# frozen_string_literal: true

# The small slice of the SketchUp API the connector touches: defaults, opening a URL in the
# external browser and timers. Timers do not fire on their own; a test runs them with
# `UI.run_timers`, which is how the main thread's polling is modelled. Every call records its
# thread, because SketchUp's API may only be called on the main thread.
module SketchupThreads
  @calls = []

  class << self
    def record(name)
      @calls << [name, Thread.current]
    end

    # The API calls made off the main thread.
    def off_main
      @calls.reject { |_name, thread| thread == Thread.main }.map(&:first)
    end

    def reset
      @calls = []
    end
  end
end

module Sketchup
  @defaults = {}
  @extensions = []

  class << self
    attr_reader :extensions

    def read_default(section, key, default = nil)
      SketchupThreads.record(:read_default)
      @defaults.fetch([section, key], default)
    end

    def write_default(section, key, value)
      SketchupThreads.record(:write_default)
      @defaults[[section, key]] = value
      true
    end

    def register_extension(extension, _load)
      @extensions << extension
      true
    end

    def version
      SketchupThreads.record(:version)
      "26.0.0"
    end

    def reset_stub
      @defaults = {}
      @extensions = []
      SketchupThreads.reset
    end

    # Every value written to defaults, for the tests that grep each surface for secrets.
    def defaults_dump
      @defaults.inspect
    end
  end
end

class SketchupExtension
  attr_accessor :description, :version, :creator
  attr_reader :name, :path

  def initialize(name, path)
    @name = name
    @path = path
  end
end

module UI
  @opened = []
  @timers = {}
  @next_timer = 0

  class << self
    attr_reader :opened

    def openURL(url) # rubocop:disable Naming/MethodName
      SketchupThreads.record(:openURL)
      @opened << url
      true
    end

    def start_timer(_seconds, repeat = false, &block)
      SketchupThreads.record(:start_timer)
      @next_timer += 1
      @timers[@next_timer] = [repeat, block]
      @next_timer
    end

    def stop_timer(id)
      SketchupThreads.record(:stop_timer)
      @timers.delete(id)
      nil
    end

    # Fires every pending timer once; one-shot timers are removed first, as SketchUp does.
    def run_timers
      @timers.to_a.each do |id, (repeat, block)|
        next unless @timers.key?(id)

        @timers.delete(id) unless repeat
        block.call
      end
      @timers.length
    end

    def reset_stub
      @opened = []
      @timers = {}
    end
  end
end
