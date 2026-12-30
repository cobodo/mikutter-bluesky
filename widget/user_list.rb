# frozen_string_literal: true

require 'gtk3'

module Plugin::Bluesky
  # ユーザの一覧。選択するとプロフィールを開く
  class UserList < Gtk::ScrolledWindow
    ICON_SIZE = Gdk::Rectangle.new(0, 0, 48, 48).freeze

    def initialize(world)
      super()
      @world = world
      set_policy(:never, :automatic)
      self.expand = true
      @users = [] # 表示している順番のUser
      @list = Gtk::ListBox.new
      @list.selection_mode = :browse
      @list.activate_on_single_click = true
      @list.ssc(:row_activated) do |_, row|
        Plugin.call(:open, @users[row.index])
        false
      end
      add(@list)
      show_message(_('検索しています'))
    end

    def show_users(users)
      return if destroyed?
      return show_message(_('見つかりませんでした')) if users.empty?
      clear
      @users = users
      users.each { |user| @list.add(row(user)) }
      show_all
    end

    # 一覧の代わりに、メッセージを表示する
    def show_message(text)
      return if destroyed?
      clear
      label = label(text)
      label.margin = 8
      message = Gtk::ListBoxRow.new.add(label)
      message.activatable = message.selectable = false
      @list.add(message)
      show_all
    end

    private

    def clear
      @users = []
      @list.children.each(&:destroy)
    end

    def row(user)
      icon = Gtk::WebIcon.new(user.icon, ICON_SIZE)
      icon.valign = :start
      body = Gtk::Box.new(:vertical, 2)
      # 表示名は誰でも自由に付けられるので、省略されても見分けられるように、ハンドルを先に表示する
      name = label("#{user.handle}  #{user.name}")
      name.set_markup("<b>#{Pango.escape(user.handle)}</b>  #{Pango.escape(user.name)}")
      body.pack_start(name, expand: false)
      status = status_of(user)
      body.pack_start(label(status), expand: false) unless status.empty?
      bio = user.bio.to_s.split.join(' ')
      body.pack_start(label(bio), expand: false) unless bio.empty?
      box = Gtk::Box.new(:horizontal, 8)
      box.margin = 4
      box.pack_start(icon, expand: false)
      box.pack_start(body, expand: true, fill: true)
      Gtk::ListBoxRow.new.add(box)
    end

    # 長い文字列がウィンドウを広げてしまわないように、省略する
    def label(text)
      label = Gtk::Label.new(text)
      label.xalign = 0
      label.ellipsize = :end
      label.tooltip_text = text
      label
    end

    def status_of(user)
      return _('それはあなたです！') if user.me?(@world)
      relationship = user.relationship(@world)
      return '' unless relationship
      [
        (_('ブロックしています') if relationship.blocking?),
        (_('ブロックされています') if relationship.blocked_by?),
        (_('ミュートしています') if relationship.muted?),
        (_('フォローしています') if relationship.following?),
        (_('フォローされています') if relationship.followed_by?)
      ].compact.join('　')
    end

    def _(text) = Plugin[:bluesky]._(text)
  end
end
