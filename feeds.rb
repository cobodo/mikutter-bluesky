# frozen_string_literal: true

# フィードとリストを、抽出タブのデータソースとして選べるようにする
Plugin.create(:bluesky) do
  # 一覧を更新する間隔（分）。公式アプリなどでフィードやリストが増減したら、この間隔で反映する
  feeds_interval = 10

  # すべてのアカウントの、フィードとリストのStream
  defevent :bluesky_feeds, prototype: [Pluggaloid::COLLECT]

  collection(:bluesky_feeds) do |feeds|
    watching = {} # DID => 一覧を更新し続けている間、そのWorld

    subscribe(:bluesky_worlds__add).each do |world|
      watching[world.did] = world
      Delayer::Deferred.next {
        while watching[world.did].equal?(world)
          sources = +fetch_feeds(world)
          # 通信している間にアカウントが削除されることがある
          break unless watching[world.did].equal?(world)
          # 取得できなければ、受信しているものを止めないように、前回の一覧を使い続ける
          feeds.rewind { |streams| streams.reject { |s| s.world.did == world.did } + sources.map(&world.method(:feed)) } if sources
          +Delayer::Deferred.sleep(60 * (sources ? feeds_interval : 1))
        end
      }.terminate
    end

    subscribe(:bluesky_worlds__delete).each do |world|
      watching.delete(world.did)
      @failing.delete("#{world.did}-feeds")
      feeds.rewind { |streams| streams.reject { |s| s.world.did == world.did } }
    end
  end

  collection(:message_stream) do |message_stream|
    subscribe(:bluesky_feeds__add).each(&message_stream.method(:add))
    subscribe(:bluesky_feeds__delete).each(&message_stream.method(:delete))
  end

  # ==== Return
  # [Delayer::Deferred] Plugin::Bluesky::SavedFeeds::Sourceの配列。取得できなければnil
  def fetch_feeds(world)
    key = "#{world.did}-feeds"
    world.async { Plugin::Bluesky::SavedFeeds.fetch(world.session) }.next { |sources|
      @failing.delete(key)
      sources
    }.trap { |err|
      receive_failed(world, key, _('Blueskyのフィードとリストの一覧/%{handle}') % { handle: world.account.handle }, err) if Plugin.collect(:bluesky_worlds).include?(world)
      nil
    }
  end
end
