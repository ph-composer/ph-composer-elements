# frozen_string_literal: true

require_relative "test_helper"
require_relative "integration/local_stack"

class IntegrationReceiptTest < ConnectorTest
  SECRET = "synthetic-csrf-0123456789abcdef"

  def test_a_failure_is_reported_by_code_or_class_never_by_message
    parse_error = begin
      JSON.parse("{\"csrf_token\": \"#{SECRET}\"")
    rescue JSON::ParserError => error
      error
    end
    [parse_error, RuntimeError.new(SECRET), PhComposerElements::Refusal.new("network.lost", SECRET)].each do |error|
      refute_includes LocalStack.diagnostic(error), SECRET
    end
    assert_equal "PhComposerElements::Refusal network.lost",
                 LocalStack.diagnostic(PhComposerElements::Refusal.new("network.lost"))
  end

  def test_a_receipt_with_any_difference_fails
    assert_includes LocalStack.failures({ "failure" => "RuntimeError" }), "connected"
    passing = LocalStack::EXPECTED.merge("rows" => { "materials" => 1 })
    assert_empty LocalStack.failures(passing)
    assert_equal ["rows"], LocalStack.failures(passing.merge("rows" => { "materials" => 0 }))
  end
end
