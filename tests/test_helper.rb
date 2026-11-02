# frozen_string_literal: true

require "minitest/autorun"
require_relative "support/sketchup_stub"

module PhComposerElements
  NO_AUTOLOAD = true
end

require_relative "../ph_composer_elements/install"

class ConnectorTest < Minitest::Test
  def teardown
    Sketchup.reset_stub
    UI.reset_stub
    super
  end
end
