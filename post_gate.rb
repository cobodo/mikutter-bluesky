# frozen_string_literal: true

# 投稿への返信や引用の制限。
# 制限は投稿とは別のレコードで表し、レコードキー（URIの末尾）を対象の投稿と同じにすることになっている。
# https://docs.bsky.app/docs/tutorials/thread-gates
module Plugin::Bluesky::PostGate
  THREADGATE = 'app.bsky.feed.threadgate'
  POSTGATE = 'app.bsky.feed.postgate'

  # 返信できる人 => app.bsky.feed.threadgate のallowに入れる値。空なら誰も返信できない
  REPLY_RULES = {
    nobody: [],
    mentioned: [{ :$type => "#{THREADGATE}#mentionRule" }],
    following: [{ :$type => "#{THREADGATE}#followingRule" }],
    followers: [{ :$type => "#{THREADGATE}#followerRule" }]
  }.freeze

  TID_CHARS = '234567abcdefghijklmnopqrstuvwxyz'

  module_function

  # 投稿を制限するために、投稿と同時に作るレコード
  # ==== Args
  # [post_uri] 対象の投稿のURI
  # [created_at] 投稿の日時 (String)
  # [reply_from] 返信できる人。REPLY_RULESのキー。誰でも返信できるならnil
  # [quote_disabled] 引用を禁止するなら真
  # ==== Return
  # [Hash] コレクション名 => レコード。制限しないなら空
  def records(post_uri, created_at, reply_from: nil, quote_disabled: false)
    base = { post: post_uri, createdAt: created_at }
    {
      THREADGATE => reply_from && { **base, allow: REPLY_RULES.fetch(reply_from) },
      POSTGATE => quote_disabled ? { **base, embeddingRules: [{ :$type => "#{POSTGATE}#disableRule" }] } : nil
    }.compact
  end

  # 投稿などのレコードキーに使う、日時を元にした文字列を作る。
  # https://atproto.com/specs/tid
  def generate_tid(time = Time.now, clock_id = rand(1024))
    number = ((time.to_i * 1_000_000) + time.usec) << 10 | clock_id
    12.downto(0).map { |i| TID_CHARS[(number >> (i * 5)) & 31] }.join
  end
end
