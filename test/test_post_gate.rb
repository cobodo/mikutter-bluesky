# frozen_string_literal: true

require_relative 'helper'
require_relative '../post_gate'

class TestPostGate < Test::Unit::TestCase
  Gate = Plugin::Bluesky::PostGate

  test '制限しなければ、何も作らない' do
    assert_equal({}, Gate.records('at://p', 'now'))
  end

  test '返信と引用の制限を、別々のレコードにする' do
    assert_equal(
      { 'app.bsky.feed.threadgate' => { post: 'at://p', createdAt: 'now', allow: [{ :$type => 'app.bsky.feed.threadgate#followerRule' }] },
        'app.bsky.feed.postgate' => { post: 'at://p', createdAt: 'now', embeddingRules: [{ :$type => 'app.bsky.feed.postgate#disableRule' }] } },
      Gate.records('at://p', 'now', reply_from: :followers, quote_disabled: true)
    )
    assert_equal [], Gate.records('at://p', 'now', reply_from: :nobody)['app.bsky.feed.threadgate'][:allow]
  end

  test '知らない制限なら、制限しないまま続けない' do
    assert_raise(KeyError) { Gate.records('at://p', 'now', reply_from: :unknown) }
  end

  test 'TIDは仕様の形式で、日時の順に並ぶ' do
    assert_equal '2222222222222', Gate.generate_tid(Time.at(0), 0)
    assert_equal '222222222232z', Gate.generate_tid(Time.at(0, 1, :usec), 31)
    tids = [1_700_000_000, 1_700_000_001, 1_900_000_000].map { |sec| Gate.generate_tid(Time.at(sec)) }
    assert_equal tids.sort, tids
    tids.each { |tid| assert_match(/\A[234567abcdefghij][234567abcdefghijklmnopqrstuvwxyz]{12}\z/, tid) }
  end
end
