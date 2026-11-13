# frozen_string_literal: true

# The loopback port collision check, run from a shell (not inside SketchUp) while a sign-in waits:
#
#   ruby tools/host/port_collision.rb <port> [seconds]
#
# `<port>` is `PhElementsHost.callback_port`. The script tries to take the port the way another
# local program could: the same address (refused while the connector holds it), the wildcard address
# with address and port reuse, then sends one forged callback with a wrong `state`. It keeps the
# wildcard socket open for `seconds` (default 60) while the person allows the consent, and prints
# one JSON line: what each bind did, the forged callback's status line, and how many connections
# reached the squatter. The connector should keep waiting after the forgery, finish the real
# callback, and the squatter should receive nothing.

require "json"
require "socket"

port = Integer(ARGV.fetch(0))
seconds = Float(ARGV.fetch(1, "60"))
result = { "port" => port }

begin
  TCPServer.new("127.0.0.1", port).close
  result["same_address_bind"] = "bound"
rescue SystemCallError => e
  result["same_address_bind"] = e.class.name.split("::").last
end

squatter = Socket.new(:INET, :STREAM)
squatter.setsockopt(:SOCKET, :REUSEADDR, true)
squatter.setsockopt(:SOCKET, :REUSEPORT, true)
begin
  squatter.bind(Addrinfo.tcp("0.0.0.0", port))
  squatter.listen(8)
  result["wildcard_bind"] = "bound"
rescue SystemCallError => e
  result["wildcard_bind"] = e.class.name.split("::").last
  squatter.close
  squatter = nil
end

begin
  Socket.tcp("127.0.0.1", port, :connect_timeout => 2) do |peer|
    peer.write("GET /ph-elements/callback?code=forged&state=forged HTTP/1.1\r\nHost: 127.0.0.1\r\n" \
               "Connection: close\r\n\r\n")
    answered = peer.wait_readable(3)
    result["forged_callback"] = answered ? peer.readpartial(512).lines.first.to_s.strip : "no answer within 3 s"
  end
rescue SystemCallError, IOError => e
  result["forged_callback"] = e.class.name.split("::").last
end

received = 0
if squatter
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
  while (left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)).positive?
    next unless squatter.wait_readable(left)

    peer, = squatter.accept
    received += 1
    peer.close
  end
  squatter.close
end
result["squatter_connections"] = received
puts JSON.generate(result)
