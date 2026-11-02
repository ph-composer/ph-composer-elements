# frozen_string_literal: true

# The connector's flow, headless, against a running local PH-Elements stack (API plus the web
# dev server proxying `/api`), with the consent confirmed through the browser routes by a
# synthetic persona's dev session instead of a person. It proves the client against the real
# broker and native routes; it is not a SketchUp host pass and not PH-Composer's credential store
# (an in-memory store stands in).
#
#   PHE_ORIGIN=http://localhost:5173 PHE_SESSION_FILE=/path/to/cookie PHE_FIRM="Firm B (synthetic)" \
#     make integration
#
# PHE_SESSION_FILE holds one line, `__Host-phe_session=<value>`, from the service's
# `make dev-signin AS=<persona>`; choose a persona that is no firm's Owner or Admin, so consent
# needs no second factor. It starts two broker transactions (the service allows ten per ten
# minutes per address). The receipt printed on stdout holds statuses, counts and booleans only;
# the job exits 1 when any expected value is missing or different. The chosen firm needs at least
# one Library record (the service's dev seed gives Firm B synthetic ones).

require "json"
require "net/http"
require "securerandom"
require_relative "../support/sketchup_stub"
require_relative "../../ph_composer_elements/seam"

module LocalStack
  # What a passing run records. `rows` and `seconds` vary and are reported, not compared.
  EXPECTED = {
    "authorizing" => true, "connected" => true, "callback_answer" => "200", "label_is_firm" => true,
    "stored_items" => 1, "store_has_refresh_only" => true, "settings_has_connection_id" => true,
    "unchanged_reuses_snapshot" => true, "use_check" => "allowed", "refresh_rotated" => true,
    "after_refresh_state" => "connected", "restart_state" => "connected", "restart_refresh" => "connected",
    "reuse_refused" => [401, "auth.revoked"], "after_reuse" => [401, "auth.revoked"],
    "after_reuse_state" => "reauthorization_required", "second_connected" => true,
    "listed_before_disconnect" => true, "listed_after_disconnect" => false, "disconnected" => "disconnected",
    "store_after_disconnect" => 0
  }.freeze

  # PH-Composer's credential store stands in as a Hash; the job checks what it holds.
  class Store
    attr_reader :items

    def initialize
      @items = {}
    end

    def write(provider_id, connection_id, value)
      @items[[provider_id, connection_id]] = value.b
    end

    def read(provider_id, connection_id)
      @items[[provider_id, connection_id]]
    end

    def delete(provider_id, connection_id)
      !@items.delete([provider_id, connection_id]).nil?
    end
  end

  # The browser's part of the consent, through the web routes with a dev session.
  class Consent
    def initialize(origin, cookie, firm)
      @origin = origin
      @cookie = cookie
      @firm = firm
    end

    def call(launch_url)
      handle = URI(launch_url).path.delete_prefix("/connect/")
      csrf = get("/api/v1/session").fetch("csrf_token")
      view = get("/api/v1/broker/transactions/#{handle}")
      choice = view.fetch("choices").find { |item| item["organization"]["name"] == @firm && item["eligible"] }
      raise "the persona cannot choose #{@firm}" unless choice

      redirect = post("/api/v1/broker/transactions/#{handle}/confirm", csrf,
                      "organization_id" => choice["organization"]["id"],
                      "transaction_token" => view.fetch("transaction_token")).fetch("redirect_url")
      callback = URI(redirect)
      raise "the redirect is not the loopback callback" unless callback.host == "127.0.0.1" &&
                                                               callback.path == "/ph-elements/callback"

      Net::HTTP.start(callback.host, callback.port) { |http| http.get(callback.request_uri) }.code
    end

    # The connection IDs the persona's Account page lists.
    def listed
      get("/api/v1/account/connections").map { |item| item["id"] }
    end

    private

    def get(path)
      request = Net::HTTP::Get.new(path)
      send_request(request)
    end

    def post(path, csrf, body)
      request = Net::HTTP::Post.new(path)
      request["X-CSRF-Token"] = csrf
      request["Origin"] = @origin
      request["Content-Type"] = "application/json"
      request.body = JSON.generate(body)
      send_request(request)
    end

    def send_request(request)
      request["Cookie"] = @cookie
      uri = URI(@origin)
      response = Net::HTTP.start(uri.host, uri.port) { |http| http.request(request) }
      unless response.code.start_with?("2")
        raise "#{request.method} #{request.path.split('/')[3]} answered #{response.code}"
      end

      JSON.parse(response.body)
    end
  end

  module_function

  def run(origin:, cookie:, firm:)
    receipt = {}
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    offset = 0
    clock = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) + offset }
    store = Store.new
    settings = PhComposerElements::Settings.new
    settings.write("developer_origin", origin)
    config = PhComposerElements::Config.load(settings)
    api = PhComposerElements::NativeApi.new(config, PhComposerElements::Http.new(config))
    consent = Consent.new(origin, cookie, firm)
    changes = Hash.new(0)
    consented = nil
    build = lambda do |name|
      PhComposerElements::Connection.new(
        :config => config, :api => api, :settings => settings, :clock => clock,
        :credentials => PhComposerElements::Credentials.new(store, PhComposerElements::Seam::PROVIDER_KIND),
        :changed => -> { changes[name] += 1 },
        :browser => lambda { |url|
          consented = Thread.new { consent.call(url) }
          consented.report_on_exception = false
        }
      )
    end
    connection = build.call(:first)

    connection.connect
    receipt["authorizing"] = connection.status["state"] == "authorizing"
    drive { changes[:first].positive? && connection.status["state"] != "authorizing" }
    status = connection.status
    receipt["connected"] = status["state"] == "connected"
    receipt["callback_answer"] = begin
      consented&.value
    rescue StandardError => error
      LocalStack.diagnostic(error)
    end
    receipt["label_is_firm"] = status["label"] == firm
    receipt["stored_items"] = store.items.length
    stored = store.items.values.first.to_s
    receipt["store_has_refresh_only"] = stored.include?("refresh_token") && !stored.include?("access_token")
    receipt["settings_has_connection_id"] = settings.read("connection_id") == status["connection_id"]
    return receipt unless receipt["connected"]

    reader = PhComposerElements::Reader.new(connection, api)
    kinds = %w[materials frames glazings]
    snapshot = reader.load(kinds)
    receipt["rows"] = kinds.to_h { |kind| [kind, snapshot["rows"][kind].length] }
    receipt["source_revisions"] = snapshot["source_revisions"].length
    receipt["unchanged_reuses_snapshot"] = reader.load(kinds).equal?(snapshot)

    row = snapshot["rows"].values.flatten.first
    receipt["use_check"] = "no record to check: give the firm a Library record" unless row
    if row
      kind = snapshot["rows"].find { |_kind, rows| rows.include?(row) }.first
      revision = snapshot["source_revisions"]["#{kind}/#{row['library_id']}/#{row['record_id']}"]
      selection = [{ "kind" => kind, "record_id" => row["record_id"], "record_revision" => revision }]
      checked = reader.use_check(:snapshot_id => snapshot["snapshot"]["id"], :operation_id => SecureRandom.uuid,
                                 :selections => selection)
      receipt["use_check"] = checked["decision"]
    end

    before = store.items.values.first
    offset += 400
    connection.with_access { nil }
    receipt["refresh_rotated"] = store.items.values.first != before
    receipt["after_refresh_state"] = connection.status["state"]

    # A restart finds the connection by its public ID and refreshes from the stored credential.
    restarted = build.call(:restarted)
    receipt["restart_state"] = restarted.status["state"]
    offset += 400
    restarted.with_access { |access| api.me(access) }
    receipt["restart_refresh"] = restarted.status["state"]

    # The first connection's refresh credential is now consumed: presenting it again is reuse,
    # which the service answers by revoking the connection.
    spent = JSON.parse(before)["refresh_token"]
    begin
      api.refresh(spent)
    rescue PhComposerElements::NativeApi::ServiceRefusal => error
      receipt["reuse_refused"] = [error.status, error.code]
    end
    begin
      restarted.with_access { |access, library| api.manifest(access, library) }
    rescue PhComposerElements::NativeApi::ServiceRefusal => error
      receipt["after_reuse"] = [error.status, error.code]
    end
    receipt["after_reuse_state"] = restarted.status["state"]

    # A fresh connection, then disconnect: revoke at the service and erase locally.
    fresh = build.call(:fresh)
    fresh.connect
    drive { changes[:fresh].positive? && fresh.status["state"] != "authorizing" }
    receipt["second_connected"] = fresh.status["state"] == "connected"
    fresh_id = fresh.status["connection_id"]
    receipt["listed_before_disconnect"] = consent.listed.include?(fresh_id)
    fresh.disconnect
    drive(5) { !consent.listed.include?(fresh_id) }
    receipt["listed_after_disconnect"] = consent.listed.include?(fresh_id)
    receipt["disconnected"] = fresh.status["state"]
    receipt["store_after_disconnect"] = store.items.length
    receipt["seconds"] = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - now).round(1)
    receipt
  end

  # What a failure may say: the connector's coded refusals give their code, anything else only
  # its class. A message can carry response text, and a response can carry a credential.
  def diagnostic(error)
    error.is_a?(PhComposerElements::Refusal) ? "#{error.class.name} #{error.code}" : error.class.name
  end

  # The keys whose values differ from EXPECTED, and whether any row was read.
  def failures(receipt)
    failed = EXPECTED.reject { |key, value| receipt[key] == value }.keys
    failed << "rows" unless receipt["rows"].is_a?(Hash) && receipt["rows"].values.sum.positive?
    failed
  end

  def drive(seconds = 30)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    until yield
      raise "timed out after #{seconds} s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      UI.run_timers
      sleep 0.02
    end
  end
end

if $PROGRAM_NAME == __FILE__
  origin = ENV.fetch("PHE_ORIGIN", "http://localhost:5173")
  cookie = File.read(ENV.fetch("PHE_SESSION_FILE")).strip
  firm = ENV.fetch("PHE_FIRM", "Firm B (synthetic)")
  receipt = begin
    LocalStack.run(:origin => origin, :cookie => cookie, :firm => firm)
  rescue StandardError => error
    { "failure" => LocalStack.diagnostic(error) }
  end
  failed = LocalStack.failures(receipt)
  receipt["failed"] = failed
  puts JSON.pretty_generate(receipt)
  exit(failed.empty? ? 0 : 1)
end
