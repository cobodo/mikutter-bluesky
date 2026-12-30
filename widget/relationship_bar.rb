# frozen_string_literal: true

require 'gtk3'

module Plugin::Bluesky
  # 自分のアカウントとユーザとの関係を表示して、フォローやミュートなどの操作をするウィジェット
  class RelationshipBar < Gtk::Box
    ICON_SIZE = Gdk::Rectangle.new(0, 0, 32, 32).freeze

    # _name_ のSpellを実行するボタンを表示する条件
    ACTIONS = {
      follow: ->(r) { !r.following? && !r.blocking? && !r.blocked_by? },
      unfollow: ->(r) { r.following? },
      mute_user: ->(r) { !r.muted? },
      unmute_user: ->(r) { r.muted? },
      block_user: ->(r) { !r.blocking? },
      unblock_user: ->(r) { r.blocking? },
      message: ->(r) { !r.blocking? && !r.blocked_by? }
    }.freeze

    def initialize(world, user)
      super(:horizontal, 8)
      @world = world
      @user = user
      icon = Gtk::WebIcon.new(world.icon, ICON_SIZE).set_tooltip_text(world.title)
      icon.valign = :start
      pack_start(icon, expand: false)
      @status = Gtk::Label.new(user.me?(world) ? _('それはあなたです！') : _('関係を取得中'))
      @status.halign = :start
      @status.xalign = 0
      @status.wrap = true
      @buttons = user.me?(world) ? {} : ACTIONS.keys.to_h { |name| [name, action_button(name)] }
      body = Gtk::Box.new(:vertical, 4)
      body.pack_start(@status, expand: false)
      body.pack_start(button_area, expand: false) unless @buttons.empty?
      pack_start(body, expand: true, fill: true)
    end

    # 分かっている関係を画面に反映する
    def refresh
      relationship = @user.relationship(@world)
      return if destroyed? || @buttons.empty? || relationship.nil?
      @status.text = status_of(relationship)
      @buttons.each { |name, button| button.parent.visible = ACTIONS[name].(relationship) }
    end

    # 関係を取得できなかった
    def failed
      @status.text = _('取得できませんでした') unless destroyed?
    end

    private

    # タブの幅が狭ければ、ボタンを折り返して並べる
    def button_area
      area = Gtk::FlowBox.new
      area.selection_mode = :none
      area.max_children_per_line = ACTIONS.size
      area.column_spacing = area.row_spacing = 4
      @buttons.each_value do |button|
        # ボタンだけを隠すと隙間が残るので、入れ物ごと隠す。関係が分かるまでは表示しない
        child = Gtk::FlowBoxChild.new
        child.can_focus = false
        child.add(button)
        button.show
        child.no_show_all = true
        area.add(child)
      end
      area
    end

    def action_button(name)
      button = Gtk::Button.new(label: action_labels[name])
      button.ssc(:clicked) do
        execute(name)
        false
      end
      button
    end

    def action_labels
      { follow: _('フォロー'), unfollow: _('フォロー解除'), mute_user: _('ミュート'), unmute_user: _('ミュート解除'),
        block_user: _('ブロック'), unblock_user: _('ブロック解除'), message: _('DMを送る') }
    end

    def status_of(relationship)
      [
        (_('ブロックしています') if relationship.blocking?),
        (_('ブロックされています') if relationship.blocked_by?),
        (_('ミュートしています') if relationship.muted?),
        relationship.following? ? _('フォローしています') : _('フォローしていません'),
        relationship.followed_by? ? _('フォローされています') : _('フォローされていません')
      ].compact.join("\n")
    end

    def execute(name)
      return Plugin[:bluesky].open_message_dialog(@world, @user) if name == :message
      confirm(name).next { act(name) }
    end

    # 相手の投稿が見えなくなる操作は、実行する前に確認する
    def confirm(name)
      case name
      when :mute_user
        Plugin[:bluesky].confirm_action(_('ミュートする'), _('以下のユーザーをミュートしますか？'), @user)
      when :block_user
        Plugin[:bluesky].confirm_action(_('ブロックする'), _('以下のユーザーをブロックしますか？ Blueskyでは、誰をブロックしているかは公開されます。'), @user)
      else
        Delayer::Deferred.new { true }
      end
    end

    def act(name)
      self.sensitive = false
      Plugin[:bluesky].spell(name, @world, @user)
                      .terminate(_('%{action}できませんでした') % { action: action_labels[name] })
                      .trap { nil }
                      .next {
        self.sensitive = true unless destroyed?
        refresh
      }
    end

    def _(text) = Plugin[:bluesky]._(text)
  end
end
