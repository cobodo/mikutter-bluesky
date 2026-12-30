# frozen_string_literal: true

module Plugin::Bluesky
  # Blueskyの投稿。APIのレスポンスからは、必ずPost.buildを使って作ること
  class Post < Diva::Model
    include Diva::Model::MessageMixin

    register :bluesky_post, name: Plugin[:bluesky]._('Blueskyの投稿'), timeline: true, reply: true, myself: true

    field.string :at_uri, required: true # at:// から始まるURI。APIではこれで投稿を識別する
    field.string :cid, required: true # 内容のハッシュ。編集されると変わる
    field.has :user, User, required: true
    field.string :description, required: true
    field.time :created, required: true
    field.time :modified
    field.int :like_count
    field.int :repost_count
    field.bool :sensitive # NSFW系プラグイン用

    POST_URI_RE = %r{\Ahttps://bsky\.app/profile/([^/?#]+)/post/([^/?#]+)/?\z}
    AT_URI_RE = %r{\Aat://(did:[^/]+)/app\.bsky\.feed\.post/([^/]+)\z}
    # 閲覧する前に警告が必要なラベル
    SENSITIVE_LABELS = %w[porn sexual nudity graphic-media !warn !hide].freeze

    attr_reader :score, :reply_refs, :mention_dids

    alias sensitive? sensitive

    @storage = WeakStorage.new(String, Post, name: 'bluesky-post')
    @lock = Monitor.new

    class << self
      # APIのpostViewからPostを作る。
      # 既に同じ投稿があれば、その内容を更新して返す
      # ==== Args
      # [view] postViewか、引用元を表すviewRecord (Hash)
      # [did] このレスポンスを取得したアカウントのDID。viewerの内容は、このアカウントから見た状態になる
      def build(view, did)
        @lock.synchronize do
          post = find_by_at_uri(view[:uri])
          if post
            post.update(view, did)
          else
            new(view, did)
          end
        end
      end

      # feedViewPostやthreadViewPostの返信先を表すフィールドからPostを作る。
      # 削除されているなどの理由で表示できない場合はnil
      def build_if_visible(view, did)
        build(view, did) if view.is_a?(Hash) && view[:author] && view[:record]
      end

      def find_by_at_uri(at_uri)
        @storage[at_uri]
      end

      def store(post)
        @storage[post.at_uri] = post
      end

      # ==== Return
      # [Delayer::Deferred] at_uriの配列に対応するPostの配列。見つからない投稿は含まれない
      def fetch(world, at_uris)
        return Delayer::Deferred.new.next { [] } if at_uris.empty?
        # 一度に取得できるのは25件まで
        Delayer::Deferred.when(at_uris.uniq.each_slice(25).map { |uris|
          world.get('app.bsky.feed.getPosts', uris:)
        }).next { |responses| responses.flat_map { |res| res[:posts].map { |view| build(view, world.did) } } }
      end
    end

    handle POST_URI_RE do |uri|
      actor, rkey = POST_URI_RE.match(uri.to_s).captures
      world = Plugin::Bluesky.current_world
      if actor.start_with?('did:')
        at_uri = "at://#{actor}/app.bsky.feed.post/#{rkey}"
        find_by_at_uri(at_uri) || (world && fetch(world, [at_uri]).next(&:first))
      elsif world
        world.get('com.atproto.identity.resolveHandle', handle: actor).next { |res|
          fetch(world, ["at://#{res[:did]}/app.bsky.feed.post/#{rkey}"])
        }.next(&:first)
      end
    end

    def initialize(view, did)
      @likes = {} # いいねしている自分のアカウントのDID => likeレコードのURI
      @reposts = {}
      @liked_by = Set.new
      @reposted_by = Set.new
      @quote_disabled = Set.new # この投稿を引用できない、自分のアカウントのDID
      super(attributes(view))
      apply_viewer(view[:viewer], did)
      self.class.store(self)
    end

    # 新しく受信した内容を反映する
    def update(view, did)
      before = [like_count, repost_count, cid, sensitive, @likes.dup, @reposts.dup]
      if view[:cid] == cid
        # 引用元として含まれている場合など、件数が省略されていることがある
        self.like_count = view[:likeCount] if view[:likeCount]
        self.repost_count = view[:repostCount] if view[:repostCount]
        self.sensitive = sensitive_labels?(view[:labels])
        User.build(view[:author])
      else
        merge(attributes(view).except(:modified))
      end
      apply_viewer(view[:viewer], did)
      changed! if before != [like_count, repost_count, cid, sensitive, @likes, @reposts]
      self
    end

    def perma_link
      @perma_link ||= begin
        author, rkey = AT_URI_RE.match(at_uri).captures
        Diva::URI.new("https://bsky.app/profile/#{author}/post/#{rkey}")
      end
    end

    def title
      description.gsub("\n", '')
    end

    def to_s
      description
    end

    def inspect
      "bluesky-post(#{at_uri} #{description})"
    end

    # 返信するときに必要な、この投稿への参照
    def strong_ref
      { uri: at_uri, cid: }
    end

    # この投稿への返信に付ける情報
    def reply_refs_to_self
      { root: reply_refs&.dig(:root) || strong_ref, parent: strong_ref }
    end

    def quoting_messages(_force_retrieve = false)
      [@quoted].compact
    end

    # この投稿が _post_ を引用していることを記録する。
    # 自分が投稿した直後の、サーバから引用元の情報を受け取っていないときに使う
    def quote!(post)
      @quoted = post
      self
    end

    # _world_ でこの投稿を引用できるなら真。投稿者は、後から引用を禁止できる
    def quotable?(world)
      !@quote_disabled.include?(world.did)
    end

    # リポストするとき、対象になる投稿
    def introducer(_world = nil)
      self
    end

    # --- いいねとリポスト

    def favorite_count
      [@liked_by.size, like_count].compact.max
    end

    def favorited_by
      @liked_by.to_a
    end

    def favorite?(counterpart = nil)
      @likes.key?(did_of(counterpart))
    end

    # タイムラインの星ボタンが押されたときに呼ばれる。選択中のWorldで、いいねするか、取り消す
    def favorite(do_favorite = true)
      cast(do_favorite ? :favorite : :unfavorite,
           do_favorite ? Plugin[:bluesky]._('いいねできませんでした') : Plugin[:bluesky]._('いいねを取り消せませんでした'))
    end

    def favoritable?(counterpart = nil)
      !!did_of(counterpart)
    end

    def like_uri(world)
      @likes[world.did]
    end

    def retweet_count
      [@reposted_by.size, repost_count].compact.max
    end

    def retweeted_by
      @reposted_by.to_a
    end

    def shared?(counterpart = nil)
      @reposts.key?(did_of(counterpart))
    end
    alias retweeted? shared?

    # 選択中のWorldでリポストする
    def retweet
      cast(:share, Plugin[:bluesky]._('リポストできませんでした'))
    end

    # 選択中のWorldによるリポスト。タイムラインのリポストボタンで取り消すときに使われる
    def retweeted_statuses
      world = Plugin.filtering(:world_current, nil).first
      return [] unless world.is_a?(World) && shared?(world)
      [Repost.new(user: world.account, post: self, created: Time.now)]
    end

    def retweetable?(counterpart = nil)
      !!did_of(counterpart)
    end

    def repost_uri(world)
      @reposts[world.did]
    end

    # いいねされたことを記録する。 _uri_ は、自分のアカウントによるものなら、そのレコードのURI
    def add_like(user, uri = nil)
      react(@likes, @liked_by, user, uri) { |n| self.like_count = like_count.to_i + n }
    end

    def remove_like(user)
      unreact(@likes, @liked_by, user) { |n| self.like_count = [like_count.to_i + n, 0].max }
    end

    def add_repost(user, uri = nil)
      react(@reposts, @reposted_by, user, uri) { |n| self.repost_count = repost_count.to_i + n }
    end

    def remove_repost(user)
      unreact(@reposts, @reposted_by, user) { |n| self.repost_count = [repost_count.to_i + n, 0].max }
    end

    # 他のユーザがこの投稿をリポストしたことだけを記録する。件数はサーバの値を使う
    def reposted_by!(user)
      @reposted_by << user
    end

    def liked_by!(user)
      @liked_by << user
    end

    # --- 自分との関係

    def from_me?(world = Plugin.collect(:worlds))
      user.me?(world)
    end

    def to_me?(world = Plugin.collect(:worlds))
      case world
      when Enumerable
        world.any?(&method(:to_me?))
      when World
        mention_dids.include?(world.did) || reply_to_did == world.did
      else
        false
      end
    end

    def repliable?(_counterpart = nil)
      true
    end

    def receive_user_idnames
      mention_dids.filter_map { |did| User.find_by_did(did)&.handle }
    end

    # --- 返信

    def has_receive_message?
      !!reply_refs
    end

    def replyto_source(force_retrieve = false)
      return unless has_receive_message?
      @replyto_source ||= self.class.find_by_at_uri(reply_refs[:parent][:uri])
      @replyto_source ||= fetch_parent if force_retrieve
      @replyto_source
    end

    def replyto_source_d(force_retrieve = true)
      parent = replyto_source
      return Delayer::Deferred.new { parent } if parent
      return Delayer::Deferred.new.next { Delayer::Deferred.fail(nil) } unless has_receive_message? && force_retrieve
      world = Plugin::Bluesky.current_world
      return Delayer::Deferred.new.next { Delayer::Deferred.fail(nil) } unless world
      self.class.fetch(world, [reply_refs[:parent][:uri]]).next { |posts|
        @replyto_source = posts.first || Delayer::Deferred.fail(Plugin[:bluesky]._('返信先の投稿が見つかりませんでした'))
      }
    end

    # 返信先を遡って、見つかった順に列挙する。最初の要素は常に _self_
    def ancestors(force_retrieve = false)
      load_thread if force_retrieve && has_receive_message? && !replyto_source
      result = [self]
      while (parent = result.last.replyto_source) && !result.include?(parent)
        result << parent
      end
      result.freeze
    end

    # この投稿の前後の会話
    def around(force_retrieve = false)
      force_retrieve ? load_thread : [self]
    end

    private

    def attributes(view)
      record = view[:record] || view[:value] || {}
      text = record[:text].to_s
      @reply_refs = record[:reply] if record[:reply].is_a?(Hash) && record.dig(:reply, :parent, :uri)
      segments = RichText.parse(text, record[:facets])
      @mention_dids = segments.filter_map { |s| s.value if s.type == :mention }
      @quoted = nil
      @score = Score.build(segments, view[:embed] || Array(view[:embeds]).first, view[:uri]) do |quoted_view|
        @quoted = self.class.build(quoted_view, nil)
      end
      created = created_time(record[:createdAt], view[:indexedAt])
      {
        at_uri: view[:uri],
        cid: view[:cid],
        user: User.build(view[:author]),
        description: Score.description(@score),
        created:,
        modified: created,
        like_count: view[:likeCount],
        repost_count: view[:repostCount],
        sensitive: sensitive_labels?(view[:labels])
      }
    end

    # createdAtは投稿したクライアントが自由に決められるので、未来の日時であればサーバが受信した日時を使う
    def created_time(created_at, indexed_at)
      indexed = Time.iso8601(indexed_at)
      created = begin
        Time.iso8601(created_at.to_s)
      rescue ArgumentError
        indexed
      end
      [created, indexed].min.localtime
    end

    def sensitive_labels?(labels)
      Array(labels).any? { |label| !label[:neg] && SENSITIVE_LABELS.include?(label[:val]) }
    end

    def apply_viewer(viewer, did)
      return unless did && viewer.is_a?(Hash)
      viewer[:embeddingDisabled] ? @quote_disabled << did : @quote_disabled.delete(did)
      me = User.find_by_did(did)
      { like: [@likes, @liked_by], repost: [@reposts, @reposted_by] }.each do |key, (uris, users)|
        if viewer[key]
          uris[did] = viewer[key]
          users << me if me
        else
          uris.delete(did)
          users.delete(me)
        end
      end
    end

    def react(uris, users, user, uri)
      uris[user.did] = uri if uri
      yield 1 if users.add?(user)
      changed!
    end

    def unreact(uris, users, user)
      uris.delete(user.did)
      yield(-1) if users.delete?(user)
      changed!
    end

    def changed!
      Plugin.call(:message_modified, self)
    end

    def cast(spell, error_message)
      world = Plugin.filtering(:world_current, nil).first
      Delayer::Deferred.next { +Plugin[:bluesky].public_send(spell, world, self) }.terminate(error_message)
    end

    def did_of(counterpart)
      counterpart ||= Plugin.filtering(:world_current, nil).first
      counterpart.did if counterpart.is_a?(World) || counterpart.is_a?(User)
    end

    def reply_to_did
      reply_refs&.dig(:parent, :uri)&.[](%r{\Aat://([^/]+)/}, 1)
    end

    def fetch_parent
      world = Plugin::Bluesky.current_world or return
      res = world.session.get('app.bsky.feed.getPosts', uris: [reply_refs[:parent][:uri]])
      res[:posts].map { |view| self.class.build(view, world.did) }.first
    end

    # 会話をまとめて取得して、古い順に返す
    def load_thread
      world = Plugin::Bluesky.current_world or return [self]
      thread = world.session.get('app.bsky.feed.getPostThread', uri: at_uri)[:thread]
      posts = []
      walk_thread(thread, world.did) { |post| posts << post }
      [self, *posts].uniq.sort_by(&:created)
    end

    def walk_thread(node, did, &block)
      return unless node.is_a?(Hash)
      walk_thread(node[:parent], did, &block)
      post = self.class.build_if_visible(node[:post], did)
      block.call(post) if post
      Array(node[:replies]).each { |reply| walk_thread(reply, did, &block) }
    end
  end
end
