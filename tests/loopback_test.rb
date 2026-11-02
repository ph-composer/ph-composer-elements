# frozen_string_literal: true

require_relative "test_helper"
require_relative "../ph_composer_elements/loopback"
require_relative "../ph_composer_elements/pkce"

class LoopbackTest < ConnectorTest
  ISSUER = "https://elements.bldgtyp.com/api/native/v1/broker"
  PATH = "/ph-elements/callback"

  def setup
    @state = PhComposerElements::Pkce.new.state
    @listener = PhComposerElements::Loopback.new(:path => PATH, :lifetime => 5)
    @port = URI(@listener.redirect_uri).port
  end

  def teardown
    @listener.close
    super
  end

  def test_binds_loopback_on_an_os_assigned_port_with_the_exact_callback_path
    assert_match %r{\Ahttp://127\.0\.0\.1:\d+/ph-elements/callback\z}, @listener.redirect_uri
    other = PhComposerElements::Loopback.new(:path => PATH)
    refute_equal @listener.redirect_uri, other.redirect_uri
  ensure
    other&.close
  end

  def test_a_valid_callback_returns_its_code_once_and_closes_the_listener
    waiter = start
    assert_includes get(query("code" => "synthetic-code")), "200 OK"
    callback = value_within(waiter)
    assert_equal "synthetic-code", callback.code
    refute_includes callback.inspect, "synthetic-code"
    assert @listener.closed?
    assert_raises(Errno::ECONNREFUSED) { TCPSocket.new("127.0.0.1", @port) }
  end

  def test_stray_and_forged_requests_are_answered_without_ending_the_wait
    waiter = start
    assert_includes get_path("/favicon.ico"), "404"
    assert_includes get(query("code" => "c", "state" => "wrong")), "400"
    assert_includes get(query("code" => "c", "iss" => "https://elements.bldgtyp.com/api/native/v1/broker/")), "400"
    assert_includes get(query("code" => "c") + "&code=again"), "400"
    assert_includes get(query("code" => "")), "400"
    assert_includes get(query("code" => "c" * 513)), "400"
    assert_includes raw("POST #{PATH}?#{query('code' => 'c')} HTTP/1.1\r\n\r\n"), "400"
    assert_includes raw("GET #{PATH}?#{query('code' => 'c')} HTTP/1.1 extra\r\n\r\n"), "400"
    assert_includes get(query("code" => "c\r\nX: y")), "400"
    assert_includes get(query("code" => "c d")), "400"
    assert_includes get("#{query('code' => 'c')}&state=#{@state}"), "400"
    assert waiter.alive?
    get(query("code" => "real"))
    assert_equal "real", value_within(waiter).code
  end

  def test_the_consent_pages_cancel_returns_its_error
    waiter = start
    assert_includes get(query("error" => "access_denied")), "200 OK"
    assert_equal "access_denied", value_within(waiter).error
  end

  def test_an_unexpected_error_value_is_reported_as_invalid_request
    waiter = start
    get(query("error" => "<script>"))
    assert_equal "invalid_request", value_within(waiter).error
  end

  def test_the_absolute_deadline_ends_a_silent_wait_and_closes_the_listener
    listener = PhComposerElements::Loopback.new(:path => PATH, :lifetime => 0.3)
    error = assert_raises(PhComposerElements::Refusal) { listener.await(:state => @state, :issuer => ISSUER) }
    assert_equal "callback.expired", error.code
    assert listener.closed?
  end

  def test_a_slow_drip_cannot_extend_the_transaction
    listener = PhComposerElements::Loopback.new(:path => PATH, :lifetime => 0.6)
    port = URI(listener.redirect_uri).port
    waiter = Thread.new { listener.await(:state => @state, :issuer => ISSUER) }
    waiter.report_on_exception = false
    peer = TCPSocket.new("127.0.0.1", port)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    dripper = Thread.new do
      loop do
        peer.write("G")
        sleep 0.05
      end
    rescue SystemCallError, IOError
      nil
    end
    error = assert_raises(PhComposerElements::Refusal) { value_within(waiter) }
    assert_equal "callback.expired", error.code
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 1.5
  ensure
    dripper&.kill
    peer&.close
  end

  def test_an_oversized_request_is_dropped_and_the_wait_continues
    waiter = start
    raw("GET #{PATH}?#{'a' * 9_000} HTTP/1.1\r\n\r\n")
    assert waiter.alive?
    get(query("code" => "after"))
    assert_equal "after", value_within(waiter).code
  end

  def test_a_reset_connection_does_not_end_the_wait
    waiter = start
    peer = TCPSocket.new("127.0.0.1", @port)
    peer.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack("ii"))
    peer.write("GET /ph-")
    peer.close
    sleep 0.1
    assert waiter.alive?
    get(query("code" => "after-reset"))
    assert_equal "after-reset", value_within(waiter).code
  end

  def test_silent_peers_cannot_delay_the_real_callback
    waiter = start
    silent = Array.new(5) { TCPSocket.new("127.0.0.1", @port) }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    get(query("code" => "prompt"))
    assert_equal "prompt", value_within(waiter).code
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 1
  ensure
    silent&.each(&:close)
  end

  def test_cancel_interrupts_an_accepted_silent_peer
    waiter = start
    peer = TCPSocket.new("127.0.0.1", @port)
    peer.write("GET")
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1
    Thread.pass until @listener.instance_variable_get(:@peers).any? ||
                      Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    refute_empty @listener.instance_variable_get(:@peers), "the peer was accepted"
    @listener.cancel
    error = assert_raises(PhComposerElements::Refusal) { value_within(waiter) }
    assert_equal "callback.cancelled", error.code
    assert @listener.closed?
  ensure
    peer&.close
  end

  def test_a_port_collision_is_refused_without_touching_the_existing_listener
    error = assert_raises(PhComposerElements::Refusal) do
      PhComposerElements::Loopback.new(:path => PATH, :port => @port)
    end
    assert_equal "callback.unavailable", error.code
    waiter = start
    get(query("code" => "kept"))
    assert_equal "kept", value_within(waiter).code
  end

  private

  def start
    waiter = Thread.new { @listener.await(:state => @state, :issuer => ISSUER) }
    waiter.report_on_exception = false
    waiter
  end

  def query(values)
    URI.encode_www_form({ "state" => @state, "iss" => ISSUER }.merge(values))
  end

  def get(query)
    get_path("#{PATH}?#{query}")
  end

  def get_path(target)
    raw("GET #{target} HTTP/1.1\r\nHost: 127.0.0.1:#{@port}\r\n\r\n")
  end

  def raw(request)
    socket = TCPSocket.new("127.0.0.1", @port)
    socket.write(request)
    socket.read.to_s
  rescue SystemCallError
    ""
  ensure
    socket&.close
  end
end
