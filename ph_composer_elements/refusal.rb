# frozen_string_literal: true

module PhComposerElements
  # A coded failure. The message is fixed text: no response body, URL, token or OS message is
  # ever kept, so an exception that reaches the Ruby Console or a crash report carries the code only.
  class Refusal < StandardError
    attr_reader :code

    def initialize(code, message = "The PH-Elements connection refused the request.")
      @code = code
      super(message)
    end

    def inspect
      "#<#{self.class.name} #{code}>"
    end
  end
end
