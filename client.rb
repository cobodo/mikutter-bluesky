# frozen_string_literal: true

require 'json'
require 'net/http'
require 'openssl'
require 'uri'

module Plugin::Bluesky
  # サーバがエラーを返した
  class APIError < StandardError
    attr_reader :status, :name

    def initialize(status, name, message)
      super([name, message].compact.reject(&:empty?).join(': ').then { |s| s.empty? ? "HTTP #{status}" : s })
      @status = status
      @name = name
    end
  end

  # トークンの有効期限が切れていて更新もできないので、ログインし直す必要がある
  class SessionExpiredError < APIError; end

  # アプリパスワードに、ダイレクトメッセージの利用が許可されていない
  class ChatNotAllowedError < APIError; end

  # XRPC（ https://atproto.com/specs/xrpc ）のリクエストを送る。
  # 通信が終わるまでブロックするので、メインスレッドから呼ばないこと。
  module XRPC
    OPEN_TIMEOUT = 10
    READ_TIMEOUT = 30

    module_function

    # パスワードやトークンを平文で送らないため、httpsのURLだけを受け付ける。
    # ただし、開発用に自分自身への接続はhttpでもよい。
    # ==== Return
    # [String] 末尾の/やパスを取り除いたURL。使えないURLならnil
    def normalize_service(url)
      url = url.to_s.strip
      url = "https://#{url}" unless url.include?('://')
      uri = URI.parse(url)
      return unless uri.is_a?(URI::HTTP) && !uri.host.to_s.empty? && !uri.userinfo
      return unless uri.scheme == 'https' || %w[localhost 127.0.0.1 [::1]].include?(uri.host)
      uri.port == uri.default_port ? "#{uri.scheme}://#{uri.host}" : "#{uri.scheme}://#{uri.host}:#{uri.port}"
    rescue URI::InvalidURIError
      nil
    end

    # ==== Args
    # [service] サーバのURL
    # [method] :get または :post
    # [nsid] メソッド名。"app.bsky.feed.getTimeline" など
    # [token] アクセストークン。不要ならnil
    # [params] クエリ。値が配列なら、同じ名前で複数回送る
    # [body] JSONとして送るHashか、そのまま送るバイト列(String)
    # [content_type] bodyがバイト列のときの、その種類
    # [proxy] リクエストを中継してもらうサービス。サーバ自身が処理するならnil
    # ==== Return
    # [Hash] レスポンス。キーはSymbol
    def request(service, method, nsid, token: nil, params: {}, body: nil, content_type: 'application/json', proxy: nil)
      uri = URI.parse("#{service}/xrpc/#{nsid}")
      uri.query = URI.encode_www_form(params) unless params.empty?
      req = method == :post ? Net::HTTP::Post.new(uri) : Net::HTTP::Get.new(uri)
      req['Accept'] = 'application/json'
      req['Authorization'] = "Bearer #{token}" if token
      req['Atproto-Proxy'] = proxy if proxy
      if body
        req['Content-Type'] = content_type
        req.body = body.is_a?(String) ? body : JSON.generate(body)
      end
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https',
                                                     open_timeout: OPEN_TIMEOUT, read_timeout: READ_TIMEOUT) { |http| http.request(req) }
      parse(response)
    end

    def parse(response)
      content = response.body.to_s.dup.force_encoding(Encoding::UTF_8)
      json = begin
        content.empty? ? {} : JSON.parse(content, symbolize_names: true)
      rescue JSON::ParserError
        nil
      end
      return json if response.is_a?(Net::HTTPSuccess) && json.is_a?(Hash)
      json = {} unless json.is_a?(Hash)
      raise APIError.new(response.code.to_i, json[:error].to_s, json[:message].to_s)
    end
  end

  # ログイン状態を持ち、アクセストークンの期限が切れたら自動的に更新する。
  # 更新するとそれまでのリフレッシュトークンは使えなくなるので、
  # 同じアカウントのSessionは1つだけにして、更新のたびに保存しなければならない。
  class Session
    attr_reader :did, :handle, :service, :access_jwt, :refresh_jwt

    # アプリパスワードでログインする
    # ==== Args
    # [service] サーバのURL。Blueskyなら https://bsky.social
    # [identifier] ハンドルまたはメールアドレス
    # [password] アプリパスワード
    def self.login(service, identifier, password)
      res = XRPC.request(service, :post, 'com.atproto.server.createSession',
                         body: { identifier:, password: })
      new(did: res[:did], handle: res[:handle], service: pds_of(res[:didDoc]) || service,
          access_jwt: res[:accessJwt], refresh_jwt: res[:refreshJwt])
    end

    # DIDドキュメントから、アカウントのデータがあるサーバのURLを得る
    def self.pds_of(did_doc)
      services = did_doc.is_a?(Hash) ? Array(did_doc[:service]) : []
      pds = services.find { |s| s.is_a?(Hash) && s[:id].to_s.end_with?('#atproto_pds') }
      XRPC.normalize_service(pds[:serviceEndpoint]) if pds
    end

    def initialize(did:, handle:, service:, access_jwt:, refresh_jwt:)
      @did = did
      @handle = handle
      @service = service
      @access_jwt = access_jwt
      @refresh_jwt = refresh_jwt
      @mutex = Mutex.new
      @on_refresh = nil
      @expired = nil
    end

    # トークンが更新されたときに呼ばれるブロックを設定する
    def on_refresh(&block)
      @on_refresh = block
      self
    end

    def get(nsid, **params)
      with_token { |token| XRPC.request(service, :get, nsid, token:, params:) }
    end

    def post(nsid, body)
      with_token { |token| XRPC.request(service, :post, nsid, token:, body:) }
    end

    # ダイレクトメッセージは別のサービスが扱っているので、サーバに中継してもらう
    CHAT_SERVICE = 'did:web:api.bsky.chat#bsky_chat'

    def chat_get(nsid, **params)
      chat { |token| XRPC.request(service, :get, nsid, token:, params:, proxy: CHAT_SERVICE) }
    end

    def chat_post(nsid, body)
      chat { |token| XRPC.request(service, :post, nsid, token:, body:, proxy: CHAT_SERVICE) }
    end

    # ファイルをアップロードする。レコードから参照しなければ、公開されずに消える
    # ==== Return
    # [Hash] レコードからこのファイルを参照するための値
    def upload_blob(data, mime_type)
      with_token { |token|
        XRPC.request(service, :post, 'com.atproto.repo.uploadBlob', token:, body: data, content_type: mime_type)
      }[:blob]
    end

    # 自分のリポジトリにレコードを作る
    def create_record(collection, record)
      post('com.atproto.repo.createRecord',
           { repo: did, collection:, record: { :$type => collection, **record } })
    end

    # 自分のリポジトリに、複数のレコードをまとめて作る。どれかが作れなければ、全て作られない
    # ==== Args
    # [rkey] レコードキー。全てのレコードで同じものを使う
    # [records] コレクション名 => レコード
    # ==== Return
    # [Array] 作ったレコードの { uri:, cid: }。 _records_ と同じ順番
    def create_records(rkey, records)
      writes = records.map { |collection, record|
        { :$type => 'com.atproto.repo.applyWrites#create', collection:, rkey:, value: { :$type => collection, **record } }
      }
      post('com.atproto.repo.applyWrites', { repo: did, writes: })[:results].map { |result| result.slice(:uri, :cid) }
    end

    # 自分のリポジトリからレコードを消す
    def delete_record(uri)
      repo, collection, rkey = uri.to_s.delete_prefix('at://').split('/', 3)
      raise ArgumentError, "not my record: #{uri}" unless repo == did && rkey
      post('com.atproto.repo.deleteRecord', { repo:, collection:, rkey: })
    end

    private

    def chat(&)
      with_token(&)
    rescue APIError => e
      raise unless e.name == 'InvalidToken' && e.message.include?('Bad token method')
      raise ChatNotAllowedError.new(e.status, nil, 'このアプリパスワードでは、ダイレクトメッセージを使えません。' \
                                                   'ダイレクトメッセージへのアクセスを許可したアプリパスワードを発行して、アカウントを追加し直してください。')
    end

    def with_token
      token = access_jwt
      begin
        yield token
      rescue APIError => e
        raise unless e.status == 401 || e.name == 'ExpiredToken'
        refresh(token)
        yield access_jwt
      end
    end

    # _expired_ は期限切れだったトークン。待っている間に他のスレッドが更新していたら何もしない
    def refresh(expired)
      @mutex.synchronize do
        return if access_jwt != expired
        raise @expired if @expired
        res = begin
          XRPC.request(service, :post, 'com.atproto.server.refreshSession', token: refresh_jwt)
        rescue APIError => e
          raise unless [400, 401].include?(e.status)
          raise @expired = SessionExpiredError.new(e.status, e.name, e.message)
        end
        @handle = res[:handle]
        @access_jwt = res[:accessJwt]
        @refresh_jwt = res[:refreshJwt]
      end
      @on_refresh&.call(self)
    end
  end
end
