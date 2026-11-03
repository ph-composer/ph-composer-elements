# frozen_string_literal: true

require "securerandom"
require_relative "refusal"
require_relative "refusals"
require_relative "native_api"

module PhComposerElements
  # PH-Composer's contract version 2 provider for the firm's Library: Materials, Frames and Glazings
  # read through the one connection. PH-Composer makes a Provider per lookup, so it holds nothing;
  # the reader and the loads in flight live in the Runtime the connection factory made (Seam).
  class Provider
    ID = "ph_elements.library.firm"
    LABEL = "PH-Elements"

    def initialize(runtime = -> { Seam.runtime })
      @runtime = runtime
    end

    def id
      ID
    end

    def provider_kind
      Seam::PROVIDER_KIND
    end

    def label
      LABEL
    end

    def kinds
      NativeApi::KINDS
    end

    def begin_load(kind, connection:, operation:) # rubocop:disable Lint/UnusedMethodArgument
      runtime.begin_load(kind, operation)
    end

    def poll_load(operation)
      runtime.poll_load(operation)
    end

    def cancel_load(operation)
      runtime.cancel_load(operation)
    end

    def authorize_use(operation_id:, snapshot_id:, selection:) # rubocop:disable Lint/UnusedMethodArgument
      runtime.authorize_use(snapshot_id, selection)
    end

    def inspect
      "#<#{self.class.name}>"
    end
    alias to_s inspect

    private

    def runtime
      @runtime.call || raise(Runtime.coded("library.not_connected"))
    end
  end

  # What the provider's callbacks share for this SketchUp process: the connection, its reader, the
  # host and the loads in flight. PH-Composer calls every callback on the main thread and polls a
  # load with its own timer, so a load runs on a worker and `poll_load` only looks. `authorize_use`
  # is the one callback that waits on the network: PH-Composer refuses an answer later than five
  # seconds, so it waits at most USE_SECONDS and then answers `unavailable`.
  #
  # Failures reach PH-Composer as its own coded error with a `library.*` diagnostic from
  # `Refusals`, which the declaration lists; any other failure becomes `library.provider_failed`.
  class Runtime
    USE_SECONDS = 4.0
    PENDING = Object.new.freeze

    attr_reader :connection, :reader, :host

    def self.coded(code)
      PhComposer::Library::Error.new(code, "The PH-Elements Library could not be loaded.")
    end

    def initialize(connection:, reader:, host:)
      @connection = connection
      @reader = reader
      @host = host
      @mutex = Mutex.new
      @loads = {}
    end

    def inspect
      "#<#{self.class.name}>"
    end
    alias to_s inspect

    # Starts one kind's load on a worker and returns at once. The worker also builds the Batch,
    # whose checks and deep copy are too slow for the main thread at 20,000 rows; a cancelled load
    # stops at its next request.
    def begin_load(kind, operation)
      id = operation.id
      @mutex.synchronize { @loads[id] = PENDING }
      cancelled = -> { @mutex.synchronize { !@loads.key?(id) } }
      work = -> { revisioned(@reader.load([kind], :cancelled => cancelled), kind) }
      @host.async(work, lambda do |batch, error|
        @mutex.synchronize { @loads[id] = [batch, error] if @loads.key?(id) }
      end)
      nil
    end

    # nil while the load runs; then the kind's rows as a RevisionedBatch, or its coded failure.
    def poll_load(operation)
      @host.run_pending
      done = @mutex.synchronize do
        raise Runtime.coded("library.reload_required") unless @loads.key?(operation.id)

        result = @loads[operation.id]
        result.equal?(PENDING) ? nil : @loads.delete(operation.id)
      end
      return nil unless done

      batch, error = done
      raise translate(error), :cause => nil if error

      batch
    end

    # The worker finishes on its own; its answer is dropped.
    def cancel_load(operation)
      @mutex.synchronize { @loads.delete(operation.id) }
      nil
    end

    # PH-Composer's answer for the selection `[{kind, library_id, record_id, source_revision}]`. A
    # connection whose credential was refused has dropped its snapshots, but PH-Composer still holds
    # the catalog: that needs a new sign-in, not a reload.
    def authorize_use(snapshot_id, selection)
      return "reauthorization_required" if reauthorization_required?

      items = Array(selection)
      libraries = items.map { |item| item["library_id"] }.uniq
      return "reload_required" unless !items.empty? && libraries.length == 1

      selections = items.map do |item|
        { "kind" => item["kind"], "record_id" => item["record_id"], "record_revision" => item["source_revision"] }
      end
      worker = Thread.new do
        [@reader.use_check(:snapshot_id => snapshot_id, :operation_id => SecureRandom.uuid,
                           :selections => selections, :library_id => libraries.first), nil]
      rescue Exception => error # rubocop:disable Lint/RescueException
        [nil, error]
      end
      finished = worker.join(USE_SECONDS)
      @host.run_pending
      return "unavailable" unless finished

      checked, error = worker.value
      return checked["decision"] unless error

      reauthorization_required? ? "reauthorization_required" : answer_for(error)
    end

    private

    def reauthorization_required?
      @connection.status["state"] == "reauthorization_required"
    end

    def code_of(error)
      error.respond_to?(:code) && error.code.is_a?(String) ? error.code : nil
    end

    # PH-Composer's own coded errors (its Batch checks) pass as they are.
    def translate(error)
      return error if error.is_a?(PhComposer::Library::Error)

      code = code_of(error)
      return Runtime.coded("library.provider_failed") unless code

      Runtime.coded(Refusals.outcome(code).diagnostic)
    end

    def answer_for(error)
      code = code_of(error)
      return "unavailable" unless code

      outcome = Refusals.outcome(code)
      return "reauthorization_required" if outcome.connection == "reauthorization_required"
      return "reload_required" if outcome.load == "stale"

      "unavailable"
    end

    # One kind of a loaded snapshot, with that kind's source revisions only (PH-Composer refuses a
    # revision keyed to another kind; a snapshot loaded for several kinds holds them all). The
    # service numbers a Library that never had a record revision 0, which PH-Composer's snapshot
    # cannot carry: that load ends as `library.empty`, not as an invalid answer.
    def revisioned(snapshot, kind)
      raise Runtime.coded("library.empty") if snapshot["snapshot"]["library_revision"].zero?

      prefix = "#{kind}/"
      revisions = snapshot["source_revisions"].select { |key, _revision| key.start_with?(prefix) }
      batch = PhComposer::Library::Provider::Batch.new(:rows => snapshot["rows"].fetch(kind), :warnings => [],
                                                       :unavailable => [], :freshness => {})
      PhComposer::Library::Provider::RevisionedBatch.new(:batch => batch, :snapshot => snapshot["snapshot"],
                                                         :source_revisions => revisions)
    end
  end
end
