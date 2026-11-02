# frozen_string_literal: true

require "securerandom"
require "digest"

module PhComposerElements
  # One sign-in's proof key and state (RFC 7636, S256), from SecureRandom and held in memory only.
  # `inspect` names neither, so the object can never print its secrets.
  class Pkce
    attr_reader :verifier, :state

    def initialize
      @verifier = SecureRandom.urlsafe_base64(48, false)
      @state = SecureRandom.urlsafe_base64(32, false)
    end

    def self.challenge(verifier)
      [Digest::SHA256.digest(verifier)].pack("m0").tr("+/", "-_").delete("=")
    end

    def challenge
      Pkce.challenge(verifier)
    end

    def inspect
      "#<#{self.class.name}>"
    end
    alias to_s inspect
  end
end
