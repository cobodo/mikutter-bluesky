# frozen_string_literal: true

module Plugin::Bluesky
  class World < Diva::Model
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
    def post(body, reply_to: nil, images: [], quote: nil)
      # 返信するとき、本文の先頭には宛先が入力されているが、Blueskyでは返信先の情報があれば宛先は必要ない
      body = body.sub(/\A@#{Regexp.escape(reply_to.user.handle)}(?:[[:space:]]+|\z)/, '') if reply_to
      async {
        media, media_view = upload_images(images)
        record = {
          text: body,
          createdAt: Time.now.utc.iso8601(3),
          facets: RichText.detect(body, &method(:resolve_handle)),
          reply: reply_to&.reply_refs_to_self,
          embed: embed_of(media, quote)
        }.compact
        record.delete(:facets) if record[:facets].empty?
        created = session.create_record('app.bsky.feed.post', record)
        {
          **created,
          author: { did:, handle: account.handle, displayName: account.name, avatar: account.avatar&.to_s }.compact,
          record:, embed: media_view, indexedAt: record[:createdAt], likeCount: 0, repostCount: 0, viewer: {}
        }.compact
      }.next { |view|
        post = Post.build(view, did)
        quote ? post.quote!(quote) : post
      }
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

    def destroy_post(post)
      async { session.delete_record(post.at_uri) }
    end

    def inspect
      "bluesky-world(#{account.handle})"
    end

    private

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
        cid = image.dig(:image, :ref, :$link)
        thumb, fullsize = %w[feed_thumbnail feed_fullsize].map { |size| "https://cdn.bsky.app/img/#{size}/plain/#{did}/#{cid}" }
        { thumb:, fullsize:, alt: image[:alt], aspectRatio: image[:aspectRatio] }
      }
      [{ :$type => 'app.bsky.embed.images', images: uploaded }, { :$type => 'app.bsky.embed.images#view', images: views }]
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

    def path
      ['', world.did, kind, source_uri&.delete_prefix('at://')].compact.join('/')
    end
  end
end
