# frozen_string_literal: true

require 'gdk_pixbuf2'

module Plugin::Bluesky
  # 投稿できない画像だった
  class ImageError < StandardError; end

  # 投稿するために変換した画像。
  # 撮影場所などのメタデータを公開してしまわないように、元のファイルは使わず、必ず作り直した画像を使う
  ImageFile = Data.define(:data, :mime_type, :width, :height)

  class ImageFile
    # app.bsky.embed.images で決められている、1枚あたりの上限
    MAX_BYTES = 2_000_000
    # 1つの投稿に添付できる枚数
    MAX_COUNT = 4
    # 巨大な画像を送らないように、長辺をこの大きさまで縮小する
    MAX_SIDE = 4000
    JPEG_QUALITIES = [92, 85, 75].freeze
    LOSSLESS_FORMATS = %w[png gif bmp tiff].freeze

    class << self
      # ==== Args
      # [path] 画像ファイルのパス
      # ==== Return
      # [ImageFile]
      # ==== Raises
      # [ImageError] 画像として読めないか、投稿できない画像だった
      def load(path)
        pixbuf, format = read(path)
        # メタデータと一緒に向きの情報もなくなるので、画像そのものを回転しておく
        pixbuf = pixbuf.apply_embedded_orientation
        pixbuf = shrink(pixbuf, MAX_SIDE.fdiv([pixbuf.width, pixbuf.height].max))
        # 線や文字が劣化しないように、もともと劣化しない形式だった画像は、できるだけPNGにする
        if pixbuf.has_alpha? || LOSSLESS_FORMATS.include?(format)
          png = encode(pixbuf, 'png')
          return png if png.data.bytesize <= MAX_BYTES
        end
        encode_jpeg(flatten(pixbuf))
      end

      private

      def read(path)
        loader = GdkPixbuf::PixbufLoader.new
        begin
          loader.write(File.binread(path))
        ensure
          loader.close
        end
        animation = loader.animation
        unless animation.static_image?
          raise ImageError, Plugin[:bluesky]._('動く画像の投稿には対応していません: %{file}') % { file: File.basename(path) }
        end
        [animation.static_image, loader.format.name]
      rescue SystemCallError, GdkPixbuf::PixbufError => e
        raise ImageError, Plugin[:bluesky]._('画像を読み込めませんでした: %{file} (%{error})') % { file: File.basename(path), error: e.message }
      end

      def encode_jpeg(pixbuf)
        loop do
          JPEG_QUALITIES.each do |quality|
            jpeg = encode(pixbuf, 'jpeg', quality: quality.to_s)
            return jpeg if jpeg.data.bytesize <= MAX_BYTES
          end
          pixbuf = shrink(pixbuf, 0.8)
        end
      end

      def encode(pixbuf, type, **options)
        new(data: pixbuf.save(type, options), mime_type: "image/#{type}", width: pixbuf.width, height: pixbuf.height)
      end

      # JPEGでは透明にできないので、透明な部分を白くする
      def flatten(pixbuf)
        return pixbuf unless pixbuf.has_alpha?
        pixbuf.composite_color_simple(pixbuf.width, pixbuf.height, :bilinear, 255, 16, 0xffffff, 0xffffff)
      end

      def shrink(pixbuf, scale)
        return pixbuf if scale >= 1
        pixbuf.scale_simple([(pixbuf.width * scale).round, 1].max, [(pixbuf.height * scale).round, 1].max, :bilinear)
      end
    end
  end
end
