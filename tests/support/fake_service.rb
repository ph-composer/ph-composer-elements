# frozen_string_literal: true

require "socket"
require "openssl"
require "json"

# An in-process HTTP/1.1 server on 127.0.0.1 standing in for the PH-Elements service. Each request
# is recorded and answered by the test's handler, which returns `[status, headers, body]`; a body
# that is not a String is sent as JSON. With `tls: true` it serves HTTPS under a fresh self-signed
# certificate for `localhost`, whose PEM is `ca_pem`.
class FakeService
  Request = Struct.new(:method, :path, :headers, :body, keyword_init: true) do
    def json
      JSON.parse(body)
    end
  end

  attr_reader :requests, :port, :ca_pem, :errors

  def initialize(tls: false, &handler)
    @handler = handler
    @ca_pem = nil
    @errors = Queue.new
    @requests = Queue.new
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.addr[1]
    @listener = tls ? tls_server : @server
    @thread = Thread.new { serve }
    @thread.report_on_exception = false
  end

  def origin
    "#{@ca_pem ? 'https' : 'http'}://localhost:#{port}"
  end

  def config
    PhComposerElements::Config.new(:origin => origin, :development => true)
  end

  def recorded_errors
    list = []
    list << @errors.pop until @errors.empty?
    list
  end

  def handler=(handler)
    @handler = handler
  end

  def recorded
    list = []
    list << @requests.pop until @requests.empty?
    list
  end

  def close
    @thread.kill
    @server.close unless @server.closed?
  end

  def self.json(status, body, headers = {})
    [status, { "Content-Type" => "application/json" }.merge(headers), body]
  end

  private

  def serve
    loop do
      socket = @listener.accept
      Thread.new(socket) { |peer| answer(peer) }.report_on_exception = false
    rescue OpenSSL::SSL::SSLError, SystemCallError
      next
    end
  end

  def answer(socket)
    line = socket.gets("\r\n").to_s
    method, path = line.split(" ")
    headers = {}
    while (header = socket.gets("\r\n")) && header != "\r\n"
      name, value = header.chomp.split(": ", 2)
      headers[name.downcase] = value
    end
    body = headers["content-length"] ? socket.read(headers["content-length"].to_i) : ""
    request = Request.new(:method => method, :path => path, :headers => headers, :body => body)
    @requests << request
    status, extra, content = @handler.call(request)
    return sleep(1) if status == :hang
    return drip(socket) if status == :drip
    return raw(socket, extra, content) if status == :raw
    return if status == :close

    content = JSON.generate(content) unless content.is_a?(String)
    reason = { 200 => "OK", 201 => "Created", 304 => "Not Modified" }.fetch(status, "Status")
    chunked = extra["Transfer-Encoding"] == "chunked"
    head = ["HTTP/1.1 #{status} #{reason}", "Connection: close"]
    head << "Content-Length: #{content.bytesize}" unless chunked
    extra.each { |name, value| head << "#{name}: #{value}" }
    socket.write("#{head.join("\r\n")}\r\n\r\n")
    return if status == 304
    return socket.write(content) unless chunked

    content.scan(/.{1,4096}/m) { |part| socket.write("#{part.bytesize.to_s(16)}\r\n#{part}\r\n") }
    socket.write("0\r\n\r\n")
  rescue Errno::EPIPE, Errno::ECONNRESET, IOError
    nil
  rescue StandardError => error
    # A broken handler must fail its test, not look like a network failure.
    @errors << error
  ensure
    socket.close unless socket.closed?
  end

  # Headers exactly as given, with no Content-Length of its own.
  def raw(socket, headers, content)
    head = ["HTTP/1.1 200 OK", "Content-Type: application/json", "Connection: close"]
    headers.each { |name, value| head << "#{name}: #{value}" }
    socket.write("#{head.join("\r\n")}\r\n\r\n#{content}")
  end

  # Response headers a byte at a time, never finishing.
  def drip(socket)
    "HTTP/1.1 200 OK\r\nX-Slow: #{'a' * 100}".each_char do |char|
      socket.write(char)
      sleep 0.05
    end
  end

  def tls_server
    key = OpenSSL::PKey::RSA.new(2048)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = 1
    cert.subject = cert.issuer = OpenSSL::X509::Name.parse("/CN=localhost")
    cert.public_key = key.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    extensions = OpenSSL::X509::ExtensionFactory.new
    extensions.subject_certificate = extensions.issuer_certificate = cert
    cert.add_extension(extensions.create_extension("subjectAltName", "DNS:localhost", false))
    cert.add_extension(extensions.create_extension("basicConstraints", "CA:TRUE", true))
    cert.sign(key, OpenSSL::Digest.new("SHA256"))
    @ca_pem = cert.to_pem
    context = OpenSSL::SSL::SSLContext.new
    context.cert = cert
    context.key = key
    server = OpenSSL::SSL::SSLServer.new(@server, context)
    server.start_immediately = true
    server
  end
end
