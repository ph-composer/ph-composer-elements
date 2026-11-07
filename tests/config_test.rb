# frozen_string_literal: true

require_relative "test_helper"

class ConfigTest < ConnectorTest
  def test_production_is_the_default_and_derives_the_service_identifiers
    config = PhComposerElements::Config.load(PhComposerElements::Settings.new)
    refute config.development?
    assert_equal "https://elements.bldgtyp.com/api/native/v2/broker", config.issuer
    assert_equal "https://elements.bldgtyp.com/api/native/v2/libraries", config.resource
    assert_equal "ph-composer-elements", config.client_id
  end

  def test_a_development_origin_needs_the_setting_and_a_loopback_host
    settings = PhComposerElements::Settings.new
    settings.write("developer_origin", "http://localhost:5173")
    config = PhComposerElements::Config.load(settings)
    assert config.development?
    assert_equal "http://localhost:5173/api/native/v2/broker", config.issuer

    ["http://elements.bldgtyp.com", "https://staging.example.test", "http://10.0.0.2:5173"].each do |origin|
      assert_refused { PhComposerElements::Config.new(:origin => origin, :development => true) }
    end
    assert_refused { PhComposerElements::Config.new(:origin => "http://localhost:5173") }
    assert_refused { PhComposerElements::Config.new(:origin => "https://localhost") }
  end

  def test_an_origin_is_bare
    ["https://user@elements.bldgtyp.com", "https://elements.bldgtyp.com/api", "https://elements.bldgtyp.com?x=1",
     "https://elements.bldgtyp.com#x", "elements.bldgtyp.com", nil, "https://[bad"].each do |origin|
      assert_refused { PhComposerElements::Config.new(:origin => origin) }
    end
    assert_equal "https://elements.bldgtyp.com", PhComposerElements::Config.new(:origin => "https://elements.bldgtyp.com/").origin
  end

  def test_the_launch_url_joins_a_consent_path_with_the_configured_origin_only
    config = PhComposerElements::Config.new
    assert_equal "https://elements.bldgtyp.com/connect/lh.abc_123", config.launch_url("/connect/lh.abc_123")
    ["https://evil.example/connect/x", "//evil.example/connect/x", "/connect/", "/connect/a/b", "/connect/a?b", nil]
      .each { |path| assert_refused { config.launch_url(path) } }
  end

  def test_settings_refuse_unknown_keys
    assert_raises(ArgumentError) { PhComposerElements::Settings.new.write("refresh_token", "x") }
  end

  private

  def assert_refused(&block)
    assert_raises(PhComposerElements::Refusal, &block)
  end
end
