# frozen_string_literal: true

require_relative 'helper'
require_relative '../image_file'
require_relative '../link_card'

class TestLinkCard < Test::Unit::TestCase
  LinkCard = Plugin::Bluesky::LinkCard

  def setup
    Plugin.define_singleton_method(:[]) { |_| Object.new.tap { |o| def o._(s) = s } }
  end

  # パス => [ステータス, ヘッダ, 本文] のページを返すサーバを動かす
  def serve(pages)
    server = TCPServer.new('127.0.0.1', 0)
    thread = Thread.new do
      loop do
        client = server.accept
        path = client.gets.split[1]
        nil until client.gets.chomp.empty?
        status, headers, body = pages.fetch(path, [404, {}, ''])
        client.write("HTTP/1.1 #{status} X\r\n#{headers.map { |k, v| "#{k}: #{v}\r\n" }.join}Content-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n")
        client.write(body)
      rescue SystemCallError
        # 途中で読むのをやめることがある
      ensure
        client&.close
      end
    end
    yield "http://127.0.0.1:#{server.addr[1]}"
  ensure
    thread&.kill
    server&.close
  end

  def png(side) = GdkPixbuf::Pixbuf.new(colorspace: :rgb, has_alpha: false, bits_per_sample: 8, width: side, height: side).fill!(0xff0000ff).save('png')

  test 'OGPの情報を優先し、なければ普通の題名と説明を使う' do
    assert_equal %w[題名 説明 /a.png], LinkCard.parse('<title>x</title><meta property="og:title" content=" 題名 "><meta property="og:description" content="説明"><meta property="og:image" content="/a.png">', 'UTF-8')
    assert_equal ['x', 'y', nil], LinkCard.parse('<title> x </title><meta name="Description" content="y"><meta property="og:title" content="">')
    assert_equal [nil, nil, nil], LinkCard.parse('')
  end

  test '文字コードの指定に従う' do
    html = '<meta charset="Shift_JIS"><title>日本語</title>'.encode('Shift_JIS').b
    assert_equal '日本語', LinkCard.parse(html).first
    assert_equal '日本語', LinkCard.parse('<title>日本語</title>'.encode('EUC-JP').b, 'EUC-JP').first
  end

  test 'リダイレクト先のページと、相対パスの画像を取得する' do
    html = { 'Content-Type' => 'text/html; charset=UTF-8' }
    serve('/' => [302, { 'Location' => '/d/ページ' }, ''], '/d/%E3%83%9A%E3%83%BC%E3%82%B8' => [200, html, '<title>猫</title><meta property="og:image" content="../i.png">'],
          '/i.png' => [200, { 'Content-Type' => 'image/png' }, png(1500)]) do |base|
      card = LinkCard.fetch("#{base}/")
      assert_equal ["#{base}/", '猫', ''], [card.uri, card.title, card.description]
      assert_equal [1200, 1200], [card.image.width, card.image.height]
    end
  end

  test '画像が使えなくても、題名がなくても作れる' do
    serve('/' => [200, { 'Content-Type' => 'text/html' }, '<title>t</title><meta property="og:image" content="/none.png">'], '/f' => [200, { 'Content-Type' => 'application/pdf' }, 'x']) do |base|
      assert_equal ['t', nil], LinkCard.fetch("#{base}/").then { |c| [c.title, c.image] }
      assert_equal "#{base}/f", LinkCard.fetch("#{base}/f").title
    end
  end

  test '大きなページは、途中までしか読まない' do
    serve('/' => [200, { 'Content-Type' => 'text/html' }, "<title>t</title>#{'x' * 3_000_000}"]) { |base| assert_equal 't', LinkCard.fetch("#{base}/").title }
  end

  test '取得できなければ失敗にする' do
    serve('/loop' => [302, { 'Location' => '/loop' }, ''], '/file' => [302, { 'Location' => 'file:///etc/passwd' }, '']) do |base|
      %w[/none /loop /file].each { |path| assert_raise(Plugin::Bluesky::LinkCardError) { LinkCard.fetch(base + path) } }
    end
    assert_raise(Plugin::Bluesky::LinkCardError) { LinkCard.fetch('http://127.0.0.1:1/') }
  end

  test 'LANの中のサーバにあるものを、外のページから指定できない' do
    %w[http://127.0.0.1/ http://192.168.0.1/ http://10.0.0.1/ http://169.254.1.1/ http://[::1]/ http://[::ffff:192.168.0.1]/ http://[fd00::1]/].each do |url|
      assert_true LinkCard.send(:local?, URI.parse(url)), url
      assert_raise(Plugin::Bluesky::LinkCardError) { LinkCard.send(:download, url, false, 100) }
    end
    assert_false LinkCard.send(:local?, URI.parse('http://1.1.1.1/'))
  end
end
