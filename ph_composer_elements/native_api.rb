# frozen_string_literal: true

require "json"
require "digest"
require "uri"
require_relative "refusal"
require_relative "mapping"
require_relative "http"
require_relative "secure"

module PhComposerElements
  # The service's native routes (`/api/native/v2`): the broker's transaction, token and revoke
  # routes and the Library reads. Every answer is checked against the published shape before any
  # field is used, and a refusal is raised as a ServiceRefusal carrying the service's code only.
  # Credentials go in as arguments and come back in Tokens; this class keeps none of them.
  class NativeApi
    KINDS = %w[materials frames glazings].freeze
    UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/.freeze
    PAIRING = /\A[A-Z2-9]{4}-[A-Z2-9]{4}\z/.freeze
    CURSOR = /\A[A-Za-z0-9._~-]{1,1024}\z/.freeze
    TIMESTAMP = /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,6})?(Z|[+-]\d{2}:\d{2})\z/.freeze
    VALID_FOR_MS = { "allowed" => 5_000, "reload_required" => 0 }.freeze
    TOKEN = /\A[A-Za-z0-9._~-]{16,512}\z/.freeze
    PAGE_BYTES = 32 * 1024 * 1024
    PAGE_LIMIT = 1_000

    # A non-success answer: the service's code (or `http.<status>` when it sent none), the
    # status, and Retry-After when present. Never the body.
    class ServiceRefusal < Refusal
      attr_reader :status, :retry_after

      def initialize(code, status, retry_after = nil)
        @status = status
        @retry_after = retry_after
        super(code)
      end
    end

    # A credential pair from the token route. `inspect` and `to_s` name only the public IDs.
    class Tokens
      attr_reader :access_token, :refresh_token, :expires_in, :connection_id, :library_id

      def initialize(access_token:, refresh_token:, expires_in:, connection_id:, library_id:)
        @access_token = access_token
        @refresh_token = refresh_token
        @expires_in = expires_in
        @connection_id = connection_id
        @library_id = library_id
        freeze
      end

      def inspect
        "#<#{self.class.name} connection=#{connection_id}>"
      end
      alias to_s inspect
    end

    def initialize(config, http)
      @config = config
      @http = http
    end

    def inspect
      "#<#{self.class.name}>"
    end
    alias to_s inspect

    # Starts a browser consent. Returns the URL to open (the configured origin plus the service's
    # path, never a host from the response) and the pairing code the consent page shows.
    def create_transaction(redirect_uri:, state:, challenge:, installation_label:)
      body = expect(@http.post("/broker/transactions",
                               { "client_id" => @config.client_id, "code_challenge" => challenge,
                                 "code_challenge_method" => "S256", "redirect_uri" => redirect_uri,
                                 "state" => state, "scope" => Config::SCOPE,
                                 "installation_label" => installation_label }), 201)
      pairing = body["pairing_display"]
      malformed! unless pairing.is_a?(String) && PAIRING.match?(pairing) && body["expires_at"].is_a?(String)
      { "launch_url" => @config.launch_url(body["launch_path"]), "pairing_display" => pairing }.freeze
    end

    def exchange(code:, verifier:, redirect_uri:)
      invalid! unless code.is_a?(String) && verifier.is_a?(String)
      tokens(@http.post("/broker/token", { "grant_type" => "authorization_code", "code" => code,
                                           "code_verifier" => verifier, "client_id" => @config.client_id,
                                           "redirect_uri" => redirect_uri }))
    end

    def refresh(refresh_token)
      invalid! unless token?(refresh_token)
      tokens(@http.post("/broker/token", { "grant_type" => "refresh_token", "refresh_token" => refresh_token,
                                           "client_id" => @config.client_id }))
    end

    # The service answers 200 for any well-formed request, known token or not.
    def revoke(token)
      invalid! unless token?(token)
      expect(@http.post("/broker/revoke", { "token" => token }), 200)
      true
    end

    def me(access)
      body = expect(@http.get("/me", :bearer => bearer(access)), 200)
      organization = body["organization"]
      library = body["library"]
      valid = uuid?(body["connection_id"]) && organization.is_a?(Hash) && uuid?(organization["id"]) &&
              label?(organization["name"]) && library.is_a?(Hash) && uuid?(library["id"]) &&
              library["label"].is_a?(String) && library["label"].length <= 200 && library["kinds"].is_a?(Array) &&
              %w[available paused gone].include?(body["fetch"])
      malformed! unless valid

      { "connection_id" => body["connection_id"], "organization_name" => organization["name"],
        "library_id" => library["id"], "library_label" => library["label"],
        "kinds" => library["kinds"] & KINDS, "fetch" => body["fetch"] }.freeze
    end

    # The current snapshot's manifest, or `:unchanged` when `etag` still names it.
    def manifest(access, library_id, etag: nil)
      headers = etag ? { "If-None-Match" => etag } : {}
      response = @http.get("/libraries/#{segment(library_id)}/manifest", :bearer => bearer(access), :headers => headers)
      return :unchanged if etag && response.status == 304

      body = expect(response, 200)
      kinds = body["kinds"]
      valid = body["api_schema_version"] == 2 && uuid?(body["snapshot_id"]) && count?(body["library_revision"], 0) &&
              count?(body["projection_schema_version"], 1) && kinds.is_a?(Hash) && response.etag &&
              kinds.all? { |kind, summary| KINDS.include?(kind) && summary?(summary) }
      malformed! unless valid

      { "snapshot_id" => body["snapshot_id"], "library_revision" => body["library_revision"],
        "projection_schema_version" => body["projection_schema_version"],
        "kinds" => kinds, "etag" => response.etag }.freeze
    end

    # One page of a snapshot's kind; an empty cursor is the first page.
    def page(access, library_id, snapshot_id, kind, cursor: nil, limit: PAGE_LIMIT)
      invalid! unless KINDS.include?(kind) && (cursor.nil? || cursor == "" || CURSOR.match?(cursor)) &&
                      limit.is_a?(Integer) && limit.between?(1, PAGE_LIMIT)
      query = URI.encode_www_form("cursor" => cursor.to_s, "limit" => limit)
      path = "/libraries/#{segment(library_id)}/snapshots/#{segment(snapshot_id)}/#{kind}?#{query}"
      body = expect(@http.get(path, :bearer => bearer(access), :max_bytes => PAGE_BYTES), 200)
      rows = body["rows"]
      following = body["next_cursor"]
      valid = body["snapshot_id"] == snapshot_id && body["kind"] == kind &&
              body["wire_schema_version"] == Mapping::SERVICE_WIRE_VERSION &&
              rows.is_a?(Array) && rows.length <= limit && rows.all? { |row| row?(row) } &&
              (following.nil? || (following.is_a?(String) && CURSOR.match?(following)))
      malformed! unless valid

      { "wire_schema_version" => body["wire_schema_version"], "rows" => rows, "next_cursor" => following }.freeze
    end

    # The service's answer must name the digest this connection computes for the same selection;
    # anything else is not an answer to this question.
    def use_check(access, library_id, connection_id:, snapshot_id:, operation_id:, selections:)
      invalid! unless uuid?(connection_id) && uuid?(snapshot_id) && uuid?(operation_id) && selections?(selections)
      expected = NativeApi.use_check_digest(:connection_id => connection_id, :snapshot_id => snapshot_id,
                                            :selections => selections)
      payload = { "snapshot_id" => snapshot_id, "operation_id" => operation_id, "selections" => selections }
      body = expect(@http.post("/libraries/#{segment(library_id)}/use-check", payload, :bearer => bearer(access)),
                    200)
      valid = VALID_FOR_MS.key?(body["decision"]) && Secure.equal?(body["digest"], expected) &&
              body["checked_at"].is_a?(String) && TIMESTAMP.match?(body["checked_at"]) &&
              body["valid_for_ms"] == VALID_FOR_MS[body["decision"]]
      malformed! unless valid

      { "decision" => body["decision"], "checked_at" => body["checked_at"],
        "valid_for_ms" => body["valid_for_ms"] }.freeze
    end

    # SHA-256 of the compact, key-sorted JSON of {connection_id, selections, snapshot_id}, the
    # selections sorted by (kind, record_id): the service's canonical form.
    def self.use_check_digest(connection_id:, snapshot_id:, selections:)
      sorted = selections.map do |selection|
        { "kind" => selection.fetch("kind"), "record_id" => selection.fetch("record_id"),
          "record_revision" => selection.fetch("record_revision") }
      end
      sorted = sorted.sort_by { |selection| [selection["kind"], selection["record_id"]] }
      canonical = { "connection_id" => connection_id, "selections" => sorted, "snapshot_id" => snapshot_id }
      Digest::SHA256.hexdigest(JSON.generate(canonical))
    end

    private

    def expect(response, status)
      return response.body if response.status == status && response.body.is_a?(Hash)

      if response.ok? || response.status == 304
        malformed!
      end
      raise ServiceRefusal.new(response.error_code || "http.#{response.status}", response.status,
                               response.retry_after)
    end

    # A token-route failure from the edge (a 5xx the service did not write as its own retryable
    # refusal) may have followed a rotation, so it is Lost: the presented credential is spent.
    def tokens(response)
      if response.status >= 500 && response.error_code != "auth.provider_unavailable"
        raise Http::Lost.new("network.lost", "The PH-Elements answer did not arrive."), :cause => nil
      end

      body = expect(response, 200)
      valid = token?(body["access_token"]) && token?(body["refresh_token"]) && body["token_type"] == "Bearer" &&
              count?(body["expires_in"], 1) && uuid?(body["connection_id"]) && uuid?(body["library_id"]) &&
              body["iss"] == @config.issuer
      malformed! unless valid

      Tokens.new(:access_token => body["access_token"], :refresh_token => body["refresh_token"],
                 :expires_in => body["expires_in"], :connection_id => body["connection_id"],
                 :library_id => body["library_id"])
    end

    def bearer(value)
      invalid! unless token?(value)
      value
    end

    def selections?(selections)
      return false unless selections.is_a?(Array) && selections.length.between?(1, 500)

      keys = selections.map do |selection|
        return false unless selection.is_a?(Hash) && selection.keys.sort == %w[kind record_id record_revision] &&
                            KINDS.include?(selection["kind"]) && uuid?(selection["record_id"]) &&
                            count?(selection["record_revision"], 1)

        [selection["kind"], selection["record_id"]]
      end
      keys.uniq.length == keys.length
    end

    def segment(value)
      invalid! unless uuid?(value)
      value
    end

    def uuid?(value)
      value.is_a?(String) && UUID.match?(value)
    end

    def token?(value)
      value.is_a?(String) && TOKEN.match?(value)
    end

    def label?(value)
      value.is_a?(String) && !value.strip.empty? && value.length <= 200
    end

    def count?(value, minimum)
      value.is_a?(Integer) && value >= minimum
    end

    def summary?(summary)
      summary.is_a?(Hash) && count?(summary["count"], 0) && count?(summary["bytes"], 0) &&
        summary["wire_schema_version"] == Mapping::SERVICE_WIRE_VERSION
    end

    def row?(row)
      row.is_a?(Hash) && uuid?(row["record_id"]) && count?(row["record_revision"], 1) && row["wire"].is_a?(Hash)
    end

    # A caller's argument that cannot be sent; nothing was sent.
    def invalid!
      raise Refusal.new("request.invalid", "The PH-Elements request is not valid."), :cause => nil
    end

    # A success whose body is not the published shape. For the token route this happens after the
    # service acted, so it is `Lost`: the presented one-time credential is spent.
    def malformed!
      raise Http::Lost.new("network.response_invalid", "The PH-Elements answer was not understood."), :cause => nil
    end
  end
end
