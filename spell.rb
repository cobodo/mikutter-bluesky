# frozen_string_literal: true

Plugin.create(:bluesky) do
  posted = lambda do |world, post|
    Plugin.call(:posted, world, [post])
    Plugin.call(:update, world, [post])
    post
  end

  # imagesには、添付する画像を { path: ファイルのパス, alt: 説明文 } の配列で指定する
  defspell(:compose, :bluesky) do |world, body:, images: []|
    world.post(body, images:).next { |post| posted.(world, post) }.terminate(_('Blueskyに投稿できませんでした'))
  end

  defspell(:compose, :bluesky, :bluesky_post) do |world, reply_to, body:, images: []|
    world.post(body, reply_to:, images:).next { |post| posted.(world, post) }.terminate(_('Blueskyに投稿できませんでした'))
  end

  # あと何文字入力できるか。長すぎれば負の数
  def remain_charcount_of(body)
    300 - Plugin::Bluesky::RichText.length(body)
  end

  defspell(:remain_charcount, :bluesky) do |_world, body:|
    remain_charcount_of(body)
  end

  defspell(:destroy, :bluesky, :bluesky_post, condition: ->(world, post) { post.from_me?(world) }) do |world, post|
    world.destroy_post(post).next {
      Plugin.call(:destroyed, [post])
      post
    }
  end

  defspell(:favorite, :bluesky, :bluesky_post, condition: ->(world, post) { !post.favorite?(world) }) do |world, post|
    Plugin.call(:before_favorite, world, world.account, post)
    world.like(post).next {
      Plugin.call(:favorite, world, world.account, post)
      post
    }.trap { |err|
      Plugin.call(:fail_favorite, world, world.account, post)
      Delayer::Deferred.fail(err)
    }
  end

  defspell(:favorited, :bluesky, :bluesky_post, condition: ->(world, post) { post.favorite?(world) }) do |_world, _post|
    true
  end

  defspell(:unfavorite, :bluesky, :bluesky_post, condition: ->(world, post) { post.favorite?(world) }) do |world, post|
    world.unlike(post).next {
      # いいねを取り消したことを画面に反映するイベントがないので、失敗したときのものを使う
      Plugin.call(:fail_favorite, world, world.account, post)
      post
    }
  end

  defspell(:share, :bluesky, :bluesky_post, condition: ->(world, post) { !post.shared?(world) }) do |world, post|
    Plugin.call(:before_share, world.account, post)
    world.repost(post).next { |repost|
      Plugin.call(:share, world.account, post)
      repost
    }.trap { |err|
      Plugin.call(:fail_share, world.account, post)
      Delayer::Deferred.fail(err)
    }
  end

  defspell(:shared, :bluesky, :bluesky_post, condition: ->(world, post) { post.shared?(world) }) do |_world, _post|
    true
  end

  defspell(:destroy_share, :bluesky, :bluesky_post, condition: ->(world, post) { post.shared?(world) }) do |world, post|
    world.unrepost(post).next {
      Plugin.call(:destroy_share, world.account, post)
      post
    }
  end

  defspell(:around_message, :bluesky_post) do |post|
    Thread.new { post.around(true) }
  end
end
