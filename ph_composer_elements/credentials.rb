# frozen_string_literal: true

require "digest"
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
  # Two more items sit beside the connections', under fixed names no connection ID can take (IDs are
  # UUIDs): the pointer to the current connection, written in the same store so it is as durable as
  # the credential it points to (SketchUp's defaults reach disk only on a clean quit), and the
  # credentials a Disconnect or a replacement still owes the service a revoke for, kept until the
  # service answers, so a quit or an outage cannot lose the revoke.
  #
  # `store` is any object with `write(provider_id, connection_id, value)`, `read` (a String or nil)
  # and `delete`; any failure it raises becomes a coded Refusal without its message.
  class Credentials
    VERSION = 1
    POINTER = "current"
    # Owed revokes are kept per issuer (`revoke-owed-` and a digest of the issuer), so a changed
    # developer origin neither sends nor erases another issuer's.
    OWED = "revoke-owed"
    # Enough for every Disconnect and replacement between two starts; the oldest goes first, also
    # when the list would not fit PH-Composer's item size (its CredentialStore::MAX_BYTES).
    OWED_LIMIT = 8
    ITEM_BYTES = 2_560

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
      @owed_key = "#{OWED}-#{Digest::SHA256.hexdigest(issuer.to_s)[0, 16]}"
    end

    attr_reader :owed_key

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

    # The current connection's public ID, or nil when none is set.
    def pointer
      value = @store.read(@provider_id, POINTER)
      return nil if value.nil?

      data = JSON.parse(value.dup.force_encoding(Encoding::UTF_8))
      id = data.is_a?(Hash) && data["v"] == VERSION ? data["connection_id"] : nil
      raise ArgumentError unless id.is_a?(String) && !id.empty?

      id
    rescue StandardError, ScriptError
      raise Refusal.new("credential.read_failed", "The credential could not be read."), :cause => nil
    end

    def point(connection_id)
      @store.write(@provider_id, POINTER, JSON.generate({ "v" => VERSION, "connection_id" => connection_id }))
      nil
    rescue StandardError, ScriptError
      raise Refusal.new("credential.write_failed", "The credential could not be stored."), :cause => nil
    end

    # Best effort: true when the pointer is gone (or was never set).
    def unpoint
      @store.delete(@provider_id, POINTER)
      true
    rescue StandardError, ScriptError
      false
    end

    # The credentials still owed a revoke at this issuer; empty when the store cannot be read.
    # Another issuer's are never returned. Callers serialize `owe` and `paid` (the connection's lock).
    def owed
      owed_list
    rescue StandardError, ScriptError
      []
    end

    # Best effort: records that `token` is owed a revoke. False when the store refused, and a list
    # that could not be read is never written over.
    def owe(token)
      tokens = ((owed_list - [token]) + [token]).last(OWED_LIMIT)
      tokens = tokens.drop(1) while tokens.length > 1 && owed_value(tokens).bytesize > ITEM_BYTES
      save_owed(tokens)
    rescue StandardError, ScriptError
      false
    end

    # Best effort: `token` was revoked, or the service will never accept it.
    def paid(token)
      tokens = owed_list
      return true unless tokens.include?(token)

      save_owed(tokens - [token])
    rescue StandardError, ScriptError
      false
    end

    def inspect
      "#<#{self.class.name} #{@provider_id}>"
    end
    alias to_s inspect

    private

    def owed_list
      value = @store.read(@provider_id, @owed_key)
      return [] if value.nil?

      data = JSON.parse(value.dup.force_encoding(Encoding::UTF_8))
      return [] unless data.is_a?(Hash) && data["v"] == VERSION && data["issuer"] == @issuer

      Array(data["tokens"]).select { |token| token.is_a?(String) && !token.empty? }
    end

    def owed_value(tokens)
      JSON.generate({ "v" => VERSION, "issuer" => @issuer, "tokens" => tokens })
    end

    def save_owed(tokens)
      if tokens.empty?
        @store.delete(@provider_id, @owed_key)
      else
        @store.write(@provider_id, @owed_key, owed_value(tokens))
      end
      true
    rescue StandardError, ScriptError
      false
    end
  end
end
