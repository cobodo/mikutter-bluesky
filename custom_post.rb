# frozen_string_literal: true

# 投稿欄の内容に、画像や公開範囲などを指定して投稿する。
# 投稿欄の内容や返信先は、GUIに依存しない方法では取得できないので、Gtk::PostBoxから直接取り出す
Plugin.create(:bluesky) do
  command(:bluesky_custom_post,
          name: _('Blueskyにカスタム投稿する'),
          condition: ->(opt) {
            opt.world.is_a?(Plugin::Bluesky::World) && opt.widget.editable? &&
              gtk_postbox(opt.widget)&.then { |postbox|
                # ダイレクトメッセージでは、ここで指定できるものが使えない
                reply_to = reply_to_of(postbox)
                !reply_to.is_a?(Plugin::Bluesky::DirectMessage) && compose?(opt.world, reply_to, body: '')
              }
          },
          visible: true,
          icon: Skin[:post],
          role: :postbox) do |opt|
    postbox = gtk_postbox(opt.widget)
    values = { body: postbox.__send__(:compose_options)[:body], lang: UserConfig[:bluesky_post_lang] }
    opt.world.interaction_defaults.terminate(_('Blueskyの設定を取得できませんでした')).next { |defaults|
      custom_post(opt.world, postbox, { **values, reply_from: reply_from_of(defaults.reply_rules), quote_disabled: defaults.quote_disabled })
    }
  end

  # ==== Return
  # [Symbol] 返信できる人を表す、ダイアログの選択肢。Blueskyの設定にしかない組み合わせならnil
  def reply_from_of(reply_rules)
    Plugin::Bluesky::PostGate::REPLY_RULES.key(reply_rules)
  end

  # ダイアログで詳しい内容を指定して投稿する。投稿できなければ、入力した内容を残したまま、もう一度ダイアログを表示する
  # ==== Args
  # [values] ダイアログに最初から入力しておく内容
  # [error_msg] 前回投稿できなかった理由
  def custom_post(world, postbox, values, error_msg = nil)
    reply_to = reply_to_of(postbox)
    quote = postbox.instance_variable_get(:@quote)
    custom_post_dialog(world, values, error_msg, reply: !!reply_to).next do |res|
      values = res.to_h
      # 使う言語はだいたい決まっているので、次からの投稿にも使う
      UserConfig[:bluesky_post_lang] = values[:lang]
      error_msg = invalid_reason(values, quote)
      next custom_post(world, postbox, values, error_msg) if error_msg
      # 投稿が終わるまで、投稿欄を操作できないようにする
      postbox.__send__(:start_post)
      compose(world, reply_to, body: values[:body].to_s, quote:, **custom_options(values, reply: !!reply_to)).next {
        close_postbox(postbox)
      }.trap { |err|
        postbox.__send__(:end_post)
        custom_post(world, postbox, values, _('投稿できませんでした: %{error}') % { error: err.to_s })
      }
    end
  end

  # ==== Args
  # [reply] 返信するなら真
  def custom_post_dialog(world, values, error_msg, reply:)
    max = Plugin::Bluesky::ImageFile::MAX_COUNT
    count = [values[:image_count] || Plugin::Bluesky::ImageFile::MAX_COUNT_WITHOUT_GALLERY, max].min
    # Blueskyの設定で、ここでは選べない組み合わせにしていることがある
    reply_from = values[:reply_from] ? reply_from_labels : { nil => _('Blueskyの設定のとおり'), **reply_from_labels }
    dialog(_('Blueskyにカスタム投稿する'), { **values, image_count: count }) {
      label error_msg if error_msg
      label _('%{handle} で投稿します。') % { handle: world.account.handle }
      multitext _('本文'), :body
      select(_('閲覧注意'), :warning, warning_labels)
      select(_('返信できる人'), :reply_from, reply_from) unless reply
      select(_('言語'), :lang, post_lang_labels)
      boolean _('引用を禁止する'), :quote_disabled
      boolean _('本文の最初のURLをリンクカードにする'), :link_card

      # 画像の欄は増やせるので、ウィンドウが画面に収まらなくならないように、スクロールできるようにする
      images = create_inner_setting
      images.margin = 6
      add_field = lambda do |number|
        images.photoselect images._('画像%{number}') % { number: }, :"image#{number}"
        images.input images._('画像%{number}の説明（ALT）') % { number: }, :"alt#{number}"
      end
      (1..count).each(&add_field)
      scroller = Gtk::ScrolledWindow.new
      scroller.set_policy(:never, :automatic)
      scroller.min_content_height = 210
      scroller.vexpand = true
      scroller.add(images)
      native scroller

      add_button = Gtk::Button.new(label: _('画像の欄を増やす（%{max}枚まで）') % { max: })
      add_button.sensitive = count < max
      add_button.ssc(:clicked) do
        self[:image_count] += 1
        add_field.(self[:image_count])
        images.show_all
        add_button.sensitive = self[:image_count] < max
        false
      end
      native add_button
    }
  end

  def warning_labels
    {
      nil => _('なし'),
      'sexual' => _('性的（きわどい内容）'),
      'nudity' => _('性的でないヌード'),
      'porn' => _('アダルト'),
      'graphic-media' => _('暴力や流血など')
    }
  end

  def reply_from_labels
    {
      everyone: _('誰でも'),
      nobody: _('誰も返信できない'),
      mentioned: _('本文でメンションした人'),
      following: _('自分がフォローしている人'),
      followers: _('自分のフォロワー')
    }
  end

  # ダイアログに入力された内容を、composeの引数に変換する
  def custom_options(values, reply:)
    options = {
      images: selected_images(values),
      warning: values[:warning],
      langs: [values[:lang]].reject(&:empty?),
      quote_disabled: !!values[:quote_disabled],
      link_card: !!values[:link_card]
    }
    options[:reply_from] = values[:reply_from] unless reply
    options
  end

  # ==== Return
  # [String] この内容では投稿できない理由。投稿できるならnil
  def invalid_reason(values, quote)
    body = values[:body].to_s
    remain = remain_charcount_of(body)
    images = selected_images(values)
    if remain.negative?
      _('本文が長すぎます（%{count}文字超過）。') % { count: -remain }
    elsif body.strip.empty? && images.empty? && !quote
      _('本文を入力するか、画像を選んでください。')
    elsif values[:link_card] && images.any?
      _('画像とリンクカードは、一緒に投稿できません。')
    elsif values[:link_card] && !Plugin::Bluesky::RichText.first_link(Plugin::Bluesky::RichText.detect(body))
      _('リンクカードにするURLが、本文にありません。')
    end
  end

  def selected_images(values)
    (1..Plugin::Bluesky::ImageFile::MAX_COUNT).filter_map { |i|
      path = values[:"image#{i}"].to_s.strip
      { path:, alt: values[:"alt#{i}"].to_s } unless path.empty?
    }
  end

  def reply_to_of(postbox)
    postbox.instance_variable_get(:@to).first unless postbox.__send__(:to_display_only?)
  end

  # いつも表示されている投稿欄なら空にして、そうでなければ閉じる
  def close_postbox(postbox)
    return if postbox.destroyed?
    if Gtk::PostBox.list.first == postbox
      postbox.__send__(:end_post)
      postbox.widget_post.buffer.text = ''
    else
      postbox.destroy
    end
  end

  def gtk_postbox(i_postbox)
    Plugin.filtering(:gui_get_gtk_widget, i_postbox).first
  end
end
