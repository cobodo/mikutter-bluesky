# frozen_string_literal: true

module Plugin::Bluesky
  class World < Diva::Model
    MAX_MESSAGE_LENGTH = 1000 # ダイレクトメッセージの長さの上限

    register :bluesky, name: Plugin[:bluesky]._('Bluesky')

    field.string :id, required: true
    field.string :slug, required: true
    field.string :did, required: true
    field.string :service, required: true
    field.string :access_jwt, required: true
    field.string :refresh_jwt, required: true
    field.has :account, User, required: true

    alias name slug
    alias user_obj account

    # Worldは保存するたびに作り直されるので、Sessionは同じアカウントのWorldで共有する
    @sessions = {}
    @sessions_lock = Mutex.new

    class << self
      # アカウントを追加するときに、ログインしたSessionからWorldを作る
      def create(session, account)
        @sessions_lock.synchronize { @sessions[session.did] = session }
        new(id: session.did, slug: "bluesky:#{session.did}", did: session.did, service: session.service,
            access_jwt: session.access_jwt, refresh_jwt: session.refresh_jwt, account:)
      end

      def session_of(world)
        @sessions_lock.synchronize do
          @sessions[world.did] ||= Session.new(did: world.did, handle: world.account.handle, service: world.service,
                                               access_jwt: world.access_jwt, refresh_jwt: world.refresh_jwt)
        end
      end

      def forget(world)
        @sessions_lock.synchronize { @sessions.delete(world.did) }
      end
    end

    def session
      self.class.session_of(self).on_refresh { Delayer.new { save } }
    end

    # 現在のトークンやアカウントの情報を保存する
    def save
      session = self.class.session_of(self)
      merge(access_jwt: session.access_jwt, refresh_jwt: session.refresh_jwt)
      Plugin.call(:world_modify, self)
    end

    def path
      "/#{did}"
    end

    def icon
      account.icon
    end

    def title
      account.title
    end

    # ==== Return
    # [Delayer::Deferred] レスポンスのHashを渡す
    def get(nsid, **params)
      async { session.get(nsid, **params) }
    end

    # 別スレッドでブロックを実行する
    # ==== Return
    # [Delayer::Deferred] ブロックの戻り値を渡す
    def async(&)
      Plugin::Bluesky.async(&)
    end

    def home
      Stream.new(world: self, kind: 'home', title: Plugin[:bluesky]._('Blueskyホームタイムライン/%{handle}') % { handle: account.handle })
    end

    def mentions
      Stream.new(world: self, kind: 'mentions', title: Plugin[:bluesky]._('Blueskyメンション/%{handle}') % { handle: account.handle })
    end

    def messages
      Stream.new(world: self, kind: 'messages', title: Plugin[:bluesky]._('Blueskyダイレクトメッセージ/%{handle}') % { handle: account.handle })
    end

    # ==== Args
    # [source] Plugin::Bluesky::SavedFeeds::Source
    def feed(source)
      format = source.type == :feed ? Plugin[:bluesky]._('Blueskyフィード/%{handle}/%{name}') : Plugin[:bluesky]._('Blueskyリスト/%{handle}/%{name}')
      # データソースを選ぶ画面では、名前が / で区切られて階層になる
      title = format % { handle: account.handle, name: source.name.tr('/', '／') }
      Stream.new(world: self, kind: source.type.to_s, title:, source_uri: source.uri)
    end

    # 投稿する
    # ==== Args
    # [body] 本文
    # [reply_to] 返信先のPost。返信でなければnil
    # [images] 添付する画像の配列。要素は { path: ファイルのパス, alt: 説明文 }
    # [quote] 引用するPost。引用しなければnil
    # ==== Return
    # [Delayer::Deferred] 作られたPost
    def post(body, reply_to: nil, images: [], quote: nil, link_card: false, warning: nil, langs: nil, reply_from: nil, quote_disabled: nil)
      # 返信の制限は会話の最初の投稿にしか設定できない。制限できないまま投稿してしまわないようにする
      raise ArgumentError, 'reply_from is not available for replies' if reply_to && reply_from
      # 返信するとき、本文の先頭には宛先が入力されているが、Blueskyでは返信先の情報があれば宛先は必要ない
      body = body.sub(/\A@#{Regexp.escape(reply_to.user.handle)}(?:[[:space:]]+|\z)/, '') if reply_to
      async {
        reply_rules, quote_disabled = interaction_rules(reply_to, reply_from, quote_disabled)
        facets = RichText.detect(body, &method(:resolve_handle))
        media, media_view = upload_images(images)
        media, media_view = upload_link_card(facets) if link_card && !media
        record = {
          text: body,
          createdAt: Time.now.utc.iso8601(3),
          facets: (facets unless facets.empty?),
          langs: (langs unless langs.to_a.empty?),
          labels: warning && { :$type => 'com.atproto.label.defs#selfLabels', values: [{ val: warning }] },
          reply: reply_to&.reply_refs_to_self,
          embed: embed_of(media, quote)
        }.compact
        created = create_post(record, reply_rules:, quote_disabled:)
        {
          **created,
          author: { did:, handle: account.handle, displayName: account.name, avatar: account.avatar&.to_s }.compact,
          record:, embed: media_view, labels: warning && [{ val: warning }], indexedAt: record[:createdAt], likeCount: 0, repostCount: 0, viewer: {}
        }.compact
      }.next { |view|
        post = Post.build(view, did)
        quote ? post.quote!(quote) : post
      }
    end

    # Blueskyの設定で決めている、返信や引用の制限の既定値を取得する
    # ==== Return
    # [Delayer::Deferred] PostGate::Defaults
    def interaction_defaults
      async { fetch_interaction_defaults }
    end

    # _post_ を引用できるか、サーバに問い合わせて確かめる。
    # サーバは、禁止されている投稿の引用も受け付けてしまい、引用元が表示されない投稿になるため、先に確かめる必要がある
    # ==== Return
    # [Delayer::Deferred] 引用できるならPost。できなければ、その理由(String)で失敗する
    def quotable_post(post)
      Post.fetch(self, [post.at_uri]).next do |posts|
        latest = posts.first
        next Delayer::Deferred.fail(Plugin[:bluesky]._('投稿が見つかりません。削除された可能性があります。')) unless latest
        next Delayer::Deferred.fail(Plugin[:bluesky]._('投稿者が、この投稿の引用を許可していません。')) unless latest.quotable?(self)
        latest
      end
    end

    def like(post)
      async { session.create_record('app.bsky.feed.like', { subject: post.strong_ref, createdAt: Time.now.utc.iso8601(3) }) }
        .next { |res| post.add_like(account, res[:uri]) }
    end

    def unlike(post)
      uri = post.like_uri(self)
      async { session.delete_record(uri) }.next { post.remove_like(account) }
    end

    # ==== Return
    # [Delayer::Deferred] 作られたRepost
    def repost(post)
      now = Time.now.utc.iso8601(3)
      async { session.create_record('app.bsky.feed.repost', { subject: post.strong_ref, createdAt: now }) }.next { |res|
        post.add_repost(account, res[:uri])
        Repost.build(account, post, now)
      }
    end

    def unrepost(post)
      uri = post.repost_uri(self)
      async { session.delete_record(uri) }.next { post.remove_repost(account) }
    end

    # 投稿を新しい順に検索する
    # ==== Args
    # [text] 検索欄に入力された文字列
    # [count] 最大の件数
    # ==== Return
    # [Delayer::Deferred] Postの配列
    def search(text, count: 100)
      params = SearchQuery.parse(text)
      # allTimeを指定しなければ、最近の投稿だけが対象になる
      get('app.bsky.feed.searchPostsV2', **params, sort: 'recent', allTime: true, limit: count.clamp(1, 100)).next { |res|
        # サーバはミュートしているユーザの投稿も返す。投稿者を指定したときは、見ようとしているので除かない
        views = params[:authors] ? res[:posts] : res[:posts].reject { |view| view.dig(:author, :viewer, :muted) }
        views.map { |view| Post.build(view, did) }
      }.trap { |err|
        err = Plugin[:bluesky]._('期間を指定するときは、検索する語句も入力してください。') if err.is_a?(APIError) && err.status == 400 && SearchQuery.period_only?(params)
        Delayer::Deferred.fail(err)
      }
    end

    # ユーザを検索する
    # ==== Return
    # [Delayer::Deferred] Userの配列
    def search_users(text, count: 50)
      get('app.bsky.actor.searchActors', q: text.gsub(/[[:space:]]+/, ' ').strip, limit: count).next { |res|
        res[:actors].map do |view|
          user = User.build(view)
          user.bio = view[:description]
          user.relate(self, Relationship.build(view[:viewer]))
          user
        end
      }
    end

    # --- 他のユーザとの関係

    # フォローしているユーザのDIDを、_limit_ 人まで取得する。
    # 通信が終わるまでブロックするので、メインスレッドから呼ばないこと
    # ==== Return
    # [Array<String>]
    def follow_dids(limit)
      collect_pages(limit, 'com.atproto.repo.listRecords', repo: did, collection: 'app.bsky.graph.follow') do |res|
        res[:records].filter_map { |record| record.dig(:value, :subject) }
      end
    end

    # リストのメンバーのDIDを、_limit_ 人まで取得する。
    # 通信が終わるまでブロックするので、メインスレッドから呼ばないこと
    # ==== Return
    # [Array<String>]
    def list_member_dids(list_uri, limit)
      collect_pages(limit, 'app.bsky.graph.getList', list: list_uri) do |res|
        res[:items].filter_map { |item| item.dig(:subject, :did) }
      end
    end

    # ==== Return
    # [Delayer::Deferred] APIのprofileViewDetailed。関係も更新する
    def profile(user)
      get('app.bsky.actor.getProfile', actor: user.did).next { |view|
        User.build(view)
        user.relate(self, Relationship.build(view[:viewer]))
        view
      }
    end

    # ==== Return
    # [Delayer::Deferred] このアカウントから見た、_user_ との関係
    def relationship(user)
      profile(user).next { user.relationship(self) }
    end

    def follow(user)
      change_relationship(user) do |current|
        # 二重にフォローしないようにする
        current.following ? current : current.with(following: create_subject_record('app.bsky.graph.follow', user))
      end
    end

    def unfollow(user)
      change_relationship(user) do |current|
        session.delete_record(current.following) if current.following
        current.with(following: nil)
      end
    end

    def mute(user)
      change_relationship(user) do |current|
        session.post('app.bsky.graph.muteActor', { actor: user.did })
        current.with(muted: true)
      end
    end

    def unmute(user)
      change_relationship(user) do |current|
        raise_managed_by_list(current.muted_by_list) if current.muted_by_list
        session.post('app.bsky.graph.unmuteActor', { actor: user.did })
        current.with(muted: false)
      end
    end

    def block(user)
      change_relationship(user) do |current|
        current.blocking? ? current : current.with(blocking: create_subject_record('app.bsky.graph.block', user))
      end
    end

    def unblock(user)
      change_relationship(user) do |current|
        # リストによるブロックのレコードを消すと、リストの他のユーザのブロックまで解除されてしまう
        raise_managed_by_list(current.blocking_by_list) if current.blocking_by_list
        session.delete_record(current.blocking) if current.blocking
        current.with(blocking: nil)
      end
    end

    # --- ダイレクトメッセージ

    # ==== Args
    # [convo] 会話 (APIのconvoView)
    # [reply_to] 返信先のDirectMessage
    # ==== Return
    # [Delayer::Deferred] 送信したDirectMessage
    def send_message(convo, body, reply_to: nil)
      # 返信するとき、本文の先頭には宛先が入力されているが、会話の相手は決まっているので必要ない
      body = body.sub(/\A@#{Regexp.escape(reply_to.user.handle)}(?:[[:space:]]+|\z)/, '') if reply_to
      deliver(body) { convo }
    end

    # _user_ との会話に送信する。会話がなければ始める
    def send_message_to(user, body)
      deliver(body) { session.chat_get('chat.bsky.convo.getConvoForMembers', members: [user.did])[:convo] }
    end

    # ==== Return
    # [Delayer::Deferred] _convo_ の最近のDirectMessageの配列
    def conversation(convo)
      async { MessageBox.fetch_messages(session, convo) }.next { |items| items.map { |item| DirectMessage.new(item, did) } }
    end

    def destroy_post(post)
      async { session.delete_record(post.at_uri) }
    end

    def inspect
      "bluesky-world(#{account.handle})"
    end

    private

    # 複数のページに分かれているレスポンスを、_limit_ 件に達するまで続けて取得する。
    # ブロックは、レスポンスから必要な値の配列を取り出す
    def collect_pages(limit, nsid, **params)
      collected = []
      cursor = nil
      loop do
        res = session.get(nsid, limit: 100, **params, **{ cursor: }.compact)
        collected.concat(yield(res))
        # 最後まで取得したのに、同じカーソルが返され続けても終わるようにする
        return collected.first(limit) if !res[:cursor] || res[:cursor] == cursor || collected.size >= limit
        cursor = res[:cursor]
      end
    end

    # ブロックに現在の関係を渡して別スレッドで実行し、その戻り値を新しい関係とする。
    # 他のアプリで変更されていることがあるので、必ずサーバから取得し直したものを使う
    def change_relationship(user)
      async { yield Relationship.build(session.get('app.bsky.actor.getProfile', actor: user.did)[:viewer]) }.next { |changed|
        user.relate(self, changed)
        user
      }
    end

    # ==== Return
    # [String] 作ったレコードのURI
    def create_subject_record(collection, user)
      session.create_record(collection, { subject: user.did, createdAt: Time.now.utc.iso8601(3) })[:uri]
    end

    def raise_managed_by_list(name)
      raise Plugin[:bluesky]._('リスト「%{name}」によるものなので、ここでは解除できません。公式アプリなどで、リストを変更してください。') % { name: }
    end

    # ==== Return
    # [String] 送信できなかった理由。サーバのメッセージのほうが詳しければnil
    def undeliverable_reason(error)
      case error.name
      when 'NotFollowedBySender', 'MessagesDisabled'
        Plugin[:bluesky]._('相手の設定により、このアカウントからはダイレクトメッセージを送れません。')
      when 'BlockedActor', 'BlockedSubject'
        Plugin[:bluesky]._('ブロックしているか、ブロックされているため、ダイレクトメッセージを送れません。')
      when 'AccountSuspended', 'RecipientNotFound'
        Plugin[:bluesky]._('相手のアカウントが利用できない状態のため、ダイレクトメッセージを送れません。')
      when 'ConvoLocked'
        Plugin[:bluesky]._('この会話は、新しいメッセージを受け付けていません。')
      end
    end

    # ブロックが返した会話に、メッセージを送信する
    def deliver(body)
      async do
        convo = yield
        message = { text: body, facets: RichText.detect(body, &method(:resolve_handle)) }
        message.delete(:facets) if message[:facets].empty?
        view = session.chat_post('chat.bsky.convo.sendMessage', { convoId: convo[:id], message: })
        MessageBox::Item.new(view:, convo:, profiles: convo[:members].to_h { |profile| [profile[:did], profile] })
      rescue APIError => e
        reason = undeliverable_reason(e)
        raise reason ? APIError.new(e.status, nil, reason) : e
      end.next { |item| DirectMessage.new(item, did) }
    end

    # ==== Args
    # [media] 添付する画像を表す値。なければnil
    # [quote] 引用するPost。なければnil
    # ==== Return
    # [Hash] 投稿するレコードのembedに入れる値。何も添付しなければnil
    def embed_of(media, quote)
      return media unless quote
      record = { :$type => 'app.bsky.embed.record', record: quote.strong_ref }
      media ? { :$type => 'app.bsky.embed.recordWithMedia', record:, media: } : record
    end

    # ==== Return
    # [Array] 投稿するレコードに入れる値と、投稿した後に表示するための値。画像がなければどちらもnil
    def upload_images(images)
      return if images.empty?
      raise ImageError, Plugin[:bluesky]._('画像は%{max}枚まで添付できます。') % { max: ImageFile::MAX_COUNT } if images.size > ImageFile::MAX_COUNT
      # 途中に使えない画像があったときに無駄にならないように、全て変換できてからアップロードする
      uploaded = images.map { |image| [ImageFile.load(image[:path]), image[:alt].to_s.strip] }.map { |file, alt|
        { image: session.upload_blob(file.data, file.mime_type), alt:, aspectRatio: { width: file.width, height: file.height } }
      }
      views = uploaded.map { |image|
        { thumb: cdn_url('feed_thumbnail', image[:image]), fullsize: cdn_url('feed_fullsize', image[:image]), **image.slice(:alt, :aspectRatio) }
      }
      if uploaded.size <= ImageFile::MAX_COUNT_WITHOUT_GALLERY
        [{ :$type => 'app.bsky.embed.images', images: uploaded }, { :$type => 'app.bsky.embed.images#view', images: views }]
      else
        gallery = 'app.bsky.embed.gallery'
        [{ :$type => gallery, items: uploaded.map { |image| { :$type => "#{gallery}#image", **image } } },
         { :$type => "#{gallery}#view", items: views.map { |view| { :$type => "#{gallery}#viewImage", thumbnail: view[:thumb], **view.except(:thumb) } } }]
      end
    end

    # 本文の最初のリンクのリンクカードを作る
    # ==== Return
    # upload_imagesと同じ
    def upload_link_card(facets)
      url = RichText.first_link(facets) or raise LinkCardError, Plugin[:bluesky]._('リンクカードにするURLが、本文にありません。')
      card = LinkCard.fetch(url)
      thumb = session.upload_blob(card.image.data, card.image.mime_type) if card.image
      external = card.to_h.slice(:uri, :title, :description)
      [{ :$type => 'app.bsky.embed.external', external: { **external, thumb: }.compact },
       { :$type => 'app.bsky.embed.external#view', external: { **external, thumb: thumb && cdn_url('feed_thumbnail', thumb) }.compact }]
    end

    def cdn_url(size, blob)
      "https://cdn.bsky.app/img/#{size}/plain/#{did}/#{blob.dig(:ref, :$link)}"
    end

    # 指定されていない制限は、アカウントの既定値に従う。
    # 既定値がわからないときは、制限しないまま公開してしまわないように、投稿しない
    # ==== Return
    # [Array] 返信できる人を表すルールと、引用を禁止するかどうか
    def interaction_rules(reply_to, reply_from, quote_disabled)
      defaults = fetch_interaction_defaults if quote_disabled.nil? || reply_from.nil? && !reply_to
      reply_rules = reply_from ? PostGate::REPLY_RULES.fetch(reply_from) : (defaults.reply_rules unless reply_to)
      [reply_rules, quote_disabled.nil? ? defaults.quote_disabled : quote_disabled]
    end

    def fetch_interaction_defaults
      PostGate.defaults(session.get('app.bsky.actor.getPreferences')[:preferences])
    end

    # 投稿のレコードを作る。返信や引用を制限するなら、制限がない状態で公開されないように、まとめて作る
    # ==== Return
    # [Hash] 作った投稿の { uri:, cid: }
    def create_post(record, reply_rules:, quote_disabled:)
      rkey = PostGate.generate_tid
      gates = PostGate.records("at://#{did}/app.bsky.feed.post/#{rkey}", record[:createdAt], reply_rules:, quote_disabled:)
      return session.create_record('app.bsky.feed.post', record) if gates.empty?
      session.create_records(rkey, { 'app.bsky.feed.post' => record, **gates }).first
    end

    def resolve_handle(handle)
      session.get('com.atproto.identity.resolveHandle', handle:)[:did]
    rescue APIError
      nil # 存在しないハンドルは、ただの文字列として投稿する
    end
  end

  # 抽出タブのデータソース
  class Stream < Diva::Model
    field.has :world, World, required: true
    field.string :kind, required: true
    field.string :title, required: true
    field.string :source_uri # フィードやリストの、at:// から始まるURI

    # ハンドルは変わることがあるので、DIDを使う
    def datasource_slug
      [:bluesky, world.did, kind, source_uri].compact.join('-').to_sym
    end

    # このStreamに流れる投稿をするユーザ
    # ==== Return
    # [Jetstream::Audience]
    # [nil] ユーザでは決まらないので、新しい投稿をすぐに知ることはできない
    def audience
      limit = Jetstream::MAX_DIDS
      case kind
      when 'home'
        Jetstream::Audience.new(owner: world.did, collection: 'app.bsky.graph.follow',
                                fetch: -> { [world.did, *world.follow_dids(limit - 1)] })
      when 'list'
        Jetstream::Audience.new(owner: source_uri.delete_prefix('at://').split('/').first, collection: 'app.bsky.graph.listitem',
                                fetch: -> { world.list_member_dids(source_uri, limit) })
      end
    end

    def path
      ['', world.did, kind, source_uri&.delete_prefix('at://')].compact.join('/')
    end
  end
end
