# frozen_string_literal: true

require 'time'

module Plugin::Bluesky
  # 検索欄に入力された文字列を、app.bsky.feed.searchPostsV2 のパラメータに変換する。
  # from:handle のような絞り込みは、サーバではなくクライアントが解釈することになっている。
  # 公式アプリと同じ書き方を受け付ける
  module SearchQuery
    OPERATORS = {
      'from' => :authors, 'mentions' => :mentions, 'to' => :mentions, 'domain' => :domains, 'url' => :urls,
      'lang' => :languages, 'since' => :since, 'until' => :until
    }.freeze

    # 空白で区切る。ただし、"" や () で囲まれた中の空白では区切らない
    TOKEN_PATTERN = /\([^()]*\)|(?:"[^"]*"?|[^[:space:]"])+/

    module_function

    # ==== Return
    # [Hash] クエリ。解釈できない絞り込みは、検索する語句の一部として扱う
    def parse(text)
      params = {}
      words = text.scan(TOKEN_PATTERN).reject do |token|
        key, value = filter(token)
        next unless key
        value.is_a?(Time) ? params[key] ||= value.utc.iso8601 : (params[key] ||= []) << value
        true
      end
      params[:query] = words.join(' ') unless words.empty?
      params
    end

    # 期間を指定しているのに、検索する語句がなければ真を返す。サーバはこのような検索を受け付けない
    def period_only?(params)
      (params[:since] || params[:until]) && params[:query].to_s.split.all? { |word| word == 'from:me' }
    end

    # ==== Return
    # [Array] パラメータの名前と値。絞り込みでなければnil
    def filter(token)
      return [:hashtags, token[1..]] if token.match?(/\A[#＃][^:]+\z/)
      operator, value = token.split(':', 2)
      key = OPERATORS[operator]
      return if key.nil? || value.to_s.empty?
      case key
      when :authors, :mentions
        # meは、サーバが検索したアカウントとして解釈する
        value == 'me' ? nil : [key, value.delete_prefix('@')]
      when :since, :until
        time = parse_time(value)
        [key, time] if time
      else
        [key, value]
      end
    end

    # 日付だけなら、その日の0時（ローカル時刻）とする
    def parse_time(value)
      match = /\A(\d{4})-(\d{2})-(\d{2})\z/.match(value)
      match ? Time.local(*match.captures) : Time.iso8601(value)
    rescue ArgumentError
      nil
    end
  end
end
