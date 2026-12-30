# frozen_string_literal: true

require_relative 'helper'
require_relative '../client'
require_relative '../message_box'
require_relative '../relationship'

class TestMessageBox < Test::Unit::TestCase
  include Plugin::Bluesky

  # convosは { id => [rev, muted, [メッセージ]] }
  class FakeSession
    attr_reader :fetched
    attr_accessor :convos, :error

    def initialize(convos) = (@convos, @fetched = convos, [])
    def did = 'did:me'

    def chat_get(nsid, **params)
      case nsid
      when 'chat.bsky.convo.listConvos'
        { convos: convos.map { |id, (rev, muted, _)| { id:, rev:, muted:, members: [{ did: 'did:me' }] } } }
      when 'chat.bsky.convo.getMessages'
        @fetched << params[:convoId]
        raise error if error
        { messages: convos[params[:convoId]].last, relatedProfiles: [{ did: 'did:bob' }] }
      end
    end
  end

  def m(id, sec, sender = 'did:bob', type: MessageBox::MESSAGE_TYPE)
    { :$type => type, id:, text: id, sender: { did: sender }, sentAt: "2026-01-01T00:00:#{'%02d' % sec}.000Z" }
  end

  def ids(items) = items.map { |item| item.view[:id] }

  setup { @box = MessageBox.new }

  test '最初に受信したものは知らせず、次から相手から届いたものだけを知らせる' do
    session = FakeSession.new('c' => ['1', false, [m('b', 2), m('a', 1)]])
    received = @box.receive(session)
    assert_equal [%w[b a], []], [ids(received.messages), received.arrived]
    assert_equal %w[did:me did:bob], received.messages.first.profiles.keys
    session.convos = { 'c' => ['2', false, [m('d', 4, 'did:me'), m('c', 3), m('b', 2), m('a', 1)]] }
    received = @box.receive(session)
    assert_equal [%w[d c b a], %w[c]], [ids(received.messages), ids(received.arrived)]
  end

  test '変化のない会話は取得し直さないが、内容は返す' do
    session = FakeSession.new('c' => ['1', false, [m('a', 1)]], 'd' => ['1', false, [m('b', 2)]])
    @box.receive(session)
    session.convos = { 'c' => ['2', false, [m('c', 3), m('a', 1)]], 'd' => ['1', false, []] }
    assert_equal %w[a b c], ids(@box.receive(session).messages).sort
    assert_equal %w[c d c], session.fetched
  end

  test '別の会話により新しいものがあっても、届いたものを知らせる' do
    session = FakeSession.new('c' => ['1', false, [m('a', 1)]], 'd' => ['1', false, [m('b', 1)]])
    @box.receive(session)
    session.convos = { 'c' => ['2', false, [m('late', 9), m('a', 1)]], 'd' => ['1', false, [m('b', 1)]] }
    @box.receive(session)
    session.convos = { 'c' => ['2', false, []], 'd' => ['2', false, [m('early', 5), m('b', 1)]] }
    assert_equal %w[early], ids(@box.receive(session).arrived)
  end

  test '後から現れた会話の古いメッセージや、ミュートしている会話のものは知らせない' do
    session = FakeSession.new('c' => ['1', false, [m('a', 5)]], 'mute' => ['1', true, []])
    @box.receive(session)
    session.convos = { 'c' => ['1', false, []], 'mute' => ['2', true, [m('x', 8)]], 'new' => ['1', false, [m('n', 7), m('old', 2)]] }
    assert_equal %w[n], ids(@box.receive(session).arrived)
  end

  test '会話が1件もない状態から始まったら、最初の1件から知らせる' do
    session = FakeSession.new({})
    assert_equal [], @box.receive(session).messages
    session.convos = { 'c' => ['1', false, [m('a', 1)]] }
    assert_equal %w[a], ids(@box.receive(session).arrived)
  end

  test '削除されたメッセージは除き、退出した会話は忘れる' do
    session = FakeSession.new('c' => ['1', false, [m('a', 1), m('x', 2, type: 'chat.bsky.convo.defs#deletedMessageView')]])
    assert_equal %w[a], ids(@box.receive(session).messages)
    session.convos = {}
    assert_equal [], @box.receive(session).messages
  end

  test '受信に失敗したら、次の受信で取りこぼさない' do
    session = FakeSession.new('c' => ['1', false, [m('a', 1)]])
    @box.receive(session)
    session.convos = { 'c' => ['2', false, [m('b', 2), m('a', 1)]] }
    session.error = APIError.new(502, 'UpstreamFailure', '')
    assert_raise(APIError) { @box.receive(session) }
    session.error = nil
    assert_equal %w[b], ids(@box.receive(session).arrived)
  end

  test 'ダイレクトメッセージが許可されていないことは、無視せずに伝える' do
    session = FakeSession.new('c' => ['1', false, []])
    session.error = ChatNotAllowedError.new(400, nil, 'だめ')
    assert_raise(ChatNotAllowedError) { @box.receive(session) }
  end

  test 'ユーザとの関係' do
    none = Relationship.build(nil)
    assert_equal [false] * 5, [none.following?, none.followed_by?, none.muted?, none.blocking?, none.blocked_by?]
    r = Relationship.build({ following: 'at://f', followedBy: 'at://g', muted: true, mutedByList: { name: 'L' }, blockedBy: true })
    assert_equal [true, true, true, 'L', false, true], [r.following?, r.followed_by?, r.muted?, r.muted_by_list, r.blocking?, r.blocked_by?]
    assert_true Relationship.build({ blockingByList: { name: 'L' } }).blocking?
  end
end
