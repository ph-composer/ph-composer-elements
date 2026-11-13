# frozen_string_literal: true

# Host-run helpers for PH-Composer case LH1 and its follow-ups, loaded into a running SketchUp
# through PH-Composer's development host bridge:
#
#   uv run tools/hostkit/host_bridge.py eval "load '<this file>'; PhElementsHost.connections"
#
# Development only; never part of the RBZ. Every reader returns statuses, codes and values, never a
# credential. Written from the 2026-11-03 06.8 runs (README.md beside this file).
module PhElementsHost
  PROVIDER = "ph_elements.library.firm"
  KIND = "ph_elements.library.hosted"

  module_function

  def context
    session = PhComposer::Sessions.for(Sketchup.active_model)
    PhComposer::API.connect(:session_id => session.id, :capabilities => %w[read view model_write setup])
  end

  def query(name, params = {})
    PhComposer::API.query(:context => context, :name => name, :params => params).fetch("value")
  end

  def setup(name, params)
    PhComposer::API.setup(:context => context, :name => name, :params => params)
  end

  def invoke(name, params)
    session = PhComposer::Sessions.for(Sketchup.active_model)
    @sequence = (@sequence || 1000) + 1
    PhComposer::API.invoke(:context => context, :name => name, :params => params,
                           :request => { "sequence" => @sequence, "expected_revision" => session.revision })
  end

  # The Libraries rows for the hosted provider: state, label and, while signing in, the pairing code.
  def connections
    query("ph_composer.library.connections").map { |row| row.slice("state", "label", "pairing_display") }
  end

  def lifecycle(action)
    setup("ph_composer.library.connections.#{action}", "provider_kind" => KIND).slice("status", "code")
  end

  def load(kind, provider: PROVIDER)
    setup("ph_composer.library.load", "provider_id" => provider, "kind" => kind).slice("status", "code")
  end

  def catalog(kind, provider: PROVIDER)
    query("ph_composer.library.catalog", "provider_id" => provider, "kind" => kind)
  end

  def summary(kind, provider: PROVIDER)
    page = catalog(kind, :provider => provider)
    { "state" => page["state"], "total" => page["total"],
      "library_revision" => page.dig("snapshot", "library_revision"), "failure" => page.dig("failure", "code") }
  end

  # Copies one catalog row (the first when `record_id` is nil). `choice` is create, keep_local or
  # use_library; the last needs `local_id` and `expected_values` from a keep_local result's resolution.
  def copy(kind, choice, record_id: nil, provider: PROVIDER, **extra)
    page = catalog(kind, :provider => provider)
    row = record_id ? page["rows"].find { |each| each["record_id"] == record_id } : page["rows"].first
    params = { "provider_id" => provider, "kind" => kind, "generation" => page["generation"],
               "library_id" => row["library_id"], "record_id" => row["record_id"], "choice" => choice }
    invoke("ph_composer.library.copy", params.merge(extra.transform_keys(&:to_s)))
  end

  def materials
    query("ph_composer.assemblies.materials.all").fetch("records")
  end

  # Each local Material's provenance: name, source kind, revision and a fingerprint prefix.
  def sources
    materials.map do |record|
      source = record.dig("values", "source") || {}
      { "name" => record.dig("values", "name"), "provider_kind" => source["provider_kind"],
        "revision" => source["source_revision"], "fingerprint" => source["fingerprint"].to_s[0, 12] }
    end
  end

  def connection
    PhComposerElements::Seam.runtime.connection
  end

  # The stored credential's state as a code: "credential", "none", or the refusal (credential.spent,
  # credential.issuer_mismatch, ...). Never the value.
  def credential_state
    id = connection.instance_variable_get(:@connection_id)
    return "none" unless id

    connection.instance_variable_get(:@credentials).read(id) ? "credential" : "none"
  rescue PhComposerElements::Refusal => e
    e.code
  end

  # The store's view without a value: the pointer's connection ID (public), whether it names the
  # connection in memory, and how many revokes are owed. A refused read is its code.
  def store_state
    credentials = connection.instance_variable_get(:@credentials)
    pointer = credentials.pointer
    { "pointer" => pointer, "pointer_matches" => pointer == connection.connection_id,
      "owed_revokes" => credentials.owed.length }
  rescue PhComposerElements::Refusal => e
    { "error" => e.code }
  end

  # The loopback port a sign-in in progress listens on, for the port collision check; nil when none.
  def callback_port
    waiting = connection.instance_variable_get(:@waiting)
    waiting && Integer(waiting.redirect_uri[/:(\d+)\//, 1])
  end

  # A copy (see `copy`) with the wall time SketchUp's main thread spent in it, in milliseconds; the
  # use-check runs inside it (ph-composer-elements#9).
  def timed_copy(kind, choice, **options)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = copy(kind, choice, **options)
    { "elapsed_ms" => ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round,
      "status" => result["status"], "code" => result["code"] }
  end

  # Holds the next use-check `seconds` before it is sent and touches `marker` when the hold starts,
  # so a record can be deleted or archived in the browser while the copy waits. Keep `seconds` under
  # the connector's 4 s bound, or the copy answers `unavailable` instead.
  def hold_use_check!(marker, seconds: 3)
    held = false
    hold = Module.new do
      define_method(:use_check) do |*args, **options|
        unless held
          held = true
          File.write(marker, Time.now.utc.iso8601(3))
          sleep seconds
        end
        super(*args, **options)
      end
    end
    PhComposerElements::NativeApi.prepend(hold)
    nil
  end

  # Records every native request from now on as method, path with IDs masked, and status or
  # refusal code; never a header, query or body. Read it back with `http_trace`.
  TRACE = Module.new do
    def call(type, path, *rest)
      response = super
      PhElementsHost.record_http(type, path, response.status)
      response
    rescue PhComposerElements::Refusal => e
      PhElementsHost.record_http(type, path, e.code)
      raise
    end
  end

  def trace_http!
    @http_trace = []
    PhComposerElements::Http.prepend(TRACE) unless PhComposerElements::Http.ancestors.include?(TRACE)
    nil
  end

  def record_http(type, path, outcome)
    @http_trace&.push([type.name.split("::").last.upcase,
                       path.split("?").first.gsub(/[0-9a-f]{8}-[0-9a-f-]{27}/, ":id"), outcome])
  end

  def http_trace
    @http_trace
  end

  # Holds the next manifest request `seconds` before it is sent, so a hosted load stays `loading`
  # long enough to see the sidebar's loading state, Cancel it, or Disconnect under it.
  def hold_load!(seconds: 15)
    held = false
    hold = Module.new do
      define_method(:manifest) do |*args, **options|
        unless held
          held = true
          sleep seconds
        end
        super(*args, **options)
      end
    end
    PhComposerElements::NativeApi.prepend(hold)
    nil
  end

  # Captures the consent URL instead of (or as well as) opening it, so a test browser can drive it.
  # Read it back with `PhElementsHost.consent_url`.
  def capture_consent!(open: true)
    @consent_url = nil
    connection.instance_variable_set(:@browser, lambda { |url|
      @consent_url = url
      UI.openURL(url) if open
    })
    nil
  end

  def consent_url
    @consent_url
  end

  # Holds the next refresh's replacement credential write (the spent marker is written first) and
  # touches `marker` when the hold starts; kill SketchUp from the shell while the file exists.
  def hold_replacement_write!(marker, seconds: 60)
    count = 0
    hold = Module.new do
      define_method(:write) do |*args|
        count += 1
        if count == 2
          File.write(marker, Time.now.utc.iso8601(3))
          sleep seconds
        end
        super(*args)
      end
    end
    PhComposer::Library::Connection::CredentialStore::Keychain.prepend(hold)
    connection.instance_variable_set(:@access_expires, 0)
    nil
  end

  # Makes the service unreachable for this SketchUp only. Net::HTTP resolves its proxy from an
  # http:// URI, so `http_proxy` is the variable that counts, not `https_proxy`.
  PROXY_VARIABLES = %w[http_proxy HTTP_PROXY].freeze
  BYPASS_VARIABLES = %w[no_proxy NO_PROXY].freeze

  # A bypass list naming the service would skip the dead proxy, so it is cleared too.
  def offline!
    @saved_proxy ||= (PROXY_VARIABLES + BYPASS_VARIABLES).to_h { |name| [name, ENV.fetch(name, nil)] }
    PROXY_VARIABLES.each { |name| ENV[name] = "http://127.0.0.1:9" }
    BYPASS_VARIABLES.each { |name| ENV.delete(name) }
    connection.instance_variable_set(:@access_expires, 0)
    nil
  end

  # Restores the proxy settings offline! found, set or absent.
  def online!
    (@saved_proxy || {}).each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
    @saved_proxy = nil
    nil
  end
end
