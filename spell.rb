# frozen_string_literal: true

Plugin.create(:bluesky) do
  posted = lambda do |world, post|
    Plugin.call(:posted, world, [post])
    Plugin.call(:update, world, [post])
    post
  end

  defspell(:compose, :bluesky) do |world, body:|
    world.post(body).next { |post| posted.(world, post) }.terminate(_('Blueskyに投稿できませんでした'))
  end

  defspell(:compose, :bluesky, :bluesky_post) do |world, reply_to, body:|
    world.post(body, reply_to:).next { |post| posted.(world, post) }.terminate(_('Blueskyに投稿できませんでした'))
  end

  defspell(:remain_charcount, :bluesky) do |_world, body:|
    300 - Plugin::Bluesky::RichText.length(body)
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

  # Bluesky以外のアカウントを選んだまま、いいねやリポストをしようとしたら、切り替えるように案内する。
  # タイムラインのボタンは、対応するspellがなくても何も表示しないので、案内を表示するspellを返す
  filter_search_spell do |yielder, name, models, optional|
    if %i[favorite share].include?(name.to_sym) && models.size == 2
      (post,), (world,) = models.partition { |m| m.is_a?(Plugin::Bluesky::Post) }
      if post && world && !world.is_a?(Plugin::Bluesky::World) && Plugin.collect(:worlds).include?(world)
        yielder << Plugin::Spell::Spell.new(name.to_sym, Set[world.class.slug, :bluesky_post], nil,
                                            ->(w, _post) { guide_to_switch_world(w) })
      end
    end
    [yielder, name, models, optional]
  end

  def guide_to_switch_world(world)
    # 1回の操作で、いいねとリポストを両方しようとすることもあるので、同時に2つは表示しない
    return if @guiding
    @guiding = true
    dialog(_('Blueskyのアカウントに切り替えてください')) {
      label _("Blueskyの投稿へのいいねやリポストは、Blueskyのアカウントで行います。\n画面左上のアイコンから、アカウントを切り替えてください。")
      label _('選択中のアカウント：%{title}') % { title: world.title }
    }.next { @guiding = false }.trap { @guiding = false }
    nil
  end

  defspell(:around_message, :bluesky_post) do |post|
    Thread.new { post.around(true) }
  end
end
