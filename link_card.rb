# frozen_string_literal: true

require 'ipaddr'
require 'net/http'
require 'nokogiri'
require 'socket'
require 'uri'

module Plugin::Bluesky
  # リンクカードを作れなかった
  class LinkCardError < StandardError; end

  # 投稿に付けるリンクカードの内容。
  # Blueskyでは、リンク先のページの情報は、投稿するクライアントが取得して投稿に含めることになっている
  LinkCard = Data.define(:uri, :title, :description, :image)

  class LinkCard
    MAX_REDIRECTS = 5
    MAX_HTML_BYTES = 2_000_000
    MAX_IMAGE_BYTES = 20_000_000
    # app.bsky.embed.external で決められている、サムネイルの上限
    MAX_THUMB_BYTES = 1_000_000
    MAX_THUMB_SIDE = 1200
    TIMEOUT = 15
    USER_AGENT = 'Mozilla/5.0 (compatible; mikutter-bluesky)'

    Page = Data.define(:uri, :type, :charset, :body)

    class << self
      # ページの情報を取得する。通信が終わるまでブロックするので、メインスレッドから呼ばないこと
      # ==== Args
      # [url] ページのURL
      # ==== Return
      # [LinkCard] imageはImageFile。画像がないか、使えなければnil
      # ==== Raises
      # [LinkCardError] ページを取得できなかった
      def fetch(url)
        local = local?(URI.parse(ascii(url)))
        page = download(url, local, MAX_HTML_BYTES)
        title, description, image_url =
          %w[text/html application/xhtml+xml].include?(page.type) ? parse(page.body, page.charset) : nil
        new(uri: url, title: title || url, description: description.to_s,
            image: image_url && fetch_image(page.uri, image_url, local))
      rescue LinkCardError
        raise
      rescue SystemCallError, SocketError, IOError, Timeout::Error, OpenSSL::SSL::SSLError, URI::Error, Net::ProtocolError, Net::HTTPBadResponse, Zlib::Error => e
        raise LinkCardError, Plugin[:bluesky]._('リンクカードを作れませんでした: %{error}') % { error: e.message }
      end

      # HTMLから、題名と説明と画像のURLを取り出す
      # ==== Return
      # [Array] それぞれ、なければnil
      def parse(html, charset = nil)
        doc = Nokogiri::HTML(html, nil, charset)
        metas = doc.css('meta[content]').each_with_object({}) { |meta, found|
          key = (meta['property'] || meta['name']).to_s.downcase
          content = meta['content'].strip
          found[key] ||= content unless content.empty?
        }
        title = metas['og:title'] || metas['twitter:title'] || doc.at_css('title')&.text&.strip
        [
          (title unless title.to_s.empty?),
          metas['og:description'] || metas['twitter:description'] || metas['description'],
          metas['og:image'] || metas['og:image:url'] || metas['twitter:image']
        ]
      end

      private

      # 画像がなくてもリンクカードは作れるので、使えない画像は無視する
      def fetch_image(base, image_url, local)
        url = URI.join(base, ascii(image_url)).to_s
        image = download(url, local, MAX_IMAGE_BYTES, truncate: false)
        ImageFile.convert(image.body, url, max_bytes: MAX_THUMB_BYTES, max_side: MAX_THUMB_SIDE)
      rescue StandardError => e
        warn "link card image: #{e.class}: #{e.message}"
        nil
      end

      # ==== Args
      # [allow_local] LANの中のサーバにも接続するなら真。
      #   画像は投稿と一緒に公開されるので、ページの作者がLANの中にある画像を指定できないようにする
      # [truncate] _limit_ より大きいとき、真なら残りを読まずに終わる。偽なら失敗にする
      def download(url, allow_local, limit, truncate: true)
        uri = URI.parse(ascii(url))
        MAX_REDIRECTS.succ.times do
          raise LinkCardError, Plugin[:bluesky]._('リンクカードを作れないURLです: %{url}') % { url: uri.to_s } unless uri.is_a?(URI::HTTP) && !uri.host.to_s.empty? && (allow_local || !local?(uri))
          result = request(uri, limit, truncate)
          return result if result.is_a?(Page)
          uri = URI.join(uri, ascii(result))
        end
        raise LinkCardError, Plugin[:bluesky]._('リンクカードを作れませんでした: %{error}') % { error: 'too many redirects' }
      end

      # ==== Return
      # [Page] 取得した内容
      # [String] リダイレクト先のURL
      def request(uri, limit, truncate)
        Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', open_timeout: TIMEOUT, read_timeout: TIMEOUT) do |http|
          http.request(Net::HTTP::Get.new(uri, 'User-Agent' => USER_AGENT)) do |response|
            return response['Location'] if response.is_a?(Net::HTTPRedirection) && response['Location']
            raise LinkCardError, Plugin[:bluesky]._('リンクカードを作れませんでした: %{error}') % { error: "HTTP #{response.code}" } unless response.is_a?(Net::HTTPSuccess)
            body = +''.b
            page = ->(content) { Page.new(uri: uri.to_s, type: response.content_type, charset: response.type_params['charset'], body: content) }
            response.read_body do |chunk|
              body << chunk
              next if body.bytesize <= limit
              raise LinkCardError, 'too large' unless truncate
              return page.(body.byteslice(0, limit))
            end
            return page.(body)
          end
        end
      end

      def local?(uri)
        Addrinfo.getaddrinfo(uri.hostname, uri.port, nil, :STREAM).any? do |info|
          ip = IPAddr.new(info.ip_address.sub(/%.*\z/, '')).native
          ip.private? || ip.loopback? || ip.link_local? || ip.to_i.zero?
        end
      end

      def ascii(url)
        url.gsub(/[^!-~]/) { |c| URI.encode_www_form_component(c) }
      end
    end
  end
end
