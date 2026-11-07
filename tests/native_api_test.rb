# frozen_string_literal: true

require_relative "test_helper"
require_relative "support/fake_service"
require_relative "../ph_composer_elements/native_api"
require_relative "../ph_composer_elements/pkce"

class NativeApiTest < ConnectorTest
  LIBRARY = "00000000-0000-4000-8000-00000000000a"
  CONNECTION = "00000000-0000-4000-8000-00000000000c"
  SNAPSHOT = "00000000-0000-4000-8000-000000000051"
  ACCESS = "at.synthetic-access-0000000000"
  REFRESH = "rt.synthetic-refresh-000000000"

  def setup
    @service = FakeService.new { |_request| FakeService.json(500, {}) }
    @api = PhComposerElements::NativeApi.new(@service.config, PhComposerElements::Http.new(@service.config))
  end

  def teardown
    @service.close
    assert_empty @service.recorded_errors
    super
  end

  def test_s256_challenge_matches_rfc_7636_appendix_b
    assert_equal "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
                 PhComposerElements::Pkce.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
    pkce = PhComposerElements::Pkce.new
    assert_match(/\A[A-Za-z0-9_-]{43,128}\z/, pkce.verifier)
    assert_match(/\A[A-Za-z0-9_-]{22,128}\z/, pkce.state)
    refute_includes pkce.inspect, pkce.verifier
  end

  def test_a_transaction_sends_the_public_client_and_s256_and_opens_only_the_configured_origin
    @service.handler = lambda do |_request|
      FakeService.json(201, { "launch_path" => "/connect/lh.handle", "pairing_display" => "ABCD-EF23",
                              "expires_at" => "2026-11-02T00:02:00Z" })
    end
    started = @api.create_transaction(:redirect_uri => "http://127.0.0.1:1/ph-elements/callback",
                                      :state => "s" * 43, :challenge => "c" * 43, :installation_label => "SketchUp")
    assert_equal "#{@service.origin}/connect/lh.handle", started["launch_url"]
    sent = @service.recorded.first
    assert_equal "/api/native/v2/broker/transactions", sent.path
    assert_equal({ "client_id" => "ph-composer-elements", "code_challenge" => "c" * 43,
                   "code_challenge_method" => "S256", "redirect_uri" => "http://127.0.0.1:1/ph-elements/callback",
                   "state" => "s" * 43, "scope" => "library.read", "installation_label" => "SketchUp" }, sent.json)
    assert_nil sent.headers["authorization"]

    @service.handler = lambda do |_request|
      FakeService.json(201, { "launch_path" => "https://evil.example/connect/x", "pairing_display" => "ABCD-EF23",
                              "expires_at" => "2026-11-02T00:02:00Z" })
    end
    assert_raises(PhComposerElements::Refusal) do
      @api.create_transaction(:redirect_uri => "x", :state => "s", :challenge => "c", :installation_label => "")
    end
  end

  def test_exchange_returns_tokens_that_never_print
    @service.handler = ->(_request) { FakeService.json(200, tokens_body) }
    tokens = @api.exchange(:code => "code", :verifier => "verifier", :redirect_uri => "http://127.0.0.1:1/cb")
    assert_equal [ACCESS, REFRESH, CONNECTION, LIBRARY],
                 [tokens.access_token, tokens.refresh_token, tokens.connection_id, tokens.library_id]
    [tokens.inspect, tokens.to_s, [tokens].inspect].each do |text|
      refute_includes text, ACCESS
      refute_includes text, REFRESH
    end
    assert_equal({ "grant_type" => "authorization_code", "code" => "code", "code_verifier" => "verifier",
                   "client_id" => "ph-composer-elements", "redirect_uri" => "http://127.0.0.1:1/cb" },
                 @service.recorded.first.json)
  end

  def test_a_token_answer_from_another_issuer_or_shape_is_lost_not_trusted
    [{ "iss" => "https://elements.bldgtyp.com/api/native/v2/broker" }, { "token_type" => "MAC" },
     { "access_token" => "short" }, { "connection_id" => "Firm A" }, { "expires_in" => 0 }].each do |change|
      @service.handler = ->(_request) { FakeService.json(200, tokens_body.merge(change)) }
      error = assert_raises(PhComposerElements::Http::Lost) { @api.refresh(REFRESH) }
      assert_equal "network.response_invalid", error.code
    end
  end

  def test_a_refusal_carries_the_service_code_and_status_never_the_body
    @service.handler = lambda do |_request|
      FakeService.json(429, { "code" => "broker.rate_limited", "correlation_id" => "c",
                              "message" => "secret detail #{REFRESH}" }, "Retry-After" => "30")
    end
    error = assert_raises(PhComposerElements::NativeApi::ServiceRefusal) { @api.refresh(REFRESH) }
    assert_equal ["broker.rate_limited", 429, 30], [error.code, error.status, error.retry_after]
    [error.message, error.inspect, error.full_message].each { |text| refute_includes text, REFRESH }

    @service.handler = ->(_request) { [502, { "Content-Type" => "text/html" }, "<html>proxy</html>"] }
    assert_equal "http.502", assert_raises(PhComposerElements::NativeApi::ServiceRefusal) { @api.me(ACCESS) }.code
  end

  def test_library_reads_send_the_bearer_only
    @service.handler = ->(_request) { FakeService.json(200, me_body) }
    me = @api.me(ACCESS)
    assert_equal ["Firm A", "available", %w[materials frames glazings]],
                 me.values_at("organization_name", "fetch", "kinds")
    sent = @service.recorded.first
    assert_equal "Bearer #{ACCESS}", sent.headers["authorization"]
    assert_equal "identity", sent.headers["accept-encoding"]
  end

  def test_a_new_library_with_no_label_and_revision_zero_is_read
    @service.handler = lambda do |_request|
      FakeService.json(200, me_body.merge("library" => me_body["library"].merge("label" => "")))
    end
    assert_equal "", @api.me(ACCESS)["library_label"]
    @service.handler = ->(_request) {
      FakeService.json(200, manifest_body.merge("library_revision" => 0), "ETag" => '"m"')
    }
    assert_equal 0, @api.manifest(ACCESS, LIBRARY)["library_revision"]
  end

  def test_an_edge_failure_on_the_token_route_spends_the_credential
    [[502, nil], [504, nil], [500, "internal"]].each do |status, code|
      body = code ? { "code" => code, "correlation_id" => "c", "message" => "m" } : "<html>gateway</html>"
      @service.handler = ->(_request) { [status, { "Content-Type" => code ? "application/json" : "text/html" }, body] }
      assert_equal "network.lost", assert_raises(PhComposerElements::Http::Lost) { @api.refresh(REFRESH) }.code
    end
    @service.handler = lambda do |_request|
      FakeService.json(503, { "code" => "auth.provider_unavailable", "correlation_id" => "c", "message" => "m" })
    end
    error = assert_raises(PhComposerElements::NativeApi::ServiceRefusal) { @api.refresh(REFRESH) }
    assert_equal "auth.provider_unavailable", error.code
  end

  def test_arguments_are_checked_before_anything_is_sent
    selection = { "kind" => "materials", "record_id" => uuid(3), "record_revision" => 1 }
    [-> { @api.me("#{ACCESS}\r\nX-Injected: 1") },
     -> { @api.refresh("short") },
     -> { @api.page(ACCESS, LIBRARY, SNAPSHOT, "frames", :limit => 0) },
     -> { @api.page(ACCESS, LIBRARY, SNAPSHOT, "frames", :limit => "2") },
     -> { use_check([selection, selection]) },
     -> { use_check([selection.merge("record_revision" => 0)]) },
     -> { use_check([selection.merge("extra" => 1)]) },
     -> { use_check([]) }].each do |call|
      assert_equal "request.invalid", assert_raises(PhComposerElements::Refusal, &call).code
    end
    assert_empty @service.recorded
  end

  def test_a_loopback_origin_never_uses_a_proxy
    previous = ENV.to_h.slice("http_proxy", "HTTP_PROXY")
    ENV["http_proxy"] = ENV["HTTP_PROXY"] = "http://127.0.0.1:9"
    @service.handler = ->(_request) { FakeService.json(200, me_body) }
    assert_equal "Firm A", @api.me(ACCESS)["organization_name"]
  ensure
    %w[http_proxy HTTP_PROXY].each { |name| ENV[name] = previous[name] }
  end

  def test_manifest_sends_if_none_match_and_reports_unchanged_on_304
    @service.handler = ->(_request) { FakeService.json(200, manifest_body, "ETag" => '"m1"') }
    manifest = @api.manifest(ACCESS, LIBRARY)
    assert_equal [SNAPSHOT, '"m1"'], manifest.values_at("snapshot_id", "etag")
    @service.handler = ->(_request) { [304, { "ETag" => '"m1"' }, ""] }
    assert_equal :unchanged, @api.manifest(ACCESS, LIBRARY, :etag => '"m1"')
    assert_equal '"m1"', @service.recorded.last.headers["if-none-match"]

    @service.handler = ->(_request) { FakeService.json(200, manifest_body) }
    assert_lost { @api.manifest(ACCESS, LIBRARY) }
    # A version 1 service, or a kind in another row version, is not one this connector maps.
    [{ "api_schema_version" => 1 },
     { "kinds" => { "materials" => { "wire_schema_version" => 1, "count" => 2, "bytes" => 100 } } }].each do |change|
      @service.handler = ->(_request) { FakeService.json(200, manifest_body.merge(change), "ETag" => '"m2"') }
      assert_lost { @api.manifest(ACCESS, LIBRARY) }
    end
    assert_raises(PhComposerElements::Refusal) { @api.manifest(ACCESS, "../../broker/token") }
  end

  def test_pages_pass_the_cursor_opaquely_and_check_every_row
    @service.handler = lambda do |_request|
      FakeService.json(200, { "snapshot_id" => SNAPSHOT, "kind" => "frames", "wire_schema_version" => 2,
                              "rows" => [row(1)], "next_cursor" => "cu.k1.r.mac" })
    end
    page = @api.page(ACCESS, LIBRARY, SNAPSHOT, "frames", :cursor => "cu.k1.prev.mac", :limit => 2)
    assert_equal "cu.k1.r.mac", page["next_cursor"]
    assert_equal "/api/native/v2/libraries/#{LIBRARY}/snapshots/#{SNAPSHOT}/frames?cursor=cu.k1.prev.mac&limit=2",
                 @service.recorded.first.path

    [{ "kind" => "materials" }, { "snapshot_id" => LIBRARY }, { "rows" => [row(1), row(2), row(3)] },
     { "rows" => [row(1).merge("record_revision" => 0)] }, { "next_cursor" => "bad cursor" }].each do |change|
      @service.handler = lambda do |_request|
        FakeService.json(200, { "snapshot_id" => SNAPSHOT, "kind" => "frames", "wire_schema_version" => 2,
                                "rows" => [row(1)], "next_cursor" => nil }.merge(change))
      end
      assert_lost { @api.page(ACCESS, LIBRARY, SNAPSHOT, "frames", :limit => 2) }
    end
    assert_raises(PhComposerElements::Refusal) { @api.page(ACCESS, LIBRARY, SNAPSHOT, "walls") }

    @service.handler = lambda do |_request|
      FakeService.json(200, { "snapshot_id" => SNAPSHOT, "kind" => "frames", "wire_schema_version" => 2,
                              "rows" => [], "next_cursor" => nil })
    end
    @api.page(ACCESS, LIBRARY, SNAPSHOT, "frames", :cursor => "")
    @api.page(ACCESS, LIBRARY, SNAPSHOT, "frames")
    paths = @service.recorded.map(&:path).last(2)
    assert_equal 1, paths.uniq.length
    assert_includes paths.first, "cursor=&limit=1000"
  end

  def test_the_use_check_digest_matches_the_services_fixed_vector
    digest = PhComposerElements::NativeApi.use_check_digest(
      :connection_id => uuid(5), :snapshot_id => uuid(1),
      :selections => [{ "kind" => "frames", "record_id" => uuid(4), "record_revision" => 2 },
                      { "kind" => "materials", "record_id" => uuid(3), "record_revision" => 1 }]
    )
    assert_equal "54afc2359c98ab456099974354b997e2211f74325650dbcd5c357daacf04436e", digest
  end

  def test_a_use_check_answer_must_name_this_selections_digest
    selections = [{ "kind" => "materials", "record_id" => uuid(3), "record_revision" => 1 }]
    digest = PhComposerElements::NativeApi.use_check_digest(:connection_id => CONNECTION, :snapshot_id => SNAPSHOT,
                                                            :selections => selections)
    @service.handler = lambda do |_request|
      FakeService.json(200, { "decision" => "allowed", "digest" => digest, "checked_at" => "2026-11-02T00:00:00Z",
                              "valid_for_ms" => 5000 })
    end
    checked = @api.use_check(ACCESS, LIBRARY, :connection_id => CONNECTION, :snapshot_id => SNAPSHOT,
                                              :operation_id => uuid(9), :selections => selections)
    assert_equal ["allowed", 5000], checked.values_at("decision", "valid_for_ms")
    assert_equal({ "snapshot_id" => SNAPSHOT, "operation_id" => uuid(9), "selections" => selections },
                 @service.recorded.first.json)

    [{ "digest" => "0" * 64 }, { "checked_at" => "not-a-time" }, { "valid_for_ms" => 86_400_000 },
     { "decision" => "reload_required" }, { "decision" => "reauthorization_required" }].each do |change|
      @service.handler = lambda do |_request|
        FakeService.json(200, { "decision" => "allowed", "digest" => digest, "checked_at" => "2026-11-02T00:00:00Z",
                                "valid_for_ms" => 5000 }.merge(change))
      end
      assert_lost { use_check(selections) }
    end
    @service.handler = lambda do |_request|
      FakeService.json(200, { "decision" => "reload_required", "digest" => digest,
                              "checked_at" => "2026-11-02T00:00:00.123456+00:00", "valid_for_ms" => 0 })
    end
    assert_equal "reload_required", use_check(selections)["decision"]
  end

  def test_network_failures_split_by_whether_the_request_left
    closed = TCPServer.new("127.0.0.1", 0)
    port = closed.addr[1]
    closed.close
    config = PhComposerElements::Config.new(:origin => "http://127.0.0.1:#{port}", :development => true)
    api = PhComposerElements::NativeApi.new(config, PhComposerElements::Http.new(config))
    assert_equal "network.unsent", assert_raises(PhComposerElements::Http::Unsent) { api.refresh(REFRESH) }.code

    @service.handler = ->(_request) { [:hang, {}, ""] }
    slow = PhComposerElements::NativeApi.new(@service.config,
                                             PhComposerElements::Http.new(@service.config, :read_timeout => 0.3))
    assert_equal "network.lost", assert_raises(PhComposerElements::Http::Lost) { slow.refresh(REFRESH) }.code

    @service.handler = ->(_request) { [:close, {}, ""] }
    assert_lost { @api.refresh(REFRESH) }
  end

  def test_the_whole_exchange_has_a_deadline_headers_included
    @service.handler = ->(_request) { [:drip, {}, ""] }
    bounded = PhComposerElements::NativeApi.new(@service.config,
                                                PhComposerElements::Http.new(@service.config, :total => 0.5))
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_lost { bounded.revoke(REFRESH) }
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2

    @service.handler = lambda do |_request|
      sleep 0.3
      FakeService.json(200, {})
    end
    late = PhComposerElements::NativeApi.new(@service.config,
                                             PhComposerElements::Http.new(@service.config, :total => 0.1))
    assert_lost { late.revoke(REFRESH) }
  end

  def test_responses_are_bounded_before_parsing_and_never_decoded
    @service.handler = ->(_request) { FakeService.json(200, { "pad" => "x" * 70_000 }) }
    assert_lost { @api.me(ACCESS) }
    @service.handler = ->(_request) { FakeService.json(200, me_body, "Content-Encoding" => "gzip") }
    assert_lost { @api.me(ACCESS) }
    @service.handler = ->(_request) { [200, { "Content-Type" => "application/json" }, "{not json"] }
    assert_lost { @api.me(ACCESS) }
    @service.handler = ->(_request) { FakeService.json(200, "[" * 100 + "]" * 100) }
    assert_lost { @api.me(ACCESS) }
  end

  def test_malformed_response_headers_are_lost
    [{ "Content-Length" => "bad" }, { "Content-Range" => "bytes x" }].each do |header|
      @service.handler = ->(_request) { [:raw, header, "{}"] }
      assert_lost { @api.refresh(REFRESH) }
    end
  end

  def test_a_streamed_answer_is_cut_off_at_the_bound
    @service.handler = lambda do |_request|
      FakeService.json(200, JSON.generate({ "pad" => "x" * 70_000 }), "Transfer-Encoding" => "chunked")
    end
    assert_lost { @api.me(ACCESS) }
    @service.handler = ->(_request) { FakeService.json(200, me_body, "Transfer-Encoding" => "chunked") }
    assert_equal "Firm A", @api.me(ACCESS)["organization_name"]
  end

  def test_tls_verifies_the_certificate
    service = FakeService.new(:tls => true) { |_request| FakeService.json(200, me_body) }
    untrusted = PhComposerElements::NativeApi.new(service.config, PhComposerElements::Http.new(service.config))
    assert_raises(PhComposerElements::Http::Unsent) { untrusted.me(ACCESS) }
    Dir.mktmpdir do |dir|
      ca = File.join(dir, "ca.pem")
      File.write(ca, service.ca_pem)
      trusted = PhComposerElements::NativeApi.new(service.config,
                                                  PhComposerElements::Http.new(service.config, :ca_file => ca))
      assert_equal "Firm A", trusted.me(ACCESS)["organization_name"]
    end
  ensure
    service&.close
  end

  private

  def assert_lost(&block)
    error = assert_raises(PhComposerElements::Http::Lost, &block)
    assert_includes %w[network.lost network.response_invalid], error.code
  end

  def use_check(selections)
    @api.use_check(ACCESS, LIBRARY, :connection_id => CONNECTION, :snapshot_id => SNAPSHOT,
                                    :operation_id => uuid(9), :selections => selections)
  end

  def uuid(number)
    format("00000000-0000-0000-0000-%012x", number)
  end

  def row(number)
    { "record_id" => uuid(number), "record_revision" => 1, "wire" => { "id" => uuid(number), "name" => "Frame" } }
  end

  def tokens_body
    { "access_token" => ACCESS, "refresh_token" => REFRESH, "token_type" => "Bearer", "expires_in" => 300,
      "connection_id" => CONNECTION, "library_id" => LIBRARY, "iss" => "#{@service.origin}/api/native/v2/broker" }
  end

  def me_body
    { "connection_id" => CONNECTION, "user_display" => "Bob", "organization" => { "id" => uuid(7), "name" => "Firm A" },
      "library" => { "id" => LIBRARY, "label" => "Firm A Library", "kinds" => %w[materials frames glazings] },
      "fetch" => "available" }
  end

  def manifest_body
    { "api_schema_version" => 2, "projection_schema_version" => 2, "snapshot_id" => SNAPSHOT,
      "library_revision" => 4, "created_at" => "2026-11-02T00:00:00Z",
      "kinds" => { "materials" => { "wire_schema_version" => 2, "count" => 2, "bytes" => 100 } } }
  end
end
