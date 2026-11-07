# frozen_string_literal: true

module PhComposerElements
  # PH-Elements' version 2 Library rows mapped to PH-Composer's version 1 wire rows
  # (ph-elements `context/COMPOSER_CONNECTION.md`, "Catalog decoupling (version 2)"). PH-Elements
  # serves every saved record in its own field names and judges none; the connector maps each row
  # and leaves out the ones PH-Composer would refuse for their name, reporting each as a coded
  # warning that PH-Composer words for the user.
  module Mapping
    # PH-Elements' row version this mapping reads, and PH-Composer's that it writes.
    SERVICE_WIRE_VERSION = 2
    COMPOSER_WIRE_VERSION = 1
    # PH-Composer's code for a row whose required name is missing (its own admission's code).
    NAMELESS = "library.row_required_invalid"

    module_function

    # PH-Composer's row for one service row. Numbers and text pass verbatim, nulls kept; nothing
    # is invented but PH-Composer's empty `product_code` and Glazing `description`.
    def composer_row(kind, wire)
      row = { "id" => wire["id"], "name" => wire["name"], "notes" => wire["comments"],
              "datasheet_links" => links(wire["external_links"]), "color" => wire["color"] }
      case kind
      when "materials"
        type = wire["material_type"]
        row["category"] = type == "uncategorized" ? "" : type
        row.merge!(wire.slice("conductivity_w_mk", "density_kg_m3", "specific_heat_j_kgk", "emissivity"))
      when "frames"
        row.merge!("manufacturer" => wire["manufacturer"], "product_code" => "", "position" => wire["location"],
                   "operation" => wire["operation"])
        row.merge!(wire.slice("width_m", "uf_w_m2k", "psi_g_w_mk"))
      when "glazings"
        row.merge!("manufacturer" => wire["manufacturer"], "product_code" => "", "description" => "")
        row.merge!(wire.slice("ug_w_m2k", "g_value"))
      end
      row
    end

    # Whether PH-Composer would refuse the row for its name: blank, or not text.
    def nameless?(row)
      !row["name"].is_a?(String) || row["name"].strip.empty?
    end

    def links(value)
      Array(value).filter_map { |link| link["url"] if link.is_a?(Hash) && link["url"].is_a?(String) }
    end
    private_class_method :links
  end
end
