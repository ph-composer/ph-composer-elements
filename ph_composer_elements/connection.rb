# frozen_string_literal: true

require_relative "refusal"
require_relative "refusals"
require_relative "config"
require_relative "pkce"
require_relative "loopback"
require_relative "native_api"
require_relative "credentials"
require_relative "host"

module PhComposerElements
  # One PH-Elements connection for this SketchUp process: the sign-in, the credentials, refresh
  # and disconnect. PH-Composer makes it, reads `status` and calls the lifecycle actions on the main
  # thread; the Library reads call `with_access` from worker threads. The SketchUp API (defaults,
  # the browser, `changed`) is only ever called on the main thread, through the Host.
  #
  # Credentials. The refresh credential is in memory and in PH-Composer's credential store, keyed
  # by the connection ID; the access credential is in memory only and lasts 300 seconds. The
  # public connection ID is kept in the same store (Credentials#point), so a restart, even after a
  # crash, can find the stored item. A revoke the service has not yet answered is owed in the store
  # too, and sent again at the next start.
  # The store is called from worker threads as well as the main thread, never while waiting for the
  # main thread.
  #
  # Refresh is single-flight: one refresh at a time, and every caller waiting on it gets its
  # result. The refresh credential is single-use, so it is taken out of use before the request is
  # sent; if the answer may have been acted on and was not received (`Http::Lost`), that credential
  # is spent and the connection needs a new sign-in. It is never sent again: the service treats a
  # reused refresh credential as theft and revokes the connection. Only a request that never left,
  # or one the service refused without acting (its own 503 or 429), puts it back, and then the next
  # attempt waits out a short backoff.
  class Connection
    LABEL = "PH-Elements"
    # A connection whose stored item the store would neither mark nor erase: SketchUp's defaults
    # name it so a restart never uses it.
    ABANDONED = "abandoned_connection_id"
    SKEW = 30
    BACKOFF = 15
    # The service's own answers that mean it rolled back without consuming the credential.
    RETRYABLE = %w[auth.provider_unavailable broker.rate_limited].freeze

    def initialize(config:, api:, credentials:, settings:, host: nil, changed: -> {}, browser: nil,
                   clock: nil, listener: nil)
      @config = config
      @api = api
      @credentials = credentials
      @settings = settings
      @host = host || Host.new
      @changed = changed
      @browser = browser || ->(url) { UI.openURL(url) }
      @clock = clock || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
      @listener = listener || ->(path) { Loopback.new(:path => path) }
      @mutex = Mutex.new
      @refreshed = ConditionVariable.new
      @observers = []
      @state = "disconnected"
      @diagnostic = nil
      @pairing = nil
      @refreshing = false
      @attempt = 0
      @prior = nil
      @waiting = nil
      @retry_at = nil
      @backoff_code = nil
      @epoch = 0
      clear_memory
      # A store that refused the restore (a locked keychain the user did not unlock) is not asked again.
      return unless @mutex.synchronize { restore }

      owed = @credentials.owed
      @mutex.synchronize { abandon_owed(owed) }
      owed.each { |token| retire(token) }
    end

    def inspect
      "#<#{self.class.name} #{@state}>"
    end
    alias to_s inspect

    # PH-Composer's view: state, label and the public connection ID. Never a credential. The label
    # names the firm once a read has learned it, within PH-Composer's 200 characters.
    def status
      @mutex.synchronize do
        label = @label && !@label.strip.empty? ? "#{LABEL}: #{@label.strip}"[0, 200] : LABEL
        value = { "state" => @state, "label" => label, "connection_id" => @connection_id }
        # While signing in, the code the consent page shows, so the user can match the two.
        value["pairing_display"] = @pairing if @state == "authorizing" && @pairing
        value
      end
    end

    # The `library.*` code for the last failure, for PH-Composer's diagnostics; nil when connected.
    def diagnostic
      @mutex.synchronize { @diagnostic }
    end

    def connection_id
      @mutex.synchronize { @connection_id }
    end

    # Called (on any thread) whenever the connection's credentials stop being the ones a reader
    # loaded with: disconnect, a refused credential, a new connection.
    def on_forget(&block)
      @observers << block
      nil
    end

    # Main thread. Starts the browser consent and returns at once; the outcome arrives through
    # `changed`. A connection already held stays usable until the new one replaces it, and stays
    # if the new sign-in does not finish.
    def connect
      label = installation_label
      attempt = @mutex.synchronize do
        return nil if @state == "authorizing"

        @attempt += 1
        @prior = credentials? ? @state : nil
        transition("authorizing", nil)
        @attempt
      end
      @host.async(-> { authorize(attempt, label) }, ->(_result, error) { authorized(attempt, error) })
      nil
    end

    # Main thread. A new sign-in that replaces this connection; the old one is revoked when the new
    # one is stored.
    def reauthorize
      connect
    end

    # Main thread. Erases the local credential and revokes the connection at the service; the
    # erasure does not wait for, or depend on, the revoke's answer, and the revoke runs off the main
    # thread with the credential still in memory (including one a refresh has in flight). Until the
    # service answers, the credential is kept only as an owed revoke, which the next start sends if
    # this one cannot. A sign-in in progress is cancelled. Imported copies in models are untouched.
    def disconnect
      token = @mutex.synchronize do
        @attempt += 1
        @waiting&.close
        @waiting = nil
        id = @connection_id
        held = [@refresh_token, @in_flight, @revocable, @access_token].compact.first || stored_token(id)
        clear_memory
        transition("disconnected", nil)
        @credentials.owe(held) if held
        if id
          @credentials.unpoint
          @credentials.delete(id)
        end
        held
      end
      forget
      retire(token) if token
      notify
      nil
    end

    # No settings of its own yet; the development origin is a developer default (README).
    def settings
      nil
    end

    # Worker thread. Yields `(access_token, library_id, connection_id)`. An access credential the
    # service calls invalid is refreshed once, single-flight, and the call is retried once.
    def with_access
      access, library, connection = access_token
      begin
        yield access, library, connection
      rescue NativeApi::ServiceRefusal => error
        raise unless error.code == "auth.invalid_token"

        access, library, connection = access_token(:stale => access)
        yield access, library, connection
      end
    rescue NativeApi::ServiceRefusal, Http::Unsent, Http::Lost => error
      report(error.code, connection)
      raise
    end

    # Any thread. What a Library read learned about connection `connection_id`. A refused credential
    # needs a new sign-in; anything else (a paused firm, an offline service) is kept as the
    # diagnostic and leaves the connection usable for the next load. A report about a connection
    # this one no longer holds changes nothing.
    def report(code, connection_id)
      outcome = Refusals.outcome(code)
      changed = @mutex.synchronize do
        next false unless connection_id && connection_id == @connection_id

        before = @state
        if outcome.connection == "reauthorization_required"
          drop_credentials
        else
          @diagnostic = outcome.diagnostic
        end
        before != @state
      end
      forget if outcome.connection == "reauthorization_required" && changed
      notify if changed
    end

    # Any thread. A successful read on connection `connection_id`: the last diagnostic is cleared and
    # the firm's name kept for the label.
    def recovered(connection_id, label: nil)
      changed = @mutex.synchronize do
        next false unless connection_id == @connection_id

        before = @label
        @label = label if label
        @diagnostic = nil if @state == "connected"
        before != @label
      end
      notify if changed
    end

    private

    # Every change of the credentials in use starts a new epoch; a refresh begun in an older epoch
    # is not applied.
    def clear_memory
      @epoch += 1
      @access_token = nil
      @access_expires = nil
      @refresh_token = nil
      @in_flight = nil
      @revocable = nil
      @library_id = nil
      @connection_id = nil
      @label = nil
      @retry_at = nil
    end

    def credentials?
      @connection_id && (@refresh_token || @in_flight || @access_token)
    end

    def transition(state, diagnostic)
      @state = state
      @diagnostic = diagnostic
      @pairing = nil
    end

    def notify
      @host.defer { @changed.call }
    end

    def forget
      @observers.each(&:call)
    end

    # Under the lock, on the main thread when made. A restart finds the connection by its public
    # ID; a missing or unreadable credential for a known connection needs a new sign-in. False
    # when the store could not be read.
    def restore
      connection_id = @credentials.pointer
      return true unless connection_id && connection_id != @settings.read(ABANDONED)

      @connection_id = connection_id
      stored = @credentials.read(connection_id)
      if stored
        @refresh_token = stored.refresh_token
        @library_id = stored.library_id
        transition("connected", nil)
      else
        transition("reauthorization_required", Refusals::REAUTHORIZE.diagnostic)
      end
      true
    rescue Refusal => error
      transition("reauthorization_required", Refusals.outcome(error.code).diagnostic)
      error.code != "credential.read_failed"
    end

    # Worker thread: the whole sign-in, from transaction to stored credential.
    def authorize(attempt, label)
      pkce = Pkce.new
      waiting = @listener.call(Config::CALLBACK_PATH)
      current!(attempt) { @waiting = waiting }
      started = @api.create_transaction(:redirect_uri => waiting.redirect_uri, :state => pkce.state,
                                        :challenge => pkce.challenge, :installation_label => label)
      launch = started["launch_url"]
      current!(attempt) { @pairing = started["pairing_display"] }
      notify
      @host.defer do
        # Main thread, later: a Disconnect or a newer Connect since the transaction was made
        # abandons this attempt, and its consent page must not open.
        next waiting.close unless @mutex.synchronize { attempt == @attempt }

        @browser.call(launch)
      rescue StandardError
        waiting.close
      end
      callback = waiting.await(:state => pkce.state, :issuer => @config.issuer)
      raise Refusal, "callback.denied" if callback.error

      tokens = @api.exchange(:code => callback.code, :verifier => pkce.verifier, :redirect_uri => waiting.redirect_uri)
      adopt(attempt, tokens)
      me = begin
        @api.me(tokens.access_token)
      rescue NativeApi::ServiceRefusal, Http::Unsent, Http::Lost => error
        report(error.code, tokens.connection_id)
        nil
      end
      return nil unless me

      recovered(tokens.connection_id, :label => me["organization_name"])
      report(me["fetch"] == "paused" ? "library.paused" : "library.gone", tokens.connection_id) unless
        me["fetch"] == "available"
      nil
    ensure
      waiting&.close
    end

    # Raises `callback.cancelled` unless `attempt` is still the current sign-in; else runs the block
    # under the lock.
    def current!(attempt)
      @mutex.synchronize do
        raise Refusal, "callback.cancelled" unless attempt == @attempt

        yield
      end
    end

    # Worker thread: stores the new connection and makes it current, under the lock, so a cancelled
    # attempt writes nothing. Each store write leaves a state a restart can finish from: the new
    # credential (and any connection it replaces) is owed its revoke before the pointer moves, the
    # pointer moves before the credential is written, and the new credential's debt is settled only
    # once it is stored. A failed write leaves the connection held before, if any; the new one is
    # revoked.
    def adopt(attempt, tokens)
      current, replaced = @mutex.synchronize do
        next [false, nil] unless attempt == @attempt

        prior = [@connection_id, [@refresh_token, @in_flight, @revocable].compact.first || stored_token(@connection_id)]
        replacing = prior[0] && prior[0] != tokens.connection_id && prior[1]
        @credentials.owe(tokens.refresh_token)
        @credentials.owe(prior[1]) if replacing
        begin
          @credentials.point(tokens.connection_id)
          @credentials.write(tokens.connection_id, :refresh_token => tokens.refresh_token,
                                                   :library_id => tokens.library_id)
        rescue Refusal
          # The held connection stays; it stays owed only if the pointer cannot go back to it.
          @credentials.paid(prior[1]) if repoint(prior[0]) && replacing
          next [:unstored, nil]
        end
        @credentials.paid(tokens.refresh_token)
        clear_memory
        @connection_id = tokens.connection_id
        @library_id = tokens.library_id
        @refresh_token = tokens.refresh_token
        @access_token = tokens.access_token
        @access_expires = @clock.call + tokens.expires_in
        @waiting = nil
        @prior = nil
        transition("connected", nil)
        [true, prior]
      end
      unless current == true
        @credentials.delete(tokens.connection_id) if current
        revoke(tokens.refresh_token)
        raise Refusal, current ? "credential.write_failed" : "callback.cancelled"
      end
      old_id, old_token = replaced
      forget if old_id
      return unless old_id && old_id != tokens.connection_id

      @credentials.delete(old_id)
      settle_revoke(old_token) if old_token
    end

    # Main thread: the sign-in's outcome. A failed sign-in returns to the connection held before
    # it, if any; otherwise the refusal's state, and `unavailable` when only the service was (no
    # credential is held then, so Connect is the way back).
    def authorized(attempt, error)
      @mutex.synchronize do
        next unless attempt == @attempt

        @waiting = nil
        if error && @state == "authorizing"
          code = error.is_a?(Refusal) ? error.code : "network.lost"
          outcome = Refusals.outcome(code)
          if @prior && credentials?
            transition(@prior, nil)
          else
            transition(outcome.connection || "unavailable", outcome.diagnostic)
          end
        end
        @prior = nil
      end
      notify
    end

    # Main thread.
    def installation_label
      version = defined?(Sketchup) && Sketchup.respond_to?(:version) ? Sketchup.version.to_s.split(".").first : nil
      version&.match?(/\A\d{1,4}\z/) ? "PH-Composer on SketchUp 20#{version}" : "PH-Composer on SketchUp"
    end

    # A current access credential, refreshing when it is missing, near expiry, or the one the
    # caller presents as `stale`. Waits for a refresh in progress instead of starting a second.
    def access_token(stale: nil)
      spent = @mutex.synchronize do
        loop do
          unless credentials? && %w[connected unavailable authorizing].include?(@state)
            raise Refusal, @connection_id ? "connection.reauthorization_required" : "connection.not_connected"
          end
          if @access_token && @access_token != stale && @clock.call < @access_expires - SKEW
            return [@access_token, @library_id, @connection_id]
          end
          break unless @refreshing

          @refreshed.wait(@mutex)
        end
        raise Refusal, "connection.reauthorization_required" unless @refresh_token
        raise Refusal, @backoff_code if @retry_at && @clock.call < @retry_at

        # The stored item becomes the no-credential marker before the credential is sent, so a
        # crash before the answer is stored leaves a connection that needs a new sign-in, never one
        # that sends a consumed credential again.
        unless @credentials.spend(@connection_id)
          drop_credentials
          raise Refusal, "credential.write_failed"
        end
        @refreshing = true
        @in_flight = @refresh_token
        @refresh_token = nil
        @access_token = nil
        [@in_flight, @connection_id, @library_id, @epoch]
      end
      refresh(*spent)
    end

    def refresh(token, connection_id, library_id, epoch)
      tokens = begin
        @api.refresh(token)
      rescue Http::Unsent, NativeApi::ServiceRefusal => error
        retryable = error.is_a?(Http::Unsent) || RETRYABLE.include?(error.code)
        retry_after = error.respond_to?(:retry_after) ? error.retry_after : nil
        settle(epoch) do
          retryable ? put_back(token, error.code, retry_after) : drop_credentials(token)
        end
        raise
      rescue StandardError
        settle(epoch) { drop_credentials(token) }
        raise
      end
      refused = nil
      settle(epoch, :always => true) do
        refused = adopt_refresh(tokens, connection_id, library_id, epoch)
        drop_credentials(tokens.refresh_token) if refused && @epoch == epoch
      end
      if refused
        revoke(tokens.refresh_token)
        raise Refusal, refused
      end
      [tokens.access_token, library_id, connection_id]
    end

    # Under the lock, so a disconnect or a refused credential cannot interleave with the store write:
    # nil when the new pair is stored and current, else the refusal code. A refresh begun in an
    # older epoch is refused even when the connection ID is unchanged.
    def adopt_refresh(tokens, connection_id, library_id, epoch)
      return "connection.reauthorization_required" unless @epoch == epoch && @connection_id == connection_id
      return "connection.reauthorization_required" unless [tokens.connection_id, tokens.library_id] ==
                                                          [connection_id, library_id]

      begin
        @credentials.write(connection_id, :refresh_token => tokens.refresh_token, :library_id => library_id)
      rescue Refusal => error
        return error.code
      end
      @in_flight = nil
      @refresh_token = tokens.refresh_token
      @access_token = tokens.access_token
      @access_expires = @clock.call + tokens.expires_in
      @retry_at = nil
      nil
    end

    # Ends the single flight: applies the outcome (only while `epoch` is still current, unless
    # `always`) and wakes every waiter, whatever the block raises.
    def settle(epoch, always: false)
      changed = false
      dropped = false
      @mutex.synchronize do
        begin
          if always || @epoch == epoch
            before = @state
            yield
            changed = before != @state
            dropped = changed && @state == "reauthorization_required"
          end
        ensure
          @refreshing = false
          @refreshed.broadcast
        end
      end
      forget if dropped
      notify if changed
    end

    # Under the lock. The request never reached the service, or the service refused it without
    # acting: the credential is still good, after a backoff, and goes back into the store.
    def put_back(token, code, retry_after)
      @in_flight = nil
      begin
        @credentials.write(@connection_id, :refresh_token => token, :library_id => @library_id)
      rescue Refusal
        return drop_credentials(token)
      end
      @refresh_token = token if @refresh_token.nil?
      @retry_at = @clock.call + [BACKOFF, retry_after.to_i].max
      @backoff_code = code
      @diagnostic = Refusals.outcome(code).diagnostic
    end

    # Under the lock. The stored refresh credential is spent or refused: the item becomes a marker
    # with no credential, so a restart shows that a new sign-in is needed and never sends it again.
    # If the store refuses both the marker and the erasure, the public connection ID is cleared
    # instead, so a restart cannot find the item. The last credential stays in memory only, so a
    # later disconnect can still revoke the connection at the service.
    def drop_credentials(revocable = nil)
      @epoch += 1
      if @connection_id && !@credentials.spend(@connection_id) && !@credentials.unpoint
        orphan = @connection_id
        @host.defer { @settings.write(ABANDONED, orphan) }
      end
      @revocable = revocable || @refresh_token || @in_flight || @revocable
      @access_token = nil
      @refresh_token = nil
      @in_flight = nil
      transition("reauthorization_required", Refusals::REAUTHORIZE.diagnostic) if @connection_id
    end

    # Worker thread, never under the lock: owes the revoke, then sends it.
    def revoke(token)
      @mutex.synchronize { @credentials.owe(token) }
      settle_revoke(token)
    end

    # Under the lock. The refresh credential stored for `connection_id` when none is in memory (a
    # restore whose read the store refused), so it can still be revoked; nil when unreadable.
    def stored_token(connection_id)
      connection_id && @credentials.read(connection_id)&.refresh_token
    rescue Refusal
      nil
    end

    # Under the lock, best effort: the pointer back on `connection_id` (nil clears it). True when
    # it is there.
    def repoint(connection_id)
      return @credentials.unpoint unless connection_id

      @credentials.point(connection_id)
      true
    rescue Refusal
      false
    end

    # Under the lock, at start. A credential both restored and owed a revoke was being disconnected
    # or replaced when the last process ended: it is never used again.
    def abandon_owed(owed)
      return unless @refresh_token && owed.include?(@refresh_token)

      @credentials.unpoint
      @credentials.delete(@connection_id)
      clear_memory
      transition("disconnected", nil)
    end

    # Any thread: revokes an owed credential off the main thread.
    def retire(token)
      @host.async(-> { settle_revoke(token) }, ->(_result, _error) {})
    end

    # Worker thread. Revokes `token` and forgets the debt once the service has answered, or has
    # refused it in its own words. A request that never arrived, a lost or unreadable answer, a
    # rate limit, a server error or a refusal without the service's code (an edge or a proxy)
    # keeps it owed for the next start. A token too malformed to send is forgotten.
    def settle_revoke(token)
      settled = begin
        @api.revoke(token)
      rescue Http::Unsent, Http::Lost
        false
      rescue NativeApi::ServiceRefusal => error
        error.status < 500 && error.status != 429 && !error.code.start_with?("http.") &&
          !RETRYABLE.include?(error.code)
      rescue Refusal
        true
      end
      @mutex.synchronize { @credentials.paid(token) } if settled
      settled
    end
  end
end
