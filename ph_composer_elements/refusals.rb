# frozen_string_literal: true

module PhComposerElements
  # The service's refusal codes and what each means for PH-Composer: the connection's state (nil
  # when the connection itself is unaffected), the state of the Library load it interrupts, and
  # the code PH-Composer's diagnostics carry. PH-Composer keeps a provider's code only when it
  # reads `library.*`, so every code handed to it is one of those; the service's text never is.
  #
  # Connection states are PH-Composer's: disconnected, authorizing, connected,
  # reauthorization_required, unavailable. `stale` is a load outcome (reload), not a connection
  # state.
  module Refusals
    Outcome = Struct.new(:connection, :load, :diagnostic, keyword_init: true)

    REAUTHORIZE = Outcome.new(:connection => "reauthorization_required", :load => "unavailable",
                              :diagnostic => "library.reauthorization_required").freeze
    DISCONNECTED = Outcome.new(:connection => "disconnected", :load => "unavailable",
                               :diagnostic => "library.not_connected").freeze
    STALE = Outcome.new(:connection => nil, :load => "stale", :diagnostic => "library.reload_required").freeze

    def self.unavailable(diagnostic, connection = "unavailable")
      Outcome.new(:connection => connection, :load => "unavailable", :diagnostic => diagnostic).freeze
    end

    TABLE = {
      "auth.native_required" => REAUTHORIZE,
      "auth.invalid_token" => REAUTHORIZE,
      "auth.token_kind" => REAUTHORIZE,
      "auth.revoked" => REAUTHORIZE,
      "auth.mfa_required" => REAUTHORIZE,
      "auth.provider_unavailable" => unavailable("library.service_unavailable"),
      "library.paused" => unavailable("library.paused"),
      "library.gone" => unavailable("library.gone"),
      "library.not_found" => unavailable("library.not_found"),
      "library.snapshot_superseded" => STALE,
      "library.snapshot_invalid" => STALE,
      "library.cursor_invalid" => STALE,
      "library.selection_invalid" => STALE,
      "library.limit" => unavailable("library.limit"),
      "broker.transaction_expired" => DISCONNECTED,
      "broker.callback_invalid" => DISCONNECTED,
      "broker.client_invalid" => DISCONNECTED,
      "broker.pkce_invalid" => DISCONNECTED,
      "broker.code_invalid" => DISCONNECTED,
      "broker.rate_limited" => unavailable("library.rate_limited"),
      # The connector's own codes.
      "network.unsent" => unavailable("library.offline"),
      "network.lost" => unavailable("library.offline"),
      "network.response_invalid" => unavailable("library.service_unavailable"),
      "callback.expired" => DISCONNECTED,
      "callback.cancelled" => DISCONNECTED,
      "callback.unavailable" => DISCONNECTED,
      "callback.denied" => DISCONNECTED,
      "credential.write_failed" => REAUTHORIZE,
      "credential.read_failed" => REAUTHORIZE,
      "credential.spent" => REAUTHORIZE,
      "connection.reauthorization_required" => REAUTHORIZE,
      "connection.not_connected" => DISCONNECTED,
      "connection.changed" => STALE,
      "library.kind_unavailable" => unavailable("library.kind_unavailable", nil),
      "library.snapshot_inconsistent" => unavailable("library.snapshot_inconsistent", nil)
    }.freeze

    # Any other code (an unknown service code, `http.<status>`) is the service being unavailable.
    FALLBACK = unavailable("library.service_unavailable")

    def self.outcome(code)
      TABLE.fetch(code, FALLBACK)
    end
  end
end
