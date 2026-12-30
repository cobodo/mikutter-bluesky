# frozen_string_literal: true

module Plugin::Bluesky
  # ダイレクトメッセージ。
  # 公開されている投稿とは別のものなので、Postのために書かれた処理の対象にはならない
  class DirectMessage < Diva::Model
    include Diva::Model::MessageMixin

    register :bluesky_direct_message, name: Plugin[:bluesky]._('Blueskyのダイレクトメッセージ'), timeline: true, reply: true, myself: true

    field.string :id, required: true
    field.string :convo_id, required: true
    field.string :account_did, required: true # このメッセージを受信した、自分のアカウントのDID
    field.has :user, User, required: true
    field.string :description, required: true
    field.time :created, required: true

    attr_reader :score, :convo

    # ==== Args
    # [item] Plugin::Bluesky::MessageBox::Item
    # [did] 受信したアカウントのDID
    def initialize(item, did)
      view = item.view
      @convo = item.convo
      sender = view.dig(:sender, :did)
      users = item.profiles.transform_values { |profile| User.build(profile) }
      body = Score.build(RichText.parse(view[:text].to_s, view[:facets]), view[:embed], nil) do |quoted_view|
        @quoted = Post.build(quoted_view, nil)
      end
      header = destination(users, sender, did)
      # 装飾のない文字だけのscoreは使われず、descriptionが表示されるので、宛先は太字にする
      @score = header ? [Plugin::Score::TextNote.new(description: header, decorations: ['bold']), Score.text("\n"), *body] : body
      super(id: view[:id], convo_id: convo[:id], account_did: did,
            user: users[sender] || User.find_by_did(sender) || User.build({ did: sender, handle: sender }),
            description: Score.description(body), created: Time.iso8601(view[:sentAt]).localtime)
    end

    def path
      "/#{account_did}/#{convo_id}/#{id}"
    end

    def title
      description.gsub("\n", '')
    end

    def to_s
      description
    end

    # 通知などに出力されるので、本文を含めない
    def inspect
      "bluesky-direct-message(#{convo_id}/#{id})"
    end

    def quoting_messages(_force_retrieve = false)
      [@quoted].compact
    end

    def from_me?(world = Plugin.collect(:worlds))
      user.me?(world)
    end

    def to_me?(world = Plugin.collect(:worlds))
      Array(world).any? { |w| w.is_a?(World) && w.did == account_did } && !from_me?(world)
    end

    def repliable?(_counterpart = nil)
      true
    end

    # このメッセージを受信したアカウント
    def world
      Plugin.collect(:bluesky_worlds).find { |w| w.did == account_did }
    end

    private

    # 本文だけでは誰との会話か分からないときに、その宛先を返す
    def destination(users, sender, did)
      name = convo.dig(:kind, :name)
      return "[#{name}]" if name
      others = users.reject { |user_did, _| user_did == did }.values
      Plugin[:bluesky]._('%{users} へ') % { users: others.map { |u| "@#{u.handle}" }.join(' ') } if sender == did
    end
  end
end
