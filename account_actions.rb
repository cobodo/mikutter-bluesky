# frozen_string_literal: true

# フォロー、ミュート、ブロックと、ダイレクトメッセージの送信
Plugin.create(:bluesky) do
  # _relationship_ がまだ分からないときは、実行するときにサーバに問い合わせるので、実行できることにする
  can = lambda do |&test|
    lambda do |world, user|
      relationship = user.relationship(world)
      !user.me?(world) && (relationship.nil? || test.(relationship))
    end
  end

  defspell(:follow, :bluesky, :bluesky_user, condition: can.() { |r| !r.following? }) { |world, user| world.follow(user) }
  defspell(:unfollow, :bluesky, :bluesky_user, condition: can.(&:following?)) { |world, user| world.unfollow(user) }
  defspell(:following, :bluesky, :bluesky_user) { |world, user| world.relationship(user).next(&:following?) }
  defspell(:mute_user, :bluesky, :bluesky_user, condition: can.() { |r| !r.muted? }) { |world, user| world.mute(user) }
  defspell(:unmute_user, :bluesky, :bluesky_user, condition: can.(&:muted?)) { |world, user| world.unmute(user) }
  defspell(:block_user, :bluesky, :bluesky_user, condition: can.() { |r| !r.blocking? }) { |world, user| world.block(user) }
  defspell(:unblock_user, :bluesky, :bluesky_user, condition: can.(&:blocking?)) { |world, user| world.unblock(user) }

  # ダイレクトメッセージに返信する。受信したアカウント以外では返信できない
  defspell(:compose, :bluesky, :bluesky_direct_message,
           condition: ->(world, message) { message.account_did == world.did }) do |world, message, body:, images: [], quote: nil|
    Delayer::Deferred.next {
      # 指定されたものがないまま送信してしまわないようにする
      Delayer::Deferred.fail(_('ダイレクトメッセージには、画像や引用を付けられません。')) if !images.empty? || quote
      error = invalid_message_reason(body)
      Delayer::Deferred.fail(error) if error
      +world.send_message(message.convo, body, reply_to: message)
    }.next { |sent| show_sent_message(world, sent) }.terminate(_('ダイレクトメッセージを送信できませんでした'))
  end

  # ダイレクトメッセージを送る
  defspell(:send_direct_message, :bluesky, :bluesky_user, condition: ->(world, user) { !user.me?(world) }) do |world, user, body:|
    error = invalid_message_reason(body)
    next Delayer::Deferred.new.next { Delayer::Deferred.fail(error) } if error
    world.send_message_to(user, body).next { |sent| show_sent_message(world, sent) }
  end

  defspell(:around_message, :bluesky_direct_message) do |message|
    world = message.world
    next Delayer::Deferred.new { [message] } unless world
    world.conversation(message.convo)
  end

  # 本文を入力するダイアログを表示して、送信する。
  # 送信できなければ、入力した内容を残したまま、もう一度ダイアログを表示する
  def open_message_dialog(world, user, body = '', error_msg = nil)
    dialog(_('ダイレクトメッセージを送る'), { body: }) {
      label error_msg if error_msg
      label _('@%{from} から @%{to} に送ります。') % { from: world.account.handle, to: user.handle }
      multitext _('本文'), :body
    }.next do |res|
      body = res[:body].to_s
      send_direct_message(world, user, body:).trap do |err|
        open_message_dialog(world, user, body, _('送信できませんでした: %{error}') % { error: err.to_s })
      end
    end
  end

  # ==== Return
  # [String] この本文では送信できない理由。送信できるならnil
  def invalid_message_reason(body)
    max = Plugin::Bluesky::World::MAX_MESSAGE_LENGTH
    if body.strip.empty?
      _('本文を入力してください。')
    elsif Plugin::Bluesky::RichText.length(body) > max
      _('本文が長すぎます（%{max}文字まで）。') % { max: }
    end
  end

  # 次の受信を待たずに、送信したメッセージを抽出タブに表示する。
  # 公開されている投稿ではないので、postedやupdateイベントは発生させない
  def show_sent_message(world, message)
    Plugin.call(:extract_receive_message, world.messages.datasource_slug, [message])
    message
  end
end
