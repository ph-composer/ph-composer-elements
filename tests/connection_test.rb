# frozen_string_literal: true

require "delegate"
require_relative "test_helper"
require_relative "support/fake_broker"
require_relative "../ph_composer_elements/seam"

class ConnectionTest < ConnectorTest
  PROVIDER = PhComposerElements::Seam::PROVIDER_KIND

  # PH-Composer's credential store, in memory: one value per (provider, connection).
  class FakeStore
    attr_reader :items
    attr_accessor :fail_writes

    def initialize
      @items = {}
      @fail_writes = false
    end

    def write(provider_id, connection_id, value)
      raise "keychain said no" if fail_writes

      @items[[provider_id, connection_id]] = value.b
      nil
    end

    def read(provider_id, connection_id)
      @items[[provider_id, connection_id]]
    end

    def delete(provider_id, connection_id)
      !@items.delete([provider_id, connection_id]).nil?
    end
  end

  def setup
    @broker = FakeBroker.new
    @store = FakeStore.new
    @settings = PhComposerElements::Settings.new
    @now = 1_000.0
    @changes = 0
    @changed_threads = []
    @opened = []
  end

  def teardown
    @broker.close
    super
  end

  def test_connect_runs_the_consent_and_stores_only_the_refresh_credential_by_connection_id
    connection = connect
    status = connection.status
    assert_equal "connected", status["state"]
    assert_equal "PH-Elements: Synthetic Firm", status["label"]
    family = @broker.live.first
    assert_equal family.connection_id, status["connection_id"]
    assert_equal [[PROVIDER, family.connection_id]], connection_items.keys
    stored = JSON.parse(connection_items.values.first)
    assert_equal family.refresh, stored["refresh_token"]
    refute_includes connection_items.values.first, family.access
    assert_equal family.connection_id, pointer
    assert_match %r{\A#{Regexp.escape(@broker.service.origin)}/connect/lh\.}, @opened.first
    assert_operator @changes, :>=, 1

    sent = @broker.requests.find { |request| request.path.end_with?("/broker/transactions") }.json
    assert_equal "S256", sent["code_challenge_method"]
    assert_match %r{\Ahttp://127\.0\.0\.1:\d+/ph-elements/callback\z}, sent["redirect_uri"]
    assert_match(/\APH-Composer on SketchUp/, sent["installation_label"])
  end

  def test_a_sign_in_shows_the_consent_pages_code_while_authorizing_and_not_after
    connection = build
    notified = []
    @on_change = -> { notified << connection.status.values_at("state", "pairing_display") }
    connection.connect
    drive { consent_ready?(1) }
    assert_equal %w[authorizing ABCD-EF23], connection.status.values_at("state", "pairing_display")
    assert_includes notified, %w[authorizing ABCD-EF23], "PH-Composer is told when the code arrives"
    consent = Thread.new { @broker.consent }
    drive { connection.status["state"] != "authorizing" }
    value_within(consent)
    assert_equal "connected", connection.status["state"]
    refute connection.status.key?("pairing_display")
  end

  # A transaction answer that arrives after its attempt was abandoned never shows its code.
  def test_a_stale_transactions_code_is_never_shown
    gate = Queue.new
    calls = 0
    gated = Class.new(SimpleDelegator) do
      define_method(:create_transaction) do |**options|
        calls += 1
        first = calls == 1
        answer = __getobj__.create_transaction(**options)
        gate.pop if first
        answer.merge("pairing_display" => first ? "OLD1-OLD1" : "NEW2-NEW2")
      end
    end.new(api)
    connection = build(gated)
    shown = []
    @on_change = -> { shown << connection.status["pairing_display"] }
    connection.connect
    drive { calls == 1 }
    connection.disconnect
    connection.connect
    drive { connection.status["pairing_display"] == "NEW2-NEW2" }
    gate << :release
    settle = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.5
    until Process.clock_gettime(Process::CLOCK_MONOTONIC) > settle
      UI.run_timers
      sleep 0.01
    end
    assert_equal "NEW2-NEW2", connection.status["pairing_display"]
    refute_includes shown, "OLD1-OLD1"
    connection.disconnect
    refute connection.status.key?("pairing_display")
  end

  def test_the_consent_pages_cancel_leaves_the_connection_disconnected
    connection = connect(:error => "access_denied")
    assert_equal "disconnected", connection.status["state"]
    assert_equal "library.not_connected", connection.diagnostic
    assert_empty @store.items
    assert_empty @broker.families
  end

  def test_a_refused_exchange_leaves_the_connection_disconnected
    @broker.override("POST /broker/token") do |_request, _query|
      FakeService.json(400, { "code" => "broker.pkce_invalid", "correlation_id" => "c", "message" => "m" })
    end
    connection = connect
    assert_equal "disconnected", connection.status["state"]
    assert_empty @store.items
  end

  def test_a_failed_credential_write_needs_a_new_sign_in_and_revokes_the_new_connection
    @store.fail_writes = true
    connection = connect
    drive { @broker.families.first&.revoked }
    assert_equal "reauthorization_required", connection.status["state"]
    assert_empty @store.items
    assert @broker.families.first.revoked
  end

  def test_refresh_rotates_and_stores_the_new_refresh_credential
    connection = connect
    first = @broker.live.first.refresh
    @now += 400
    library = connection.with_access { |_access, library_id| library_id }
    assert_equal FakeBroker::LIBRARY, library
    family = @broker.live.first
    assert_equal 2, family.generation
    refute_equal first, family.refresh
    assert_equal family.refresh, JSON.parse(connection_items.values.first)["refresh_token"]
  end

  def test_refresh_is_single_flight
    connection = connect
    @now += 400
    gate = Queue.new
    calls = 0
    @broker.override("POST /broker/token") do |request, _query|
      calls += 1
      gate.pop
      @broker.send(:route_to, "POST /broker/token", request, nil)
    end
    threads = 3.times.map { Thread.new { connection.with_access { |access| access } } }
    sleep 0.2
    gate << :go
    tokens = threads.map(&:value)
    assert_equal 1, calls
    assert_equal 1, tokens.uniq.length
    assert_equal @broker.live.first.access, tokens.first
  end

  def test_a_refused_refresh_stops_and_never_sends_the_old_credential_again
    connection = connect
    @now += 400
    @broker.override("POST /broker/token") do |_request, _query|
      FakeService.json(401, { "code" => "auth.revoked", "correlation_id" => "c", "message" => "m" })
    end
    error = assert_raises(PhComposerElements::NativeApi::ServiceRefusal) { connection.with_access { nil } }
    assert_equal "auth.revoked", error.code
    assert_equal "reauthorization_required", connection.status["state"]
    assert_no_credential_stored
    refreshes = refresh_count
    assert_raises(PhComposerElements::Refusal) { connection.with_access { nil } }
    assert_equal refreshes, refresh_count
  end

  def test_a_lost_refresh_answer_spends_the_credential
    connection = connect
    @now += 400
    @broker.override("POST /broker/token") do |request, _query|
      @broker.send(:route_to, "POST /broker/token", request, nil)
      [:close, {}, ""]
    end
    assert_raises(PhComposerElements::Http::Lost) { connection.with_access { nil } }
    assert_equal "reauthorization_required", connection.status["state"]
    assert_no_credential_stored
    assert_equal "reauthorization_required", build.status["state"], "a restart needs a new sign-in too"
    refreshes = refresh_count
    assert_raises(PhComposerElements::Refusal) { connection.with_access { nil } }
    assert_equal refreshes, refresh_count

    connection.disconnect
    drive { @broker.families.first.revoked }
    assert @broker.families.first.revoked, "disconnect revokes the abandoned connection"
  end

  def test_a_refresh_the_service_did_not_act_on_keeps_the_credential
    connection = connect
    stored = @store.items.dup
    @now += 400
    @broker.override("POST /broker/token") do |_request, _query|
      FakeService.json(503, { "code" => "auth.provider_unavailable", "correlation_id" => "c", "message" => "m" })
    end
    assert_raises(PhComposerElements::NativeApi::ServiceRefusal) { connection.with_access { nil } }
    assert_equal ["connected", "library.service_unavailable"], [connection.status["state"], connection.diagnostic]
    assert_equal stored, @store.items

    @broker.override("POST /broker/token") { |request, _query| pass_through(request) }
    @now += PhComposerElements::Connection::BACKOFF
    connection.with_access { nil }
    assert_equal "connected", connection.status["state"]
  end

  # PH-Composer starts a load only on a connected connection; an offline service must not need a
  # new browser sign-in once it is back.
  def test_an_unreachable_service_keeps_the_connection_and_the_credential
    connection = connect
    stored = @store.items.dup
    @broker.close
    @now += 400
    assert_raises(PhComposerElements::Http::Unsent) { connection.with_access { nil } }
    assert_equal "connected", connection.status["state"]
    assert_equal "library.offline", connection.diagnostic
    assert_equal stored, @store.items
  end

  def test_an_invalid_access_credential_is_refreshed_once_and_retried
    connection = connect
    attempts = 0
    connection.with_access do |access|
      attempts += 1
      raise PhComposerElements::NativeApi::ServiceRefusal.new("auth.invalid_token", 401) if attempts == 1

      assert_equal @broker.live.first.access, access
    end
    assert_equal 2, attempts
    assert_equal 2, @broker.live.first.generation
  end

  def test_disconnect_erases_locally_and_revokes_at_the_service
    connection = connect
    refresh = @broker.live.first.refresh
    connection.disconnect
    assert_equal "disconnected", connection.status["state"]
    assert_empty connection_items
    assert_nil pointer
    drive { @store.items.empty? }
    assert_equal [refresh], @broker.revoked_tokens
    assert_empty @broker.live
  end

  def test_disconnect_without_a_network_still_erases_everything
    connection = connect
    @broker.close
    connection.disconnect
    pump(0.5)
    assert_equal "disconnected", connection.status["state"]
    assert_empty connection_items
    assert_nil pointer
    assert_equal [[PROVIDER, owed_key]], @store.items.keys, "the revoke is still owed"
  end

  # A quit right after Disconnect (#10): the revoke never ran, so the next start sends it once,
  # then forgets it.
  def test_a_revoke_a_quit_interrupted_is_sent_on_the_next_start
    quitting = Class.new(PhComposerElements::Host) do
      attr_accessor :quit

      def async(work, done)
        quit ? nil : super
      end
    end.new
    connection = connect(:connection => build(:host => quitting))
    refresh = @broker.live.first.refresh
    quitting.quit = true
    connection.disconnect
    pump(0.2)
    assert_empty @broker.revoked_tokens
    assert_equal [[PROVIDER, owed_key]], @store.items.keys
    restarted = build
    assert_equal "disconnected", restarted.status["state"]
    drive { @store.items.empty? }
    assert_equal [refresh], @broker.revoked_tokens
    assert_empty @broker.live
  end

  # A refusal without the service's own code (an edge or a proxy answered) is not the service's
  # answer: the revoke stays owed until the service gives one.
  def test_a_revoke_answered_only_by_an_edge_stays_owed
    connection = connect
    refresh = @broker.live.first.refresh
    @broker.override("POST /broker/revoke") { |_request, _query| FakeService.json(403, {}) }
    connection.disconnect
    pump(0.3)
    assert_equal [[PROVIDER, owed_key]], @store.items.keys
    @broker.override("POST /broker/revoke") { |request, _query| pass_through(request) }
    build
    drive { @store.items.empty? }
    assert_includes @broker.revoked_tokens, refresh
    assert_empty @broker.live
  end

  # A process that ended between owing a revoke and erasing the connection left both: the start
  # never uses that credential, and revokes it.
  def test_a_restart_never_restores_a_credential_it_owes_a_revoke
    connect
    refresh = @broker.live.first.refresh
    PhComposerElements::Credentials.new(@store, PROVIDER, :issuer => @broker.config.issuer).owe(refresh)
    restarted = build
    assert_equal "disconnected", restarted.status["state"]
    drive { @store.items.empty? }
    assert_equal [refresh], @broker.revoked_tokens
    assert_empty @broker.live
  end

  # An owed revoke is bound to the issuer that minted the credential, like the credential itself:
  # another issuer's is neither sent nor erased.
  def test_a_revoke_owed_to_another_issuer_is_never_sent_or_erased
    other = "phe_rt.other-#{SecureRandom.hex(16)}"
    elsewhere = PhComposerElements::Credentials.new(@store, PROVIDER, :issuer => "http://127.0.0.1:9/api/native/v2/broker")
    elsewhere.owe(other)
    connection = connect
    connection.disconnect
    drive { !@store.items.key?([PROVIDER, owed_key]) }
    refute(@broker.requests.any? { |request| request.body.to_s.include?(other) })
    assert_equal [other], elsewhere.owed
  end

  # The owed list fits PH-Composer's item size: the oldest debts go first, never the newest.
  def test_owed_revokes_drop_the_oldest_to_fit_the_stores_item_size
    credentials = PhComposerElements::Credentials.new(@store, PROVIDER, :issuer => @broker.config.issuer)
    tokens = Array.new(6) { |index| "phe_rt.#{index}.#{'x' * 500}" }
    tokens.each { |token| assert credentials.owe(token) }
    assert_operator @store.items.fetch([PROVIDER, owed_key]).bytesize, :<=, PhComposerElements::Credentials::ITEM_BYTES
    assert_equal tokens.last(credentials.owed.length), credentials.owed
    assert_operator credentials.owed.length, :<, tokens.length
  end

  # SketchUp keeps its defaults in memory until a clean quit (#12): a crash right after Connect
  # still finds the connection, and its stored credential is not orphaned.
  def test_a_crash_right_after_connect_keeps_the_connection
    connection = connect
    id = connection.connection_id
    Sketchup.reset_stub
    restarted = build
    assert_equal %W[connected #{id}], [restarted.status["state"], restarted.connection_id]
    @now += 400
    restarted.with_access { nil }
    assert_equal 2, @broker.live.first.generation
  end

  # A process that ends between the store writes of a new connection (the pointer moved, the
  # credential not yet written) leaves a store a restart finishes from: the new credential is owed
  # its revoke, and nothing usable is left that nothing points to.
  def test_a_crash_while_a_new_connection_is_stored_leaves_it_owed_and_unused
    image = nil
    @store.define_singleton_method(:write) do |provider, key, value|
      if image.nil? && key != PhComposerElements::Credentials::POINTER &&
         !key.start_with?(PhComposerElements::Credentials::OWED)
        image = items.dup
        raise "the process ended here"
      end
      super(provider, key, value)
    end
    connection = build
    connect(:connection => connection)
    refute_nil image
    newest = @broker.families.last.refresh
    @store.singleton_class.send(:remove_method, :write)
    @store.items.replace(image)
    assert_equal [newest], PhComposerElements::Credentials.new(@store, PROVIDER, :issuer => @broker.config.issuer).owed
    restarted = build
    refute_equal "connected", restarted.status["state"]
    drive { !@store.items.key?([PROVIDER, owed_key]) }
    assert_empty connection_items
    assert_empty @broker.live
  end

  # A replacement sign-in the store cannot record leaves the connection already held, pointer included.
  def test_a_replacement_the_store_refuses_keeps_the_connection_already_held
    connection = connect
    held = connection.status
    @store.fail_writes = true
    connect(:connection => connection)
    @store.fail_writes = false
    assert_equal held, connection.status
    assert_equal held["connection_id"], pointer
    @now += 400
    connection.with_access { nil }
    assert_equal 2, @broker.live.find { |family| family.connection_id == held["connection_id"] }.generation
  end

  def test_reconnecting_replaces_and_revokes_the_previous_connection
    connection = connect
    old = @broker.live.first
    connect(:connection => connection)
    drive { old.revoked }
    refute_equal old.connection_id, connection.status["connection_id"]
    assert_equal [[PROVIDER, @broker.live.first.connection_id]], connection_items.keys
    drive { !@store.items.key?([PROVIDER, owed_key]) }
  end

  def test_a_cancelled_re_sign_in_keeps_the_connection_already_held
    connection = connect
    held = connection.status
    stored = @store.items.dup
    connect(:error => "access_denied", :connection => connection)
    assert_equal held, connection.status
    assert_equal stored, @store.items
    assert_equal held["connection_id"], pointer
    @now += 400
    connection.with_access { nil }
    assert_equal 2, @broker.live.first.generation
  end

  def test_disconnect_during_a_refresh_revokes_the_credential_in_flight
    connection = connect
    family = @broker.live.first
    @now += 400
    gate = Queue.new
    @broker.override("POST /broker/token") do |_request, _query|
      gate.pop
      token_refusal(503, "auth.provider_unavailable")
    end
    reading = Thread.new { connection.with_access { nil } }
    reading.report_on_exception = false
    drive { connection.instance_variable_get(:@refreshing) }
    connection.disconnect
    gate << :go
    assert_raises(PhComposerElements::NativeApi::ServiceRefusal) { value_within(reading) }
    drive { family.revoked }
    assert_equal "disconnected", connection.status["state"]
    drive { @store.items.empty? }
  end

  def test_a_late_refresh_failure_does_not_touch_the_connection_that_replaced_it
    connection = connect
    @now += 400
    gate = Queue.new
    @broker.override("POST /broker/token") do |request, _query|
      next pass_through(request) unless request.json["grant_type"] == "refresh_token" && gate.empty?

      gate.pop
      token_refusal(401, "auth.revoked")
    end
    reading = Thread.new { connection.with_access { nil } }
    reading.report_on_exception = false
    drive { connection.instance_variable_get(:@refreshing) }
    @broker.override("POST /broker/token") do |request, _query|
      next pass_through(request) unless request.json["grant_type"] == "refresh_token"

      gate.pop
      token_refusal(401, "auth.revoked")
    end
    connect(:connection => connection)
    replacement = connection.status
    assert_equal "connected", replacement["state"]
    gate << :go
    assert_raises(PhComposerElements::NativeApi::ServiceRefusal) { value_within(reading) }
    pump(0.2)
    assert_equal replacement, connection.status
    assert_equal [[PROVIDER, replacement["connection_id"]]], connection_items.keys
  end

  def test_a_retryable_refresh_failure_backs_off_before_trying_again
    connection = connect
    @now += 400
    @broker.override("POST /broker/token") { |_request, _query| token_refusal(429, "broker.rate_limited") }
    assert_raises(PhComposerElements::NativeApi::ServiceRefusal) { connection.with_access { nil } }
    sent = refresh_count
    error = assert_raises(PhComposerElements::Refusal) { connection.with_access { nil } }
    assert_equal "broker.rate_limited", error.code
    assert_equal sent, refresh_count
    @broker.override("POST /broker/token") { |request, _query| pass_through(request) }
    @now += 20
    connection.with_access { nil }
    assert_equal "connected", connection.status["state"]
  end

  def test_a_rate_limited_sign_in_is_unavailable
    @broker.override("POST /broker/transactions") { |_request, _query| token_refusal(429, "broker.rate_limited") }
    connection = build
    connection.connect
    drive { connection.status["state"] != "authorizing" }
    assert_equal ["unavailable", "library.rate_limited"], [connection.status["state"], connection.diagnostic]
  end

  def test_the_sketchup_api_and_changed_are_only_called_on_the_main_thread
    connection = connect
    reader = PhComposerElements::Reader.new(connection, api)
    reading = Thread.new { reader.load(%w[materials]) }
    value_within(reading)
    @now += 400
    value_within(Thread.new { connection.with_access { nil } })
    connect(:connection => connection)
    connection.disconnect
    pump(0.3)
    assert_empty SketchupThreads.off_main
    assert(@changed_threads.all? { |thread| thread == Thread.main })
  end

  def test_disconnect_drops_the_loaded_snapshot
    connection = connect
    reader = PhComposerElements::Reader.new(connection, api)
    reader.load(%w[materials])
    connection.disconnect
    assert_nil reader.last
  end

  def test_a_restart_finds_the_connection_by_its_public_id
    connect
    restarted = build
    assert_equal "connected", restarted.status["state"]
    @now += 400
    restarted.with_access { nil }
    assert_equal 2, @broker.live.first.generation
  end

  # A changed origin never receives a credential another issuer minted: the restart asks for a new
  # sign-in and sends nothing.
  def test_a_credential_minted_by_another_issuer_is_never_sent
    connect
    @broker.requests
    other = PhComposerElements::Connection.new(
      :config => @broker.config, :api => api, :settings => @settings,
      :credentials => PhComposerElements::Credentials.new(@store, PROVIDER,
                                                          :issuer => "http://127.0.0.1:9/api/native/v2/broker"),
      :clock => -> { @now }, :browser => ->(url) { @opened << url }
    )
    assert_equal "reauthorization_required", other.status["state"]
    @now += 400
    assert_raises(PhComposerElements::Refusal) { other.with_access { nil } }
    refute(@broker.requests.any? { |request| request.path.end_with?("/broker/token") })
  end

  # A Disconnect after the launch was queued, before it ran, keeps the page closed. The host runs
  # nothing until the test says so, and counts what the worker queues: the code's notification,
  # then the launch.
  def test_a_disconnect_before_the_queued_launch_runs_keeps_the_consent_page_closed
    queued = Queue.new
    host = Class.new(PhComposerElements::Host) do
      define_method(:defer) { |&block| super(&block).tap { queued << true } }
    end.new(:timer => false)
    connection = build(:host => host)
    connection.connect
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    until queued.size >= 2
      flunk "the launch was never queued" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.01
    end
    connection.disconnect
    host.run_pending
    assert_empty @opened
    assert_equal "disconnected", connection.status["state"]
  end

  # An item stored before credentials named their issuer is never sent: it reads as a mismatch,
  # the restart asks for a new sign-in, and neither a load nor Disconnect sends it.
  def test_a_credential_stored_without_an_issuer_is_never_sent
    legacy = "phe_rt.legacy-#{SecureRandom.hex(16)}"
    @store.items[[PROVIDER, "legacy-connection"]] =
      JSON.generate({ "v" => 1, "refresh_token" => legacy, "library_id" => FakeBroker::LIBRARY }).b
    point("legacy-connection")
    error = assert_raises(PhComposerElements::Refusal) do
      PhComposerElements::Credentials.new(@store, PROVIDER, :issuer => @broker.config.issuer)
                                     .read("legacy-connection")
    end
    assert_equal "credential.issuer_mismatch", error.code
    connection = build
    assert_equal "reauthorization_required", connection.status["state"]
    @now += 400
    assert_raises(PhComposerElements::Refusal) { connection.with_access { nil } }
    connection.disconnect
    drive(1) { true }
    refute(@broker.requests.any? { |request| request.body.to_s.include?(legacy) })
  end

  def test_a_spent_credential_the_store_cannot_mark_or_erase_is_not_found_after_a_restart
    connection = connect
    id = connection.connection_id
    @now += 400
    @broker.override("POST /broker/token") { |_request, _query| token_refusal(401, "auth.revoked") }
    def @store.write(*)
      raise "keychain said no"
    end

    def @store.delete(*)
      raise "keychain said no"
    end
    sent = refresh_count
    assert_raises(PhComposerElements::Refusal) { connection.with_access { nil } }
    assert_equal sent, refresh_count, "a credential that cannot be marked spent is not sent"
    drive { @settings.read(PhComposerElements::Connection::ABANDONED) == id }
    assert_equal "disconnected", build.status["state"]
  end

  def test_a_refresh_begun_before_a_refused_credential_is_not_applied
    connection = connect
    @now += 400
    gate = Queue.new
    @broker.override("POST /broker/token") do |request, _query|
      gate.pop
      pass_through(request)
    end
    reading = Thread.new { connection.with_access { nil } }
    reading.report_on_exception = false
    drive { connection.instance_variable_get(:@refreshing) }
    connection.report("auth.revoked", connection.connection_id)
    gate << :go
    assert_raises(PhComposerElements::Refusal) { value_within(reading) }
    assert_equal "reauthorization_required", connection.status["state"]
    assert_no_credential_stored
    drive { @broker.live.empty? }
  end

  def test_a_refusal_of_the_first_read_after_the_exchange_is_applied
    @broker.override("GET /me") { |_request, _query| token_refusal(403, "auth.mfa_required") }
    connection = connect
    drive { connection.status["state"] == "reauthorization_required" }
    assert_no_credential_stored
  end

  def test_a_load_finished_after_a_disconnect_is_not_kept
    connection = connect
    reader = PhComposerElements::Reader.new(connection, api)
    gate = Queue.new
    @broker.override(%r{\AGET /libraries/.+/snapshots/.+/glazings\z}) do |_request, query|
      gate.pop
      @broker.send(:page, "glazings", query)
    end
    loading = Thread.new { reader.load(%w[glazings]) }
    loading.report_on_exception = false
    drive { @broker.service.requests.size.positive? && gate.num_waiting.positive? }
    connection.disconnect
    gate << :go
    error = assert_raises(PhComposerElements::Refusal) { value_within(loading) }
    assert_equal "connection.changed", error.code
    assert_nil reader.last
  end

  def test_a_crash_during_a_refresh_leaves_a_connection_that_needs_a_new_sign_in
    connection = connect
    @now += 400
    gate = Queue.new
    @broker.override("POST /broker/token") do |request, _query|
      gate.pop
      pass_through(request)
    end
    reading = Thread.new { connection.with_access { nil } }
    reading.report_on_exception = false
    drive { gate.num_waiting.positive? }
    assert_equal "reauthorization_required", build.status["state"], "a restart now must not resend it"
    gate << :go
    value_within(reading)
    assert_equal 2, @broker.live.first.generation
  end

  def test_a_first_read_that_finds_the_firm_paused_keeps_the_connection_with_the_diagnostic
    @broker.override("GET /me") do |request, _query|
      status, headers, body = @broker.send(:authorized, request) { |family| @broker.send(:me, family) }
      [status, headers, body.merge("fetch" => "paused")]
    end
    connection = connect
    drive { connection.diagnostic == "library.paused" }
    assert_equal "connected", connection.status["state"]
  end

  def test_a_kind_over_composers_budget_is_refused_while_it_loads
    connection = connect
    reader = PhComposerElements::Reader.new(connection, api)
    def reader.batch_bytes
      300
    end
    error = assert_raises(PhComposerElements::Refusal) { reader.load(%w[materials]) }
    assert_equal "library.limit", error.code
    pages = @broker.requests.count { |request| request.path.include?("/snapshots/") }
    assert_equal 1, pages, "refused on the first page, before reading the rest"
  end

  def test_a_missing_library_is_a_load_outcome_that_keeps_the_connection
    connection = connect
    connection.report("library.not_found", connection.connection_id)
    assert_equal ["connected", "library.not_found"], [connection.status["state"], connection.diagnostic]
  end

  def test_a_known_connection_without_a_credential_needs_a_new_sign_in
    point("00000000-0000-4000-8000-0000000000cc")
    assert_equal "reauthorization_required", build.status["state"]
  end

  def test_every_service_refusal_maps_to_a_composer_state
    expected = {
      "auth.native_required" => "reauthorization_required", "auth.invalid_token" => "reauthorization_required",
      "auth.token_kind" => "reauthorization_required", "auth.revoked" => "reauthorization_required",
      "auth.mfa_required" => "reauthorization_required", "auth.provider_unavailable" => "unavailable",
      "library.paused" => "unavailable", "library.gone" => "unavailable", "library.not_found" => "unavailable",
      "library.snapshot_superseded" => "stale", "library.snapshot_invalid" => "stale",
      "library.cursor_invalid" => "stale", "library.selection_invalid" => "stale", "library.limit" => "unavailable",
      "broker.transaction_expired" => "disconnected", "broker.callback_invalid" => "disconnected",
      "broker.client_invalid" => "disconnected", "broker.pkce_invalid" => "disconnected",
      "broker.code_invalid" => "disconnected", "broker.rate_limited" => "unavailable"
    }
    expected.each do |code, state|
      outcome = PhComposerElements::Refusals.outcome(code)
      if state == "stale"
        assert_equal ["stale", nil], [outcome.load, outcome.connection], code
      elsif state == "unavailable"
        assert_equal ["unavailable", nil], [outcome.load, outcome.connection], code
      else
        assert_equal state, outcome.connection, code
        refute_equal "stale", outcome.load, code
      end
      assert_match(/\Alibrary\.[a-z0-9_.]+\z/, outcome.diagnostic, code)
    end
    assert_equal "library.paused", PhComposerElements::Refusals.outcome("library.paused").diagnostic
    assert_equal "library.gone", PhComposerElements::Refusals.outcome("library.gone").diagnostic
    assert_equal "unavailable", PhComposerElements::Refusals.outcome("http.502").load
  end

  def test_a_complete_load_pages_every_kind_and_reuses_the_snapshot_while_unchanged
    connection = connect
    reader = PhComposerElements::Reader.new(connection, api)
    snapshot = reader.load(%w[materials frames glazings])
    assert_equal [3, 0, 1], %w[materials frames glazings].map { |kind| snapshot["rows"][kind].length }
    row = snapshot["rows"]["materials"].first
    assert_equal %w[library_id library_name record_id wire_schema_version snapshot], row.keys
    assert_equal "Synthetic Library", row["library_name"]
    assert_equal 1, snapshot["source_revisions"]["materials/#{FakeBroker::LIBRARY}/#{row['record_id']}"]
    assert_equal({ "id" => FakeBroker::SNAPSHOT, "library_revision" => 3, "projection_schema_version" => 2 },
                 snapshot["snapshot"])
    pages = @broker.requests.count { |request| request.path.include?("/snapshots/") }
    assert_equal 4, pages

    assert_same snapshot, reader.load(%w[materials])
    later = @broker.requests
    assert(later.any? { |request| request.headers["if-none-match"] })
    assert(later.none? { |request| request.path.include?("/snapshots/") })
  end

  def test_version_2_rows_reach_composer_as_its_version_1_rows
    @broker.rows["materials"] = [@broker.send(:row, 1, "materials", :material_type => "uncategorized",
                                                                    :comments => "Note", :density_kg_m3 => nil,
                                                                    :external_links => [{ "url" => "https://example.test/a",
                                                                                          "label" => "A" }])]
    @broker.rows["frames"] = [@broker.send(:row, 2, "frames", :location => "Head", :operation => "Fixed",
                                                              :psi_g_w_mk => -0.01, :width_m => 0.0)]
    snapshot = PhComposerElements::Reader.new(connect, api).load(%w[materials frames glazings])
    material, frame, glazing = %w[materials frames glazings].map { |kind| snapshot["rows"][kind].first }
    assert_equal [1, 1, 1], [material, frame, glazing].map { |row| row["wire_schema_version"] }
    assert_equal({ "id" => material["record_id"], "name" => "Synthetic 1", "notes" => "Note",
                   "datasheet_links" => ["https://example.test/a"], "color" => "#ffffff", "category" => "",
                   "conductivity_w_mk" => 0.04, "density_kg_m3" => nil, "specific_heat_j_kgk" => 1000.0,
                   "emissivity" => nil }, material["snapshot"])
    assert_equal({ "manufacturer" => "", "product_code" => "", "position" => "Head", "operation" => "Fixed",
                   "width_m" => 0.0, "uf_w_m2k" => 0.9, "psi_g_w_mk" => -0.01 },
                 frame["snapshot"].slice(*%w[manufacturer product_code position operation width_m uf_w_m2k psi_g_w_mk]))
    assert_equal %w[id name notes datasheet_links color manufacturer product_code description ug_w_m2k g_value],
                 glazing["snapshot"].keys
  end

  def test_a_nameless_row_is_left_out_with_its_revision_and_reported_by_code
    @broker.rows["frames"] = [@broker.send(:row, 2, "frames", :name => ""), @broker.send(:row, 3, "frames")]
    snapshot = PhComposerElements::Reader.new(connect, api).load(%w[frames])
    nameless = @broker.rows["frames"].first["record_id"]
    assert_equal [@broker.rows["frames"].last["record_id"]], snapshot["rows"]["frames"].map { |row| row["record_id"] }
    refute snapshot["source_revisions"].key?("frames/#{FakeBroker::LIBRARY}/#{nameless}")
    assert_equal [{ "code" => "library.row_required_invalid", "kind" => "frames", "library_id" => FakeBroker::LIBRARY,
                    "record_id" => nameless }], snapshot["warnings"]["frames"]
  end

  def test_a_name_composer_would_refuse_is_nameless_and_a_link_is_its_text_url
    [nil, "", " \t", 5].each do |name|
      assert PhComposerElements::Mapping.nameless?("name" => name), name.inspect
    end
    refute PhComposerElements::Mapping.nameless?("name" => " Wool ")
    links = [{ "url" => "https://example.test/a" }, { "url" => 5 }, "https://example.test/b", { "label" => "x" }]
    row = PhComposerElements::Mapping.composer_row("glazings", "external_links" => links)
    assert_equal ["https://example.test/a"], row["datasheet_links"]
  end

  def test_the_byte_budget_is_composers_batch_size_exactly
    [[2, 3], [], [2]].each do |nameless|
      @broker.rows["frames"] = [2, 3, 4].map do |n|
        @broker.send(:row, n, "frames", **(nameless.include?(n) ? { :name => "" } : {}))
      end
      reader = PhComposerElements::Reader.new(connect, api)
      kept = reader.load(%w[frames])
      size = JSON.generate({ "rows" => kept["rows"]["frames"], "warnings" => kept["warnings"]["frames"],
                             "unavailable" => [], "freshness" => {} }).bytesize
      [[size, nil], [size - 1, "library.limit"]].each do |limit, refused|
        reader = PhComposerElements::Reader.new(connect, api)
        reader.define_singleton_method(:batch_bytes) { limit }
        if refused
          assert_equal refused, assert_raises(PhComposerElements::Refusal) { reader.load(%w[frames]) }.code
        else
          assert_equal kept["rows"]["frames"].length, reader.load(%w[frames])["rows"]["frames"].length
        end
      end
    end
  end

  def test_the_row_limit_counts_the_rows_kept_not_the_rows_served
    @broker.rows["frames"] = [@broker.send(:row, 2, "frames", :name => ""), @broker.send(:row, 3, "frames")]
    reader = PhComposerElements::Reader.new(connect, api)
    def reader.row_limit
      1
    end
    assert_equal 1, reader.load(%w[frames])["rows"]["frames"].length
    @broker.rows["frames"] << @broker.send(:row, 4, "frames")
    error = assert_raises(PhComposerElements::Refusal) { reader.load(%w[frames]) }
    assert_equal "library.limit", error.code
  end

  def test_rows_of_an_unlabeled_library_name_the_firm
    connection = connect
    @broker.override("GET /me") do |request, _query|
      status, headers, body = @broker.send(:authorized, request) { |family| @broker.send(:me, family) }
      body["library"]["label"] = "" if body.is_a?(Hash)
      [status, headers, body]
    end
    snapshot = PhComposerElements::Reader.new(connection, api).load(%w[glazings])
    assert_equal "Synthetic Firm", snapshot["rows"]["glazings"].first["library_name"]
  end

  def test_an_interrupted_load_keeps_the_last_complete_snapshot
    connection = connect
    reader = PhComposerElements::Reader.new(connection, api)
    first = reader.load(%w[glazings])
    @broker.rows["materials"] << @broker.send(:row, 4)
    @broker.override(%r{\AGET /libraries/.+/snapshots/.+/materials\z}) do |_request, query|
      next @broker.send(:page, "materials", query) unless query.include?("cu.k.2")

      FakeService.json(409, { "code" => "library.snapshot_superseded", "correlation_id" => "c", "message" => "m" })
    end
    error = assert_raises(PhComposerElements::NativeApi::ServiceRefusal) { reader.load(%w[materials]) }
    assert_equal "stale", PhComposerElements::Refusals.outcome(error.code).load
    assert_same first, reader.last
    assert_equal "connected", connection.status["state"]
  end

  def test_a_short_or_duplicated_kind_is_refused_whole
    connection = connect
    reader = PhComposerElements::Reader.new(connection, api)
    @broker.override(%r{\AGET /libraries/.+/manifest\z}) do |request, _query|
      status, headers, body = @broker.send(:manifest, request)
      body["kinds"]["materials"]["count"] = 4
      [status, headers, body]
    end
    error = assert_raises(PhComposerElements::Refusal) { reader.load(%w[materials]) }
    assert_equal "library.snapshot_inconsistent", error.code
    assert_nil reader.last
  end

  def test_a_paused_firm_makes_the_library_unavailable_not_empty_until_it_resumes
    connection = connect
    reader = PhComposerElements::Reader.new(connection, api)
    @broker.fetch = "paused"
    error = assert_raises(PhComposerElements::Refusal) { reader.load(%w[materials]) }
    assert_equal "library.paused", error.code
    assert_equal ["connected", "library.paused"], [connection.status["state"], connection.diagnostic]
    assert_nil reader.last

    @broker.fetch = "available"
    assert_equal 3, reader.load(%w[materials])["rows"]["materials"].length
    assert_nil connection.diagnostic
  end

  def test_the_use_check_returns_the_services_decision_for_this_selection
    connection = connect
    reader = PhComposerElements::Reader.new(connection, api)
    reader.load(%w[materials])
    selections = [{ "kind" => "materials", "record_id" => @broker.send(:row, 1)["record_id"],
                    "record_revision" => 1 }]
    %w[allowed reload_required].each do |decision|
      @broker.override(%r{\APOST /libraries/.+/use-check\z}) do |request, _query|
        digest = PhComposerElements::NativeApi.use_check_digest(
          :connection_id => connection.connection_id, :snapshot_id => request.json["snapshot_id"],
          :selections => request.json["selections"]
        )
        FakeService.json(200, { "decision" => decision, "digest" => digest, "checked_at" => "2026-11-02T00:00:00Z",
                                "valid_for_ms" => decision == "allowed" ? 5000 : 0 })
      end
      checked = reader.use_check(:snapshot_id => FakeBroker::SNAPSHOT, :operation_id => SecureRandom.uuid,
                                 :selections => selections)
      assert_equal decision, checked["decision"]
    end
    error = assert_raises(PhComposerElements::Refusal) do
      reader.use_check(:snapshot_id => FakeBroker::LIBRARY, :operation_id => SecureRandom.uuid,
                       :selections => selections)
    end
    assert_equal "connection.changed", error.code
  end

  # PH-Composer loads one kind at a time; each kind's use-check is checked against its own snapshot,
  # even after the Library moved on and another kind was loaded from the newer one.
  def test_kinds_loaded_one_at_a_time_each_keep_the_snapshot_their_use_check_names
    connection = connect
    reader = PhComposerElements::Reader.new(connection, api)
    materials = reader.load(%w[materials])
    assert_same materials, reader.load(%w[materials]), "the unchanged manifest reuses that kind's snapshot"
    newer = "00000000-0000-4000-8000-000000000052"
    @broker.snapshot_id = newer
    glazings = reader.load(%w[glazings])
    assert_equal [[%w[materials], FakeBroker::SNAPSHOT], [%w[glazings], newer]],
                 [materials, glazings].map { |snapshot| [snapshot["rows"].keys, snapshot["snapshot"]["id"]] }
    selection = [{ "kind" => "materials", "record_id" => @broker.send(:row, 1)["record_id"], "record_revision" => 1 }]
    checked = reader.use_check(:snapshot_id => FakeBroker::SNAPSHOT, :operation_id => SecureRandom.uuid,
                               :selections => selection, :library_id => FakeBroker::LIBRARY)
    assert_equal "allowed", checked["decision"]
    stale = assert_raises(PhComposerElements::Refusal) do
      reader.use_check(:snapshot_id => newer, :operation_id => SecureRandom.uuid, :selections => selection)
    end
    assert_equal "connection.changed", stale.code, "materials were not loaded from the newer snapshot"
    error = assert_raises(PhComposerElements::Refusal) do
      reader.use_check(:snapshot_id => FakeBroker::SNAPSHOT, :operation_id => SecureRandom.uuid,
                       :selections => selection, :library_id => "another-library")
    end
    assert_equal "connection.changed", error.code
  end

  # Each open model loads on its own: an older snapshot's load finishing after a newer one must not
  # stop the newer catalog's use-check.
  def test_a_same_kind_load_finishing_out_of_order_keeps_both_snapshots_usable
    connection = connect
    reader = PhComposerElements::Reader.new(connection, api)
    newer = "00000000-0000-4000-8000-000000000052"
    @broker.snapshot_id = newer
    reader.load(%w[materials])
    @broker.snapshot_id = FakeBroker::SNAPSHOT
    reader.load(%w[materials])
    selection = [{ "kind" => "materials", "record_id" => @broker.send(:row, 1)["record_id"], "record_revision" => 1 }]
    [newer, FakeBroker::SNAPSHOT].each do |snapshot_id|
      checked = reader.use_check(:snapshot_id => snapshot_id, :operation_id => SecureRandom.uuid,
                                 :selections => selection, :library_id => FakeBroker::LIBRARY)
      assert_equal "allowed", checked["decision"], snapshot_id
    end
    reader.clear
    error = assert_raises(PhComposerElements::Refusal) do
      reader.use_check(:snapshot_id => newer, :operation_id => SecureRandom.uuid, :selections => selection)
    end
    assert_equal "connection.changed", error.code
  end

  def test_a_cancelled_load_stops_at_its_next_request_and_publishes_nothing
    connection = connect
    reader = PhComposerElements::Reader.new(connection, api)
    asked = 0
    error = assert_raises(PhComposerElements::Refusal) do
      reader.load(%w[materials], :cancelled => -> { (asked += 1) > 1 })
    end
    assert_equal "load.cancelled", error.code
    assert_nil reader.last
    assert_equal [0, nil], [@broker.requests.count { |request| request.path.include?("/snapshots/") },
                            connection.diagnostic]
  end

  # PH-Composer asks on the main thread and refuses an answer later than five seconds.
  def test_the_providers_use_answer_translates_the_selection_and_never_blocks_past_its_bound
    connection = connect
    reader = PhComposerElements::Reader.new(connection, api)
    reader.load(%w[materials])
    runtime = PhComposerElements::Runtime.new(:connection => connection, :reader => reader,
                                              :host => PhComposerElements::Host.new(:timer => false))
    record = @broker.send(:row, 1)["record_id"]
    selection = [{ "kind" => "materials", "library_id" => FakeBroker::LIBRARY, "record_id" => record,
                   "source_revision" => 1 }]
    assert_equal "allowed", runtime.authorize_use(FakeBroker::SNAPSHOT, selection)
    sent = @broker.requests.reverse.find { |request| request.path.end_with?("/use-check") }.json
    assert_equal [{ "kind" => "materials", "record_id" => record, "record_revision" => 1 }], sent["selections"]
    assert_match PhComposerElements::NativeApi::UUID, sent["operation_id"]

    @broker.use_decision = "reload_required"
    assert_equal "reload_required", runtime.authorize_use(FakeBroker::SNAPSHOT, selection)
    foreign = [selection.first.merge("library_id" => "another-library")]
    assert_equal "reload_required", runtime.authorize_use(FakeBroker::SNAPSHOT, foreign)
    assert_equal "reload_required", runtime.authorize_use(FakeBroker::SNAPSHOT, selection + foreign)

    @broker.override(%r{\APOST /libraries/.+/use-check\z}) do |_request, _query|
      sleep PhComposerElements::Runtime::USE_SECONDS + 1
      token_refusal(503, "library.unavailable")
    end
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_equal "unavailable", runtime.authorize_use(FakeBroker::SNAPSHOT, selection)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 4.5

    @broker.override(%r{\APOST /libraries/.+/use-check\z}) { |_request, _query| token_refusal(401, "auth.revoked") }
    assert_equal "reauthorization_required", runtime.authorize_use(FakeBroker::SNAPSHOT, selection)
  end

  def test_no_secret_reaches_any_surface_the_extension_writes
    connection = connect
    reader = PhComposerElements::Reader.new(connection, api)
    snapshot = reader.load(%w[materials])
    @now += 400
    connection.with_access { nil }
    errors = []
    @broker.override("POST /broker/token") do |_request, _query|
      FakeService.json(401, { "code" => "auth.revoked", "correlation_id" => "c", "message" => "m" })
    end
    @now += 400
    begin
      connection.with_access { nil }
    rescue StandardError => error
      errors << error
    end
    secrets = @broker.families.flat_map { |family| [family.access, family.refresh] } +
              @broker.requests.select { |request| request.path.end_with?("/broker/token") }
                     .flat_map { |request| request.json.values_at("code", "code_verifier", "refresh_token") }
    secrets = secrets.compact.uniq
    surfaces = [Sketchup.defaults_dump, UI.opened.inspect, @opened.inspect, connection.inspect,
                connection.status.inspect, connection.diagnostic.to_s, reader.inspect, snapshot.inspect, api.inspect,
                @settings.inspect] + errors.flat_map { |error| [error.message, error.inspect, error.full_message] }
    secrets.each do |secret|
      surfaces.each { |surface| refute_includes surface, secret }
    end
  end

  private

  def api
    @api ||= PhComposerElements::NativeApi.new(@broker.config, PhComposerElements::Http.new(@broker.config))
  end

  def build(client = api, host: nil)
    PhComposerElements::Connection.new(
      :config => @broker.config, :api => client, :settings => @settings, :host => host,
      :credentials => PhComposerElements::Credentials.new(@store, PROVIDER, :issuer => @broker.config.issuer),
      :changed => lambda {
        @changed_threads << Thread.current
        @changes += 1
        @on_change&.call
      }, :clock => -> { @now },
      :browser => ->(url) { @opened << url }
    )
  end

  # Connects through the real Host: SketchUp's timers are run by `drive`, the browser's consent by
  # the fake broker once the transaction exists.
  def connect(error: nil, connection: build)
    opened = @opened.length
    changes = @changes
    connection.connect
    assert_equal "authorizing", connection.status["state"]
    drive { consent_ready?(opened + 1) }
    consent = Thread.new { @broker.consent(:error => error) }
    drive { @changes > changes && connection.status["state"] != "authorizing" }
    value_within(consent)
    connection
  end

  def consent_ready?(count)
    @opened.length >= count
  end

  def refresh_count
    @broker.service.requests.size
  end

  def drive(seconds = 5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    until yield
      flunk "no result within #{seconds} s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      UI.run_timers
      sleep 0.01
    end
    UI.run_timers
  end

  # Runs SketchUp's timers for a while, for work whose end has no observable signal.
  def pump(seconds)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      UI.run_timers
      sleep 0.01
    end
  end

  # Nothing in the store can be sent: at most the no-credential marker of a refused connection.
  def assert_no_credential_stored
    refute @store.items.key?([PROVIDER, owed_key])
    connection_items.each_value { |value| assert_equal({ "v" => 1, "spent" => true }, JSON.parse(value)) }
  end

  # The connections' own items: the store less its pointer and owed revokes.
  def connection_items
    @store.items.reject do |(_provider, key), _value|
      key == PhComposerElements::Credentials::POINTER || key.start_with?(PhComposerElements::Credentials::OWED)
    end
  end

  def owed_key
    PhComposerElements::Credentials.new(@store, PROVIDER, :issuer => @broker.config.issuer).owed_key
  end

  def pointer
    PhComposerElements::Credentials.new(@store, PROVIDER, :issuer => @broker.config.issuer).pointer
  end

  def point(connection_id)
    @store.items[[PROVIDER, PhComposerElements::Credentials::POINTER]] =
      JSON.generate({ "v" => 1, "connection_id" => connection_id }).b
  end

  def token_refusal(status, code)
    FakeService.json(status, { "code" => code, "correlation_id" => "c", "message" => "m" })
  end

  def pass_through(request)
    @broker.send(:route_to, "#{request.method} #{request.path.delete_prefix('/api/native/v2').split('?').first}",
                 request, nil)
  end
end
