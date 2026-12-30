# frozen_string_literal: true

require_relative 'helper'
require_relative '../inbox'

class TestInbox < Test::Unit::TestCase
  Message = Data.define(:uri)

  def n(id, sec, reason = 'like') = { uri: id, reason:, indexedAt: "2026-01-01T00:00:#{'%02d' % sec}.000Z" }
  def ids(list) = list.map { |x| x[:uri] }

  setup { @inbox = Plugin::Bluesky::Inbox.new }

  test '最初に受信した通知は知らせず、次から届いたものだけを知らせる' do
    assert_equal [], @inbox.arrived_notifications([n('b', 2), n('a', 1)])
    assert_equal [], @inbox.arrived_notifications([n('b', 2), n('a', 1)])
    assert_equal ['c'], ids(@inbox.arrived_notifications([n('c', 3), n('b', 2), n('a', 1)]))
    assert_equal [], @inbox.arrived_notifications([n('c', 3), n('b', 2)])
  end

  test '通知が取り消されて古い通知が繰り上がっても知らせない' do
    @inbox.arrived_notifications([n('c', 3), n('b', 2)])
    assert_equal [], @inbox.arrived_notifications([n('b', 2), n('a', 1)])
    assert_equal ['d'], ids(@inbox.arrived_notifications([n('d', 4), n('b', 2)]))
  end

  test '同じ日時の通知が後から届いても取りこぼさない' do
    @inbox.arrived_notifications([n('a', 1)])
    assert_equal ['b'], ids(@inbox.arrived_notifications([n('b', 1), n('a', 1)]))
    assert_equal ['a'], ids(@inbox.arrived_notifications([n('b', 1), n('a', 1, 'repost'), n('a', 1)]))
    assert_equal [], @inbox.arrived_notifications([n('b', 1), n('a', 1, 'repost'), n('a', 1)])
  end

  test '通知が1件もない状態から始まったら、最初の1件から知らせる' do
    assert_equal [], @inbox.arrived_notifications([])
    assert_equal ['a'], ids(@inbox.arrived_notifications([n('a', 1)]))
  end

  test '通知を受信したことがあるかを見分ける' do
    assert_false @inbox.notifications_received?
    @inbox.arrived_notifications([])
    assert_true @inbox.notifications_received?
  end

  test '受信済みの投稿を見分け、古いものから忘れる' do
    a = Message.new(uri: 'a')
    assert_equal [a], @inbox.unseen_posts([a])
    assert_equal [], @inbox.unseen_posts([a])
    @inbox.unseen_posts(1000.times.map { |i| Message.new(uri: i) })
    assert_equal [a], @inbox.unseen_posts([a])
    assert_equal [], @inbox.unseen_posts([Message.new(uri: 999)])
  end
end
