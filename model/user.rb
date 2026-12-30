# frozen_string_literal: true

module Plugin::Bluesky
  # Blueskyのユーザ。ハンドルは変わることがあるので、DIDで識別する。
  # APIのレスポンスからは、必ずUser.buildを使って作ること
  class User < Diva::Model
    include Diva::Model::UserMixin

    register :bluesky_user, name: Plugin[:bluesky]._('Blueskyユーザ')

    field.string :did, required: true
    field.string :handle, required: true
    field.string :name, required: true
    field.uri :avatar

    USER_URI_RE = %r{\Ahttps://bsky\.app/profile/([^/?#]+)/?\z}

    # アバターを設定していないユーザに使う画像がある場所
    SKIN_DIR = File.expand_path('../skin', __dir__).freeze

    alias idname handle

    # 自己紹介。検索結果など、一部のAPIからしか得られないので、なければnil
    attr_accessor :bio

    @storage = WeakStorage.new(String, User, name: 'bluesky-user')

    class << self
      # APIのprofileView（profileViewBasicなども同様）からUserを作る。
      # 既に同じユーザがあれば、その内容を更新して返す
      def build(view)
        attrs = {
          did: view[:did],
          handle: view[:handle],
          name: view[:displayName].to_s.strip.then { |name| name.empty? ? view[:handle] : name },
          avatar: view[:avatar]
        }
        user = find_by_did(attrs[:did])
        return new(attrs) unless user
        user.update(attrs)
      end

      def find_by_did(did)
        @storage[did]
      end

      def store(user)
        @storage[user.did] = user
      end
    end

    handle USER_URI_RE do |uri|
      actor = USER_URI_RE.match(uri.to_s)[1]
      find_by_did(actor) || Plugin::Bluesky.current_world&.get('app.bsky.actor.getProfile', actor:)&.next { |res| build(res) }
    end

    def initialize(hash)
      super({ **hash, idname: hash[:handle] })
      self.class.store(self)
    end

    def update(attrs)
      merge({ **attrs, idname: attrs[:handle] })
      self
    end

    # _world_ から見た、このユーザとの関係。まだ取得していなければnil
    # ==== Return
    # [Relationship]
    def relationship(world)
      @relationships&.[](world.did)
    end

    def relate(world, relationship)
      (@relationships ||= {})[world.did] = relationship
    end

    def perma_link
      @perma_link ||= Diva::URI.new("https://bsky.app/profile/#{did}")
    end

    def title
      "#{handle}(#{name})"
    end

    def description
      "@#{handle}"
    end

    def icon
      return Skin.photo('bluesky_avatar.svg', [SKIN_DIR]) unless avatar
      Plugin.collect(:photo_filter, avatar, Pluggaloid::COLLECT).lazy.map { |photo|
        Plugin.filtering(:miracle_icon_filter, photo).first
      }.first
    end

    def me?(world = Plugin.collect(:worlds))
      case world
      when Enumerable
        world.any?(&method(:me?))
      when World
        world.did == did
      else
        false
      end
    end

    def inspect
      "bluesky-user(#{handle})"
    end
    alias to_s inspect
  end
end
