# frozen_string_literal: true

require_relative "refusal"
require_relative "config"
require_relative "settings"

# This extension never loads or edits PH-Composer's files. It registers through Composer's
# provider seam once PH-Composer has composed.
module PhComposerElements
  FEATURE_ID = "ph_elements.library"

  module_function

  # PH-Composer's hosted Library seam (contract version 2) is not released yet. Until it is, the
  # extension loads, registers nothing and says so once.
  def activate
    unless defined?(PhComposer::Library::Connection)
      warn "PH-Elements Library: this PH-Composer has no hosted Library support yet. Nothing registered."
      return false
    end

    false
  end
end

PhComposerElements.activate if defined?(Sketchup) && !defined?(PhComposerElements::NO_AUTOLOAD)
