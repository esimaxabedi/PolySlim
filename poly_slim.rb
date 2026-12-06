# frozen_string_literal: true

# PolySlim - SketchUp extension registrar
# Drop this file (+ the poly_slim folder) into Plugins, or install PolySlim.rbz.
# Compatible with SketchUp 2020-2027 (live overlay preview on 2023+).

require 'sketchup.rb'
require 'extensions.rb'

module PolySlim
  unless defined?(self::PLUGIN_ROOT)
    PLUGIN_ROOT = File.dirname(__FILE__).freeze
  end
end

begin
  extension = SketchupExtension.new('PolySlim — Simplify', File.join(PolySlim::PLUGIN_ROOT, 'poly_slim', 'main'))
  extension.description = 'Reduce the polygon count of selected geometry with a live, Skimp-style preview (QEM edge-collapse decimation).'
  extension.version     = '2.1.4'
  extension.creator     = 'PolySlim'
  extension.copyright   = "2026 PolySlim"
  Sketchup.register_extension(extension, true)
rescue StandardError => e
  # keep SketchUp alive even if registration fails
  begin
    UI.messagebox("PolySlim failed to register: #{e.message}")
  rescue StandardError
    nil
  end
end
