# frozen_string_literal: true

require 'uri'

# 本文と、本文中のリンクなどの範囲（facet）を相互に変換する。
# facetの範囲は、文字数ではなくUTF-8のバイト数で表される。
# https://docs.bsky.app/docs/advanced-guides/post-richtext
module Plugin::Bluesky::RichText
  # 本文の断片。typeはnil（ただの文字列）, :link, :mention, :tag のいずれか
  Segment = Data.define(:text, :type, :value)

  MAX_TAG_LENGTH = 64

  # URLは空白で区切られているとは限らない（日本語が続くことがある）ので、ASCIIの範囲だけを対象にする
  URL_PATTERN = %r{https?://[!-~]+}i
  MENTION_PATTERN = /(?<![A-Za-z0-9_.@\/-])@((?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z][a-z0-9-]*[a-z0-9])(?![a-z0-9-])/i
  TAG_PATTERN = /(?<=\A|[[:space:]])[#＃]([^[:space:]\u00AD\u2060\u200B-\u200D\u20E2]+)/

  FEATURE_TYPES = {
    'app.bsky.richtext.facet#link' => [:link, :uri],
    'app.bsky.richtext.facet#mention' => [:mention, :did],
    'app.bsky.richtext.facet#tag' => [:tag, :tag]
  }.freeze

  module_function

  # 本文をSegmentの配列に分割する。
  # 範囲がおかしいfacetや知らない種類のfacetは、無視してただの文字列にする。
  # ==== Args
  # [text] 本文
  # [facets] APIから取得したfacetの配列。なければnil
  def parse(text, facets)
    segments = []
    cursor = 0
    valid_facets(text, facets).each do |range, type, value|
      next if range.begin < cursor
      segments << plain(text.byteslice(cursor...range.begin)) if cursor < range.begin
      segments << Segment.new(text: text.byteslice(range), type:, value:)
      cursor = range.end
    end
    segments << plain(text.byteslice(cursor..)) if cursor < text.bytesize
    segments
  end

  # 投稿する本文から、リンクなどを探す
  # ==== Return
  # [Array] facetの配列。ただしメンションは、 _resolver_ にハンドルを渡して得たDIDを使う。nilなら無視する
  def detect(text, &resolver)
    urls = scan(text, URL_PATTERN).filter_map do |range, match|
      url = trim_url(match[0])
      next unless valid_url?(url)
      facet(range.begin, range.begin + url.bytesize, :link, uri: url)
    end
    tags = scan(text, TAG_PATTERN).filter_map do |range, match|
      tag = match[1].sub(/[[:punct:]]+\z/, '')
      next if tag.empty? || tag.match?(/\A[[:digit:]]+\z/) || tag.each_grapheme_cluster.count > MAX_TAG_LENGTH
      sign = match[0][0]
      facet(range.begin, range.begin + sign.bytesize + tag.bytesize, :tag, tag:)
    end
    found = urls + tags
    mentions = scan(text, MENTION_PATTERN).filter_map do |range, match|
      next if found.any? { |f| f[:index][:byteStart] < range.end && range.begin < f[:index][:byteEnd] }
      did = resolver&.call(match[1])
      facet(range.begin, range.end, :mention, did:) if did
    end
    (found + mentions).sort_by { |f| f[:index][:byteStart] }
  end

  # ==== Args
  # [facets] detectの戻り値
  # ==== Return
  # [String] 最初のリンクのURL。なければnil
  def first_link(facets)
    facets.lazy.flat_map { |facet| facet[:features] }.filter_map { |feature| feature[:uri] }.first
  end

  # 本文の長さ。Blueskyの文字数制限は、見た目の文字数で数える
  def length(text)
    text.each_grapheme_cluster.count
  end

  def plain(text)
    Segment.new(text:, type: nil, value: nil)
  end

  def valid_facets(text, facets)
    Array(facets).filter_map { |facet|
      first, last = facet.is_a?(Hash) && facet[:index].is_a?(Hash) ? facet[:index].values_at(:byteStart, :byteEnd) : nil
      next unless first.is_a?(Integer) && last.is_a?(Integer)
      next unless first >= 0 && first < last && last <= text.bytesize
      # 文字の途中で区切られている
      next unless text.byteslice(first...last).valid_encoding? && text.byteslice(0...first).valid_encoding?
      type, value = Array(facet[:features]).lazy.filter_map { |f| feature(f) }.first
      [first...last, type, value] if type
    }.sort_by { |range, *| range.begin }
  end

  def feature(feature)
    type, key = FEATURE_TYPES[feature[:$type]] if feature.is_a?(Hash)
    value = feature[key] if type
    return unless value.is_a?(String) && !value.empty?
    return if type == :link && !valid_url?(value)
    [type, value]
  end

  # 投稿に含まれるリンクは誰でも自由に指定できるので、http(s)以外は開けるようにしない
  def valid_url?(url)
    uri = URI.parse(url.gsub(/[^!-~]/) { |c| URI.encode_www_form_component(c) })
    uri.is_a?(URI::HTTP) && !uri.host.to_s.empty?
  rescue URI::InvalidURIError
    false
  end

  # 文の終わりの記号や、文を囲んでいる括弧はURLに含めない
  def trim_url(url)
    url = url.sub(/["'<>].*\z/, '')
    loop do
      trimmed = url.sub(/[.,;:!?]+\z/, '')
      trimmed = trimmed.chop if trimmed.end_with?(')') && trimmed.count(')') > trimmed.count('(')
      return url if trimmed == url
      url = trimmed
    end
  end

  def scan(text, pattern)
    results = []
    position = 0
    while (match = pattern.match(text, position))
      results << [match.byteoffset(0).then { |first, last| first...last }, match]
      position = match.end(0)
    end
    results
  end

  def facet(first, last, type, value)
    { index: { byteStart: first, byteEnd: last },
      features: [{ :$type => "app.bsky.richtext.facet##{type}", **value }] }
  end
end
