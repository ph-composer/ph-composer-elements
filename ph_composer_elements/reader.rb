# frozen_string_literal: true

require "json"
require_relative "refusal"
require_relative "native_api"

module PhComposerElements
  # Loads a Library snapshot into memory: the manifest, then every page of each requested kind,
  # checked before anything is handed on. A load is all or nothing; the last complete snapshot is
  # kept in memory for the session (never on disk) and reused while the manifest's ETag still
  # names it. The result is plain data shaped as PH-Composer's v1 rows plus the Batch-v2 transport
  # (`snapshot` and `source_revisions`); converting it to PH-Composer's objects is the seam's job.
  #
  # Every request of one load or use-check is made on one connection: a reconnect part way through
  # refuses it as `connection.changed` (reload). The in-memory snapshot is dropped whenever the
  # connection forgets its credentials (disconnect, a refused credential, a new connection) or the
  # firm is paused or gone.
  #
  # `load` and `use_check` block on the network; they run on worker threads.
  class Reader
    ROW_LIMIT = 20_000
    BATCH_BYTES = 64 * 1024 * 1024
    ENDED = %w[library.paused library.gone].freeze

    def initialize(connection, api)
      @connection = connection
      @api = api
      @last = nil
      @generation = 0
      @mutex = Mutex.new
      connection.on_forget { clear }
    end

    def inspect
      "#<#{self.class.name}>"
    end
    alias to_s inspect

    # The last complete snapshot, or nil.
    def last
      @mutex.synchronize { @last }
    end

    # Drops the snapshot; a load or use-check in progress then finishes as `connection.changed`.
    def clear
      @mutex.synchronize do
        @generation += 1
        @last = nil
      end
    end

    def load(kinds)
      kinds = Array(kinds)
      generation = @mutex.synchronize { @generation }
      refuse("library.kind_unavailable", nil) unless kinds.all? { |kind| NativeApi::KINDS.include?(kind) }
      me = @connection.with_access do |access, library, connection|
        found = @api.me(access)
        refuse("connection.changed", connection) unless [found["connection_id"], found["library_id"]] ==
                                                        [connection, library]
        found
      end
      pin = [me["connection_id"], me["library_id"]]
      unless me["fetch"] == "available"
        clear
        refuse(me["fetch"] == "paused" ? "library.paused" : "library.gone", pin[0])
      end

      previous = last
      previous = nil unless previous && previous["connection_id"] == pin[0]
      manifest = on(pin) { |access, library| @api.manifest(access, library, :etag => previous && previous["etag"]) }
      if manifest == :unchanged && kinds.all? { |kind| previous["rows"].key?(kind) }
        publish(previous, generation, pin)
        @connection.recovered(pin[0], :label => me["organization_name"])
        return previous
      end

      manifest = on(pin) { |access, library| @api.manifest(access, library) } if manifest == :unchanged
      snapshot = publish(build(manifest, kinds, me, pin), generation, pin)
      @connection.recovered(pin[0], :label => me["organization_name"])
      snapshot
    rescue NativeApi::ServiceRefusal => error
      clear if ENDED.include?(error.code)
      raise
    end

    # The use-check for a selection from the last loaded snapshot; returns the service's decision.
    def use_check(snapshot_id:, operation_id:, selections:)
      snapshot, generation = @mutex.synchronize { [@last, @generation] }
      refuse("connection.changed", nil) unless snapshot && snapshot["snapshot"]["id"] == snapshot_id

      pin = [snapshot["connection_id"], snapshot["library_id"]]
      checked = on(pin) do |access, library, connection|
        @api.use_check(access, library, :connection_id => connection, :snapshot_id => snapshot_id,
                                        :operation_id => operation_id, :selections => selections)
      end
      current = @mutex.synchronize { @generation == generation }
      refuse("connection.changed", pin[0]) unless current
      checked
    end

    private

    # Keeps `snapshot` as the last one unless the reader was cleared since the load began (a
    # disconnect or a new connection while its last request was in flight).
    def publish(snapshot, generation, pin)
      current = @mutex.synchronize do
        @last = snapshot if @generation == generation
        @generation == generation
      end
      refuse("connection.changed", pin[0]) unless current
      snapshot
    end

    # A request on the pinned connection and Library, or `connection.changed`.
    def on(pin)
      @connection.with_access do |access, library, connection|
        refuse("connection.changed", connection) unless [connection, library] == pin
        yield access, library, connection
      end
    end

    def build(manifest, kinds, me, pin)
      rows = {}
      revisions = {}
      kinds.each do |kind|
        summary = manifest["kinds"][kind]
        refuse("library.kind_unavailable", pin[0]) unless summary
        rows[kind] = read_kind(manifest, kind, summary, pin, library_name(me), revisions)
      end
      { "connection_id" => pin[0], "library_id" => pin[1], "etag" => manifest["etag"],
        "snapshot" => { "id" => manifest["snapshot_id"], "library_revision" => manifest["library_revision"],
                        "projection_schema_version" => manifest["projection_schema_version"] },
        "rows" => rows, "source_revisions" => revisions }.freeze
    end

    # A new Library has no label of its own yet; rows then name the firm.
    def library_name(me)
      me["library_label"].strip.empty? ? me["organization_name"] : me["library_label"]
    end

    def read_kind(manifest, kind, summary, pin, library_name, revisions)
      count = summary["count"]
      refuse("library.limit", pin[0]) if count > ROW_LIMIT
      wire_version = summary["wire_schema_version"]
      library_id = pin[1]
      rows = []
      seen = {}
      bytes = 0
      cursor = nil
      loop do
        page = on(pin) { |access, library|
          @api.page(access, library, manifest["snapshot_id"], kind, :cursor => cursor)
        }
        inconsistent!(pin) unless page["wire_schema_version"] == wire_version
        page["rows"].each do |row|
          record = row["record_id"]
          inconsistent!(pin) if seen.key?(record) || row["wire"]["id"] != record
          seen[record] = true
          revisions["#{kind}/#{library_id}/#{record}"] = row["record_revision"]
          rows << { "library_id" => library_id, "library_name" => library_name, "record_id" => record,
                    "wire_schema_version" => wire_version, "snapshot" => row["wire"] }
          # Composer budgets each kind's Batch; refuse as soon as this one is over it.
          bytes += JSON.generate(rows.last).bytesize + 1
          refuse("library.limit", pin[0]) if bytes > batch_bytes
        end
        inconsistent!(pin) if rows.length > count
        cursor = page["next_cursor"]
        break if cursor.nil?

        inconsistent!(pin) if page["rows"].empty?
      end
      inconsistent!(pin) unless rows.length == count
      rows
    end

    def batch_bytes
      BATCH_BYTES
    end

    def inconsistent!(pin)
      refuse("library.snapshot_inconsistent", pin[0])
    end

    # The connection learns what the load learned (a paused firm makes it unavailable).
    def refuse(code, connection_id)
      @connection.report(code, connection_id)
      raise Refusal.new(code, "The PH-Elements Library could not be loaded."), :cause => nil
    end
  end
end
