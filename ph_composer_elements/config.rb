# frozen_string_literal: true

require "uri"
require_relative "refusal"

module PhComposerElements
  # Where the connector talks. Production is the default; a development origin is used only when
  # the explicit developer setting names one, and only on this computer's loopback interface.
  # The issuer and Library resource derive from the origin, as the service derives them.
  class Config
    PRODUCTION_ORIGIN = "https://elements.bldgtyp.com"
    CLIENT_ID = "ph-composer-elements"
    NATIVE_PREFIX = "/api/native/v1"
    CALLBACK_PATH = "/ph-elements/callback"
    SCOPE = "library.read"
    LOOPBACK_HOSTS = %w[localhost 127.0.0.1].freeze
    LAUNCH_PATH = %r{\A/connect/[A-Za-z0-9._~-]{1,256}\z}.freeze

    # The developer setting's key in the extension's SketchUp defaults section.
    DEVELOPER_ORIGIN = "developer_origin"

    attr_reader :origin, :client_id

    # `settings` reads the extension's own defaults (Settings). No setting is production.
    def self.load(settings)
      developer = settings.read(DEVELOPER_ORIGIN)
      developer.nil? ? new : new(:origin => developer, :development => true)
    end

    def initialize(origin: PRODUCTION_ORIGIN, development: false)
      uri = parse(origin)
      bare = uri.host && !uri.userinfo && [nil, "", "/"].include?(uri.path) && !uri.query && !uri.fragment
      raise Refusal.new("config.origin_invalid", "The PH-Elements address is invalid.") unless bare

      loopback = LOOPBACK_HOSTS.include?(uri.host)
      unless development ? loopback && %w[http https].include?(uri.scheme) : uri.scheme == "https" && !loopback
        raise Refusal.new("config.origin_invalid", "The PH-Elements address is invalid.")
      end

      @origin = "#{uri.scheme}://#{uri.host}#{uri.port == uri.default_port ? '' : ":#{uri.port}"}".freeze
      @development = development
      @client_id = CLIENT_ID
      freeze
    end

    def development?
      @development
    end

    def native_base
      "#{origin}#{NATIVE_PREFIX}"
    end

    def issuer
      "#{native_base}/broker"
    end

    def resource
      "#{native_base}/libraries"
    end

    # The consent page. The service returns a path only; no host in a response is trusted.
    def launch_url(launch_path)
      unless launch_path.is_a?(String) && LAUNCH_PATH.match?(launch_path)
        raise Refusal.new("broker.response_invalid", "The PH-Elements sign-in could not start.")
      end

      "#{origin}#{launch_path}"
    end

    private

    def parse(value)
      raise URI::InvalidURIError unless value.is_a?(String)

      URI.parse(value)
    rescue URI::InvalidURIError
      raise Refusal.new("config.origin_invalid", "The PH-Elements address is invalid.")
    end
  end
end
