# frozen_string_literal: true

require 'time'

module Plugin::Bluesky
  # 定期的に受信した内容の中から、前回までに受信していないものを見分ける
  class Inbox
    MAX_POSTS = 1000

    def initialize
      @post_uris = Set.new
      @latest = nil # これまでに受信した通知のうち、最も新しいものの日時
      @latest_keys = Set.new # @latestと同じ日時の通知
    end

    # _messages_ のうち、まだ渡されたことがないものを返す
    def unseen_posts(messages)
      unseen = messages.select { |m| @post_uris.add?(m.uri.to_s) }
      # Setは追加した順に並んでいるので、古いものから忘れる
      @post_uris = @post_uris.drop(@post_uris.size - MAX_POSTS).to_set if @post_uris.size > MAX_POSTS
      unseen
    end

    # _notifications_ のうち、前回より後に届いたものを返す。
    # 起動する前に届いていた通知を知らせないために、最初に受信したものは全て届いていたものとみなす。
    # 通知が取り消されると、古い通知が繰り上がって受信範囲に入ってくるので、日時で判断する。
    # ==== Args
    # [notifications] APIから取得した通知の配列 (Hash)
    def arrived_notifications(notifications)
      dated = notifications.map { |n| [Time.iso8601(n[:indexedAt]), key(n), n] }
      previous, previous_keys = @latest, @latest_keys
      newest = [previous, *dated.map(&:first)].compact.max
      if newest != previous
        @latest = newest
        @latest_keys = Set.new
      end
      @latest_keys |= dated.filter_map { |time, key,| key if time == newest }
      return remember_empty(notifications) if previous.nil?
      dated.filter_map { |time, key, n| n if time > previous || time == previous && !previous_keys.include?(key) }
    end

    # 通知を一度でも受信していれば真
    def notifications_received? = !@latest.nil?

    private

    # 最初の受信で通知が1件もなければ、次からは全て新しい通知になる
    def remember_empty(notifications)
      @latest = Time.at(0) if notifications.empty?
      []
    end

    def key(notification)
      [notification[:uri], notification[:reason]]
    end
  end
end
