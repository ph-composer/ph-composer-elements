# frozen_string_literal: true

require_relative "config"
require_relative "settings"
require_relative "http"
require_relative "native_api"
require_relative "credentials"
require_relative "refusals"
require_relative "host"
require_relative "connection"
require_relative "reader"
require_relative "provider"

module PhComposerElements
  # What the connector declares to PH-Composer's hosted Library seam (contract version 2) and the
  # connection factory PH-Composer calls. install.rb registers it.
  module Seam
    # The declaration's name, under the feature's id. PH-Composer keys the credential store by it.
    PROVIDER_KIND = "ph_elements.library.hosted"
    # No `settings`: the connector has none a user sets (the developer origin is a developer default).
    LIFECYCLE = %i[connect disconnect reauthorize].freeze
    # Only `poll_load` raises: every load failure is one of Refusals' diagnostics or PH-Composer's
    # own `library.provider_invalid` when a snapshot does not fit its Batch. The use check answers
    # instead of raising, and the lifecycle actions return at once.
    POLL_REFUSES = (Refusals::DIAGNOSTICS + %w[library.provider_invalid]).uniq.freeze
    REFUSES = { :begin_load => [], :poll_load => POLL_REFUSES,
                :cancel_load => [], :authorize_use => [], :connect => [], :disconnect => [],
                :reauthorize => [] }.freeze

    module_function

    # The Runtime of the connection PH-Composer made, or nil before it made one.
    def runtime
      @runtime
    end

    # Makes the Host; a harness whose timers cannot repeat sets one that polls by hand.
    def host_factory
      @host_factory ||= -> { Host.new }
    end

    def host_factory=(factory)
      @host_factory = factory
    end

    # PH-Composer calls the factory once per SketchUp process, on the main thread, with a context
    # carrying the declaration's name, its credential store and `changed`.
    def connection_factory(settings = Settings.new)
      lambda do |context|
        config = Config.load(settings)
        api = NativeApi.new(config, Http.new(config))
        made = host_factory.call
        connection = Connection.new(:config => config, :api => api, :settings => settings, :host => made,
                                    :changed => context.changed,
                                    :credentials => Credentials.new(context.credentials, context.provider_kind,
                                                                    :issuer => config.issuer))
        @runtime = Runtime.new(:connection => connection, :reader => Reader.new(connection, api), :host => made)
        connection
      end
    end
  end
end
