# frozen_string_literal: true

# The deployed rewrite observation (PH-Elements G4, 2026-11-03). Connects to production through
# the connector's own client with a real browser consent, compares the manifest's headers through
# the static site's /api rewrite and the direct API origin, then disconnects and waits for the
# revoke. Prints statuses and header comparisons only; no token, firm name or ETag value.
#
#   ruby -Itests tools/host/rewrite_check.rb    # then Allow in the browser within 120 s
CONNECTOR = File.expand_path("../..", __dir__)
require "delegate"
require "json"
require "net/http"
require "#{CONNECTOR}/tests/support/sketchup_stub"
require "#{CONNECTOR}/ph_composer_elements/seam"
require "#{CONNECTOR}/tests/integration/consent"

WEB = "https://elements.bldgtyp.com"
API = "https://ph-elements-api.onrender.com"
HEADERS = %w[etag cache-control vary content-type].freeze

def drive(seconds)
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
  until yield
    raise "timed out after #{seconds} s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

    UI.run_timers
    sleep 0.05
  end
end

def get(origin, path, access, etag = nil, encoding = nil)
  uri = URI("#{origin}/api/native/v1#{path}")
  request = Net::HTTP::Get.new(uri)
  request["Authorization"] = "Bearer #{access}"
  request["If-None-Match"] = etag if etag
  request["Accept-Encoding"] = encoding if encoding
  response = Net::HTTP.start(uri.host, uri.port, :use_ssl => true) { |http| http.request(request) }
  { "status" => response.code.to_i, "headers" => HEADERS.to_h { |name| [name, response[name]] },
    "body_bytes" => response.body.to_s.bytesize }
end

settings = PhComposerElements::Settings.new
config = PhComposerElements::Config.load(settings)
api = PhComposerElements::NativeApi.new(config, PhComposerElements::Http.new(config))
# Records how the background revoke ended, so the script waits for it and reports it.
revoked = Queue.new
api = Class.new(SimpleDelegator) do
  define_method(:revoke) do |token|
    __getobj__.revoke(token).tap { revoked << "ok" }
  rescue StandardError => e
    revoked << e.class.name
    raise
  end
end.new(api)
changes = 0
connection = PhComposerElements::Connection.new(
  :config => config, :api => api, :settings => settings,
  :credentials => PhComposerElements::Credentials.new(LocalStack::Store.new, PhComposerElements::Seam::PROVIDER_KIND,
                                                      :issuer => config.issuer),
  :changed => -> { changes += 1 },
  :browser => lambda { |url|
    warn "Consent page opened in the default browser; Allow within 120 s."
    system("open", url)
  }
)
connection.connect
drive(600) { changes.positive? && connection.status["state"] != "authorizing" }
receipt = { "state" => connection.status["state"] }
abort JSON.pretty_generate(receipt.merge("diagnostic" => connection.diagnostic)) unless receipt["state"] == "connected"

begin
  connection.with_access do |access, library|
    path = "/libraries/#{library}/manifest"
    web = get(WEB, path, access)
    direct = get(API, path, access)
    etag = web["headers"]["etag"]
    web304 = get(WEB, path, access, etag)
    direct304 = get(API, path, access, etag)
    stale = get(WEB, path, access, %("not-the-current-snapshot"))
    receipt.merge!(
      "web_200" => web["status"], "direct_200" => direct["status"],
      "etag_present" => !etag.nil?, "etag_same_both_origins" => etag == direct["headers"]["etag"],
      "cache_control_web" => web["headers"]["cache-control"],
      "cache_control_direct" => direct["headers"]["cache-control"],
      "vary_web" => web["headers"]["vary"], "vary_direct" => direct["headers"]["vary"],
      "body_bytes_equal" => web["body_bytes"] == direct["body_bytes"],
      "web_304" => web304["status"], "direct_304" => direct304["status"],
      "web_304_etag_same" => web304["headers"]["etag"] == etag,
      "direct_304_etag_same" => direct304["headers"]["etag"] == etag,
      "web_304_cache_control" => web304["headers"]["cache-control"],
      "web_304_body_bytes" => web304["body_bytes"],
      "stale_etag_web" => stale["status"]
    )
    strong = ->(tag) { tag&.delete_prefix("W/") }
    plain_web = get(WEB, path, access, nil, "identity")
    plain_direct = get(API, path, access, nil, "identity")
    receipt.merge!(
      "gzip_200_etag_weak" => etag.to_s.start_with?("W/"),
      "web_304_etag_present" => !web304["headers"]["etag"].nil?,
      "web_304_etag_weak" => web304["headers"]["etag"].to_s.start_with?("W/"),
      "304_etag_equals_200_strong" =>
        [web304, direct304].map { |r| r["headers"]["etag"] } == [strong.call(etag)] * 2,
      "identity_200_etag_weak" => [plain_web, plain_direct].map { |r| r["headers"]["etag"].to_s.start_with?("W/") },
      "identity_200_etag_equals_304" =>
        [plain_web, plain_direct].map { |r| r["headers"]["etag"] } == [web304["headers"]["etag"]] * 2
    )
  end
ensure
  connection.disconnect
  drive(15) { connection.status["state"] == "disconnected" }
  # The revoke runs in the background; exiting before it ends can lose it (ph-composer-elements#10).
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 30
  until !revoked.empty? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    UI.run_timers
    sleep 0.05
  end
  receipt["revoke"] = revoked.empty? ? "timeout" : revoked.pop
  receipt["after_disconnect"] = connection.status["state"]
  puts JSON.pretty_generate(receipt)
end
