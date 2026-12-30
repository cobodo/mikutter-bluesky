# frozen_string_literal: true

module Plugin::Bluesky
  # アカウントで見られるフィードとリストを調べる。
  # 通信が終わるまでブロックするので、メインスレッドから呼ばないこと。
  module SavedFeeds
    # type: :feedか:list、uri: at:// から始まるURI、name: 表示名
    Source = Data.define(:type, :uri, :name)

    CURATE_LIST = 'app.bsky.graph.defs#curatelist'
    MAX_PAGES = 10

    module_function

    # Blueskyで保存しているフィードとリスト、自分で作ったリストを返す。
    # 削除されたものは含まない
    # ==== Return
    # [Array] Sourceの配列
    def fetch(session)
      feed_uris, list_uris = saved_uris(session.get('app.bsky.actor.getPreferences')[:preferences])
      own = own_lists(session)
      others = (list_uris - own.map { |view| view[:uri] }).filter_map { |uri| list(session, uri) }
      sources(:feed, feeds(session, feed_uris), :displayName) + sources(:list, own + others, :name)
    end

    # ==== Args
    # [preferences] getPreferencesで得られる設定の配列
    # ==== Return
    # [Array] 保存しているフィードのURIの配列と、リストのURIの配列
    def saved_uris(preferences)
      find = ->(name) { Array(preferences).find { |pref| pref[:$type] == "app.bsky.actor.defs##{name}" } }
      if (current = find.('savedFeedsPrefV2'))
        %w[feed list].map { |type| current[:items].select { |item| item[:type] == type }.map { |item| item[:value] }.uniq }
      else
        # 古い形式では種類が区別されていないので、URIで見分ける
        old = find.('savedFeedsPref') || {}
        [*old[:pinned], *old[:saved]].uniq.partition { |uri| uri.include?('/app.bsky.feed.generator/') }
      end
    end

    def feeds(session, uris)
      uris.each_slice(25).flat_map { |slice| session.get('app.bsky.feed.getFeedGenerators', feeds: slice)[:feeds] }
    end

    # モデレーション用のリストには、見たくないアカウントが入っているので除く
    def own_lists(session)
      lists = []
      cursor = nil
      MAX_PAGES.times do
        res = session.get('app.bsky.graph.getLists', **{ actor: session.did, limit: 100, cursor: }.compact)
        lists.concat(res[:lists])
        cursor = res[:cursor]
        break unless cursor
      end
      lists.select { |view| view[:purpose] == CURATE_LIST }
    end

    # ==== Return
    # [Hash] リストの情報。削除されていればnil
    def list(session, uri)
      session.get('app.bsky.graph.getList', list: uri, limit: 1)[:list]
    rescue SessionExpiredError
      raise
    rescue APIError => e
      raise unless [400, 404].include?(e.status)
    end

    # 同じ名前のものが複数あれば、作った人のハンドルを付けて区別する
    def sources(type, views, name_key)
      count = views.map { |view| view[name_key] }.tally
      views.map do |view|
        name = view[name_key]
        name = "#{name} (@#{view.dig(:creator, :handle)})" if count[name] > 1
        Source.new(type:, uri: view[:uri], name:)
      end
    end
  end
end
