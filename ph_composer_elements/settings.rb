# frozen_string_literal: true

module PhComposerElements
  # The extension's public, per-computer settings in SketchUp's defaults (never the SKP): the
  # developer origin and the current connection ID, which is public record identity and the key
  # the credential store needs after a restart. No credential is ever written here.
  class Settings
    SECTION = "PhComposerElements"
    KEYS = %w[developer_origin connection_id].freeze

    def read(key)
      check!(key)
      value = Sketchup.read_default(SECTION, key, nil)
      value.is_a?(String) && !value.empty? ? value : nil
    end

    def write(key, value)
      check!(key)
      Sketchup.write_default(SECTION, key, value.nil? ? "" : value.to_s)
      nil
    end

    private

    def check!(key)
      raise ArgumentError, "unknown setting" unless KEYS.include?(key)
    end
  end
end
