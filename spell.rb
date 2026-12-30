# frozen_string_literal: true

Plugin.create(:bluesky) do
  posted = lambda do |world, post|
    Plugin.call(:posted, world, [post])
    Plugin.call(:update, world, [post])
    post
  end

  # ==== Args
  # [images] 添付する画像の配列。要素は { path: ファイルのパス, alt: 説明文 }
  # [quote] 引用する投稿
  # [link_card] 真なら、本文の最初のリンクをリンクカードにする。画像があれば無視する
  # [warning] 閲覧注意の理由を表すラベル (String)
  # [langs] 本文の言語の配列。nilなら、設定で選んでいる言語
  # [reply_from] 返信できる人。PostGate::REPLY_RULESのキー。返信には指定できない。nilなら、Blueskyの設定の既定値
  # [quote_disabled] 引用を禁止するなら真、許可するなら偽。nilなら、Blueskyの設定の既定値
  compose_post = lambda do |world, body, langs:, **options|
    quote = options[:quote]
    Delayer::Deferred.next {
      # 引用元がないまま投稿してしまわないようにする
      Delayer::Deferred.fail(_('Bluesky以外の投稿は引用できません。')) if quote && !quote.is_a?(Plugin::Bluesky::Post)
      +world.post(body, langs: langs || [UserConfig[:bluesky_post_lang]].reject(&:empty?), **options)
    }.next { |post| posted.(world, post) }.terminate(_('Blueskyに投稿できませんでした'))
  end

  defspell(:compose, :bluesky) do |world, body:, images: [], quote: nil, link_card: false, warning: nil, langs: nil, reply_from: nil, quote_disabled: nil|
    compose_post.(world, body, images:, quote:, link_card:, warning:, langs:, reply_from:, quote_disabled:)
  end

  defspell(:compose, :bluesky, :bluesky_post) do |world, reply_to, body:, images: [], quote: nil, link_card: false, warning: nil, langs: nil, quote_disabled: nil|
    compose_post.(world, body, reply_to:, images:, quote:, link_card:, warning:, langs:, quote_disabled:)
  end

  # 投稿する言語の選択肢
  # ==== Return
  # [Hash] 言語コード => 表示する名前。指定しないなら空文字列
  def post_lang_labels
    labels = {
      '' => _('指定しない'),
      'ja' => '日本語',
      'en' => 'English',
      'ko' => '한국어',
      'zh' => '中文',
      'es' => 'Español',
      'pt' => 'Português',
      'fr' => 'Français',
      'de' => 'Deutsch'
    }
    # OSで使っている言語が、上に書かれていないことがある
    labels.fetch(UserConfig[:bluesky_post_lang]) { |lang| labels[lang] = lang }
    labels
  end

  # ==== Return
  # [Post] リポストなら、リポストされた投稿。Blueskyの投稿でなければnil
  def original_post(message)
    message = message.post if message.is_a?(Plugin::Bluesky::Repost)
    message if message.is_a?(Plugin::Bluesky::Post)
  end

  command(:bluesky_quote_post,
          name: _('引用して投稿'),
          condition: ->(opt) {
            opt.world.is_a?(Plugin::Bluesky::World) && opt.messages.size == 1 && original_post(opt.messages.first)
          },
          visible: true,
          icon: Skin[:quote],
          role: :timeline) do |opt|
    opt.world.quotable_post(original_post(opt.messages.first)).next { |post|
      opt.widget.create_postbox(quote: post)
    }.trap { |err|
      dialog(_('引用して投稿')) {
        label _('この投稿は引用できません')
        label err.to_s
      }
    }
  end

  # あと何文字入力できるか。長すぎれば負の数
  def remain_charcount_of(body)
    300 - Plugin::Bluesky::RichText.length(body)
  end

  defspell(:remain_charcount, :bluesky) do |_world, body:|
    remain_charcount_of(body)
  end

  defspell(:destroy, :bluesky, :bluesky_post, condition: ->(world, post) { post.from_me?(world) }) do |world, post|
    world.destroy_post(post).next {
      Plugin.call(:destroyed, [post])
      post
    }
  end

  defspell(:favorite, :bluesky, :bluesky_post, condition: ->(world, post) { !post.favorite?(world) }) do |world, post|
    Plugin.call(:before_favorite, world, world.account, post)
    world.like(post).next {
      Plugin.call(:favorite, world, world.account, post)
      post
    }.trap { |err|
      Plugin.call(:fail_favorite, world, world.account, post)
      Delayer::Deferred.fail(err)
    }
  end

  defspell(:favorited, :bluesky, :bluesky_post, condition: ->(world, post) { post.favorite?(world) }) do |_world, _post|
    true
  end

  defspell(:unfavorite, :bluesky, :bluesky_post, condition: ->(world, post) { post.favorite?(world) }) do |world, post|
    world.unlike(post).next {
      # いいねを取り消したことを画面に反映するイベントがないので、失敗したときのものを使う
      Plugin.call(:fail_favorite, world, world.account, post)
      post
    }
  end

  defspell(:share, :bluesky, :bluesky_post, condition: ->(world, post) { !post.shared?(world) }) do |world, post|
    Plugin.call(:before_share, world.account, post)
    world.repost(post).next { |repost|
      Plugin.call(:share, world.account, post)
      repost
    }.trap { |err|
      Plugin.call(:fail_share, world.account, post)
      Delayer::Deferred.fail(err)
    }
  end

  defspell(:shared, :bluesky, :bluesky_post, condition: ->(world, post) { post.shared?(world) }) do |_world, _post|
    true
  end

  defspell(:destroy_share, :bluesky, :bluesky_post, condition: ->(world, post) { post.shared?(world) }) do |world, post|
    world.unrepost(post).next {
      Plugin.call(:destroy_share, world.account, post)
      post
    }
  end

  # searchプラグインの検索結果のタブに表示される
  defspell(:search, :bluesky) do |world, q:, count: 100|
    world.search(q, count:)
  end

  defspell(:around_message, :bluesky_post) do |post|
    Thread.new { post.around(true) }
  end
end
