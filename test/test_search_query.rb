# frozen_string_literal: true

require_relative 'helper'
require_relative '../search_query'

class TestSearchQuery < Test::Unit::TestCase
  def parse(text) = Plugin::Bluesky::SearchQuery.parse(text)

  test '絞り込みがなければ、そのまま検索する' do
    assert_equal({ query: '猫 かわいい' }, parse(' 猫　かわいい '))
    assert_equal({ query: '"a b" (c OR d) -e' }, parse('"a b" (c OR d) -e'))
  end

  test '絞り込みを、検索する語句から取り除く' do
    assert_equal({ query: '猫', authors: %w[a.test b.test], mentions: %w[c.test], domains: %w[example.com],
                   urls: %w[https://example.com/x], languages: %w[ja], hashtags: %w[ねこ 犬] },
                 parse('from:@a.test 猫 from:b.test to:c.test domain:example.com url:https://example.com/x lang:ja #ねこ ＃犬'))
    assert_equal({ hashtags: %w[猫] }, parse('#猫'))
  end

  test '日付は、ローカル時刻のその日の0時にする' do
    day = Time.local(2026, 12, 1).utc.iso8601
    assert_equal({ query: 'x', since: day, until: '2026-12-02T03:00:00Z' }, parse('x since:2026-12-01 until:2026-12-02T12:00:00+09:00'))
  end

  test '解釈できない絞り込みや、引用符の中のものは、語句の一部とする' do
    ['from:me 猫', 'from: 猫', 'since:昨日', 'since:2026-13-40', '"from:a.test b"', 'replies:none', 'https://example.com/a', '# 猫', '"閉じていない 引用'].each do |text|
      assert_equal({ query: text }, parse(text))
    end
  end

  test '期間だけを指定している' do
    { 'since:2026-12-01' => true, 'from:me until:2026-12-01 #猫' => true, '猫 since:2026-12-01' => false, 'from:me' => false }.each do |text, expected|
      assert_equal expected, !!Plugin::Bluesky::SearchQuery.period_only?(parse(text)), text
    end
  end

  test '何も入力されていない' do
    assert_equal({}, parse('　 '))
  end
end
