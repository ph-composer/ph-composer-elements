# frozen_string_literal: true

require "json"
require_relative "refusal"
require_relative "native_api"
require_relative "mapping"

module PhComposerElements
  # Loads a Library snapshot into memory: the manifest, then every page of each requested kind,
  # checked before anything is handed on. A load is all or nothing; the last complete snapshot of
  # each kind is kept in memory for the session (never on disk) and reused while the manifest's
  # ETag still names it. PH-Composer loads one kind at a time and each open model loads on its own,
  # so a use-check may name any snapshot this connection loaded for that kind, not only the latest:
  # the reader remembers which (ids only, no rows) until it is cleared. The result is plain data shaped as
  # PH-Composer's v1 rows (mapped from the service's version 2 rows, `Mapping`) plus the Batch-v2
  # transport (`snapshot` and `source_revisions`) and, per kind, the coded warnings for rows left
  # out; converting it to PH-Composer's objects is the provider's job (provider.rb).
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
    # What PH-Composer's measure (`JSON.generate(batch.to_h)`) adds around the rows and warnings.
    BATCH_OVERHEAD = JSON.generate({ "rows" => [], "warnings" => [], "unavailable" => [], "freshness" => {} })
                         .bytesize
    ENDED = %w[library.paused library.gone].freeze
    # How many (kind, snapshot) pairs a use-check can still name; the oldest are forgotten first.
    LOADED_LIMIT = 256
    # The worker's `cancelled` callable, read before each request and before publishing.
    CANCEL = :ph_composer_elements_load_cancelled

    def initialize(connection, api)
      @connection = connection
      @api = api
      @last = nil
      @snapshots = {}
      @loaded = {}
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

    # Drops every snapshot; a load or use-check in progress then finishes as `connection.changed`.
    def clear
      @mutex.synchronize do
        @generation += 1
        @last = nil
        @snapshots = {}
        @loaded = {}
      end
    end

    # `cancelled`, when given, is asked before each request: a load PH-Composer cancelled stops at
    # the next one and publishes nothing.
    def load(kinds, cancelled: nil)
      Thread.current[CANCEL] = cancelled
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

      previous = @mutex.synchronize { kept(kinds) }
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
    ensure
      Thread.current[CANCEL] = nil
    end

    # The use-check for a selection from a snapshot this connection loaded for every kind in it, in
    # that snapshot's Library (`library_id`, when given, must name it); returns the service's decision.
    def use_check(snapshot_id:, operation_id:, selections:, library_id: nil)
      kinds = Array(selections).map { |selection| selection.is_a?(Hash) ? selection["kind"] : nil }.uniq
      pins, generation = @mutex.synchronize do
        [kinds.map { |kind| @loaded["#{kind}/#{snapshot_id}"] }.uniq, @generation]
      end
      pin = pins.length == 1 ? pins.first : nil
      refuse("connection.changed", nil) unless pin && (library_id.nil? || library_id == pin[1])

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
      cancelled!
      current = @mutex.synchronize do
        if @generation == generation
          @last = snapshot
          snapshot["rows"].each_key do |kind|
            @snapshots[kind] = snapshot
            remember("#{kind}/#{snapshot['snapshot']['id']}", pin)
          end
        end
        @generation == generation
      end
      refuse("connection.changed", pin[0]) unless current
      snapshot
    end

    # The one snapshot every kind in `kinds` was last loaded from, or nil. Compared by identity: a
    # snapshot can be tens of megabytes.
    def kept(kinds)
      found = kinds.map { |kind| @snapshots[kind] }.uniq(&:object_id)
      found.length == 1 ? found.first : nil
    end

    # Under the lock.
    def remember(key, pin)
      @loaded.delete(key)
      @loaded[key] = pin.dup.freeze
      @loaded.delete(@loaded.keys.first) while @loaded.length > LOADED_LIMIT
    end

    # Ends a cancelled load without telling the connection anything.
    def cancelled!
      check = Thread.current[CANCEL]
      raise Refusal.new("load.cancelled", "The PH-Elements Library load was cancelled."), :cause => nil if check&.call
    end

    # A request on the pinned connection and Library, or `connection.changed`.
    def on(pin)
      cancelled!
      @connection.with_access do |access, library, connection|
        refuse("connection.changed", connection) unless [connection, library] == pin
        yield access, library, connection
      end
    end

    def build(manifest, kinds, me, pin)
      rows = {}
      revisions = {}
      warnings = {}
      kinds.each do |kind|
        summary = manifest["kinds"][kind]
        refuse("library.kind_unavailable", pin[0]) unless summary
        rows[kind], warnings[kind] = read_kind(manifest, kind, summary, pin, library_name(me), revisions)
      end
      { "connection_id" => pin[0], "library_id" => pin[1], "etag" => manifest["etag"],
        "snapshot" => { "id" => manifest["snapshot_id"], "library_revision" => manifest["library_revision"],
                        "projection_schema_version" => manifest["projection_schema_version"] },
        "rows" => rows, "source_revisions" => revisions, "warnings" => warnings }.freeze
    end

    # A new Library has no label of its own yet; rows then name the firm.
    def library_name(me)
      me["library_label"].strip.empty? ? me["organization_name"] : me["library_label"]
    end

    # The kind's mapped rows and the warnings for rows left out. The envelope checks (served count,
    # `id` against `record_id`, no repeats) run on every served row; a row PH-Composer would refuse
    # for its name is then left out with its source revision, as one coded warning. PH-Composer's
    # Batch budget is checked on what it will measure: the mapped rows and the warnings.
    def read_kind(manifest, kind, summary, pin, library_name, revisions)
      count = summary["count"]
      wire_version = summary["wire_schema_version"]
      library_id = pin[1]
      rows = []
      warnings = []
      served = 0
      seen = {}
      bytes = BATCH_OVERHEAD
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
          served += 1
          mapped = Mapping.composer_row(kind, row["wire"])
          if Mapping.nameless?(mapped)
            list = warnings
            entry = { "code" => Mapping::NAMELESS, "kind" => kind, "library_id" => library_id, "record_id" => record }
          else
            revisions["#{kind}/#{library_id}/#{record}"] = row["record_revision"]
            list = rows
            entry = { "library_id" => library_id, "library_name" => library_name, "record_id" => record,
                      "wire_schema_version" => Mapping::COMPOSER_WIRE_VERSION, "snapshot" => mapped }
          end
          # Composer budgets each kind's Batch (`JSON.generate(batch.to_h)`); refuse as soon as this one
          # is over it. A comma separates an entry from the one before it in its array.
          bytes += JSON.generate(entry).bytesize + (list.empty? ? 0 : 1)
          list << entry
          refuse("library.limit", pin[0]) if bytes > batch_bytes || rows.length > row_limit
        end
        inconsistent!(pin) if served > count
        cursor = page["next_cursor"]
        break if cursor.nil?

        inconsistent!(pin) if page["rows"].empty?
      end
      inconsistent!(pin) unless served == count
      [rows, warnings]
    end

    def batch_bytes
      BATCH_BYTES
    end

    def row_limit
      ROW_LIMIT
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
