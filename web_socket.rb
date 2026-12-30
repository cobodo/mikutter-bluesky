# frozen_string_literal: true

require 'digest'
require 'openssl'
require 'securerandom'
require 'socket'
require 'uri'

module Plugin::Bluesky
  # WebSocket（RFC 6455）のクライアント。テキストを送受信する機能だけを持つ。
  # 1つのスレッドだけから使うこと。
  class WebSocket
    class Error < StandardError; end

    # 相手が接続を閉じた
    class ClosedError < Error; end

    OPEN_TIMEOUT = 10
    MAX_MESSAGE_SIZE = 4 * 1024 * 1024
    GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'

    # ==== Args
    # [url] wss:// または ws:// で始まるURL
    def initialize(url)
      uri = URI.parse(url)
      raise ArgumentError, "not a WebSocket URL: #{url}" unless uri.is_a?(URI::WS)
      @buffer = ''.b
      @message = nil # 分割して送られているメッセージの、これまでに届いた部分
      @io = @tcp = Socket.tcp(uri.host, uri.port, connect_timeout: OPEN_TIMEOUT)
      @tcp.timeout = OPEN_TIMEOUT
      start_tls(uri.host) if uri.scheme == 'wss'
      handshake(uri)
    rescue StandardError
      close
      raise
    end

    def send_text(text)
      send_frame(0x1, text)
    end

    def ping
      send_frame(0x9, '')
    end

    # 次のメッセージが届くまで待つ
    # ==== Return
    # [String] 届いたテキスト
    # [Symbol] :pong pingへの応答が届いた
    # [nil] _timeout_ 秒待っても届かなかった
    def receive(timeout)
      deadline = now + timeout
      loop do
        while (frame = shift_frame)
          received = accept(*frame)
          return received if received
        end
        return unless fill_buffer(deadline)
      end
    end

    def close
      @io&.close
      @tcp&.close
    rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
      # 既に切断されている
    end

    private

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def start_tls(host)
      context = OpenSSL::SSL::SSLContext.new
      context.set_params # 証明書を検証する
      @io = OpenSSL::SSL::SSLSocket.new(@tcp, context)
      @io.hostname = host
      @io.connect
      @io.post_connection_check(host)
    end

    def handshake(uri)
      key = SecureRandom.base64(16)
      host = uri.port == uri.default_port ? uri.host : "#{uri.host}:#{uri.port}"
      @io.write("GET #{uri.request_uri} HTTP/1.1\r\nHost: #{host}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
                "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: #{key}\r\n\r\n")
      deadline = now + OPEN_TIMEOUT
      until (length = @buffer.index("\r\n\r\n"))
        raise Error, 'too long response header' if @buffer.bytesize > 65_536
        raise Error, 'handshake timeout' unless fill_buffer(deadline)
      end
      status, *headers = @buffer.slice!(0, length + 4).split("\r\n")
      raise Error, "handshake failed: #{status}" unless status.to_s.match?(%r{\AHTTP/1\.1 101\b})
      accept = headers.map { |line| line.split(':', 2) }.find { |name, _| name.casecmp?('Sec-WebSocket-Accept') }&.last
      raise Error, 'invalid Sec-WebSocket-Accept' unless accept.to_s.strip == Digest::SHA1.base64digest(key + GUID)
    end

    # 届いたデータを読み込む
    # ==== Return
    # _deadline_ までに何も届かなければfalse
    def fill_buffer(deadline)
      loop do
        case data = @io.read_nonblock(65_536, exception: false)
        when String
          @buffer << data
          return true
        when nil
          raise ClosedError, 'connection closed'
        else
          rest = [deadline - now, 0].max
          ready = data == :wait_writable ? IO.select(nil, [@tcp], nil, rest) : IO.select([@tcp], nil, nil, rest)
          return false unless ready
        end
      end
    end

    # バッファから、フレームを1つ取り出す
    # ==== Return
    # [Array] 最後のフレームならtrue、opcode、内容
    # [nil] まだ全体が届いていない
    def shift_frame
      return if @buffer.bytesize < 2
      first, second = @buffer.unpack('CC')
      raise Error, 'masked frame from server' if second.anybits?(0x80)
      length = second & 0x7F
      offset = 2
      if length >= 126
        size, format = length == 126 ? [2, 'n'] : [8, 'Q>']
        return if @buffer.bytesize < offset + size
        length = @buffer.byteslice(offset, size).unpack1(format)
        offset += size
      end
      raise Error, "too large frame: #{length}" if length > MAX_MESSAGE_SIZE
      return if @buffer.bytesize < offset + length
      payload = @buffer.slice!(0, offset + length).byteslice(offset, length)
      [first.anybits?(0x80), first & 0x0F, payload]
    end

    def accept(final, opcode, payload)
      case opcode
      when 0x0, 0x1, 0x2
        @message = opcode.zero? && @message ? @message << payload : payload
        raise Error, 'too large message' if @message.bytesize > MAX_MESSAGE_SIZE
        return unless final
        text = @message.force_encoding(Encoding::UTF_8)
        @message = nil
        text
      when 0x8
        raise ClosedError, "closed by server: #{payload.unpack1('n')} #{payload.byteslice(2..).to_s.force_encoding(Encoding::UTF_8).scrub}"
      when 0x9
        send_frame(0xA, payload)
        nil
      when 0xA
        :pong
      end
    end

    # クライアントから送るデータには、必ずマスクをかけることになっている
    def send_frame(opcode, payload)
      data = payload.b
      length = data.bytesize
      header =
        if length < 126
          [0x80 | opcode, 0x80 | length].pack('CC')
        elsif length < 65_536
          [0x80 | opcode, 0x80 | 126, length].pack('CCn')
        else
          [0x80 | opcode, 0x80 | 127, length].pack('CCQ>')
        end
      mask = SecureRandom.bytes(4)
      key = mask.bytes
      masked = data.each_byte.with_index.map { |byte, i| byte ^ key[i & 3] }.pack('C*')
      @io.write(header + mask + masked)
    end
  end
end
