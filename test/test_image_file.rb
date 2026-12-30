# frozen_string_literal: true

require_relative 'helper'
require_relative '../image_file'
require 'tmpdir'

class TestImageFile < Test::Unit::TestCase
  ImageFile = Plugin::Bluesky::ImageFile
  ImageError = Plugin::Bluesky::ImageError

  def setup
    Plugin.define_singleton_method(:[]) { |_| Object.new.tap { |o| def o._(s) = s } }
  end

  def pixbuf(width, height, alpha: false, data: nil)
    channels = alpha ? 4 : 3
    data ||= Random.new(1).bytes(width * height * channels)
    GdkPixbuf::Pixbuf.new(data:, colorspace: :rgb, has_alpha: alpha, bits_per_sample: 8, width:, height:, row_stride: width * channels)
  end

  def load(content, name = '画像 1.dat')
    Dir.mktmpdir do |dir|
      path = File.join(dir, name)
      File.binwrite(path, content)
      return ImageFile.load(path)
    end
  end

  def decode(image)
    loader = GdkPixbuf::PixbufLoader.new
    loader.write(image.data)
    loader.close
    [loader.format.name, loader.pixbuf]
  end

  # 向きと、撮影場所の代わりの文字列が書かれたEXIFを、JPEGに埋め込む
  def with_exif(jpeg, orientation, comment)
    ifd = [2, 0x0112, 3, 1, orientation, 0, 0x010e, 2, comment.bytesize + 1, 38, 0].pack('vvvVvvvvVVV')
    exif = "Exif\0\0".b + 'II*'.b + "\0".b + [8].pack('V') + ifd + comment.b + "\0".b
    jpeg.byteslice(0, 2) + "\xFF\xE1".b + [exif.bytesize + 2].pack('n') + exif + jpeg.byteslice(2..)
  end

  def test_jpeg_metadata_is_removed_and_orientation_is_applied
    source = with_exif(pixbuf(40, 20).save('jpeg'), 6, 'SECRET-LOCATION')
    assert_include source, 'SECRET-LOCATION'
    image = load(source)
    assert_equal ['image/jpeg', 20, 40], [image.mime_type, image.width, image.height]
    assert_not_include image.data, 'SECRET-LOCATION'
    assert_not_include image.data, 'Exif'
    format, decoded = decode(image)
    assert_equal ['jpeg', 20, 40], [format, decoded.width, decoded.height]
  end

  def test_png_stays_png_without_text
    source = pixbuf(30, 20, alpha: true).save('png', 'tEXt::Comment' => 'SECRET-LOCATION')
    assert_include source, 'SECRET-LOCATION'
    image = load(source)
    assert_equal ['image/png', 30, 20], [image.mime_type, image.width, image.height]
    assert_not_include image.data, 'SECRET-LOCATION'
    assert decode(image)[1].has_alpha?
  end

  def test_too_large_image_is_compressed
    source = pixbuf(1200, 1000).save('png')
    assert_operator source.bytesize, :>, ImageFile::MAX_BYTES
    image = load(source)
    assert_equal 'image/jpeg', image.mime_type
    assert_operator image.data.bytesize, :<=, ImageFile::MAX_BYTES
    _, decoded = decode(image)
    assert_equal [decoded.width, decoded.height], [image.width, image.height]
  end

  def test_long_side_is_limited
    image = load(pixbuf(5000, 100, data: "\0" * (5000 * 100 * 3)).save('png'))
    assert_equal [ImageFile::MAX_SIDE, 80], [image.width, image.height]
  end

  def test_transparent_part_becomes_white
    noise = Random.new(1).bytes(1200 * 1000 * 4)
    noise[0, 1200 * 4 * 200] = "\0" * (1200 * 4 * 200)
    image = load(pixbuf(1200, 1000, alpha: true, data: noise).save('png'))
    assert_equal 'image/jpeg', image.mime_type
    assert_operator decode(image)[1].pixels.first(3).min, :>, 250
  end

  def test_animation_is_rejected
    frame = "\x21\xF9\x04\x00\x0A\x00\x00\x00\x2C\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02D\x01\x00".b
    gif = "GIF89a\x01\x00\x01\x00\x80\x00\x00\x00\x00\x00\xFF\xFF\xFF".b
    assert_equal 'image/png', load("#{gif}#{frame};").mime_type
    assert_raise_message(/動く画像/) { load("#{gif}#{frame}#{frame};") }
  end

  def test_not_an_image
    assert_raise(ImageError) { load('abc') }
    assert_raise(ImageError) { load('') }
    assert_raise(ImageError) { ImageFile.load('/no/such/file.png') }
    assert_raise(ImageError) { ImageFile.load(Dir.tmpdir) }
  end
end
