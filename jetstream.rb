# frozen_string_literal: true

require 'json'
require_relative 'web_socket'

module Plugin::Bluesky
  # フォローしているユーザやリストのメンバーの、新しい投稿とリポストを、
  # Jetstream（ https://bsky.network/docs/jetstream/ ）から受け取って知らせる。
  # 別スレッドで接続し、切断されたら接続し直す。
  #
  # v2は絞り込む条件をURLでしか渡せず、対象のユーザが数百人いると長すぎて拒否されるので、
  # 接続してから条件を送れるv1を使う。
  class Jetstream
    ENDPOINTS = %w[
      wss://jetstream1.us-west.bsky.network
      wss://jetstream2.us-east.bsky.network
    ].freeze

    POST_COLLECTIONS = %w[app.bsky.feed.post app.bsky.feed.repost].freeze
    MAX_DIDS = 10_000 # サーバが受け付ける人数の上限

    PING_INTERVAL = 30 # 何も届かなければ、この秒数ごとに接続を確認する
    DEAD_AFTER = 90    # この秒数の間何も届かなければ、切断されたとみなす
    STABLE_AFTER = 60  # この秒数の間接続できていれば、次に切断されたときはすぐに接続し直す
    RELOAD_DELAY = 3   # 対象のユーザが変わったとき、この秒数の間続けて変わらなければ取得し直す
    RETRY_MIN = 5
    RETRY_MAX = 300

    # 誰の投稿を受信するか。
    # owner: 対象のユーザを決めている人のDID。自分か、リストの作者
    # collection: 対象のユーザを増減させたときに、ownerのリポジトリで変更されるレコードの種類
    # fetch: 対象のユーザのDIDの配列を返すProc。通信するので、接続用のスレッドで呼び出す
    Audience = Data.define(:owner, :collection, :fetch)

    # ==== Args
    # [on_arrival] 新しい投稿があったか、その可能性があるときに、接続用のスレッドで呼び出される
    def initialize(audience, endpoints: ENDPOINTS, &on_arrival)
      @audience = audience
      @members = Set.new
      @endpoints = endpoints
      @on_arrival = on_arrival
      @stopping = Thread::Queue.new # 止めるときに閉じる
    end

    def start
      @thread ||= Thread.new { run }
      self
    end

    # 接続を切る。スレッドの終了は待たない
    def stop
      @stopping.close
      self
    end

    def stopped? = @stopping.closed?

    # サーバから届いた1つのイベントが、何を表しているかを調べる
    # ==== Return
    # [Symbol] :post 対象のユーザの新しい投稿かリポスト
    # [Symbol] :members 対象のユーザが変わったかもしれない
    # [nil] それ以外
    def classify(event)
      commit = event['commit'] if event.is_a?(Hash) && event['kind'] == 'commit'
      return unless commit.is_a?(Hash)
      if POST_COLLECTIONS.include?(commit['collection'])
        # リストの作者がメンバーでなくても、その投稿は届く
        :post if commit['operation'] == 'create' && @members.include?(event['did'])
      elsif commit['collection'] == @audience.collection
        :members if event['did'] == @audience.owner
      end
    end

    # 対象のユーザを取得して、受信したいものをサーバに伝えるメッセージを作る
    def options
      @members = @audience.fetch.call.first(MAX_DIDS).to_set
      # DIDを1つも指定しないと全員の投稿が届くが、ownerが必ず含まれるので、そうはならない
      dids = [@audience.owner, *@members].uniq.first(MAX_DIDS)
      JSON.generate(type: 'options_update',
                    payload: { wantedCollections: [*POST_COLLECTIONS, @audience.collection], wantedDids: dids })
    end

    private

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def run
      retry_after = RETRY_MIN
      @endpoints.cycle.with_index do |endpoint, count|
        break if stopped?
        started = now
        begin
          # つながっていない間の投稿は届かないので、接続し直したときは確認してもらう
          listen(endpoint, reconnected: count.positive?)
        rescue StandardError => e
          warn "Bluesky Jetstream: #{e.class}: #{e.message}" unless stopped?
        end
        retry_after = RETRY_MIN if now - started >= STABLE_AFTER
        # 多くのクライアントが同時に接続し直さないように、ばらつかせる
        @stopping.pop(timeout: retry_after * rand(1.0..1.5))
        retry_after = [retry_after * 2, RETRY_MAX].min
      end
    end

    def listen(endpoint, reconnected:)
      message = options
      return if stopped?
      socket = WebSocket.new("#{endpoint}/subscribe?requireHello=true")
      socket.send_text(message)
      @on_arrival.call if reconnected
      last_received = last_ping = now
      @reload_at = nil
      until stopped?
        # 止めるように言われたら、すぐに終われるようにする
        received = socket.receive(1)
        if received
          last_received = now
          handle(received) if received.is_a?(String)
        elsif now - last_received >= DEAD_AFTER
          raise WebSocket::ClosedError, 'no response'
        elsif now - [last_received, last_ping].max >= PING_INTERVAL
          socket.ping
          last_ping = now
        end
        reload(socket) if @reload_at && now >= @reload_at
      end
    ensure
      socket&.close
    end

    def reload(socket)
      @reload_at = nil
      socket.send_text(options)
      @on_arrival.call
    end

    def handle(text)
      case classify(JSON.parse(text))
      when :post
        @on_arrival.call
      when :members
        # 続けて変更されることがあり、変更がサーバに反映されるまで時間もかかるので、少し待つ
        @reload_at = now + RELOAD_DELAY
      end
    rescue JSON::ParserError
      # 解釈できないメッセージは無視する
    end
  end
end
