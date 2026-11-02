# frozen_string_literal: true

require_relative "config"
require_relative "settings"
require_relative "http"
require_relative "native_api"
require_relative "credentials"
require_relative "connection"
require_relative "reader"

module PhComposerElements
  # The only place that names PH-Composer's hosted Library seam (contract version 2), so a rename
  # in PH-Composer's review changes this file alone. Registration itself waits for that seam to
  # ship; until then nothing here is called by PH-Composer.
  module Seam
    # The declaration's name. PH-Composer keys the credential store by it.
    PROVIDER_KIND = "ph_elements.library"

    module_function

    # PH-Composer calls the factory once per SketchUp process with a context carrying the
    # declaration's name, its credential store and `changed` (call on the main thread when the
    # status changes outside a lifecycle action).
    def connection_factory(settings = Settings.new)
      lambda do |context|
        config = Config.load(settings)
        api = NativeApi.new(config, Http.new(config))
        Connection.new(:config => config, :api => api, :settings => settings, :changed => context.changed,
                       :credentials => Credentials.new(context.credentials, context.provider_kind))
      end
    end
  end
end
