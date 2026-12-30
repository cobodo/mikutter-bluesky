# frozen_string_literal: true

require_relative 'helper'
require_relative '../rich_text'

class TestRichText < Test::Unit::TestCase
  RT = Plugin::Bluesky::RichText

  def facet(text, part, type, **value)
    first = text.byteindex(part)
    { index: { byteStart: first, byteEnd: first + part.bytesize },
      features: [{ :$type => "app.bsky.richtext.facet##{type}", **value }] }
  end

  def summary(segments) = segments.map { |s| [s.text, s.type, s.value] }

  def detected(text, &) = RT.detect(text, &).map { |f|
    [text.byteslice(f[:index][:byteStart]...f[:index][:byteEnd]), f[:features][0].values.last]
  }

  test '日本語や絵文字の後ろのリンクを、バイト単位の位置で切り出す' do
    text = '👨‍👩‍👧見て example.com です @alice #猫'
    facets = [
      facet(text, '#猫', :tag, tag: '猫'),
      facet(text, 'example.com', :link, uri: 'https://example.com/long'),
      facet(text, '@alice', :mention, did: 'did:plc:alice')
    ]
    assert_equal [
      ['👨‍👩‍👧見て ', nil, nil], ['example.com', :link, 'https://example.com/long'], [' です ', nil, nil],
      ['@alice', :mention, 'did:plc:alice'], [' ', nil, nil], ['#猫', :tag, '猫']
    ], summary(RT.parse(text, facets))
  end

  test 'facetがなければ全体が1つの文字列になる' do
    assert_equal [['あ', nil, nil]], summary(RT.parse('あ', nil))
    assert_equal [], RT.parse('', nil)
  end

  test 'おかしなfacetは無視する' do
    ok = [{ :$type => 'app.bsky.richtext.facet#link', uri: 'https://example.com' }]
    [
      { index: { byteStart: 1, byteEnd: 3 }, features: ok }, # 文字の途中
      { index: { byteStart: 0, byteEnd: 100 }, features: ok }, # 範囲外
      { index: { byteStart: 3, byteEnd: 3 }, features: ok },
      { index: { byteStart: -3, byteEnd: 3 }, features: ok },
      { index: nil, features: ok },
      { index: { byteStart: 0, byteEnd: 3 }, features: [{ :$type => 'unknown' }] },
      { index: { byteStart: 0, byteEnd: 3 }, features: nil },
      { index: { byteStart: 0, byteEnd: 3 }, features: [{ :$type => 'app.bsky.richtext.facet#link', uri: 'file:///etc/passwd' }] },
      { index: { byteStart: 0, byteEnd: 3 }, features: [{ :$type => 'app.bsky.richtext.facet#link', uri: 'javascript:alert(1)' }] },
      'x'
    ].each do |f|
      assert_equal [['あい', nil, nil]], summary(RT.parse('あい', [f])), f.inspect
    end
  end

  test '重なっているfacetは先のものを優先する' do
    text = 'abcdef'
    facets = [facet(text, 'abcd', :tag, tag: 'x'), facet(text, 'cdef', :tag, tag: 'y')]
    assert_equal [['abcd', :tag, 'x'], ['ef', nil, nil]], summary(RT.parse(text, facets))
  end

  test 'URLを見つける' do
    assert_equal [['https://example.com/a?b=c#d'] * 2], detected('見てhttps://example.com/a?b=c#dこれ')
    assert_equal [['https://example.com/'] * 2], detected('(https://example.com/).')
    assert_equal [['https://ja.wikipedia.org/wiki/A_(B)'] * 2], detected('https://ja.wikipedia.org/wiki/A_(B)')
    assert_equal [], detected('https:// http://')
  end

  test 'タグを見つける' do
    assert_equal [['#猫', '猫'], ['＃b1', 'b1']], detected('#猫 ＃b1! a#c #123 #')
    assert_equal [], detected("##{'a' * 65}")
  end

  test 'メンションはDIDがわかったものだけを対象にする' do
    resolver = ->(handle) { "did:plc:#{handle}" if handle == 'alice.bsky.social' }
    assert_equal [['@alice.bsky.social', 'did:plc:alice.bsky.social']],
                 detected('こんにちは@alice.bsky.socialさん @bob.example.com a@alice.bsky.social @carol', &resolver)
    assert_equal [['https://example.com/@alice.bsky.social'] * 2], detected('https://example.com/@alice.bsky.social', &resolver)
  end

  test '見つけた範囲を元の本文に当てはめると、同じ内容が得られる' do
    text = '👍 https://example.com/ #猫'
    assert_equal ['👍 ', 'https://example.com/', ' ', '#猫'], RT.parse(text, RT.detect(text)).map(&:text)
  end

  test '長さは見た目の文字数で数える' do
    assert_equal 3, RT.length('👨‍👩‍👧がé')
  end
end
