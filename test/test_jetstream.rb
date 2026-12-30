# frozen_string_literal: true

require 'timeout'
require_relative 'helper'
require_relative '../jetstream'

# 実際に通信する、最小限のWebSocketサーバ
class FakeWebSocketServer
  attr_reader :requests

  def initialize(accept: nil, &handler)
    @server = TCPServer.new('127.0.0.1', 0)
    @requests = Thread::Queue.new
    @thread = Thread.new do
      loop do
        socket = @server.accept
        request = +''
        request << socket.gets until request.end_with?("\r\n\r\n")
        @requests << request
        key = request[/Sec-WebSocket-Key: (\S+)/, 1]
        socket.write("HTTP/1.1 101 Switching Protocols\r\nsec-websocket-accept: " \
                     "#{accept || Digest::SHA1.base64digest(key + Plugin::Bluesky::WebSocket::GUID)}\r\n\r\n")
        handler&.call(socket)
        socket.close
      rescue SystemCallError, IOError
        # クライアントが切断した
      end
    end
  end

  def url = "ws://127.0.0.1:#{@server.addr[1]}"

  def stop
    @thread.kill
    @server.close
  end

  def self.frame(payload, opcode = 1, final: true)
    data = payload.b
    length = data.bytesize
    size = if length < 126 then [length].pack('C')
           elsif length < 65_536 then [126, length].pack('Cn')
           else [127, length].pack('CQ>')
           end
    [(final ? 0x80 : 0) | opcode].pack('C') + size + data
  end

  # ==== Return
  # [Array] opcodeと、マスクを外した内容
  def self.read(socket)
    first, second = (socket.read(2) or raise EOFError).unpack('CC')
    raise 'not masked' unless second.anybits?(0x80)
    length = second & 127
    length = socket.read(2).unpack1('n') if length == 126
    length = socket.read(8).unpack1('Q>') if length == 127
    mask = socket.read(4).bytes
    [first & 15, socket.read(length).to_s.bytes.each_with_index.map { |b, i| b ^ mask[i % 4] }.pack('C*').force_encoding('UTF-8')]
  end
end

class TestWebSocket < Test::Unit::TestCase
  include Plugin::Bluesky

  def connect(handler, **opts)
    server = FakeWebSocketServer.new(**opts, &handler)
    client = nil
    Timeout.timeout(10) do
      client = WebSocket.new("#{server.url}/path?a=b")
      yield client, server
    end
  ensure
    client&.close
    server&.stop
  end

  def test_send_and_receive_various_length
    echo = lambda do |socket|
      loop { socket.write(FakeWebSocketServer.frame(FakeWebSocketServer.read(socket).last)) }
    end
    connect(echo) do |client, server|
      assert_match(%r{\AGET /path\?a=b HTTP/1\.1\r\n}, server.requests.pop)
      ['猫', 'a' * 125, 'b' * 126, 'c' * 65_535, 'd' * 65_536, 'あ' * 130_000].each do |text|
        client.send_text(text)
        assert_equal(text, client.receive(5))
      end
    end
  end

  def test_fragmented_message_with_ping
    received = Thread::Queue.new
    handler = lambda do |socket|
      data = '猫が好き'.b
      socket.write(FakeWebSocketServer.frame(data[0, 4], 1, final: false))
      socket.write(FakeWebSocketServer.frame('hi', 9))
      socket.write(FakeWebSocketServer.frame(data[4..], 0))
      received << FakeWebSocketServer.read(socket)
    end
    connect(handler) do |client, _|
      assert_equal('猫が好き', client.receive(5))
      assert_equal([10, 'hi'], received.pop)
    end
  end

  def test_frame_arriving_little_by_little
    handler = lambda do |socket|
      (FakeWebSocketServer.frame('x' * 200) + FakeWebSocketServer.frame('next')).each_char.each_slice(50) do |part|
        socket.write(part.join)
        sleep 0.01
      end
      sleep 1
    end
    connect(handler) do |client, _|
      assert_equal('x' * 200, client.receive(5))
      assert_equal('next', client.receive(5))
      assert_nil(client.receive(0.1))
    end
  end

  def test_ping_and_close
    handler = lambda do |socket|
      FakeWebSocketServer.read(socket).then { |opcode, body| socket.write(FakeWebSocketServer.frame(body, 10)) if opcode == 9 }
      socket.write(FakeWebSocketServer.frame([1008].pack('n') + 'bad', 8))
    end
    connect(handler) do |client, _|
      client.ping
      assert_equal(:pong, client.receive(5))
      error = assert_raise(WebSocket::ClosedError) { client.receive(5) }
      assert_include(error.message, '1008 bad')
    end
  end

  def test_disconnected
    connect(->(_) {}) { |client, _| assert_raise(WebSocket::ClosedError) { client.receive(5) } }
  end

  def test_too_large_frame
    connect(->(socket) { socket.write([0x81, 127, 1 << 40].pack('CCQ>')); sleep 1 }) do |client, _|
      assert_raise(WebSocket::Error) { client.receive(5) }
    end
  end

  def test_invalid_accept
    assert_raise(WebSocket::Error) { connect(nil, accept: 'wrong') {} }
  end
end

class TestJetstream < Test::Unit::TestCase
  include Plugin::Bluesky

  def event(collection, operation, did = 'did:plc:bob')
    { 'did' => did, 'kind' => 'commit', 'commit' => { 'collection' => collection, 'operation' => operation } }
  end

  def jetstream(members = %w[did:plc:me], owner: 'did:plc:me', collection: 'app.bsky.graph.follow', **, &block)
    audience = Jetstream::Audience.new(owner:, collection:, fetch: -> { members })
    Jetstream.new(audience, **, &(block || proc {}))
  end

  def payload(jetstream) = JSON.parse(jetstream.options)['payload']

  def test_classify
    j = jetstream(%w[did:plc:me did:plc:bob])
    j.options
    assert_equal(:post, j.classify(event('app.bsky.feed.post', 'create')))
    assert_equal(:post, j.classify(event('app.bsky.feed.repost', 'create')))
    assert_nil(j.classify(event('app.bsky.feed.post', 'delete')))
    assert_nil(j.classify(event('app.bsky.graph.follow', 'create')))
    assert_equal(:members, j.classify(event('app.bsky.graph.follow', 'create', 'did:plc:me')))
    assert_equal(:members, j.classify(event('app.bsky.graph.follow', 'delete', 'did:plc:me')))
    assert_nil(j.classify({ 'did' => 'did:plc:me', 'kind' => 'identity' }))
    assert_nil(j.classify([]))
  end

  def test_owner_of_list_is_not_always_member
    j = jetstream(%w[did:plc:bob], owner: 'did:plc:alice', collection: 'app.bsky.graph.listitem')
    assert_equal(%w[did:plc:alice did:plc:bob], payload(j)['wantedDids'])
    assert_include(payload(j)['wantedCollections'], 'app.bsky.graph.listitem')
    assert_equal(:post, j.classify(event('app.bsky.feed.post', 'create')))
    assert_nil(j.classify(event('app.bsky.feed.post', 'create', 'did:plc:alice')))
    assert_equal(:members, j.classify(event('app.bsky.graph.listitem', 'delete', 'did:plc:alice')))
    assert_nil(j.classify(event('app.bsky.graph.listitem', 'create')))
  end

  def test_options
    assert_equal(%w[did:plc:me did:plc:bob], payload(jetstream(%w[did:plc:bob did:plc:me did:plc:bob]))['wantedDids'])
    # 空にすると、全員の投稿が届いてしまう
    assert_equal(%w[did:plc:me], payload(jetstream([]))['wantedDids'])
    many = Array.new(12_000) { |i| "did:plc:#{i}" }
    assert_equal(10_000, payload(jetstream(many))['wantedDids'].size)
  end

  def test_notifies_and_follows_changes
    received = Thread::Queue.new
    server = FakeWebSocketServer.new do |socket|
      received << FakeWebSocketServer.read(socket).last
      follow = JSON.generate(event('app.bsky.graph.follow', 'create', 'did:plc:me'))
      ['{broken', JSON.generate(event('app.bsky.feed.like', 'create')), JSON.generate(event('app.bsky.feed.post', 'create')),
       follow, follow].each { |m| socket.write(FakeWebSocketServer.frame(m)) }
      received << FakeWebSocketServer.read(socket).last
      sleep
    end
    members = %w[did:plc:me did:plc:bob]
    arrivals = Thread::Queue.new
    j = jetstream(members, endpoints: [server.url]) { arrivals << (members << 'did:plc:alice') }
    j.start
    Timeout.timeout(10) do
      assert_equal(%w[did:plc:me did:plc:bob], JSON.parse(received.pop)['payload']['wantedDids'])
      # 続けて変更されても、取得し直すのは1回だけ
      assert_equal(%w[did:plc:me did:plc:bob did:plc:alice], JSON.parse(received.pop)['payload']['wantedDids'])
      2.times { arrivals.pop }
    end
    assert_nil(arrivals.pop(timeout: 0.2))
    thread = j.instance_variable_get(:@thread)
    j.stop
    assert_not_nil(thread.join(3))
  ensure
    j&.stop
    server&.stop
  end

  def test_reconnects_to_another_server
    first = FakeWebSocketServer.new { |socket| FakeWebSocketServer.read(socket) }
    second = FakeWebSocketServer.new { |_| sleep }
    arrivals = Thread::Queue.new
    j = jetstream(endpoints: [first.url, second.url]) { arrivals << true }
    j.define_singleton_method(:rand) { |_| 0.01 }
    j.define_singleton_method(:warn) { |_| }
    j.start
    Timeout.timeout(10) { arrivals.pop }
    assert_equal([1, 1], [first, second].map { |s| s.requests.size })
  ensure
    j&.stop
    [first, second].each { |s| s&.stop }
  end
end
