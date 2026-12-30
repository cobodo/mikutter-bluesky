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

    # 投稿する
    # ==== Args
    # [body] 本文
    # [reply_to] 返信先のPost。返信でなければnil
    # ==== Return
    # [Delayer::Deferred] 作られたPost
    def post(body, reply_to: nil)
      # 返信するとき、本文の先頭には宛先が入力されているが、Blueskyでは返信先の情報があれば宛先は必要ない
      body = body.sub(/\A@#{Regexp.escape(reply_to.user.handle)}(?:[[:space:]]+|\z)/, '') if reply_to
      async {
        record = {
          text: body,
          createdAt: Time.now.utc.iso8601(3),
          facets: RichText.detect(body, &method(:resolve_handle)),
          reply: reply_to&.reply_refs_to_self
        }.compact
        record.delete(:facets) if record[:facets].empty?
        created = session.create_record('app.bsky.feed.post', record)
        {
          **created,
          author: { did:, handle: account.handle, displayName: account.name, avatar: account.avatar&.to_s }.compact,
          record:, indexedAt: record[:createdAt], likeCount: 0, repostCount: 0, viewer: {}
        }
      }.next { |view| Post.build(view, did) }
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

    # ハンドルは変わることがあるので、DIDを使う
    def datasource_slug
      :"bluesky-#{world.did}-#{kind}"
    end

    def path
      "/#{world.did}/#{kind}"
    end
  end
end
