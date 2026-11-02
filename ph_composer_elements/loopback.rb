# frozen_string_literal: true

require "socket"
require "uri"
require_relative "refusal"
require_relative "secure"

module PhComposerElements
  # The browser's way back into SketchUp: a one-transaction HTTP listener on 127.0.0.1 at a port
  # the OS assigns before the sign-in starts. It answers exactly one callback, on exactly the
  # allowlisted path, whose `state` matches byte for byte and whose `iss` is the configured issuer.
  # Anything else (a stray favicon request, a forged or duplicated query, a reset, a slow or silent
  # peer) is answered or dropped without ending the wait. Peers are served side by side, each
  # within its own short deadline, so no peer can hold the listener; the transaction's absolute
  # deadline bounds the whole wait, and the listener is closed on every path out, so a second
  # callback is refused.
  #
  # `await` blocks: it runs on a worker thread, never on SketchUp's main thread.
  class Loopback
    LIFETIME = 120
    READ_LIMIT = 8_192
    PEER_DEADLINE = 2
    PEER_LIMIT = 16
    # The service's opaque values are `phe_<kind>.<key id>.<secret>` in URL-safe characters.
    CODE = /\A[A-Za-z0-9._~-]{1,512}\z/.freeze
    ERROR_VALUE = /\A[a-z_]{1,64}\z/.freeze
    PEER_ERRORS = [IOError, SystemCallError].freeze

    # What the browser brought back: a code to exchange, or the consent page's error.
    class Callback
      attr_reader :code, :error

      def initialize(code: nil, error: nil)
        @code = code
        @error = error
        freeze
      end

      def inspect
        "#<#{self.class.name} #{error ? "error=#{error}" : 'code'}>"
      end
      alias to_s inspect
    end

    attr_reader :redirect_uri

    def initialize(path:, lifetime: LIFETIME, port: 0, clock: nil)
      @clock = clock || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
      @deadline = @clock.call + lifetime
      @path = path
      @mutex = Mutex.new
      @peers = {}
      @closed = false
      begin
        @server = TCPServer.new("127.0.0.1", port)
      rescue SystemCallError, SocketError
        raise Refusal.new("callback.unavailable", "SketchUp could not listen for the sign-in."), :cause => nil
      end
      @redirect_uri = "http://127.0.0.1:#{@server.addr[1]}#{path}".freeze
    end

    def await(state:, issuer:)
      loop do
        callback = turn(state, issuer)
        return callback if callback
      end
    ensure
      close
    end

    # Ends the wait from another thread: the listener and every accepted peer close at once.
    def close
      @mutex.synchronize do
        @closed = true
        @server.close unless @server.closed?
        @peers.each_key { |peer| peer.close unless peer.closed? }
        @peers.clear
      end
      nil
    end
    alias cancel close

    def closed?
      @closed
    end

    def inspect
      "#<#{self.class.name}>"
    end
    alias to_s inspect

    private

    # One wait on the listener and every open peer. Only the listener's own failure is terminal.
    def turn(state, issuer)
      now = @clock.call
      expire!(now)
      expire_peers(now)
      ready = select(now)
      return nil unless ready

      ready.first.each do |io|
        if io.equal?(@server)
          admit
        else
          callback = read_peer(io, state, issuer)
          return callback if callback
        end
      end
      nil
    end

    def expire!(now)
      return if now < @deadline

      raise Refusal.new(@closed ? "callback.cancelled" : "callback.expired", "The sign-in took too long.")
    end

    def select(now)
      watched, nearest = @mutex.synchronize do
        terminal! if @closed
        [[@server] + @peers.keys, @peers.values.map { |peer| peer[:deadline] }.min]
      end
      wait = [@deadline, nearest].compact.min - now
      IO.select(watched, nil, nil, [wait, 0].max)
    rescue IOError, SystemCallError
      terminal!
    end

    def admit
      socket = @server.accept_nonblock(:exception => false)
      return if socket == :wait_readable

      @mutex.synchronize do
        if @closed || @peers.length >= PEER_LIMIT
          socket.close
        else
          @peers[socket] = { :buffer => +"", :deadline => @clock.call + PEER_DEADLINE }
        end
      end
    rescue IOError, SystemCallError
      terminal! if @closed || @server.closed?
    end

    # A Callback when this peer's request ends the transaction; nil otherwise.
    def read_peer(socket, state, issuer)
      peer = @mutex.synchronize { @peers[socket] }
      return nil unless peer

      chunk = socket.read_nonblock(READ_LIMIT, :exception => false)
      return nil if chunk == :wait_readable
      return drop(socket) if chunk.nil?

      peer[:buffer] << chunk
      return drop(socket) if peer[:buffer].bytesize > READ_LIMIT
      return nil unless peer[:buffer].include?("\r\n\r\n")

      begin
        serve(socket, peer[:buffer].b, state, issuer)
      ensure
        drop(socket)
      end
    rescue *PEER_ERRORS
      terminal! if @closed
      drop(socket)
    end

    def expire_peers(now)
      late = @mutex.synchronize { @peers.select { |_socket, peer| peer[:deadline] <= now }.keys }
      late.each { |socket| drop(socket) }
    end

    def drop(socket)
      @mutex.synchronize { @peers.delete(socket) }
      socket.close unless socket.closed?
      nil
    rescue *PEER_ERRORS
      nil
    end

    def terminal!
      raise Refusal.new(@closed ? "callback.cancelled" : "callback.unavailable",
                        "The sign-in did not return to SketchUp."), :cause => nil
    end

    def serve(socket, head, state, issuer)
      method, target, version, extra = head.lines.first.to_s.chomp.split(" ")
      unless method == "GET" && extra.nil? && %w[HTTP/1.1 HTTP/1.0].include?(version) && target&.start_with?("/")
        return respond(socket, 400)
      end

      path, query = target.split("?", 2)
      return respond(socket, 404) unless path == @path

      values = query_values(query)
      return respond(socket, 400) unless values && Secure.equal?(values["state"], state) && values["iss"] == issuer

      if values.key?("error")
        error = ERROR_VALUE.match?(values["error"]) ? values["error"] : "invalid_request"
        respond(socket, 200)
        return Callback.new(:error => error)
      end
      code = values["code"]
      return respond(socket, 400) unless code.is_a?(String) && CODE.match?(code)

      respond(socket, 200)
      Callback.new(:code => code)
    end

    # Each key once; a repeated or malformed query is refused rather than guessed at.
    def query_values(query)
      pairs = URI.decode_www_form(query.to_s)
      keys = pairs.map(&:first)
      keys.uniq.length == keys.length ? pairs.to_h : nil
    rescue ArgumentError
      nil
    end

    PAGES = {
      200 => "PH-Elements: return to SketchUp. You can close this window.",
      400 => "This sign-in link is not valid.",
      404 => "Not found."
    }.freeze
    REASONS = { 200 => "OK", 400 => "Bad Request", 404 => "Not Found" }.freeze

    # Always nil, so a refused request keeps the wait going. The page is a few hundred bytes, so
    # one write to a fresh socket completes; the write side is shut before the socket closes.
    def respond(socket, status)
      body = PAGES.fetch(status)
      head = "HTTP/1.1 #{status} #{REASONS.fetch(status)}\r\nContent-Type: text/plain; charset=utf-8\r\n" \
             "Content-Length: #{body.bytesize}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
      socket.write_nonblock(head + body, :exception => false)
      socket.close_write
      nil
    rescue *PEER_ERRORS
      nil
    end
  end
end
