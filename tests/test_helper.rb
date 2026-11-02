# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "support/sketchup_stub"

module PhComposerElements
  NO_AUTOLOAD = true
end

require_relative "../ph_composer_elements/install"

class ConnectorTest < Minitest::Test
  # A thread's value, or a failure instead of a hung suite.
  def value_within(thread, seconds = 5)
    assert thread.join(seconds), "the waiting thread did not finish"
    thread.value
  end

  def teardown
    Sketchup.reset_stub
    UI.reset_stub
    super
  end
end
