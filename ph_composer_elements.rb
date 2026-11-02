# frozen_string_literal: true

require "sketchup.rb"
require "extensions.rb"

extension = SketchupExtension.new("PH-Elements Library", "ph_composer_elements/install")
extension.description = "Connects PH-Composer to a PH-Elements company Library (read-only)."
extension.version = "0.1.0"
extension.creator = "BLDGTYP"
Sketchup.register_extension(extension, true)
