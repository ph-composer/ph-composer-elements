# frozen_string_literal: true

require_relative "refusal"
require_relative "config"
require_relative "settings"
require_relative "seam"

# This extension never loads or edits PH-Composer's files. It registers through Composer's hosted
# Library seam once PH-Composer has composed; PH-Composer installs it again whenever it composes.
module PhComposerElements
  FEATURE_ID = "ph_elements.library"
  REQUIRES = %w[ph_composer.library ph_composer.assemblies ph_composer.windows].freeze

  # The feature PH-Composer installs: one contract version 2 provider for the three kinds, with
  # PH-Composer's own adapters.
  module Feature
    def self.install(registry)
      feature = registry.feature(FEATURE_ID, :contract_version => 1, :requires => REQUIRES)
      feature.library_provider(Seam::PROVIDER_KIND, :contract_version => 2, :kinds => NativeApi::KINDS,
                                                    :lifecycle => Seam::LIFECYCLE, :refuses => Seam::REFUSES,
                                                    :connection => Seam.connection_factory) do |_registry|
        [Provider.new]
      end
    end
  end

  module_function

  # Registers the feature, or says once why it did not.
  def activate
    unless defined?(PhComposer::Library::Connection::Manager) && defined?(PhComposer::Registry) &&
           REQUIRES.all? { |id| PhComposer::Registry.installed?(id) }
      warn "PH-Elements Library: needs a PH-Composer with hosted Library support, loaded first. Nothing registered."
      return false
    end

    PhComposer::Registry.install([Feature])
    true
  rescue PhComposer::RegistrationError
    warn "PH-Elements Library: PH-Composer refused the registration. Nothing registered."
    false
  end
end

PhComposerElements.activate if defined?(Sketchup) && !defined?(PhComposerElements::NO_AUTOLOAD)
