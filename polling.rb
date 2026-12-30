# frozen_string_literal: true

# ホームタイムラインと通知を定期的に受信する。
Plugin.create(:bluesky) do
  @tags = {} # DID => handler_tag
  @inboxes = {} # DID => Plugin::Bluesky::Inbox
  @failing = {} # datasource_slug => 直前の受信に失敗していればtrue
  @expired = {} # DID => ログインの有効期限が切れたことを表示済みならtrue

  subscribe(:bluesky_worlds__add).each do |world|
    tag = @tags[world.did] = handler_tag
    generate_stream(world.home, tag) { receive_home(world) }
    generate_stream(world.mentions, tag) { receive_notifications(world) }
  end

  subscribe(:bluesky_worlds__delete).each do |world|
    @tags.delete(world.did)&.then(&method(:detach))
    @inboxes.delete(world.did)
    @expired.delete(world.did)
    @failing.delete(world.home.datasource_slug)
    @failing.delete(world.mentions.datasource_slug)
  end

  # _stream_ を使っている抽出タブがある間、ブロックを定期的に呼び出して、その結果を流す
  def generate_stream(stream, tag, &receive)
    generate(:extract_receive_message, stream.datasource_slug, tags: [tag]) do |stream_input|
      Delayer::Deferred.next do
        wait_count = Float::INFINITY
        loop do
          wait_count += 1
          if wait_count >= UserConfig[:bluesky_interval]
            wait_count = 0
            messages = +receive.call.next { |result|
              @failing[stream.datasource_slug] = false
              result
            }.trap { |err|
              receive_failed(stream, err)
              []
            }
            stream_input.bulk_add(messages)
          end
          +Delayer::Deferred.sleep(60)
        end
      rescue Pluggaloid::NoReceiverError
        # このデータソースを使っている抽出タブがなくなった
      end.trap do |err|
        Delayer.new { raise err }
      end
    end
  end

  # 通信できない間、受信のたびに同じエラーを表示しないように、最初の1回だけ表示する
  def receive_failed(stream, err)
    warn err
    if err.is_a?(Plugin::Bluesky::SessionExpiredError)
      # ホームと通知の両方で失敗するので、アカウントごとに1回だけ表示する
      return if @expired[stream.world.did]
      @expired[stream.world.did] = true
      activity(:error, _('Blueskyのログインの有効期限が切れました (%{handle})') % { handle: stream.world.account.handle },
               description: _('アカウントを一度削除して、追加し直してください。'), exception: err)
    else
      return if @failing[stream.datasource_slug]
      @failing[stream.datasource_slug] = true
      activity(:error, _('%{title}を受信できませんでした') % { title: stream.title }, description: err.to_s, exception: err)
    end
  end

  def receive_home(world)
    # 受信中にアカウントが削除されることがあるので、先に取得しておく
    inbox = inbox_of(world)
    world.get('app.bsky.feed.getTimeline', limit: 50).next { |res|
      messages = res[:feed].map { |item| build_feed_item(item, world) }
      inbox.unseen_posts(messages).then do |unseen|
        unseen.each { |m| Plugin.call(:share, m.user, m.post) if m.is_a?(Plugin::Bluesky::Repost) }
        Plugin.call(:update, nil, unseen) unless unseen.empty?
      end
      messages
    }
  end

  def build_feed_item(item, world)
    # 返信先も一緒に送られてくるので、後で問い合わせなくて済むように作っておく
    parent = Plugin::Bluesky::Post.build_if_visible(item.dig(:reply, :parent), world.did)
    post = Plugin::Bluesky::Post.build(item[:post], world.did)
    post.replyto_source if parent
    reason = item[:reason]
    return post unless reason && reason[:$type] == 'app.bsky.feed.defs#reasonRepost'
    Plugin::Bluesky::Repost.build(Plugin::Bluesky::User.build(reason[:by]), post, reason[:indexedAt])
  end

  # 通知を受信して、メンションと返信と引用を返す。
  # 前回の受信より後に届いた通知は、イベントを発生させて知らせる。
  def receive_notifications(world)
    inbox = inbox_of(world)
    world.get('app.bsky.notification.listNotifications', limit: 50).next { |res|
      notifications = res[:notifications]
      arrived = inbox.arrived_notifications(notifications)
      posts = notifications.select { |n| %w[mention reply quote].include?(n[:reason]) }.map { |n| n[:uri] }
      subjects = arrived.select { |n| %w[like repost].include?(n[:reason]) }.map { |n| n[:reasonSubject] }
      Plugin::Bluesky::Post.fetch(world, (posts + subjects).compact).next { |fetched|
        dictionary = fetched.to_h { |post| [post.at_uri, post] }
        arrived.reverse_each { |n| notify_arrival(world, n, dictionary) }
        dictionary.values_at(*posts).compact
      }
    }
  end

  def notify_arrival(world, notification, posts)
    user = Plugin::Bluesky::User.build(notification[:author])
    case notification[:reason]
    when 'mention', 'reply'
      post = posts[notification[:uri]]
      Plugin.call(:mention, world, [post]) if post
    when 'quote'
      post = posts[notification[:uri]]
      Plugin.call(:quoted, world, [post]) if post
    when 'like'
      post = posts[notification[:reasonSubject]]
      return unless post
      post.liked_by!(user)
      Plugin.call(:favorite, world, user, post)
    when 'repost'
      post = posts[notification[:reasonSubject]]
      return unless post
      repost = Plugin::Bluesky::Repost.build(user, post, notification[:indexedAt])
      Plugin.call(:share, user, post)
      Plugin.call(:mention, world, [repost])
    when 'follow'
      Plugin.call(:followers_created, world, [user])
    end
  end

  def inbox_of(world)
    @inboxes[world.did] ||= Plugin::Bluesky::Inbox.new
  end
end
