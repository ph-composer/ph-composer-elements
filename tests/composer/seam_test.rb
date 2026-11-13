# frozen_string_literal: true

# The connector inside PH-Composer's own code: its hosted Library seam, connection manager, load
# polling, admission, use check and copy, run on PH-Composer's SketchUp stub (which refuses any
# SketchUp call off the main thread), against the fake service on loopback. PH-Composer is AGPL
# and is not vendored: `make composer COMPOSER=<checkout>` loads a ph-composer-skp checkout's
# test helper (CI clones the pinned commit).

composer = ENV.fetch("COMPOSER") { abort "COMPOSER must name a ph-composer-skp checkout" }
require File.join(File.expand_path(composer), "tests", "test_helper")

module PhComposerElements
  NO_AUTOLOAD = true
end

require_relative "../../ph_composer_elements/install"
require_relative "../support/fake_broker"

class ComposerSeamTest < PhComposerTestCase
  API = PhComposer::API
  Manager = PhComposer::Library::Connection::Manager
  Seam = PhComposerElements::Seam
  KIND = Seam::PROVIDER_KIND
  PROVIDER = PhComposerElements::Provider::ID
  MATERIALS = "ph_composer.assemblies.materials"

  def setup
    super
    @broker = FakeBroker.new
    Seam.host_factory = -> { PhComposerElements::Host.new(:timer => false) }
    PhComposerElements::Settings.new.write("developer_origin", @broker.service.origin)
    assert PhComposerElements.activate, "the feature registers"
    @session = PhComposer::Sessions.for(Sketchup.active_model)
    @context = API.connect(:session_id => @session.id, :capabilities => %w[read view model_write setup])
    @sequence = 0
  end

  def teardown
    @broker.close
    Seam.host_factory = nil
    super
  end

  def declaration
    PhComposer::Registry.current.library_providers.fetch(KIND)
  end

  def setup_call(name, params)
    API.setup(:context => @context, :name => name, :params => params)
  end

  def lifecycle(action)
    setup_call("ph_composer.library.connections.#{action}", "provider_kind" => KIND)
  end

  def listed
    API.query(:context => @context, :name => "ph_composer.library.connections").fetch("value")
       .find { |row| row.fetch("provider_kind") == KIND }
  end

  def catalog(kind = "materials")
    API.query(:context => @context, :name => "ph_composer.library.catalog",
              :params => { "provider_id" => PROVIDER, "kind" => kind }).fetch("value")
  end

  def invoke(name, values)
    @sequence += 1
    API.invoke(:context => @context, :name => name, :params => values,
               :request => { "sequence" => @sequence, "expected_revision" => @session.revision })
  end

  # SketchUp's main thread: the connector's deferred work and PH-Composer's timers, until `yield`.
  # A load's poll timer re-arms itself, so timers run a few at a time, with time between for the
  # connector's workers, never to exhaustion.
  def drive(seconds = 5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    until yield
      flunk "no result within #{seconds} s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      Seam.runtime&.host&.run_pending
      8.times { break unless UI.run_next_timer }
      sleep 0.01
    end
  end

  def connect
    started = lifecycle("connect")
    assert_equal "authorizing", started.dig("value", "state"), started.inspect
    drive { UI.opened_urls.length.positive? }
    consent = Thread.new { @broker.consent }
    drive { listed.fetch("state") != "authorizing" }
    assert_equal "200", consent.value
    assert_equal "connected", listed.fetch("state")
  end

  def load(kind = "materials")
    started = setup_call("ph_composer.library.load", "provider_id" => PROVIDER, "kind" => kind)
    assert_equal "completed", started.fetch("status"), started.inspect
    drive { catalog(kind).fetch("state") != "loading" }
    catalog(kind)
  end

  def copy_params(page)
    row = page.fetch("rows").first
    { "provider_id" => PROVIDER, "kind" => "materials", "generation" => page.fetch("generation"),
      "library_id" => row.fetch("library_id"), "record_id" => row.fetch("record_id"), "choice" => "create" }
  end

  def materials
    API.query(:context => @context, :name => "#{MATERIALS}.all").dig("value", "records")
  end

  def secrets
    @broker.families.flat_map { |family| [family.access, family.refresh] } + @broker.revoked_tokens
  end

  def assert_no_secret(value)
    text = value.is_a?(String) ? value : JSON.generate(value)
    secrets.compact.each { |secret| refute_includes text, secret }
  end

  def test_the_declaration_registers_and_survives_a_new_composition
    assert_equal [2, %i[connect disconnect reauthorize], %w[materials frames glazings]],
                 [declaration.contract_version, declaration.lifecycle, declaration.kinds]
    assert_includes declaration.refuses.fetch(:poll_load), "library.paused"
    assert_equal({ "state" => "disconnected", "label" => "PH-Elements" }, listed.slice("state", "label"))
    PhComposer.compose
    assert PhComposer::Registry.current.library_providers.key?(KIND), "PH-Composer installs it again"
  end

  def test_connect_stores_the_refresh_credential_in_composers_store_by_connection_id
    connect
    assert_equal "PH-Elements: Synthetic Firm", listed.fetch("label")
    family = @broker.live.first
    items = PhComposer::Library::Connection::CredentialStore.backend.items
    assert_equal [[KIND, PhComposerElements::Credentials::POINTER], [KIND, family.connection_id]].sort, items.keys.sort
    assert_equal family.refresh, JSON.parse(items.fetch([KIND, family.connection_id])).fetch("refresh_token")
    assert_no_secret(listed)
  end

  def test_each_kind_loads_as_a_revisioned_snapshot_with_its_own_source_revisions
    connect
    page = load("materials")
    assert_equal ["ready", 3], [page.fetch("state"), page.fetch("total")], page.inspect
    assert_equal({ "id" => FakeBroker::SNAPSHOT, "library_revision" => 3, "projection_schema_version" => 2 },
                 page.fetch("snapshot"))
    assert_equal "Synthetic Library", page.fetch("rows").first.fetch("library_name")
    assert_equal ["ready", 0], load("frames").values_at("state", "total")
    assert_equal "ready", load("glazings").fetch("state")
    assert_no_secret(page)
  end

  def test_a_copy_asks_the_service_about_the_exact_revision_and_keeps_it
    connect
    page = load
    copied = invoke("ph_composer.library.copy", copy_params(page))
    assert_equal "committed", copied.fetch("effect"), copied.inspect
    sent = @broker.requests.reverse.find { |request| request.path.end_with?("/use-check") }.json
    assert_equal [{ "kind" => "materials", "record_id" => page.dig("rows", 0, "record_id"), "record_revision" => 1 }],
                 sent.fetch("selections")
    source = materials.first.dig("values", "source")
    assert_equal [1, KIND], source.values_at("source_revision", "provider_kind")
    # What the copy wrote into the model, what PH-Composer's dialogs read, and its diagnostics log.
    assert_no_secret(materials)
    stored = Array(Sketchup.active_model.attribute_dictionaries).map(&:inspect).join("\n")
    assert_includes stored, page.dig("rows", 0, "record_id"), "the model holds the copy's provenance"
    assert_no_secret(stored)
    assert_no_secret([listed, page, catalog("materials")])
    assert_no_secret(PhComposer::Diagnostics.recent_lines(1_000_000).to_s)
  end

  # Both of PH-Composer's exports, after a hosted copy: the model export every contributor writes and
  # the Library file export, which carries each record's origin.
  def test_neither_export_carries_a_credential_after_a_hosted_copy
    connect
    page = load
    assert_equal "committed", invoke("ph_composer.library.copy", copy_params(page)).fetch("effect")
    record = page.dig("rows", 0, "record_id")

    model = PhComposer::Export::Collection.build(Sketchup.active_model, :run_id => SecureRandom.uuid)
    exported = JSON.generate(model.document)
    assert_includes exported, materials.first.fetch("id"), "the model export holds the copied Material"
    assert_no_secret(exported)

    Dir.mktmpdir("ph-elements-export") do |directory|
      path = File.join(directory, "library.json")
      context = API.connect(:session_id => @session.id, :capabilities => %w[read export])
      approval = PhComposer::NativeApproval::Granted.new(:path => path, :replace => true)
      result = PhComposer::Dispatch.new.file_export(context, "ph_composer.library.export_file", {},
                                                    :approval => approval)
      assert_equal "completed", result.fetch("status"), result.inspect
      written = File.read(path)
      assert_includes written, record, "the Library export names the copy's origin"
      assert_no_secret(written)
      assert_no_secret(result)
    end
  end

  def test_a_use_the_service_does_not_allow_writes_nothing
    connect
    page = load
    @broker.use_decision = "reload_required"
    refused = invoke("ph_composer.library.copy", copy_params(page))
    assert_equal %w[refused library.reload_required none], refused.values_at("status", "code", "effect")
    assert_empty materials
  end

  # PH-Composer starts a load only on a connected connection, so a paused firm must not cost one.
  def test_a_paused_firm_fails_the_load_with_its_code_and_the_next_load_works
    connect
    @broker.fetch = "paused"
    failed = load
    assert_equal ["unavailable", "library.paused"], [failed.fetch("state"), failed.dig("failure", "code")]
    assert_equal "connected", listed.fetch("state")
    @broker.fetch = "available"
    assert_equal "ready", load.fetch("state")
  end

  # The service numbers a Library that never had a record revision 0; it loads ready and empty.
  def test_a_library_that_never_had_a_record_loads_ready_and_empty
    connect
    @broker.rows = { "materials" => [], "frames" => [], "glazings" => [] }
    @broker.override(%r{\AGET /libraries/.+/manifest\z}) do |request, _query|
      @broker.send(:authorized, request) do
        status, headers, body = @broker.send(:manifest, request)
        [status, headers, body.merge("library_revision" => 0)]
      end
    end
    loaded = load
    assert_equal ["ready", 0, 0],
                 [loaded.fetch("state"), loaded.fetch("total"), loaded.dig("snapshot", "library_revision")]
  end

  # Libraries setup shows the consent page's code while signing in, and drops it once connected.
  def test_libraries_setup_lists_the_consent_pages_code_while_signing_in
    lifecycle("connect")
    drive { UI.opened_urls.length.positive? && listed.key?("pairing_display") }
    assert_equal %w[authorizing ABCD-EF23], listed.values_at("state", "pairing_display")
    consent = Thread.new { @broker.consent }
    drive { listed.fetch("state") != "authorizing" }
    assert_equal "200", consent.value
    assert_equal "connected", listed.fetch("state")
    refute listed.key?("pairing_display")
  end

  # A snapshot the reader loaded for several kinds hands PH-Composer each kind's revisions alone.
  def test_a_snapshot_read_for_several_kinds_loads_each_kind_alone
    connect
    Seam.runtime.reader.load(%w[materials glazings])
    assert_equal ["ready", 3], load("materials").values_at("state", "total")
    assert_equal ["ready", 1], load("glazings").values_at("state", "total")
    paths = @broker.requests.map(&:path) # the fake hands each request over once
    pages = %w[materials glazings].map do |kind|
      paths.count { |path| path.include?("/snapshots/") && path.include?("/#{kind}?") }
    end
    assert_equal [2, 1], pages, "one read of each kind (two rows a page): the core loads reused the reader's snapshot"
    assert_operator paths.count { |path| path.end_with?("/manifest") }, :>=, 3
  end

  def test_a_cancelled_load_leaves_nothing_behind
    connect
    @broker.override(%r{\AGET /libraries/.+/manifest\z}) do |request, _query|
      sleep 0.3
      @broker.send(:authorized, request) { @broker.send(:manifest, request) }
    end
    setup_call("ph_composer.library.load", "provider_id" => PROVIDER, "kind" => "materials")
    cancelled = setup_call("ph_composer.library.cancel_load", "provider_id" => PROVIDER, "kind" => "materials")
    assert_equal({ "cancelled" => true }, cancelled.fetch("value"))
    loads = Seam.runtime.instance_variable_get(:@loads)
    assert_empty loads
    sleep 0.5
    drive { true }
    assert_empty loads
    assert_nil Seam.runtime.reader.last, "the cancelled load published nothing"
    assert_equal 0, @broker.requests.count { |request| request.path.include?("/snapshots/") }
  end

  # The refused credential drops the connector's snapshots while PH-Composer still holds the catalog.
  def test_a_copy_after_the_credential_was_refused_asks_for_a_new_sign_in
    connect
    page = load
    @broker.families.each { |family| family.revoked = true }
    assert_equal "library.reauthorization_required", load("frames").dig("failure", "code")
    refused = invoke("ph_composer.library.copy", copy_params(page))
    assert_equal %w[refused library.reauthorization_required none], refused.values_at("status", "code", "effect")
    assert_empty materials
  end

  def test_a_revoked_connection_needs_a_new_sign_in
    connect
    @broker.families.each { |family| family.revoked = true }
    failed = load
    assert_equal "library.reauthorization_required", failed.dig("failure", "code")
    drive { listed.fetch("state") == "reauthorization_required" }
  end

  def test_disconnect_revokes_erases_and_clears_what_was_loaded
    connect
    load
    family = @broker.live.first
    assert_equal "disconnected", lifecycle("disconnect").dig("value", "state")
    drive { family.revoked && PhComposer::Library::Connection::CredentialStore.backend.items.empty? }
    assert_nil catalog.fetch("generation")
  end

  def test_remove_erases_the_credential_even_when_the_service_is_gone
    connect
    @broker.close
    assert_equal "disconnected", lifecycle("remove").dig("value", "state")
    # Only the revoke stays, owed until the service answers.
    owed = PhComposerElements::Credentials.new(nil, KIND, :issuer => @broker.config.issuer).owed_key
    assert_equal [[KIND, owed]],
                 PhComposer::Library::Connection::CredentialStore.backend.items.keys
  end

  def test_version_2_rows_are_admitted_whole_and_a_nameless_frame_is_reported_by_code
    @broker.rows["frames"] = [@broker.send(:row, 2, "frames", :name => ""),
                              @broker.send(:row, 3, "frames", :location => "Head")]
    kinds = PhComposer::Registry.current.library_kinds.values.map(&:adapter)
    assert_equal [PhComposerElements::Mapping::COMPOSER_WIRE_VERSION],
                 kinds.select { |adapter| %w[materials frames glazings].include?(adapter.wire_kind) }
                      .map(&:wire_version).uniq, "the version the mapping writes is the one PH-Composer reads"
    connect
    materials = load("materials")
    assert_equal [3, []], [materials.fetch("rows").length, materials.fetch("warnings")],
                 "mapped rows carry exactly PH-Composer's wire fields"
    frames = load("frames")
    nameless, named = @broker.rows["frames"].map { |row| row["record_id"] }
    assert_equal [named], frames.fetch("rows").map { |row| row.fetch("record_id") }
    assert_equal "Head", frames.fetch("rows").first.dig("snapshot", "position")
    assert_equal [{ "code" => "library.row_required_invalid", "kind" => "frames",
                    "library_id" => FakeBroker::LIBRARY, "record_id" => nameless }], frames.fetch("warnings")
  end
end
