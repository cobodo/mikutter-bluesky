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
    # 1つの投稿に添付できる枚数。仕様では20枚までだが、当面は10枚までにするように決められている
    MAX_COUNT = 10
    # app.bsky.embed.images で添付できる枚数。これより多ければ app.bsky.embed.gallery を使う
    MAX_COUNT_WITHOUT_GALLERY = 4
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
        convert(File.binread(path), path)
      rescue SystemCallError => e
        raise unreadable(path, e)
      end

      # ==== Args
      # [content] 画像ファイルの内容
      # [name] ファイルのパスやURL。エラーメッセージに使う
      # [max_bytes] 変換した画像の大きさの上限
      # [max_side] 長辺がこれより大きければ縮小する
      def convert(content, name, max_bytes: MAX_BYTES, max_side: MAX_SIDE)
        pixbuf, format = decode(content, name)
        # メタデータと一緒に向きの情報もなくなるので、画像そのものを回転しておく
        pixbuf = pixbuf.apply_embedded_orientation
        pixbuf = shrink(pixbuf, max_side.fdiv([pixbuf.width, pixbuf.height].max))
        # 線や文字が劣化しないように、もともと劣化しない形式だった画像は、できるだけPNGにする
        if pixbuf.has_alpha? || LOSSLESS_FORMATS.include?(format)
          png = encode(pixbuf, 'png')
          return png if png.data.bytesize <= max_bytes
        end
        encode_jpeg(flatten(pixbuf), max_bytes)
      end

      private

      def decode(content, name)
        loader = GdkPixbuf::PixbufLoader.new
        begin
          loader.write(content)
        ensure
          loader.close
        end
        animation = loader.animation
        unless animation.static_image?
          raise ImageError, Plugin[:bluesky]._('動く画像の投稿には対応していません: %{file}') % { file: File.basename(name) }
        end
        [animation.static_image, loader.format.name]
      rescue GdkPixbuf::PixbufError => e
        raise unreadable(name, e)
      end

      def unreadable(name, error)
        ImageError.new(Plugin[:bluesky]._('画像を読み込めませんでした: %{file} (%{error})') % { file: File.basename(name), error: error.message })
      end

      def encode_jpeg(pixbuf, max_bytes)
        loop do
          JPEG_QUALITIES.each do |quality|
            jpeg = encode(pixbuf, 'jpeg', quality: quality.to_s)
            return jpeg if jpeg.data.bytesize <= max_bytes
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
