# frozen_string_literal: true

require 'cgi'
require 'digest'
require 'erb'
require 'open-uri'
require 'securerandom'
require 'time'

module Plugin::Bluesky
  # アカウントのパスワードを誤って入力しても送信しないように、形式を確認する
  APP_PASSWORD_RE = /\A[a-z0-9]{4}(?:-[a-z0-9]{4}){3}\z/

  class << self
    # Blueskyと通信するのに適当なWorldを返す。現在のWorldがBlueskyならそれを、そうでなければ最初に見つかったものを使う。
    # ==== Return
    # [World] 見つかったWorld
    # [nil] Blueskyのアカウントが登録されていない
    def current_world
      world, = Plugin.filtering(:world_current, nil)
      world.is_a?(World) ? world : Plugin.collect(:bluesky_worlds).first
    end

    def login(service, identifier, password)
      async { Session.login(service, identifier, password) }
    end

    def profile(session)
      async { session.get('app.bsky.actor.getProfile', actor: session.did) }
    end

    # 別スレッドでブロックを実行し、その結果を渡すDeferredを返す
    def async
      promise = Delayer::Deferred.new(true)
      Thread.new do
        promise.call(yield)
      rescue StandardError => e
        promise.fail(e)
      end
      promise
    end
  end
end

require_relative 'client'
require_relative 'rich_text'
require_relative 'inbox'
require_relative 'image_file'
require_relative 'link_card'
require_relative 'post_gate'
require_relative 'saved_feeds'
require_relative 'relationship'
require_relative 'search_query'
require_relative 'message_box'
require_relative 'jetstream'
require_relative 'refresh_schedule'
require_relative 'live_update'
require_relative 'score'
require_relative 'model/user'
require_relative 'model/post'
require_relative 'model/repost'
require_relative 'model/world'
require_relative 'model/direct_message'
require_relative 'model/user_search'

Plugin.create(:bluesky) do
  UserConfig[:bluesky_interval] ||= 1
  UserConfig[:bluesky_streaming] = true if UserConfig[:bluesky_streaming].nil?
  # Blueskyのアプリと同じように、最初はOSで使っている言語にする
  UserConfig[:bluesky_post_lang] ||= Locale.current.language.to_s

  # すべてのBlueskyのWorld
  defevent :bluesky_worlds, prototype: [Pluggaloid::COLLECT]

  # サムネイルや添付画像のURLには、拡張子が付いていない
  defimageopener(_('Blueskyの画像'), %r{\Ahttps://cdn\.bsky\.app/img/}) do |url|
    URI.open(url)
  end

  collection(:bluesky_worlds) do |mutation|
    subscribe(:worlds__add).select { |world| world.is_a?(Plugin::Bluesky::World) }.each(&mutation.method(:add))
    subscribe(:worlds__delete).select { |world| world.is_a?(Plugin::Bluesky::World) }.each(&mutation.method(:delete))
  end

  collection(:message_stream) do |message_stream|
    subscribe(:bluesky_worlds__add).each { |world| message_stream.add(world.home, world.mentions, world.messages) }
    subscribe(:bluesky_worlds__delete).each { |world| message_stream.delete(world.home, world.mentions, world.messages) }
  end

  on_world_destroy do |world|
    Plugin::Bluesky::World.forget(world) if world.is_a?(Plugin::Bluesky::World)
  end

  filter_score_filter do |model, note, yielder|
    if model == note && (model.is_a?(Plugin::Bluesky::Post) || model.is_a?(Plugin::Bluesky::DirectMessage)) &&
       model.score.any? { |n| !Plugin::Score.plain?(n) }
      yielder << model.score
    end
    [model, note, yielder]
  end

  settings _('Bluesky') do
    adjustment(_('受信する間隔（分）'), :bluesky_interval, 1, 60)
    boolean(_('ホームタイムラインとリストの新しい投稿をすぐに受信する'), :bluesky_streaming)
    select(_('投稿する言語'), :bluesky_post_lang, post_lang_labels)
  end

  # アカウントを追加したら、対応する抽出タブを作る
  on_world_create do |world|
    next unless world.is_a?(Plugin::Bluesky::World)
    exists = Plugin.filtering(:extract_tabs_get, []).first.map { |tab| tab.slug.to_sym }
    id = Digest::SHA1.hexdigest(world.did)
    [
      [:"bluesky_home_#{id}", _('Blueskyホーム (%{handle})'), [world.home, world.mentions], :timeline],
      [:"bluesky_mentions_#{id}", _('Blueskyメンション (%{handle})'), [world.mentions], :reply]
    ].each do |slug, name, streams, icon|
      next if exists.include?(slug)
      Plugin.call(:extract_tab_create, {
                    name: name % { handle: world.account.handle },
                    slug:,
                    sources: streams.to_set(&:datasource_slug),
                    icon: Skin[icon].uri
                  })
    end
  end

  world_setting(:bluesky, _('Bluesky')) do
    set_value service: 'https://bsky.social'
    error_msg = nil
    session = nil
    until session
      label error_msg if error_msg
      label _('Blueskyの「設定→プライバシーとセキュリティ→アプリパスワード」で発行した、アプリパスワードを入力してください。')
      input _('サーバー'), :service
      input _('ハンドル（例: example.bsky.social）'), :identifier
      inputpass _('アプリパスワード'), :password
      result = await_input

      service = Plugin::Bluesky::XRPC.normalize_service(result[:service])
      identifier = result[:identifier].to_s.strip.delete_prefix('@')
      password = result[:password].to_s.strip
      error_msg =
        if !service
          _('サーバーのURLが正しくありません。')
        elsif identifier.empty?
          _('ハンドルを入力してください。')
        elsif !Plugin::Bluesky::APP_PASSWORD_RE.match?(password)
          _('アプリパスワードは「xxxx-xxxx-xxxx-xxxx」の形式です。アカウントのパスワードは入力しないでください。')
        end
      next if error_msg

      session = await(Plugin::Bluesky.login(service, identifier, password).trap { |err|
        warn err
        error_msg = _('ログインできませんでした: %{error}') % { error: err.to_s }
        nil
      })
    end

    profile = await(Plugin::Bluesky.profile(session))
    account = Plugin::Bluesky::User.build(profile)

    label _('ログインに成功しました。このアカウントを追加しますか？')
    label _('ハンドル：%{handle}') % { handle: account.handle }
    label _('名前：%{name}') % { name: account.name }
    Plugin::Bluesky::World.create(session, account)
  end
end

# 上で定義したイベントを使うので、最後に読み込む
require_relative 'spell'
require_relative 'account_actions'
require_relative 'profile'
require_relative 'user_search'
require_relative 'custom_post'
require_relative 'feeds'
require_relative 'polling'
