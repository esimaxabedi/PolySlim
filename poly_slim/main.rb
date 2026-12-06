# frozen_string_literal: true

# PolySlim - main module: paths, menu, toolbar, command, controller singleton.
# Loaded by the extension registrar (../poly_slim.rb) or manually:
#   load '/path/to/poly_slim/main.rb'

require 'sketchup.rb'

module PolySlim
  unless defined?(self::VERSION)
    VERSION = '2.1.4'.freeze
    DIR = File.dirname(__FILE__).freeze
    PLUGIN_ROOT = File.dirname(DIR).freeze
  end

  # load in dependency order
  ['compat.rb', 'qem.rb', 'stats.rb', 'native.rb', 'extractor.rb',
   'rebuilder.rb', 'overlay.rb', 'dialog.rb'].each do |f|
    require File.join(DIR, f)
  end

  @controller = nil

  class << self
    def dir
      DIR
    end

    def controller
      @controller ||= DialogController.new
    end

    def show_dialog
      return if unsupported?
      controller.show
    end

    def unsupported?
      @unsupported
    end

    def check_platform
      # Overlay preview needs SU2023+; everything else works on SU2020+.
      if Sketchup.version.to_i < 20
        msg = "PolySlim requires SketchUp 2020 or newer (best on 2023+ where the " \
              "live overlay preview is available). Found SketchUp #{Sketchup.version}."
        UI.messagebox(msg)
        @unsupported = true
      else
        @unsupported = false
      end
    rescue StandardError
      @unsupported = false
    end

    def diagnostics
      native_line =
        if Native.available?
          "Native engine: C++ kernel #{Native::VERSION} loaded (binary: #{Native.variant_name})"
        else
          err = Native.last_error || 'no binary present for this Ruby'
          "Native engine: NOT loaded (#{err}) - using the built-in Ruby decimator"
        end
      lines = ["PolySlim v#{VERSION}",
               "SketchUp #{Sketchup.version} - Ruby #{RUBY_VERSION} (#{RUBY_PLATFORM})",
               native_line,
               "The C++ kernel activates for meshes >= #{PolySlim::Decimator::NATIVE_MIN_TRIS} " \
               'triangles; smaller meshes always use Ruby, and it needs SketchUp 2024+ on Windows.',
               "Preview API: #{defined?(Sketchup::Overlay) ? 'Sketchup::Overlay' : 'Tool fallback'}"]
      c = @controller
      lines.push("UI: #{c.state_report}") if c
      lines.join("\n")
    rescue StandardError => e
      "PolySlim diagnostics error: #{e.message}"
    end

    # Best-effort texture repair: re-applies each selected textured face's
    # own UV projection. Useful when UVs were lost after paste/scale or when
    # a decimated face shows misplaced texture.
    def repair_textures
      model = Sketchup.active_model
      faces = model.selection.grep(Sketchup::Face)
      return UI.messagebox('Select faces to repair their texture placement.') if faces.empty?
      model.start_operation('PolySlim Repair Textures', true)
      fixed = 0
      faces.each do |f|
        [true, false].each do |front|
          mat = front ? f.material : f.back_material
          next if mat.nil?
          proj = f.get_texture_projection(mat, front)
          next if proj.nil?
          pts = f.vertices.map(&:position)
          pairs = pts.map { |p| [p, p.transform(proj)] }
          f.position_material(mat, pairs, front)
          fixed += 1
        end
      end
      model.commit_operation
      model.active_view.invalidate
      UI.messagebox("PolySlim: re-projected #{fixed} material side(s).")
    rescue StandardError => e
      model.abort_operation rescue nil
      UI.messagebox("PolySlim texture repair failed: #{e.message}")
    end

    def create_command
      cmd = UI::Command.new('Simplify Selection') { PolySlim.show_dialog }
      cmd.tooltip = 'PolySlim — Simplify Selection'
      cmd.status_bar_text = 'Reduce the polygon count of the selected objects'
      cmd.menu_text = 'Simplify Selection...'
      cmd.small_icon = File.join(DIR, 'icons', 'polyslim_16.png')
      cmd.large_icon = File.join(DIR, 'icons', 'polyslim_24.png')
      cmd.set_validation_proc do
        Sketchup.active_model.selection.empty? ? MF_GRAYED : MF_ENABLED
      end
      cmd
    end

    def build_ui
      check_platform
      return if unsupported?

      cmd = create_command

      # every UI piece installs independently: if one API call behaves
      # differently on some SketchUp build, the rest still work
      begin
        toolbar = UI::Toolbar.new('PolySlim')
        toolbar.add_item(cmd)
        toolbar.restore
        @toolbar = toolbar
      rescue StandardError => e
        warn("PolySlim: toolbar unavailable (#{e.message})")
      end

      begin
        menu = UI.menu('Extensions').add_submenu('PolySlim')
        menu.add_item(cmd)
        menu.add_separator
        menu.add_item(UI::Command.new('Repair Texture Placement') { PolySlim.repair_textures })
        menu.add_item(UI::Command.new('Diagnostics') { UI.messagebox(PolySlim.diagnostics) })
      rescue StandardError => e
        warn("PolySlim: menu unavailable (#{e.message})")
      end

      begin
        # right-click on a selection
        UI.add_context_menu_handler do |ctx_menu|
          sel = Sketchup.active_model.selection
          next if sel.empty?
          ok = sel.grep(Sketchup::Face).any? ||
               sel.grep(Sketchup::Group).any? ||
               sel.grep(Sketchup::ComponentInstance).any?
          next unless ok
          ctx_menu.add_item('Simplify Selection (PolySlim)') { PolySlim.show_dialog }
          if sel.grep(Sketchup::Face).any?
            ctx_menu.add_item('Repair Texture Placement (PolySlim)') { PolySlim.repair_textures }
          end
        end
      rescue StandardError => e
        warn("PolySlim: context menu unavailable (#{e.message})")
      end
    end
  end

  # app observer: reset the controller when the active model changes.
  # Works with both observer APIs: Class-based (SketchUp 2024+/2027) and
  # Module-based (older versions).
  #
  # SketchUp 2025/2026 hardening: observer callbacks run inside SketchUp's
  # own dispatch loop, and community reports tie extension crashes around
  # model switching to exceptions raised there. Every callback therefore
  # accepts any argument list (splat) and swallows its own errors.
  begin
    AppWatcher = PolySlim.make_observer(Sketchup::AppObserver) do
      def initialize(owner)
        @owner = owner
      end

      def onNewModel(*_args)
        begin
          c = @owner.instance_variable_get(:@controller)
          c&.close
          c&.cleanup
          @owner.instance_variable_set(:@controller, nil)
        rescue StandardError
          nil
        end
      end

      def onOpenModel(*_args); end

      def onQuitActiveModel(*_args); end
    end
    # never attach a second watcher after a reload
    unless @app_watcher
      @app_watcher = AppWatcher.new(PolySlim)
      Sketchup.add_observer(@app_watcher)
    end
  rescue StandardError => e
    # observers are optional - the plugin still works without them
    warn("PolySlim: model observer not installed (#{e.message})")
  end
end

PolySlim.build_ui
