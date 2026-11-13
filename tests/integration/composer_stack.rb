# frozen_string_literal: true

# The connector inside PH-Composer's own code against a running local PH-Elements stack: sign-in
# through PH-Composer's Connect command, each kind loaded through its load command (version 2 polling,
# admission, revisioned snapshot), one Material copied through its copy action (the use check against
# the real service) and Disconnect. PH-Composer's SketchUp stub runs it, so it is not a host pass, and
# an in-memory backend stands in for the OS credential store.
#
#   COMPOSER=../ph-composer-skp PHE_ORIGIN=http://localhost:5173 PHE_SESSION_FILE=/path/to/cookie \
#     PHE_FIRM="Firm B (synthetic)" make integration-composer
#
# The persona and firm follow local_stack.rb; the firm needs at least one Material. The receipt on
# stdout holds states, counts and codes only; the run fails when any differs from EXPECTED.

composer = ENV.fetch("COMPOSER") { abort "COMPOSER must name a ph-composer-skp checkout" }
require File.join(File.expand_path(composer), "tests", "test_helper")

module PhComposerElements
  NO_AUTOLOAD = true
end

require_relative "../../ph_composer_elements/install"
require_relative "consent"

class ComposerStackTest < PhComposerTestCase
  API = PhComposer::API
  Seam = PhComposerElements::Seam
  KIND = Seam::PROVIDER_KIND
  PROVIDER = PhComposerElements::Provider::ID
  FIRM = ENV.fetch("PHE_FIRM", "Firm B (synthetic)")

  EXPECTED = {
    "registered" => true, "authorizing" => true, "connected" => "connected", "callback_answer" => "200",
    "label" => "PH-Elements: #{FIRM}", "stored_items" => 2,
    "materials" => "ready", "frames" => "ready", "glazings" => "ready", "revisioned" => true,
    "copy" => "committed", "source_revision_kept" => true,
    "disconnected" => "disconnected", "listed_after_disconnect" => false, "stored_after_disconnect" => 0,
    "catalog_after_disconnect" => nil
  }.freeze

  def setup
    super
    Seam.host_factory = -> { PhComposerElements::Host.new(:timer => false) }
    @origin = ENV.fetch("PHE_ORIGIN", "http://localhost:5173")
    @consent = LocalStack::Consent.new(@origin, File.read(ENV.fetch("PHE_SESSION_FILE")).strip, FIRM)
    PhComposerElements::Settings.new.write("developer_origin", @origin)
    @session = PhComposer::Sessions.for(Sketchup.active_model)
    @sequence = 0
  end

  def teardown
    Seam.host_factory = nil
    super
  end

  def test_sign_in_load_copy_and_disconnect_through_composer
    receipt = {}
    begin
      walk(receipt)
    rescue StandardError => error
      receipt["failure"] = error.respond_to?(:code) ? "#{error.class.name} #{error.code}" : error.class.name
    ensure
      remove_leftover
    end
    failed = EXPECTED.reject { |key, value| receipt[key] == value }.keys
    receipt["failed"] = failed
    puts JSON.pretty_generate(receipt)
    assert_empty failed
  end

  private

  def walk(receipt)
    receipt["registered"] = PhComposerElements.activate
    @context = API.connect(:session_id => @session.id, :capabilities => %w[read view model_write setup])
    receipt["authorizing"] = lifecycle("connect").dig("value", "state") == "authorizing"
    drive { UI.opened_urls.length.positive? }
    launch = UI.opened_urls.last
    consent = Thread.new { @consent.call(launch) }
    consent.report_on_exception = false
    # A consent that fails ends the wait too, so the receipt names it.
    drive(30) { listed.fetch("state") != "authorizing" || !consent.alive? }
    receipt["callback_answer"] = begin
      consent.value
    rescue StandardError => error
      error.class.name
    end
    drive(30) { listed.fetch("state") != "authorizing" } if receipt["callback_answer"] == "200"
    receipt["connected"] = listed.fetch("state")
    receipt["stored_items"] = store.items.length
    return unless receipt["connected"] == "connected"

    pages = %w[materials frames glazings].to_h { |kind| [kind, load(kind)] }
    pages.each do |kind, page|
      receipt[kind] = page.fetch("state")
      receipt["#{kind}_rows"] = page.fetch("total")
      receipt["#{kind}_failure"] = page.dig("failure", "code") if page["failure"]
    end
    receipt["revisioned"] = pages.values.all? { |page| page.dig("snapshot", "library_revision").is_a?(Integer) }
    # The firm's name arrives with the first read, after the connection is already connected.
    receipt["label"] = listed.fetch("label")

    material = pages.fetch("materials").fetch("rows").first
    receipt["copy"] = material ? copy(pages.fetch("materials"), material) : "no Material to copy"
    source = materials.first&.dig("values", "source")
    receipt["source_revision_kept"] = source.is_a?(Hash) && source["source_revision"].is_a?(Integer) &&
                                      source["source_revision"].positive?

    connection_id = store.items.keys.map(&:last).find { |key| key.match?(/\A[0-9a-f-]{36}\z/) }
    receipt["disconnected"] = lifecycle("disconnect").dig("value", "state")
    drive(10) { !@consent.listed.include?(connection_id) && store.items.empty? }
    receipt["listed_after_disconnect"] = @consent.listed.include?(connection_id)
    receipt["stored_after_disconnect"] = store.items.length
    receipt["catalog_after_disconnect"] = catalog("materials").fetch("generation")
  end

  # A run that failed after connecting signs out, so no connection is left on the dev stack.
  def remove_leftover
    lifecycle("remove") if @context && listed.fetch("state") != "disconnected"
  rescue StandardError
    nil
  end

  def store
    PhComposer::Library::Connection::CredentialStore.backend
  end

  def lifecycle(action)
    API.setup(:context => @context, :name => "ph_composer.library.connections.#{action}",
              :params => { "provider_kind" => KIND })
  end

  def listed
    API.query(:context => @context, :name => "ph_composer.library.connections").fetch("value")
       .find { |row| row.fetch("provider_kind") == KIND }
  end

  def catalog(kind)
    API.query(:context => @context, :name => "ph_composer.library.catalog",
              :params => { "provider_id" => PROVIDER, "kind" => kind }).fetch("value")
  end

  def load(kind)
    API.setup(:context => @context, :name => "ph_composer.library.load",
              :params => { "provider_id" => PROVIDER, "kind" => kind })
    drive(60) { catalog(kind).fetch("state") != "loading" }
    catalog(kind)
  end

  def copy(page, row)
    @sequence += 1
    params = { "provider_id" => PROVIDER, "kind" => "materials", "generation" => page.fetch("generation"),
               "library_id" => row.fetch("library_id"), "record_id" => row.fetch("record_id"), "choice" => "create" }
    result = API.invoke(:context => @context, :name => "ph_composer.library.copy", :params => params,
                        :request => { "sequence" => @sequence, "expected_revision" => @session.revision })
    result["effect"] == "committed" ? "committed" : [result["status"], result["code"]].join(" ")
  end

  def materials
    API.query(:context => @context, :name => "ph_composer.assemblies.materials.all").dig("value", "records")
  end

  # SketchUp's main thread, as seam_test.rb drives it.
  def drive(seconds = 5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    until yield
      raise "timed out after #{seconds} s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      Seam.runtime&.host&.run_pending
      8.times { break unless UI.run_next_timer }
      sleep 0.02
    end
  end
end
