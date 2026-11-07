# frozen_string_literal: true

require "securerandom"
require_relative "fake_service"

# The service side of the native routes, in memory, behind FakeService: transactions, a consent
# step the test drives, S256 exchange, rotating refresh with reuse revocation, revoke, and the
# Library reads over a synthetic snapshot. It follows the published shapes and codes; a test
# overrides any route with `override`.
class FakeBroker
  LIBRARY = "00000000-0000-4000-8000-00000000000a"
  SNAPSHOT = "00000000-0000-4000-8000-000000000051"
  Family = Struct.new(:connection_id, :generation, :access, :refresh, :revoked, keyword_init: true)

  attr_reader :service, :families, :revoked_tokens
  # `snapshot_id` is the current snapshot; a test that changes the Library sets a new one.
  attr_accessor :fetch, :rows, :use_decision, :snapshot_id

  def initialize
    @mutex = Mutex.new
    @transactions = {}
    @codes = {}
    @families = []
    @consumed = {}
    @revoked_tokens = []
    @overrides = {}
    @fetch = "available"
    @use_decision = "allowed"
    @snapshot_id = SNAPSHOT
    @rows = { "materials" => (1..3).map { |n| row(n) }, "frames" => [], "glazings" => [row(9, "glazings")] }
    @service = FakeService.new { |request| answer(request) }
  end

  def config
    service.config
  end

  def issuer
    "#{service.origin}/api/native/v2/broker"
  end

  def close
    service.close
  end

  # `path` is the route without the native prefix and query, e.g. "POST /broker/token".
  def override(route, &block)
    @overrides[route] = block
  end

  # The browser's part: consent on the last transaction, then the redirect to the loopback.
  def consent(error: nil, code: nil)
    transaction = @mutex.synchronize { @transactions.values.last }
    code ||= "ac.#{SecureRandom.hex(16)}"
    @mutex.synchronize { @codes[code] = transaction } unless error
    values = { "state" => transaction["state"], "iss" => issuer }
    values = values.merge(error ? { "error" => error } : { "code" => code })
    uri = URI("#{transaction['redirect_uri']}?#{URI.encode_www_form(values)}")
    Net::HTTP.start(uri.host, uri.port) { |http| http.get(uri.request_uri) }.code
  end

  def live
    @mutex.synchronize { @families.reject(&:revoked) }
  end

  def requests
    service.recorded
  end

  private

  def answer(request)
    path, query = request.path.delete_prefix("/api/native/v2").split("?", 2)
    route = "#{request.method} #{path}"
    override = @overrides.find { |pattern, _| pattern.is_a?(Regexp) ? pattern.match?(route) : pattern == route }
    return override[1].call(request, query) if override

    @mutex.synchronize { route_to(route, request, query) }
  end

  def route_to(route, request, query)
    case route
    when "POST /broker/transactions" then transaction(request.json)
    when "POST /broker/token" then token(request.json)
    when "POST /broker/revoke" then revoke(request.json["token"])
    when "GET /me" then authorized(request) { |family| me(family) }
    when %r{\AGET /libraries/#{LIBRARY}/manifest\z} then authorized(request) { manifest(request) }
    when %r{\AGET /libraries/#{LIBRARY}/snapshots/#{snapshot_id}/(\w+)\z}
      kind = Regexp.last_match(1)
      authorized(request) { page(kind, query) }
    when "POST /libraries/#{LIBRARY}/use-check" then authorized(request) { |family| use_check(family, request.json) }
    else FakeService.json(404, error("library.not_found"))
    end
  end

  def error(code)
    { "code" => code, "correlation_id" => "synthetic", "message" => "synthetic refusal" }
  end

  def transaction(body)
    handle = "lh.#{SecureRandom.hex(8)}"
    @transactions[handle] = body
    FakeService.json(201, { "launch_path" => "/connect/#{handle}", "pairing_display" => "ABCD-EF23",
                            "expires_at" => "2026-11-02T00:02:00Z" })
  end

  def token(body)
    return FakeService.json(400, error("broker.client_invalid")) unless body["client_id"] == "ph-composer-elements"

    case body["grant_type"]
    when "authorization_code"
      transaction = @codes.delete(body["code"])
      return FakeService.json(400, error("broker.code_invalid")) unless transaction

      challenge = PhComposerElements::Pkce.challenge(body["code_verifier"].to_s)
      unless challenge == transaction["code_challenge"] && body["redirect_uri"] == transaction["redirect_uri"]
        return FakeService.json(400, error("broker.pkce_invalid"))
      end

      family = Family.new(:connection_id => SecureRandom.uuid, :generation => 0, :revoked => false)
      @families << family
      issue(family)
    when "refresh_token"
      family = @families.find { |candidate| candidate.refresh == body["refresh_token"] }
      reused = @consumed[body["refresh_token"]]
      if reused
        reused.revoked = true
        return FakeService.json(401, error("auth.revoked"))
      end
      return FakeService.json(401, error("auth.invalid_token")) unless family
      return FakeService.json(401, error("auth.revoked")) if family.revoked

      @consumed[family.refresh] = family
      issue(family)
    end
  end

  def issue(family)
    family.generation += 1
    family.access = "at.#{SecureRandom.hex(16)}"
    family.refresh = "rt.#{SecureRandom.hex(16)}"
    FakeService.json(200, { "access_token" => family.access, "refresh_token" => family.refresh,
                            "token_type" => "Bearer", "expires_in" => 300, "connection_id" => family.connection_id,
                            "library_id" => LIBRARY, "iss" => issuer })
  end

  def revoke(token)
    @revoked_tokens << token
    family = @families.find { |candidate| [candidate.access, candidate.refresh].include?(token) } ||
             @consumed[token]
    family.revoked = true if family
    FakeService.json(200, {})
  end

  def authorized(request)
    bearer = request.headers["authorization"].to_s.delete_prefix("Bearer ")
    family = @families.find { |candidate| candidate.access == bearer }
    return FakeService.json(401, error("auth.invalid_token")) unless family
    return FakeService.json(401, error("auth.revoked")) if family.revoked
    return FakeService.json(403, error("library.paused")) if @fetch == "paused" && !request.path.end_with?("/me")

    yield family
  end

  def me(family)
    FakeService.json(200, { "connection_id" => family.connection_id, "user_display" => "Bob Reader",
                            "organization" => { "id" => SecureRandom.uuid, "name" => "Synthetic Firm" },
                            "library" => { "id" => LIBRARY, "label" => "Synthetic Library",
                                           "kinds" => %w[materials frames glazings] }, "fetch" => @fetch })
  end

  def manifest(request)
    etag = %("#{snapshot_id}-#{@rows.values.flatten.length}")
    return [304, { "ETag" => etag }, ""] if request.headers["if-none-match"] == etag

    kinds = @rows.to_h { |kind, rows| [kind, { "wire_schema_version" => 2, "count" => rows.length, "bytes" => 1 }] }
    FakeService.json(200, { "api_schema_version" => 2, "projection_schema_version" => 2, "snapshot_id" => snapshot_id,
                            "library_revision" => 3, "created_at" => "2026-11-02T00:00:00Z", "kinds" => kinds },
                     "ETag" => etag)
  end

  # The decision the test chose, for the published digest of what was asked.
  def use_check(family, body)
    digest = PhComposerElements::NativeApi.use_check_digest(:connection_id => family.connection_id,
                                                            :snapshot_id => body["snapshot_id"],
                                                            :selections => body["selections"])
    FakeService.json(200, { "decision" => use_decision, "digest" => digest, "checked_at" => "2026-11-02T00:00:00Z",
                            "valid_for_ms" => use_decision == "allowed" ? 5000 : 0 })
  end

  # Two rows a page, cursors naming the offset.
  def page(kind, query)
    values = URI.decode_www_form(query.to_s).to_h
    offset = values["cursor"].to_s.empty? ? 0 : values["cursor"].delete_prefix("cu.k.").to_i
    rows = @rows.fetch(kind)
    following = offset + 2 < rows.length ? "cu.k.#{offset + 2}" : nil
    FakeService.json(200, { "snapshot_id" => snapshot_id, "kind" => kind, "wire_schema_version" => 2,
                            "rows" => rows[offset, 2] || [], "next_cursor" => following })
  end

  # A version 2 row: every property present, as the service writes it.
  def row(number, kind = "materials", **values)
    id = format("00000000-0000-4000-8000-%012d", number)
    wire = { "id" => id, "name" => "Synthetic #{number}", "comments" => "", "source" => "", "color" => "#ffffff",
             "external_links" => [] }.merge(KIND_FIELDS.fetch(kind)).merge(values.transform_keys(&:to_s))
    { "record_id" => id, "record_revision" => number, "wire" => wire }
  end

  KIND_FIELDS = {
    "materials" => { "material_type" => "insulation", "conductivity_w_mk" => 0.04, "density_kg_m3" => 30.0,
                     "specific_heat_j_kgk" => 1000.0, "emissivity" => nil, "air_permeance_l_s_m2_at_75pa" => nil,
                     "vapor_diffusion_resistance_mu" => nil, "vapor_sd_equivalent_m" => nil },
    "frames" => { "manufacturer" => "", "brand" => "", "prefix" => "", "use" => "", "operation" => "",
                  "location" => "", "mull_type" => "", "material" => "", "suffix" => "", "width_m" => 0.1,
                  "uf_w_m2k" => 0.9, "psi_g_w_mk" => 0.03, "psi_install_w_mk" => nil },
    "glazings" => { "manufacturer" => "", "brand" => "", "suffix" => "", "ug_w_m2k" => 0.6, "g_value" => 0.5 }
  }.freeze
end
