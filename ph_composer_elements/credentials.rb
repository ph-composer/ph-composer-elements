# frozen_string_literal: true

require "json"
require_relative "refusal"

module PhComposerElements
  # The connector's use of PH-Composer's credential store: one item per connection, keyed by the
  # provider's name and the connection's public ID, never a firm name or an email. The item holds
  # the refresh credential, the Library ID and the issuer that minted them; access credentials live
  # in memory only. An item minted by another issuer (a changed developer origin) or naming none is
  # never used: reading it asks for a new sign-in, so its credential is never sent elsewhere. The
  # store replaces an item in one call, so a crash mid-write leaves the last complete value.
  #
  # `store` is any object with `write(provider_id, connection_id, value)`, `read` (a String or nil)
  # and `delete`; any failure it raises becomes a coded Refusal without its message.
  class Credentials
    VERSION = 1

    # The stored secret. `inspect` names the Library only.
    class Stored
      attr_reader :refresh_token, :library_id

      def initialize(refresh_token:, library_id:)
        @refresh_token = refresh_token
        @library_id = library_id
        freeze
      end

      def inspect
        "#<#{self.class.name} library=#{library_id}>"
      end
      alias to_s inspect
    end

    def initialize(store, provider_id, issuer:)
      @store = store
      @provider_id = provider_id
      @issuer = issuer
    end

    def write(connection_id, refresh_token:, library_id:)
      value = JSON.generate({ "v" => VERSION, "issuer" => @issuer, "refresh_token" => refresh_token,
                              "library_id" => library_id })
      @store.write(@provider_id, connection_id, value)
      nil
    rescue StandardError, ScriptError
      raise Refusal.new("credential.write_failed", "The credential could not be stored."), :cause => nil
    end

    # The Stored item, or nil when there is none.
    def read(connection_id)
      value = @store.read(@provider_id, connection_id)
      return nil if value.nil?

      data = JSON.parse(value.dup.force_encoding(Encoding::UTF_8))
      spent = data.is_a?(Hash) && data["v"] == VERSION && data["spent"] == true
      raise Refusal.new("credential.spent", "The credential needs a new sign-in.") if spent
      unless data.is_a?(Hash) && data["issuer"] == @issuer
        raise Refusal.new("credential.issuer_mismatch", "The credential needs a new sign-in.")
      end
      unless data.is_a?(Hash) && data["v"] == VERSION && data["refresh_token"].is_a?(String) &&
             data["library_id"].is_a?(String)
        raise ArgumentError
      end

      Stored.new(:refresh_token => data["refresh_token"], :library_id => data["library_id"])
    rescue Refusal
      raise
    rescue StandardError, ScriptError
      raise Refusal.new("credential.read_failed", "The credential could not be read."), :cause => nil
    end

    # Replaces the item with a marker that holds no credential, so a restart can never send a spent
    # or refused credential again and still shows that a new sign-in is needed. Falls back to
    # erasing it. False when neither worked.
    def spend(connection_id)
      @store.write(@provider_id, connection_id, JSON.generate({ "v" => VERSION, "spent" => true }))
      true
    rescue StandardError, ScriptError
      delete(connection_id)
    end

    # Best effort: true when an item was erased. A failure is not raised, because erasing is what
    # every caller does on the way out of a connection.
    def delete(connection_id)
      @store.delete(@provider_id, connection_id) ? true : false
    rescue StandardError, ScriptError
      false
    end

    def inspect
      "#<#{self.class.name} #{@provider_id}>"
    end
    alias to_s inspect
  end
end
