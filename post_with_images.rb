# frozen_string_literal: true

# 投稿欄の内容に、画像を添付して投稿する。
# 投稿欄の内容や返信先は、GUIに依存しない方法では取得できないので、Gtk::PostBoxから直接取り出す
Plugin.create(:bluesky) do
  command(:bluesky_post_with_images,
          name: _('画像を付けてBlueskyに投稿する'),
          condition: ->(opt) {
            opt.world.is_a?(Plugin::Bluesky::World) && opt.widget.editable? &&
              gtk_postbox(opt.widget)&.then { |postbox|
                # ダイレクトメッセージには、画像を付けられない
                reply_to = reply_to_of(postbox)
                !reply_to.is_a?(Plugin::Bluesky::DirectMessage) && compose?(opt.world, reply_to, body: '')
              }
          },
          visible: true,
          icon: Skin[:post],
          role: :postbox) do |opt|
    postbox = gtk_postbox(opt.widget)
    post_with_images(opt.world, postbox, { body: postbox.__send__(:compose_options)[:body] })
  end

  # ダイアログで画像を選んで投稿する。投稿できなければ、入力した内容を残したまま、もう一度ダイアログを表示する
  # ==== Args
  # [values] ダイアログに最初から入力しておく内容
  # [error_msg] 前回投稿できなかった理由
  def post_with_images(world, postbox, values, error_msg = nil)
    images_dialog(world, values, error_msg).next do |res|
      values = res.to_h
      error_msg = invalid_reason(values)
      next post_with_images(world, postbox, values, error_msg) if error_msg
      # 投稿が終わるまで、投稿欄を操作できないようにする
      postbox.__send__(:start_post)
      compose(world, reply_to_of(postbox), body: values[:body].to_s, images: selected_images(values),
                                          quote: postbox.instance_variable_get(:@quote)).next {
        close_postbox(postbox)
      }.trap { |err|
        postbox.__send__(:end_post)
        post_with_images(world, postbox, values, _('投稿できませんでした: %{error}') % { error: err.to_s })
      }
    end
  end

  def images_dialog(world, values, error_msg)
    dialog(_('画像を付けてBlueskyに投稿する'), values) {
      label error_msg if error_msg
      label _('%{handle} で投稿します。') % { handle: world.account.handle }
      multitext _('本文'), :body
      (1..Plugin::Bluesky::ImageFile::MAX_COUNT).each do |i|
        photoselect _('画像%{number}') % { number: i }, :"image#{i}"
        input _('画像%{number}の説明（ALT）') % { number: i }, :"alt#{i}"
      end
    }
  end

  # ==== Return
  # [String] この内容では投稿できない理由。投稿できるならnil
  def invalid_reason(values)
    remain = remain_charcount_of(values[:body].to_s)
    if selected_images(values).empty?
      _('画像を選んでください。')
    elsif remain.negative?
      _('本文が長すぎます（%{count}文字超過）。') % { count: -remain }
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
