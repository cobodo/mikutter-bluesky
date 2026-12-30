# frozen_string_literal: true

require 'time'

module Plugin::Bluesky
  # 1つのアカウントのダイレクトメッセージを受信して、最近のものを持っておく。
  # 通信が終わるまでブロックするので、メインスレッドから呼ばないこと。
  class MessageBox
    # 受信したメッセージ。viewとconvoはAPIのmessageViewとconvoView、profilesは { DID => profileViewBasic }
    Item = Data.define(:view, :convo, :profiles)
    # messages: 最近のメッセージ全て、arrived: そのうち、前回の受信より後に相手から届いたもの
    Received = Data.define(:messages, :arrived)

    MAX_CONVOS = 20
    MAX_MESSAGES = 50
    MESSAGE_TYPE = 'chat.bsky.convo.defs#messageView'

    def self.fetch_messages(session, convo)
      res = session.chat_get('chat.bsky.convo.getMessages', convoId: convo[:id], limit: MAX_MESSAGES)
      profiles = [*convo[:members], *res[:relatedProfiles]].to_h { |profile| [profile[:did], profile] }
      # 削除されたメッセージや、グループへの参加を知らせるものなどは除く
      res[:messages].select { |view| view[:$type] == MESSAGE_TYPE }.map { |view| Item.new(view:, convo:, profiles:) }
    end

    def initialize
      @revs = {} # convoのid => 前回受信したときのrev
      @items = {} # convoのid => Itemの配列
      @started = nil # 最初に受信した時点で、最も新しいメッセージの日時
    end

    def receive(session)
      convos = session.chat_get('chat.bsky.convo.listConvos', limit: MAX_CONVOS, status: 'accepted')[:convos]
      # 変化のなかった会話は、取得し直さない
      changed = convos.reject { |convo| @revs[convo[:id]] == convo[:rev] }.map { |convo| [convo, fetch(session, convo)] }
      arrived = @started ? changed.flat_map { |convo, items| arrived_items(session.did, convo, items) } : []
      changed.each do |convo, items|
        @revs[convo[:id]] = convo[:rev]
        @items[convo[:id]] = items
      end
      @started ||= newest(@items.values.flatten) || Time.at(0)
      # 退出したものなど、一覧からなくなった会話は忘れる
      ids = convos.map { |convo| convo[:id] }
      [@revs, @items].each { |hash| hash.keep_if { |id, _| ids.include?(id) } }
      Received.new(messages: @items.values.flatten, arrived:)
    end

    private

    def fetch(session, convo)
      self.class.fetch_messages(session, convo)
    rescue SessionExpiredError, ChatNotAllowedError
      raise
    rescue APIError => e
      raise unless e.status == 400
      [] # 一覧を取得した後に退出した
    end

    # ミュートしている会話のものは、届いたことを知らせない
    def arrived_items(did, convo, items)
      return [] if convo[:muted]
      known = @items.fetch(convo[:id], [])
      since = newest(known) || @started
      known_ids = known.map { |item| item.view[:id] }
      items.select do |item|
        item.view.dig(:sender, :did) != did && !known_ids.include?(item.view[:id]) && sent_at(item) >= since
      end
    end

    def newest(items) = items.map { |item| sent_at(item) }.max

    def sent_at(item) = Time.iso8601(item.view[:sentAt])
  end
end
