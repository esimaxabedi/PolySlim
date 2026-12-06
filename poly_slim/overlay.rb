# frozen_string_literal: true

# PolySlim - live viewport preview
# Draws the simplified mesh over the original selection, Skimp-style:
#   - translucent "ghost" fill of the decimated triangles
#   - thin wireframe of the triangle edges
#   - optional per-material ghost colours (View > Textures)
#   - floating status banner ("Smoothing (24.0%)...", "Cleaning (0)...")
#
# Uses the Sketchup::Overlay API (SU2023+, incl. 2026/2027). On older
# versions a lightweight Tool with the same drawing is used as fallback.

module PolySlim
  module PreviewRender
    GHOST_COLOR = Sketchup::Color.new(205, 208, 212, 96)  if defined?(Sketchup::Color)
    EDGE_COLOR  = Sketchup::Color.new(60, 64, 70, 210)    if defined?(Sketchup::Color)
    BANNER_BG   = Sketchup::Color.new(246, 168, 33, 235)  if defined?(Sketchup::Color)
    BANNER_FG   = Sketchup::Color.new(255, 255, 255, 255) if defined?(Sketchup::Color)

    module_function

    def render(view, tri_batches, line_pts, banner)
      unless tri_batches.empty?
        tri_batches.each do |color, pts|
          next if pts.empty?
          view.drawing_color = color
          view.draw(GL_TRIANGLES, pts)
        end
      end
      unless line_pts.empty?
        view.drawing_color = EDGE_COLOR
        view.line_width = 1
        view.draw(GL_LINES, line_pts)
      end
      if banner && !banner.to_s.empty?
        pt = view.camera.target
        view.draw_text(pt, banner, size: 16, bold: true, color: BANNER_FG)
      end
    rescue StandardError
      nil # never let a preview draw break the viewport
    end
  end

  # SU2023+ overlay -----------------------------------------------------------------
  if defined?(Sketchup::Overlay)
    class PreviewOverlay < Sketchup::Overlay
      attr_accessor :show_edges, :show_ghost
      attr_reader :banner

      def initialize(*_args)
        # Overlay constructor differs across versions: accept both
        # Overlay.new(description) and Overlay.new
        begin
          super('PolySlim Preview')
        rescue ArgumentError
          begin
            super()
          rescue StandardError
            nil
          end
        end
        @tri_batches = []   # [[color, [Point3d...]], ...]
        @line_pts    = []   # [Point3d, Point3d, ...] pairs
        @banner      = nil
        @show_edges  = true
        @show_ghost  = true
      end

      def set_preview(tri_batches, line_pts)
        @tri_batches = tri_batches
        @line_pts = line_pts
        invalidate_view
      end

      def banner=(text)
        @banner = text
        invalidate_view
      end

      def clear
        @tri_batches = []
        @line_pts = []
        @banner = nil
        invalidate_view
      end

      # anything to draw right now?
      def data?
        @tri_batches.any? { |_c, pts| !pts.empty? } || !@line_pts.empty?
      end

      # public redraw request (used by show/hide toggling)
      def invalidate
        invalidate_view
      end

      # 1-arg or 2-arg dispatch, depending on the SketchUp version
      def draw(view, _options = nil)
        return if !@show_ghost && !@show_edges
        return if @tri_batches.empty? && @line_pts.empty?
        PreviewRender.render(view, @show_ghost ? @tri_batches : [], @show_edges ? @line_pts : [], @banner)
      end

      private

      def invalidate_view
        Sketchup.active_model.active_view.invalidate
      rescue StandardError
        nil
      end
    end
  end

  # Pre-2023 fallback tool ------------------------------------------------------------
  class PreviewTool
    attr_accessor :show_edges, :show_ghost
    attr_reader :banner

    def initialize
      @tri_batches = []
      @line_pts = []
      @banner = nil
      @show_edges = true
      @show_ghost = true
    end

    def set_preview(tri_batches, line_pts)
      @tri_batches = tri_batches
      @line_pts = line_pts
      invalidate_view
    end

    def banner=(text)
      @banner = text
      invalidate_view
    end

    def clear
      set_preview([], [])
      @banner = nil
      invalidate_view
    end

    # anything to draw right now?
    def data?
      @tri_batches.any? { |_c, pts| !pts.empty? } || !@line_pts.empty?
    end

    # public redraw request (used by show/hide toggling)
    def invalidate
      invalidate_view
    end

    # keep clicks from disturbing the selection while previewing
    def onMouseDown(_flags, _x, _y, _view); true; end
    def onMouseMove(_flags, _x, _y, _view); nil; end
    def onSetCursor
      return UI.set_cursor(@cursor) if @cursor
      return unless UI.respond_to?(:create_cursor)
      @cursor = UI.create_cursor(File.join(PolySlim.dir, 'icons', 'polyslim_cursor.png'), 7, 1)
      UI.set_cursor(@cursor)
    rescue StandardError
      nil
    end
    def onCancel(_reason, _view)
      Sketchup.active_model.select_tool(nil)
    end
    def draw(view)
      PreviewRender.render(view, @show_ghost ? @tri_batches : [], @show_edges ? @line_pts : [], @banner)
    end

    private

    def invalidate_view
      Sketchup.active_model.active_view.invalidate
    rescue StandardError
      nil
    end
  end

  # Owner that hides the Overlay/Tool differences from the dialog ---------------------
  class Preview
    attr_accessor :show_edges, :show_ghost

    def initialize
      @impl = nil
      @mode = nil
      @show_edges = true
      @show_ghost = true
      @hidden = false
    end

    def attach
      return if @impl
      if defined?(Sketchup::Overlay)
        model = Sketchup.active_model
        ov = PreviewOverlay.new
        added = false
        begin
          added = model.overlays.add(ov)
        rescue StandardError
          added = false
        end
        if added
          @impl = ov
          @mode = :overlay
        end
      end
      return if @impl
      @impl = PreviewTool.new
      @mode = :tool
      select_impl_tool
    end

    def detach
      return unless @impl
      if @mode == :overlay
        begin
          Sketchup.active_model.overlays.remove(@impl)
        rescue StandardError
          nil
        end
      else
        begin
          Sketchup.active_model.select_tool(nil)
        rescue StandardError
          nil
        end
      end
      @impl = nil
      @mode = nil
      @hidden = false
    end

    def attached?
      !@impl.nil?
    end

    # A Tool only draws while it is the ACTIVE tool, so the fallback must be
    # selected on attach / show / set_preview, and deselected again when the
    # preview is hidden or cleared - otherwise it would keep eating clicks.
    def select_impl_tool
      return unless @mode == :tool && @impl
      Sketchup.active_model.select_tool(@impl)
    rescue StandardError
      nil
    end
    private :select_impl_tool

    def deselect_impl_tool
      return unless @mode == :tool
      Sketchup.active_model.select_tool(nil)
    rescue StandardError
      nil
    end
    private :deselect_impl_tool

    def set_preview(tri_batches, line_pts)
      attach
      @hidden = false
      apply_flags
      select_impl_tool
      @impl.set_preview(tri_batches, line_pts)
    end

    def banner=(text)
      @impl&.banner = text
    end

    def clear
      @impl&.clear
      deselect_impl_tool
    end

    # visibility control (kept data, just gated drawing)
    def show
      @hidden = false
      apply_flags
      select_impl_tool
    end

    def hide
      @hidden = true
      apply_flags
      deselect_impl_tool
    end

    def hidden?
      @hidden == true
    end

    def has_data?
      @impl&.data? == true
    end

    def sync_flags
      apply_flags
    end

    private

    def apply_flags
      return unless @impl
      @impl.show_ghost = @show_ghost && !@hidden
      @impl.show_edges = @show_edges && !@hidden
      @impl.invalidate if @impl.respond_to?(:invalidate)
    rescue StandardError
      nil
    end
  end
end
