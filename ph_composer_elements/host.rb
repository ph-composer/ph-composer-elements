# frozen_string_literal: true

module PhComposerElements
  # Runs blocking work (network, the loopback wait) on Ruby threads and brings results back to
  # SketchUp's main thread. Workers never call the SketchUp API: they `defer` blocks to a queue, and
  # a repeating UI timer, started on the main thread when the Host is made, runs them there and
  # keeps Ruby scheduled so workers progress.
  class Host
    POLL = 0.1

    # Call on the main thread (PH-Composer calls the connection factory there). `timer: false` is
    # for a host whose own polling calls `run_pending` (a test harness whose timers cannot repeat).
    def initialize(timer: true)
      @queue = Queue.new
      @timer = timer ? UI.start_timer(POLL, true) { run_pending } : nil
    end

    # Any thread: runs the block on the main thread at the next tick.
    def defer(&block)
      @queue << block
      nil
    end

    # Runs `work.call` on a worker thread, then `done.call(result, error)` on the main thread.
    def async(work, done)
      thread = Thread.new do
        result = work.call
        defer { done.call(result, nil) }
      rescue Exception => error # rubocop:disable Lint/RescueException
        # Anything a worker raises, even a ScriptError from a native call, must reach `done`, or
        # the connection would wait forever.
        defer { done.call(nil, error) }
      end
      thread.report_on_exception = false
      thread
    end

    def inspect
      "#<#{self.class.name}>"
    end
    alias to_s inspect

    # Main thread: runs every block deferred so far. The provider calls it before answering
    # PH-Composer, so a status change a worker deferred is visible in the same tick.
    def run_pending
      until @queue.empty?
        block = @queue.pop
        begin
          block.call
        rescue StandardError
          nil # A failing block must not stop the timer that carries the rest of the work.
        end
      end
    end
  end
end
