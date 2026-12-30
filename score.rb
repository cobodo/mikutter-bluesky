# frozen_string_literal: true

# 投稿の本文や添付されているものを、mikutterで表示するためのScoreに変換する
module Plugin::Bluesky::Score
  module_function

  # ==== Args
  # [segments] RichText.parse の結果
  # [embed] 添付されているもの。なければnil
  # [post_uri] この投稿のat_uri
  # [&quote] 他の投稿を引用していれば、その内容を引数に呼ばれる
  def build(segments, embed, post_uri, &quote)
    score = segments.map { |segment| note(segment) }
    urls = segments.filter_map { |s| s.value if s.type == :link }
    embed_notes(embed, urls, post_uri, &quote).each do |n|
      score << text("\n") unless score.empty?
      score << n
    end
    score
  end

  # 装飾のない文字列にする。本文でURLが省略されていることがあるので、リンクはリンク先のURLにする
  def description(score)
    score.map { |n| n.is_a?(Plugin::Score::HyperLinkNote) && !n[:bluesky_text] ? n.uri.to_s : n.description }.join
  end

  def note(segment)
    case segment.type
    when :link
      link(segment.text, segment.value)
    when :mention
      link(segment.text, "https://bsky.app/profile/#{segment.value}", bluesky_text: true)
    when :tag
      link(segment.text, "https://bsky.app/hashtag/#{ERB::Util.url_encode(segment.value)}", bluesky_text: true)
    else
      text(segment.text)
    end
  end

  def embed_notes(embed, urls, post_uri, &quote)
    return [] unless embed.is_a?(Hash)
    case embed[:$type]
    when 'app.bsky.embed.images#view'
      embed[:images].map { |image| image_note(image) }
    when 'app.bsky.embed.gallery#view'
      embed[:items].filter_map { |item| image_note(item) if item[:fullsize] }
    when 'app.bsky.embed.video#view'
      [video_note(embed, post_uri)]
    when 'app.bsky.embed.external#view'
      external = embed[:external]
      return [] if urls.include?(external[:uri]) || !Plugin::Bluesky::RichText.valid_url?(external[:uri])
      [link(external[:title].to_s.empty? ? external[:uri] : external[:title], external[:uri])]
    when 'app.bsky.embed.record#view'
      record_notes(embed[:record], &quote)
    when 'app.bsky.embed.recordWithMedia#view'
      embed_notes(embed[:media], urls, post_uri, &quote) + record_notes(embed.dig(:record, :record), &quote)
    else
      [text(Plugin[:bluesky]._('[表示できない添付があります]'))]
    end
  end

  def record_notes(record)
    case record[:$type]
    when 'app.bsky.embed.record#viewRecord'
      yield record
      []
    when 'app.bsky.embed.record#viewNotFound'
      [text(Plugin[:bluesky]._('[引用元の投稿は削除されました]'))]
    when 'app.bsky.embed.record#viewBlocked'
      [text(Plugin[:bluesky]._('[ブロックしているか、ブロックされているユーザの投稿を引用しています]'))]
    when 'app.bsky.embed.record#viewDetached'
      [text(Plugin[:bluesky]._('[引用元の投稿者が、引用を取り消しました]'))]
    else
      # フィードやリストなど
      name = record[:displayName] || record[:name] || record.dig(:record, :name)
      [text(name ? "[#{name}]" : Plugin[:bluesky]._('[表示できない添付があります]'))]
    end
  end

  def image_note(image)
    alt = image[:alt].to_s.strip
    label = alt.empty? ? Plugin[:bluesky]._('[画像]') : Plugin[:bluesky]._('[画像: %{alt}]') % { alt: }
    link(label, image[:fullsize],
         reference: Plugin.collect(:photo_filter, image[:fullsize], Pluggaloid::COLLECT).first)
  end

  # 動画は再生できないので、サムネイルを表示し、開いたらブラウザで投稿を表示する
  def video_note(video, post_uri)
    alt = video[:alt].to_s.strip
    label = alt.empty? ? Plugin[:bluesky]._('[動画]') : Plugin[:bluesky]._('[動画: %{alt}]') % { alt: }
    did, rkey = Plugin::Bluesky::Post::AT_URI_RE.match(post_uri).captures
    page = "https://bsky.app/profile/#{did}/post/#{rkey}#video"
    link(label, video[:thumbnail] || page, reference: Diva::Model(:web).new(perma_link: page))
  end

  def text(description)
    Plugin::Score::TextNote.new(description:)
  end

  def link(description, uri, **rest)
    Plugin::Score::HyperLinkNote.new(description:, uri:, **rest)
  end
end
