# frozen_string_literal: true

require_relative 'widget/relationship_bar'

# プロフィールタブ
Plugin.create(:bluesky) do
  # deffragmentのブロックのselfはFragmentで、通信が終わった後はこのプラグインのメソッドを呼べないため
  bluesky = self

  defmodelviewer(Plugin::Bluesky::User) do |user|
    [
      [_('名前'), user.name],
      [_('ハンドル'), "@#{user.handle}"]
    ]
  end

  deffragment(Plugin::Bluesky::User, :bio, _('ユーザについて')) do |user|
    set_icon user.icon
    container = Gtk::Box.new(:vertical, 8)
    container.margin = 4
    details = Gtk::Box.new(:vertical, 8)
    container.pack_start(details, expand: false)
    current = Plugin::Bluesky.current_world
    Plugin.collect(:bluesky_worlds).each do |world|
      bar = Plugin::Bluesky::RelationshipBar.new(world, user)
      container.pack_start(bar, expand: false)
      world.profile(user).next { |view|
        bar.refresh
        bluesky.profile_details(details, view) if world.did == current.did
      }.terminate(_('プロフィールを取得できませんでした')).trap { bar.failed }
    end
    nativewidget container
  end

  deffragment(Plugin::Bluesky::User, :user_timeline, _('ユーザタイムライン')) do |user|
    set_icon Skin[:timeline]
    reposted = {} # このユーザがリポストした投稿のURI => その日時
    tl = timeline(nil) do
      order { |message| (reposted[message.uri.to_s] || message.created).to_i }
    end
    world = Plugin::Bluesky.current_world
    world&.get('app.bsky.feed.getAuthorFeed', actor: user.did, limit: 50)&.next { |res|
      tl << res[:feed].map do |item|
        message = bluesky.build_feed_item(item, world)
        next message unless message.is_a?(Plugin::Bluesky::Repost)
        reposted[message.post.uri.to_s] = message.created
        message.post
      end
    }&.terminate(_('ユーザの投稿を取得できませんでした'))
  end

  # ==== Args
  # [container] 表示する場所
  # [view] APIのprofileViewDetailed
  def profile_details(container, view)
    return if container.destroyed?
    text = view[:description].to_s
    unless text.empty?
      score = Plugin::Bluesky::Score.build(Plugin::Bluesky::RichText.parse(text, Plugin::Bluesky::RichText.detect(text)), nil, nil)
      container.pack_start(Gtk::IntelligentTextview.new(score), expand: false)
    end
    counts = { _('フォロー') => :followsCount, _('フォロワー') => :followersCount, _('投稿') => :postsCount }
    summary = counts.map { |label, key| "#{label}: #{view[key].to_i}" }.join('　')
    if view[:createdAt]
      summary += "　#{_('開始日')}: #{Time.iso8601(view[:createdAt]).localtime.strftime('%Y/%m/%d')}"
    end
    label = Gtk::Label.new(summary)
    label.halign = :start
    label.wrap = true
    container.pack_start(label, expand: false)
    container.show_all
  end

  # ミュートやブロックをしてよいか確認する
  def confirm_action(title, message, user)
    dialog(title) {
      label message
      link user
    }
  end
end
