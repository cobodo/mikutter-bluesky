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
      Gate.records('at://p', 'now', reply_rules: Gate::REPLY_RULES[:followers], quote_disabled: true)
    )
    assert_equal [], Gate.records('at://p', 'now', reply_rules: Gate::REPLY_RULES[:nobody])['app.bsky.feed.threadgate'][:allow]
  end

  test 'サーバに保存されている既定値を読み取る' do
    pref = ->(**value) { Gate.defaults([{ :$type => 'app.bsky.actor.defs#adultContentPref' }, { :$type => 'app.bsky.actor.defs#postInteractionSettingsPref', **value }]) }
    assert_equal Gate::Defaults.new(reply_rules: nil, quote_disabled: false), Gate.defaults([])
    assert_equal Gate::Defaults.new(reply_rules: nil, quote_disabled: false), pref.(postgateEmbeddingRules: [])
    assert_equal Gate::Defaults.new(reply_rules: [], quote_disabled: true),
                 pref.(threadgateAllowRules: [], postgateEmbeddingRules: [{ :$type => 'app.bsky.feed.postgate#disableRule' }])
    assert_equal :following, Gate::REPLY_RULES.key(pref.(threadgateAllowRules: [{ :$type => 'app.bsky.feed.threadgate#followingRule' }]).reply_rules)
  end

  test 'TIDは仕様の形式で、日時の順に並ぶ' do
    assert_equal '2222222222222', Gate.generate_tid(Time.at(0), 0)
    assert_equal '222222222232z', Gate.generate_tid(Time.at(0, 1, :usec), 31)
    tids = [1_700_000_000, 1_700_000_001, 1_900_000_000].map { |sec| Gate.generate_tid(Time.at(sec)) }
    assert_equal tids.sort, tids
    tids.each { |tid| assert_match(/\A[234567abcdefghij][234567abcdefghijklmnopqrstuvwxyz]{12}\z/, tid) }
  end
end
