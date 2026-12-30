# frozen_string_literal: true

# ホームタイムラインと通知、フィードとリスト、ダイレクトメッセージを定期的に受信する。
Plugin.create(:bluesky) do
  @generators = {} # datasource_slug => 受信しているPluggaloid::StreamGenerator
  @message_boxes = {} # DID => Plugin::Bluesky::MessageBox
  @inboxes = {} # DID => Plugin::Bluesky::Inbox
  @failing = {} # datasource_slug => 直前の受信に失敗していればtrue
  @expired = {} # DID => ログインの有効期限が切れたことを表示済みならtrue

  subscribe(:bluesky_worlds__add).each do |world|
    generate_stream(world.home) { receive_home(world) }
    generate_stream(world.mentions) { receive_notifications(world) }
    generate_stream(world.messages) { receive_messages(world) }
  end

  subscribe(:bluesky_worlds__delete).each do |world|
    stop_stream(world.home)
    stop_stream(world.mentions)
    stop_stream(world.messages)
    @message_boxes.delete(world.did)
    @inboxes.delete(world.did)
    @expired.delete(world.did)
  end

  subscribe(:bluesky_feeds__add).each do |stream|
    generate_stream(stream) { receive_feed(stream) }
  end

  subscribe(:bluesky_feeds__delete).each { |stream| stop_stream(stream) }

  # StreamGeneratorは、tagsを付けて作ってもdetach(tag)では止まらないので、直接止める
  def stop_stream(stream)
    @generators.delete(stream.datasource_slug)&.detach
    @failing.delete(stream.datasource_slug)
  end

  # _stream_ を使っている抽出タブがある間、ブロックを定期的に呼び出して、その結果を流す
  def generate_stream(stream, &receive)
    @generators[stream.datasource_slug] = generate(:extract_receive_message, stream.datasource_slug) do |stream_input|
      Delayer::Deferred.next do
        wait_count = Float::INFINITY
        until stream_input.die?
          wait_count += 1
          if wait_count >= UserConfig[:bluesky_interval]
            wait_count = 0
            messages = +receive.call.next { |result|
              @failing[stream.datasource_slug] = false
              result
            }.trap { |err|
              # 通信している間に、抽出タブやアカウントが削除されていることがある
              receive_failed(stream.world, stream.datasource_slug, stream.title, err) unless stream_input.die?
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
  # ==== Args
  # [key] 何の受信に失敗したかを区別するためのキー
  # [title] 受信できなかったものの名前
  def receive_failed(world, key, title, err)
    warn err
    if err.is_a?(Plugin::Bluesky::SessionExpiredError)
      # すべての受信が失敗するので、アカウントごとに1回だけ表示する
      return if @expired[world.did]
      @expired[world.did] = true
      activity(:error, _('Blueskyのログインの有効期限が切れました (%{handle})') % { handle: world.account.handle },
               description: _('アカウントを一度削除して、追加し直してください。'), exception: err)
    else
      return if @failing[key]
      @failing[key] = true
      activity(:error, _('%{title}を受信できませんでした') % { title: }, description: err.to_s, exception: err)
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

  # フィードやリストには、フォローしていない人の投稿も含まれるので、ホームとは違ってイベントは発生させない
  def receive_feed(stream)
    world = stream.world
    received =
      if stream.kind == 'feed'
        world.get('app.bsky.feed.getFeed', feed: stream.source_uri, limit: 50)
      else
        world.get('app.bsky.feed.getListFeed', list: stream.source_uri, limit: 50)
      end
    received.next { |res| res[:feed].map { |item| build_feed_item(item, world) } }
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

  # 公開されている投稿ではないので、updateやmentionなどのイベントは発生させない
  def receive_messages(world)
    box = @message_boxes[world.did] ||= Plugin::Bluesky::MessageBox.new
    world.async { box.receive(world.session) }.next { |received|
      build = ->(item) { Plugin::Bluesky::DirectMessage.new(item, world.did) }
      notify_messages(received.arrived.map(&build))
      received.messages.map(&build)
    }
  end

  # 設定の「通知→ダイレクトメッセージ受信」に従って、届いたことを知らせる
  def notify_messages(messages)
    return if messages.empty?
    messages.each { |m| Plugin.call(:popup_notify, m.user, m.description) } if UserConfig[:notify_direct_message]
    sound = UserConfig[:notify_sound_direct_message].to_s
    Plugin.call(:play_sound, sound) if !sound.empty? && File.exist?(sound)
  end

  def inbox_of(world)
    @inboxes[world.did] ||= Plugin::Bluesky::Inbox.new
  end
end
