# frozen_string_literal: true

require "net/http"
require "openssl"
require "json"
require "uri"
require "zlib"
require_relative "refusal"
require_relative "config"

module PhComposerElements
  # HTTPS to the service's native routes over Net::HTTP. Certificate and host-name verification are
  # always on; timeouts are fixed; a loopback origin (development only) never goes through a proxy;
  # responses are size-bounded while they stream, before anything parses them; content encoding is
  # refused, so the bound is the bound on what is parsed. Nothing here copies a body, header or URL
  # into an exception: callers see a code.
  #
  # Failures split by what the server may have seen. `Unsent` means the request never left (no
  # connection, no DNS, TLS refused): safe to try again later. `Lost` means it may have been
  # received and acted on (a read timeout, a reset, an oversized or unreadable answer): a caller
  # spending a one-time credential must treat that credential as gone.
  #
  # Calls block; they run on worker threads, never on SketchUp's main thread.
  class Http
    class Unsent < Refusal; end
    class Lost < Refusal; end

    # A parsed answer. `inspect` names the status only; the body may hold tokens.
    class Response
      ERROR_CODE = /\A[a-z0-9_.]{1,64}\z/.freeze

      attr_reader :status, :body, :etag, :retry_after

      def initialize(status:, body:, etag:, retry_after:)
        @status = status
        @body = body
        @etag = etag
        @retry_after = retry_after
        freeze
      end

      def ok?
        status.between?(200, 299)
      end

      # The service's refusal code from its error envelope, or nil when there is none to trust.
      def error_code
        code = body.is_a?(Hash) ? body["code"] : nil
        code.is_a?(String) && ERROR_CODE.match?(code) ? code : nil
      end

      def inspect
        "#<#{self.class.name} #{status}>"
      end
      alias to_s inspect
    end

    OPEN_TIMEOUT = 10
    READ_TIMEOUT = 30
    SMALL = 65_536
    TOTAL = 120
    USER_AGENT = "PH-Composer-Elements/0.1.0"
    # Connecting, TLS and a proxy's CONNECT all happen in `start`, before the request is written.
    UNSENT_ERRORS = [SocketError, SystemCallError, IOError, EOFError, OpenSSL::SSL::SSLError, Net::OpenTimeout,
                     Net::ReadTimeout, Net::HTTPBadResponse, Net::ProtocolError].freeze
    LOST_ERRORS = [Net::ReadTimeout, Net::WriteTimeout, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError,
                   Net::ProtocolError, EOFError, IOError, SystemCallError, OpenSSL::SSL::SSLError, Zlib::Error].freeze

    # Each read waits at most `read_timeout`; a whole answer arrives within `total` seconds.
    def initialize(config, ca_file: nil, open_timeout: OPEN_TIMEOUT, read_timeout: READ_TIMEOUT, total: TOTAL)
      @config = config
      @ca_file = ca_file
      @open_timeout = open_timeout
      @read_timeout = read_timeout
      @total = total
    end

    # `path` is below the native prefix and already escaped by the caller.
    def get(path, bearer: nil, headers: {}, max_bytes: SMALL)
      call(Net::HTTP::Get, path, bearer, headers, nil, max_bytes)
    end

    def post(path, json, bearer: nil, max_bytes: SMALL)
      call(Net::HTTP::Post, path, bearer, {}, JSON.generate(json), max_bytes)
    end

    def inspect
      "#<#{self.class.name} #{@config.origin}>"
    end
    alias to_s inspect

    private

    def call(type, path, bearer, headers, payload, max_bytes)
      uri = URI.parse("#{@config.native_base}#{path}")
      request = type.new(uri.request_uri)
      request["Accept"] = "application/json"
      request["Accept-Encoding"] = "identity"
      request["User-Agent"] = USER_AGENT
      request["Authorization"] = "Bearer #{bearer}" if bearer
      headers.each { |name, value| request[name] = value }
      if payload
        request["Content-Type"] = "application/json"
        request.body = payload
      end
      http = connection(uri)
      begin
        http.start
      rescue *UNSENT_ERRORS
        raise Unsent.new("network.unsent", "PH-Elements could not be reached."), :cause => nil
      end
      # The whole exchange, headers included, has `total` seconds: a watchdog closes the socket
      # at the deadline, which ends any read in progress, and a late answer is not trusted.
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @total
      watchdog = Thread.new do
        sleep @total
        close(http)
      end
      watchdog.report_on_exception = false
      begin
        response = exchange(http, request, max_bytes)
        lost! if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        response
      rescue Lost
        raise
      rescue *LOST_ERRORS
        raise Lost.new("network.lost", "The PH-Elements answer did not arrive."), :cause => nil
      ensure
        watchdog.kill
        watchdog.join
        close(http)
      end
    end

    def close(http)
      http.finish if http.started?
    rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
      nil
    end

    def connection(uri)
      http = if Config::LOOPBACK_HOSTS.include?(uri.host)
               Net::HTTP.new(uri.host, uri.port, nil)
             else
               Net::HTTP.new(uri.host, uri.port)
             end
      http.open_timeout = @open_timeout
      http.read_timeout = @read_timeout
      http.write_timeout = @read_timeout if http.respond_to?(:write_timeout=)
      http.max_retries = 0 if http.respond_to?(:max_retries=)
      if uri.scheme == "https"
        http.use_ssl = true
        http.verify_mode = OpenSSL::SSL::VERIFY_PEER
        http.min_version = OpenSSL::SSL::TLS1_2_VERSION
        http.ca_file = @ca_file if @ca_file
        http.ssl_timeout = @open_timeout
      end
      http
    end

    def exchange(http, request, max_bytes)
      status = nil
      etag = retry_after = content_type = nil
      body = +""
      http.request(request) do |response|
        status = response.code.to_i
        etag = header(response, "ETag", 256)
        retry_after = header(response, "Retry-After", 16)
        content_type = response["Content-Type"].to_s
        lost! unless response["Content-Encoding"].to_s.empty? || response["Content-Encoding"] == "identity"
        lost! if response["Content-Length"].to_i > max_bytes
        response.read_body do |chunk|
          lost! if body.bytesize + chunk.bytesize > max_bytes
          body << chunk
        end
      end
      Response.new(:status => status, :body => parse(body, content_type), :etag => etag,
                   :retry_after => retry_after && retry_after.match?(/\A\d{1,6}\z/) ? retry_after.to_i : nil)
    end

    def header(response, name, limit)
      value = response[name]
      value.is_a?(String) && value.bytesize <= limit ? value : nil
    end

    def parse(body, content_type)
      return nil if body.empty? || !content_type.start_with?("application/json")

      JSON.parse(body.force_encoding(Encoding::UTF_8), :max_nesting => 64)
    rescue JSON::ParserError, EncodingError
      lost!
    end

    def lost!
      raise Lost.new("network.lost", "The PH-Elements answer did not arrive."), :cause => nil
    end
  end
end
