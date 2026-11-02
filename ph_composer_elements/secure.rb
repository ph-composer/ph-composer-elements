# frozen_string_literal: true

require "digest"

module PhComposerElements
  module Secure
    module_function

    # Constant-time equality for secrets of any length (Ruby 2.7's openssl has no secure compare).
    # Both sides are hashed first, so the loop always runs over 32 bytes.
    def equal?(left, right)
      return false unless left.is_a?(String) && right.is_a?(String)

      a = Digest::SHA256.digest(left.b).bytes
      b = Digest::SHA256.digest(right.b).bytes
      a.zip(b).reduce(0) { |sum, (x, y)| sum | (x ^ y) }.zero?
    end
  end
end
