# frozen_string_literal: true

require_relative 'helper'
require_relative '../client'
require 'socket'

class TestClient < Test::Unit::TestCase
  include Plugin::Bluesky

  # リクエストを受け取って [status, body] を返すブロックで応答する、小さなHTTPサーバ
  def with_server(handler)
    server = TCPServer.new('127.0.0.1', 0)
    requests = Queue.new
    thread = Thread.new do
      loop do
        Thread.new(server.accept) do |sock|
          method, path = sock.gets.split
          headers = {}
          while (line = sock.gets.chomp) != ''
            key, value = line.split(': ', 2)
            headers[key.downcase] = value
          end
          body = sock.read(headers['content-length'].to_i)
          request = { method:, path:, token: headers['authorization']&.delete_prefix('Bearer '), body:, type: headers['content-type'], proxy: headers['atproto-proxy'] }
          requests << request
          status, response = handler.call(request)
          response = JSON.generate(response) unless response.is_a?(String)
          sock.write("HTTP/1.1 #{status} X\r\nContent-Length: #{response.bytesize}\r\nConnection: close\r\n\r\n#{response}")
          sock.close
        end
      end
    end
    yield "http://127.0.0.1:#{server.addr[1]}", requests
  ensure
    thread&.kill
    server&.close
  end

  def session(service) = Plugin::Bluesky::Session.new(did: 'did:plc:me', handle: 'me.test', service:, access_jwt: 'old', refresh_jwt: 'r1')

  test 'サーバのURLはhttpsだけを受け付ける' do
    n = Plugin::Bluesky::XRPC.method(:normalize_service)
    assert_equal 'https://bsky.social', n.call(' bsky.social/ ')
    assert_equal 'https://example.com:8443', n.call('https://example.com:8443/path')
    assert_equal 'http://localhost:3000', n.call('http://localhost:3000')
    ['http://example.com', 'ftp://example.com', 'https://u:p@example.com', '', 'a b', 'http://localhost.example.com'].each { |url| assert_nil n.call(url), url }
  end

  test 'ログインすると、DIDドキュメントにあるサーバを使う' do
    doc = { service: [{ id: '#atproto_pds', serviceEndpoint: 'https://pds.example.com' }] }
    with_server(->(_) { [200, { did: 'did:plc:me', handle: 'me.test', accessJwt: 'a', refreshJwt: 'r', didDoc: doc }] }) do |url, requests|
      s = Plugin::Bluesky::Session.login(url, 'me.test', 'pass')
      assert_equal ['did:plc:me', 'https://pds.example.com', 'a', 'r'], [s.did, s.service, s.access_jwt, s.refresh_jwt]
      request = requests.pop
      assert_equal '/xrpc/com.atproto.server.createSession', request[:path]
      assert_equal({ 'identifier' => 'me.test', 'password' => 'pass' }, JSON.parse(request[:body]))
    end
  end

  test 'エラーの内容を例外にする' do
    with_server(->(_) { [401, { error: 'AuthenticationRequired', message: 'Invalid identifier or password' }] }) do |url,|
      err = assert_raise(Plugin::Bluesky::APIError) { Plugin::Bluesky::Session.login(url, 'a', 'b') }
      assert_equal [401, 'AuthenticationRequired'], [err.status, err.name]
      assert_equal 'AuthenticationRequired: Invalid identifier or password', err.message
    end
    with_server(->(_) { [502, '<html>'] }) do |url,|
      assert_equal 'HTTP 502', assert_raise(Plugin::Bluesky::APIError) { session(url).get('x') }.message
    end
  end

  test '期限が切れたら、同時に何度呼ばれても1回だけ更新して再試行する' do
    handler = lambda do |r|
      if r[:path].end_with?('refreshSession')
        r[:token] == 'r1' ? [200, { did: 'did:plc:me', handle: 'new.test', accessJwt: 'new', refreshJwt: 'r2' }] : [400, { error: 'ExpiredToken' }]
      else
        r[:token] == 'new' ? [200, { ok: r[:path] }] : [400, { error: 'ExpiredToken', message: 'Token has expired' }]
      end
    end
    with_server(handler) do |url, requests|
      saved = []
      s = session(url).on_refresh { |x| saved << [x.handle, x.access_jwt, x.refresh_jwt] }
      results = 5.times.map { Thread.new { s.get('a.b', limit: 1, uris: %w[x y]) } }.map(&:value)
      assert_equal ['/xrpc/a.b?limit=1&uris=x&uris=y'], results.map { |r| r[:ok] }.uniq
      assert_equal [%w[new.test new r2]], saved
      assert_equal(1, Array.new(requests.size) { requests.pop }.count { |r| r[:path].end_with?('refreshSession') })
    end
  end

  test '更新できなければ、ログインし直す必要があることを例外で知らせる' do
    with_server(->(_) { [400, { error: 'ExpiredToken' }] }) do |url,|
      assert_raise(Plugin::Bluesky::SessionExpiredError) { session(url).get('a.b') }
    end
  end

  test '更新中のサーバの不調は、ログインし直す必要があるとはみなさない' do
    with_server(->(r) { r[:path].end_with?('refreshSession') ? [503, ''] : [401, {}] }) do |url,|
      err = assert_raise(Plugin::Bluesky::APIError) { session(url).get('a.b') }
      assert_equal 503, err.status
      refute_kind_of Plugin::Bluesky::SessionExpiredError, err
    end
  end

  test 'レコードを作って消す' do
    with_server(->(_) { [200, {}] }) do |url, requests|
      s = session(url)
      s.create_record('app.bsky.feed.like', { createdAt: 'now' })
      assert_equal({ 'repo' => 'did:plc:me', 'collection' => 'app.bsky.feed.like',
                     'record' => { '$type' => 'app.bsky.feed.like', 'createdAt' => 'now' } }, JSON.parse(requests.pop[:body]))
      s.delete_record('at://did:plc:me/app.bsky.feed.like/abc')
      assert_equal({ 'repo' => 'did:plc:me', 'collection' => 'app.bsky.feed.like', 'rkey' => 'abc' }, JSON.parse(requests.pop[:body]))
      assert_raise(ArgumentError) { s.delete_record('at://did:plc:other/app.bsky.feed.like/abc') }
    end
  end

  def test_upload_blob_sends_bytes_and_retries_after_refresh
    data = (0..255).to_a.pack("C*") * 40
    handler = lambda do |r|
      next [200, { accessJwt: "new", refreshJwt: "r2", handle: "me.test" }] if r[:path].end_with?("refreshSession")
      next [400, { error: "ExpiredToken" }] if r[:token] == "old"
      [200, { blob: { :$type => "blob", ref: { :$link => "bafy" }, size: r[:body].bytesize, mimeType: r[:type] } }]
    end
    with_server(handler) do |url, requests|
      blob = session(url).upload_blob(data, "image/png")
      assert_equal ["bafy", data.bytesize, "image/png"], [blob.dig(:ref, :$link), blob[:size], blob[:mimeType]]
      sent = Array.new(3) { requests.pop }
      assert_equal data, sent.last[:body]
    end
  end

  test 'ダイレクトメッセージは、別のサービスに中継してもらう' do
    with_server(->(_) { [200, { convos: [] }] }) do |url, requests|
      s = session(url)
      s.chat_get('chat.bsky.convo.listConvos', limit: 1)
      s.get('app.bsky.feed.getTimeline')
      assert_equal ['did:web:api.bsky.chat#bsky_chat', nil], [requests.pop[:proxy], requests.pop[:proxy]]
    end
  end

  test 'アプリパスワードにダイレクトメッセージが許可されていないことを区別する' do
    with_server(->(_) { [400, { error: 'InvalidToken', message: 'Bad token method' }] }) do |url, _|
      e = assert_raise(Plugin::Bluesky::ChatNotAllowedError) { session(url).chat_get('chat.bsky.convo.listConvos') }
      assert_match(/許可したアプリパスワード/, e.message)
    end
    with_server(->(_) { [400, { error: 'InvalidConvo', message: 'x' }] }) do |url, _|
      assert_instance_of Plugin::Bluesky::APIError, assert_raise(Plugin::Bluesky::APIError) { session(url).chat_get('chat.bsky.convo.getMessages') }
    end
  end
end
