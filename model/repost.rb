# frozen_string_literal: true

module Plugin::Bluesky
  # リポスト。タイムラインには、リポストされた投稿が表示される
  class Repost < Diva::Model
    include Diva::Model::MessageMixin

    register :bluesky_repost, name: Plugin[:bluesky]._('Blueskyのリポスト'), timeline: true, reply: false, myself: true

    field.has :user, User, required: true
    field.has :post, Post, required: true
    field.time :created, required: true

    # ==== Args
    # [user] リポストしたUser
    # [post] リポストされたPost
    # [indexed_at] リポストされた日時 (String)
    def self.build(user, post, indexed_at)
      post.reposted_by!(user)
      new(user:, post:, created: Time.iso8601(indexed_at).localtime)
    end

    def perma_link
      @perma_link ||= Diva::URI.new("#{post.perma_link}#repost-#{user.did}")
    end

    def description
      post.description
    end
    alias to_s description

    def title
      post.title
    end

    def retweet?
      true
    end

    def retweet_source(_force_retrieve = nil)
      post
    end

    def retweet_source_d(_force_retrieve = nil)
      Delayer::Deferred.new { post }
    end

    def from_me?(world = Plugin.collect(:worlds))
      user.me?(world)
    end

    def to_me?(world = Plugin.collect(:worlds))
      post.from_me?(world)
    end

    def introducer(_world = nil)
      post
    end

    # 自分のリポストを取り消す
    def destroy
      world = Plugin.collect(:bluesky_worlds).find { |w| w.did == user.did }
      Delayer::Deferred.next { +Plugin[:bluesky].destroy_share(world, post) }
        .terminate(Plugin[:bluesky]._('リポストを取り消せませんでした'))
    end

    def inspect
      "bluesky-repost(#{user.handle} #{post.inspect})"
    end
  end
end
