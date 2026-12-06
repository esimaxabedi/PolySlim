# frozen_string_literal: true

require 'json'

# PolySlim - HtmlDialog controller (v2)
# Owns the dialog, the preview pipeline and the Apply flow.
#
# Preview pipeline (animated):
#   slider / transport / params  ->  debounce  ->  QEM decimation in ~30 ms
#   chunks on UI.start_timer ("Smoothing (x.x%)...")  ->
#   "Cleaning (n)..."  ->  "Removing Isolated (n)..."  ->  ghost+wireframe
#   overlay preview, dialog updates "Faces: N" and "-xx.x%".
#
# Large meshes (>= Decimator::NATIVE_MIN_TRIS) take the native fast path
# when the C++ extension is built: one-shot decimation with the VM lock
# released, so the viewport stays responsive; the result follows the same
# QEM semantics as the Ruby stepper.
#
# Reduction modes: percentage of the original faces, or an absolute target
# face count (distributed across targets proportionally).
#
# Protected edges (boundary / sharp crease / UV seam) are computed per
# target by the Extractor and honoured by both decimators.
#
# Apply bakes the previewed mesh into the model inside a single undoable
# operation, re-extracts, and resets. Shared definitions ask the user to
# make unique first, apply to all instances, or cancel.

module PolySlim
  class DialogController
    STRENGTH_STEP_SMALL = 1
    STRENGTH_STEP_LARGE = 10
    DEBOUNCE = 0.30
    TICK = 0.05
    CHUNK_MS = 30
    DEFAULT_SHARP_ANGLE = 35.0
    DEFAULT_TOLERANCE = 2.0
    # momentary preview: the wireframe stays on screen briefly, then hides
    FLASH_SECONDS = 2.2       # Preview button press
    IDLE_HIDE_SECONDS = 2.5   # after the last slider / computation update

    def initialize
      @dlg = nil
      @preview = Preview.new
      @targets = []
      @orig_tris = 0
      @orig_verts = 0
      @vol0 = 0.0
      @strength = 0
      @opts = {
        edges: true, textures: true, smooth: true,
        boundary: true, uvseam: true, sharp: DEFAULT_SHARP_ANGLE,
        tol: DEFAULT_TOLERANCE
      }
      @mode = :percent
      @target_count = 500
      @units = 0
      @gen = 0
      @timer = nil
      @debounce = nil
      @hide_timer = nil
      @busy = false
      @closing = false
      @sel_observer = nil
      @observed_model = nil
      @script_error = nil
      @script_error_shown = false
      @poll_timer = nil
      @retry_timer = nil
      @last_sel_count = nil
      @targets_extracted = false
      @results = []
      @decimators = []
    end

    attr_reader :preview

    # ------------------------------------------------------------------ show

    def show
      # HtmlDialog has no close callback in the official SketchUp API, so a
      # dialog closed via the OS close button is detected lazily here, right
      # before reopening: stop timers, detach the preview, re-observe, then
      # build a fresh dialog.
      cleanup if @dlg && !@dlg.visible?
      return restore_and_focus if @dlg
      @dlg = UI::HtmlDialog.new(
        dialog_title: "PolySlim — Simplify v#{VERSION}",
        width: 300, height: 640,
        min_width: 300, min_height: 560,
        resizable: true,
        style: UI::HtmlDialog::STYLE_DIALOG
      )
      attach_callbacks(@dlg)
      @dlg.set_file(File.join(PolySlim.dir, 'html', 'dialog.html'))
      attach_selection_observer
      @dlg.show
      # don't depend on the page's 'ready' callback: the sketchup JS bridge
      # is injected asynchronously on some SketchUp builds (2025/2026 CEF),
      # so the page's load event can fire before it exists and 'ready' is
      # lost - the UI would stay disabled forever. Extract and push right
      # away, re-push after a short delay, and start the selection poll.
      begin
        refresh_selection(reset_strength: true)
      rescue StandardError
        nil
      end
      @retry_timer = UI.start_timer(0.8, false) do
        begin
          refresh_selection(reset_strength: false) if visible? && !@busy && !@closing
          push_state
        rescue StandardError
          nil
        end
      end
      start_selection_poll
    end

    def visible?
      @dlg&.visible? == true
    end

    def close
      @dlg&.close
    end

    # -------------------------------------------------- selection observer

    def attach_selection_observer
      return unless SelectionWatcher
      model = Sketchup.active_model
      @sel_observer = SelectionWatcher.new(self)
      begin
        model.selection.add_observer(@sel_observer)
        # remember WHICH model's selection we observe: onNewModel fires when
        # the new model is already active, so cleanup must detach from the
        # stored (old) model, not from active_model - detaching from the
        # wrong model leaked the observer on the closed model, which
        # SketchUp 2025/2026 punishes with errors/crashes on File > Open
        @observed_model = model
      rescue StandardError
        @sel_observer = nil
        @observed_model = nil
      end
    end

    def notify_selection_changed
      # ignore selection noise while the dialog is closed or busy; a dialog
      # closed via the OS close button is reset lazily in #show
      return if @busy || @closing || !visible?
      UI.stop_timer(@debounce) if @debounce
      @debounce = UI.start_timer(DEBOUNCE, false) { refresh_selection }
    end

    # Selection observer built via PolySlim.make_observer: SketchUp 2024+
    # ships observers as Classes, older versions as Modules - this works
    # with both (see compat.rb). Callbacks never raise into SketchUp's
    # dispatch loop (SU2025/2026 crash hardening - see compat/main).
    SelectionWatcher = if defined?(Sketchup::SelectionObserver)
                         PolySlim.make_observer(Sketchup::SelectionObserver) do
                           def initialize(owner)
                             @owner = owner
                           end

                           def onSelectionBulkChange(_selection)
                             safe_notify
                           end

                           def onSelectionAdded(_selection, _entity)
                             safe_notify
                           end

                           def onSelectionRemoved(_selection, _entity)
                             safe_notify
                           end

                           def onSelectionCleared(_selection)
                             safe_notify
                           end

                           private

                           def safe_notify
                             @owner.notify_selection_changed
                           rescue StandardError
                             nil
                           end
                         end
                       end

    # ------------------------------------------------------- pipeline steps

    def refresh_selection(reset_strength: false)
      return if @closing
      model = Sketchup.active_model
      @last_sel_count = model.selection.respond_to?(:count) ? model.selection.count : -1
      begin
        @targets = Extractor.extract(model.selection, protect: protect_opts)
        @orig_tris = @targets.sum(&:orig_tris)
        @orig_verts = @targets.sum(&:orig_verts)
        @vol0 = @targets.sum { |t| Stats.volume(t.verts, t.tris) }
        @strength = 0 if reset_strength || @orig_tris.zero?
        @gen += 1
        stop_timers
        @preview.clear
        if @orig_tris.positive?
          push_state
          schedule_preview(0.0) if @strength.positive?
        else
          push_state
          push_status(model.selection.empty? ?
            'Select objects, then drag the slider.' :
            'Selection has no simplifiable faces - select faces, groups or components.')
        end
      rescue StandardError => e
        @targets = []
        @orig_tris = 0
        @orig_verts = 0
        @vol0 = 0.0
        @strength = 0
        push_state
        push_status("Extraction failed: #{e.message}")
        warn("PolySlim: extraction error - #{e.class}: #{e.message}\n#{e.backtrace.first(6).join("\n")}")
      end
    end

    def protect_opts
      {
        boundary: @opts[:boundary],
        sharp: @opts[:sharp],
        uvseam: @opts[:uvseam]
      }
    end
    private :protect_opts

    def schedule_preview(delay = DEBOUNCE)
      stop_timers
      @gen += 1
      gen = @gen
      @debounce = UI.start_timer(delay, false) do
        @debounce = nil
        compute_preview(gen)
      end
    end

    def compute_preview(gen)
      return push_state if gen != @gen
      begin
        @preview.attach
        @preview.show
        if @orig_tris.zero?
          @preview.clear
          return push_state
        end
        if !reduction_active?
          @results = @targets.map { |t| [t.verts, t.tris, { removed_degenerate: 0, removed_isolated: 0 }] }
          show_results(banner: nil)
          return
        end

        plan = decimate_plan
        if Decimator.native_worthwhile?(@orig_tris)
          native_preview(plan, gen)
        else
          start_ruby_stepper(plan, gen)
        end
      rescue StandardError => e
        push_status("Preview failed: #{e.message}")
        warn("PolySlim: preview error - #{e.class}: #{e.message}\n#{e.backtrace.first(6).join("\n")}")
      end
    end

    def reduction_active?
      if @mode == :count
        @target_count < @orig_tris
      else
        @strength.positive?
      end
    end
    private :reduction_active?

    # per-target plan: [target, target_face_count, max_shift]
    def decimate_plan
      if @mode == :count
        total = @target_count.clamp(@targets.size, @orig_tris)
        @targets.map do |t|
          tt = [(t.orig_tris.to_f * total / @orig_tris).round, 2].max
          [t, tt, max_shift_for(t)]
        end
      else
        @targets.map do |t|
          tt = [(t.orig_tris * (100.0 - @strength) / 100.0).round, 2].max
          [t, tt, max_shift_for(t)]
        end
      end
    end
    private :decimate_plan

    def start_ruby_stepper(plan, gen)
      @decimators = plan.map do |t, tt, ms|
        [t, QemDecimator.new(t.verts, t.tris, target_tris: tt,
                             max_shift: ms, protected: t.protect)]
      end
      UI.stop_timer(@timer) if @timer
      @timer = UI.start_timer(TICK, true) { decimate_tick(gen) }
    end
    private :start_ruby_stepper

    # one-shot native decimation with the GVL released: the viewport keeps
    # repainting while the C++ kernel works
    def native_preview(plan, gen)
      @preview.banner = 'Simplifying (native)...'
      results = []
      plan.each do |t, tt, ms|
        verts, tris = Decimator.run_native(t.verts, t.tris,
                                           target_tris: tt, max_shift: ms,
                                           protected: t.protect)
        raise 'native decimation returned nothing' if verts.nil?
        results.push([verts, tris, { removed_degenerate: 0, removed_isolated: 0 }])
      end
      @results = results
      @decimators = []
      show_results(banner: nil)
    rescue StandardError => e
      warn("PolySlim: native path failed (#{e.class}: #{e.message}) - Ruby fallback")
      @results = []
      start_ruby_stepper(plan, gen)
    end
    private :native_preview

    def decimate_tick(gen)
      if gen != @gen
        UI.stop_timer(@timer)
        @timer = nil
        return
      end
      @decimators.each { |_t, d| d.step(CHUNK_MS) }
      total = @decimators.sum { |_t, d| d.orig_tris }
      done  = @decimators.sum { |_t, d| d.orig_tris - d.live_tris }
      pct = total.positive? ? 100.0 * done / total : 100.0
      @preview.banner = format('Smoothing (%.1f%%)...', pct)
      return if @decimators.any? { |_t, d| !d.finished? }
      UI.stop_timer(@timer)
      @timer = nil
      finish_preview
    end

    # collapse shift guard: tol% of the target's bounding-box diagonal
    def max_shift_for(target)
      xs = target.verts.map { |v| v[0] }
      ys = target.verts.map { |v| v[1] }
      zs = target.verts.map { |v| v[2] }
      dx = xs.max - xs.min
      dy = ys.max - ys.min
      dz = zs.max - zs.min
      diag = Math.sqrt(dx * dx + dy * dy + dz * dz)
      tol = (@opts[:tol] || DEFAULT_TOLERANCE) / 100.0
      diag.positive? ? diag * tol : nil
    end
    private :max_shift_for

    def finish_preview
      @results = @decimators.map { |_t, d| d.result }
      cleaned = @results.sum { |_v, _t, s| s[:removed_degenerate] }
      isolated = @results.sum { |_v, _t, s| s[:removed_isolated] }
      show_results(banner: nil)
      return if cleaned.zero? && isolated.zero?
      @preview.banner = "Cleaning (#{cleaned})..."
      UI.start_timer(0.45, false) do
        @preview.banner = "Removing Isolated (#{isolated})..."
        UI.start_timer(0.45, false) { @preview.banner = nil; push_state }
      end
    end

    def show_results(banner: nil)
      @preview.show
      @preview.banner = banner
      batches = build_batches
      line_pts = build_lines
      @preview.set_preview(batches, line_pts)
      schedule_preview_hide(IDLE_HIDE_SECONDS)
      push_state
    end

    # --------------------------------------------------- momentary preview
    # The wireframe preview is momentary: it appears on demand (Preview
    # button or any slider-driven update) and hides itself shortly after
    # the last update, so the viewport never stays cluttered.

    def flash_preview
      return push_status('Select something first.') if @targets.empty?
      stop_hide_timer
      @preview.attach
      if @timer
        # a computation is already running - keep it visible and let it finish
        @preview.show
      elsif @results.empty? || !@preview.has_data?
        # no reduction computed yet: flash the current mesh as wireframe
        @results = @targets.map { |t| [t.verts, t.tris, { removed_degenerate: 0, removed_isolated: 0 }] }
        show_results(banner: 'Preview...')
      else
        @preview.show
        @preview.banner = 'Preview...'
        schedule_preview_hide(FLASH_SECONDS)
      end
      push_state
    end

    def schedule_preview_hide(delay)
      stop_hide_timer
      @hide_timer = UI.start_timer(delay, false) do
        @hide_timer = nil
        @preview.hide
      end
    end
    private :schedule_preview_hide

    def stop_hide_timer
      UI.stop_timer(@hide_timer) if @hide_timer
      @hide_timer = nil
    end
    private :stop_hide_timer

    # preview geometry cap: on a huge mesh, building every triangle/edge as
    # Ruby Point3d objects freezes the UI for seconds AFTER the (native)
    # reduction has already finished - the user sees nothing while it builds.
    # The preview only has to show the shape, so on big meshes we sample
    # evenly. Apply always rebuilds the full mesh, so nothing is lost.
    PREVIEW_MAX_TRIS = 24_000

    def preview_stride
      total = @results.sum { |_v, tris, _s| tris.size }
      return 1 if total <= PREVIEW_MAX_TRIS
      (total.to_f / PREVIEW_MAX_TRIS).ceil
    end
    private :preview_stride

    # builds ghost fill batches (per material colour when View > Textures on)
    def build_batches
      stride = preview_stride
      idx = -1
      gray = PreviewRender::GHOST_COLOR
      return [[gray, all_tri_points]] unless @opts[:textures]
      begin
        groups = Hash.new { |h, k| h[k] = [] }
        @results.each_with_index do |(verts, tris, _s), ti|
          t = @targets[ti]
          tris.each do |a, b, c, src|
            idx += 1
            next if idx % stride != 0
            meta = t.meta[src]
            key = color_key(meta && meta[:front])
            groups[key].push(verts[a], verts[b], verts[c])
          end
        end
        groups.map do |key, pts|
          [batch_color(key), pts.map { |v| Geom::Point3d.new(v[0], v[1], v[2]) }]
        end
      rescue StandardError => e
        # a bad material can never be allowed to kill the preview
        warn("PolySlim: batch build failed - #{e.class}: #{e.message}")
        [[gray, all_tri_points]]
      end
    end

    def color_key(mat)
      return :none if mat.nil?
      c = mat.color
      return :none if c.nil?
      [mat, c.red, c.green, c.blue]
    end

    def batch_color(key)
      return PreviewRender::GHOST_COLOR if key == :none
      # key = [material, r, g, b] - use the captured channels directly
      Sketchup::Color.new(key[1], key[2], key[3], 110)
    end

    def all_tri_points
      stride = preview_stride
      idx = -1
      pts = []
      @results.each do |(verts, tris, _s)|
        tris.each do |a, b, c, _src|
          idx += 1
          next if idx % stride != 0
          pts.push(to_pt(verts[a]), to_pt(verts[b]), to_pt(verts[c]))
        end
      end
      pts
    end

    # unique edges only - avoids double-drawing shared triangle edges
    def build_lines
      stride = preview_stride
      idx = -1
      pts = []
      @results.each do |(verts, tris, _s)|
        seen = {}
        tris.each do |a, b, c, _src|
          idx += 1
          next if idx % stride != 0
          [[a, b], [b, c], [c, a]].each do |p, q|
            k = p < q ? [p, q] : [q, p]
            next if seen.key?(k)
            seen[k] = true
            pts.push(to_pt(verts[p]), to_pt(verts[q]))
          end
        end
      end
      pts
    end

    def to_pt(v)
      Geom::Point3d.new(v[0], v[1], v[2])
    end

    # ------------------------------------------------------------- actions

    def apply_replace
      return push_status('Select something first.') if @targets.empty?
      unless reduction_active? && !@results.empty?
        return push_status(@mode == :count ?
          'Set a target face count below the original to reduce.' :
          'Drag the slider above 0 to choose a reduction level first.')
      end
      return unless resolve_shared_definitions

      # identity guard: the engine collapsed nothing (e.g. every edge is
      # protected on a scanned mesh). Rebuilding an identical mesh would
      # freeze SketchUp for minutes for zero benefit.
      out_total = 0
      @results.each { |_v, tris, _s| out_total += tris.size }
      orig_total = @targets.sum(&:orig_tris)
      if orig_total.positive? && out_total >= orig_total
        return push_status('The engine collapsed 0 faces - protection is likely too ' \
                           'strict for this mesh. Lower the Tolerance or turn off ' \
                           'Sharp/Boundary protection, then try again.')
      end

      @busy = true
      model = Sketchup.active_model
      model.start_operation('PolySlim Reduce', true)
      stats = { faces: 0, cleaned: 0, isolated: 0 }
      t0 = Time.now
      begin
        @results.each_with_index do |(verts, tris, _s), i|
          t = @targets[i]
          next if t.nil?
          st = Rebuilder.replace(t, verts, tris,
                                 smooth: @opts[:smooth],
                                 smooth_angle: Rebuilder::DEFAULT_SMOOTH_ANGLE)
          stats[:faces] += st[:faces_added]
          stats[:cleaned] += st[:cleaned]
          stats[:isolated] += st[:isolated]
          stats[:slow_reason] ||= st[:fast_path_error] if st[:fast_path] == 'loop'
        end
        model.commit_operation
        Sketchup.active_model.active_view.invalidate
        elapsed = Time.now - t0
        msg = format('Applied. New faces: %d (cleaned %d, isolated %d) in %.1fs',
                     stats[:faces], stats[:cleaned], stats[:isolated], elapsed)
        msg += " - slow rebuild used (#{stats[:slow_reason]})" if stats[:slow_reason]
        push_status(msg)
      rescue StandardError => e
        model.abort_operation
        push_status("Error: #{e.message}")
        UI.messagebox("PolySlim error:\n#{e.message}\n\n#{e.backtrace.first(4).join("\n")}")
      ensure
        @busy = false
      end
      @results = []
      @decimators = []
      refresh_selection(reset_strength: true)
    end

    # Shared definitions would change every instance in the model. Ask:
    # YES = make the selected ones unique first (recommended),
    # NO  = apply to all instances of the shared definitions,
    # CANCEL = do nothing. Returns true when the replace may proceed.
    def resolve_shared_definitions
      shared = @targets.select { |t| t.entity && t.definition && t.definition.instances.size > 1 }
      return true if shared.empty?
      n_inst = shared.sum { |t| t.definition.instances.size }
      answer = UI.messagebox(
        "PolySlim\n\n#{shared.size} selected component(s) share their definition " \
        "(#{n_inst} instances in the model).\n\n" \
        "YES = make the selected ones unique first (recommended)\n" \
        "NO = replace ALL instances of the shared definitions\n" \
        'CANCEL = do nothing',
        UI::MB_YESNOCANCEL
      )
      if answer == UI::IDCANCEL
        push_status('Cancelled - the model was not changed.')
        return false
      end
      if answer == UI::IDYES
        shared.each do |t|
          t.entity.make_unique
          t.definition = t.entity.definition
          t.entities = t.definition.entities
        end
        push_status('Made unique - applying...')
      end
      true
    end

    def cancel_preview
      stop_timers
      @results = []
      @decimators = []
      @strength = 0
      @preview.clear
      push_state
      push_status('Cancelled - the model was not changed.')
    end

    def rotate(axis)
      model = Sketchup.active_model
      sel = model.selection
      return push_status('Select something to rotate.') if sel.empty?
      @busy = true
      model.start_operation('PolySlim Rotate', true)
      center = sel.bounds.center
      ax = case axis
           when 'x' then Geom::Vector3d.new(1, 0, 0)
           when 'y' then Geom::Vector3d.new(0, 1, 0)
           else Geom::Vector3d.new(0, 0, 1)
           end
      rot = Geom::Transformation.rotation(center, ax, 90.0 * Math::PI / 180.0)
      movers = sel.grep(Sketchup::Group) + sel.grep(Sketchup::ComponentInstance)
      movers.each { |e| e.transformation = rot * e.transformation }
      faces = sel.grep(Sketchup::Face)
      model.active_entities.transform_entities(rot, faces) unless faces.empty?
      model.commit_operation
      model.active_view.invalidate
    rescue StandardError => e
      model.abort_operation rescue nil
      push_status("Rotate failed: #{e.message}")
    ensure
      @busy = false
      refresh_selection
    end

    UNITS = { 0 => 'inches', 1 => 'feet', 2 => 'mm', 3 => 'cm', 4 => 'meters' }.freeze

    def set_unit(idx)
      idx = idx.to_i
      return unless UNITS.key?(idx)
      begin
        model = Sketchup.active_model
        opts = model.options['UnitsOptions']
        opts['LengthUnit'] = idx
        @units = idx
      rescue StandardError
        nil
      end
      push_state
    end

    def toggle(key, on)
      key = key.to_sym
      case key
      when :edges
        @opts[:edges] = on ? true : false
        @preview.show_edges = @opts[:edges]
        @preview.sync_flags
      when :textures
        @opts[:textures] = on ? true : false
        # results already exist - just re-batch the ghost colours
        show_results if !@results.empty? && reduction_active?
      when :smooth
        @opts[:smooth] = on ? true : false
      when :boundary, :uvseam
        @opts[key] = on ? true : false
        refresh_selection(reset_strength: false)
        return
      when :sharp
        @opts[:sharp] = on ? DEFAULT_SHARP_ANGLE : 0.0
        refresh_selection(reset_strength: false)
        return
      end
      push_state
    end

    def set_mode(mode)
      @mode = mode == 'count' ? :count : :percent
      schedule_preview if @orig_tris.positive?
      push_state
    end

    def set_target_count(n)
      n = n.to_i
      n = 2 if n < 2
      @target_count = n
      schedule_preview if @mode == :count && @orig_tris.positive?
      push_state
    end

    def set_tolerance(v)
      v = v.to_f
      v = 0.0 if v.negative?
      v = 10.0 if v > 10.0
      @opts[:tol] = v
      schedule_preview if @orig_tris.positive? && reduction_active?
      push_state
    end

    def recompute_now
      @gen += 1
      compute_preview(@gen)
    end
    private :recompute_now

    def set_strength(v)
      @mode = :percent
      v = v.to_i
      v = 0 if v.negative?
      v = 100 if v > 100
      @strength = v
      schedule_preview
    end

    def nudge(delta)
      set_strength(@strength + delta)
    end

    def zoom_extents
      Sketchup.active_model.active_view.zoom_extents
    end

    def zoom_window
      Sketchup.send_action('zoomwindow:')
    end

    def current_faces
      if @results.empty?
        @orig_tris
      else
        @results.sum { |_v, tris, _s| tris.size }
      end
    end

    def current_verts
      if @results.empty?
        @orig_verts
      else
        @results.sum { |verts, _t, _s| verts.size }
      end
    end

    # --------------------------------------------------------- dialog I/O

    def push_state
      return unless @dlg
      faces = current_faces
      pct = (@orig_tris.positive? && !@results.empty? && reduction_active?) ?
            (1.0 - faces.to_f / @orig_tris) * 100.0 : 0.0
      vol1 = @results.empty? ? @vol0 : @results.sum { |verts, tris, _s| Stats.volume(verts, tris) }
      state = {
        faces: faces,
        orig: @orig_tris,
        percent: -pct,
        strength: @strength,
        busy: @busy,
        hasSelection: @orig_tris.positive?,
        edges: @opts[:edges],
        textures: @opts[:textures],
        smooth: @opts[:smooth],
        boundary: @opts[:boundary],
        uvseam: @opts[:uvseam],
        sharpOn: @opts[:sharp].positive?,
        tol: @opts[:tol],
        mode: @mode.to_s,
        target: @target_count,
        native: Native.available?,
        engine: Native.available? ? 'native' : 'ruby',
        nativeMin: Decimator::NATIVE_MIN_TRIS,
        unit: @units,
        verts0: @orig_verts,
        verts1: current_verts,
        vol0: @vol0,
        vol1: vol1
      }
      @dlg.execute_script("window.ui.setState(#{state.to_json});")
      @script_error = nil
    rescue StandardError => e
      script_failed(e)
    end

    def push_status(text)
      return unless @dlg
      @dlg.execute_script("window.ui.setStatus(#{text.to_json});")
      @script_error = nil
    rescue StandardError => e
      script_failed(e)
    end

    # a dead Ruby->JS bridge is the #1 "slider never enables" report and it
    # fails silently - surface the first failure to the user exactly once
    def script_failed(err)
      @script_error = "#{err.class}: #{err.message}"
      return if @script_error_shown
      @script_error_shown = true
      begin
        UI.messagebox("PolySlim: cannot update the dialog UI (#{@script_error}).\n" \
                      'Close and reopen the dialog; if it persists use ' \
                      'Extensions > PolySlim > Diagnostics.')
      rescue StandardError
        nil
      end
    end
    private :script_failed

    # one-line health summary for the Diagnostics command: dialog state,
    # extracted selection, and whether the JS bridge is answering
    def state_report
      dlg_state = @dlg ? (@dlg.visible? ? 'open' : 'hidden') : 'none'
      "dialog=#{dlg_state} targets=#{@targets.size} tris=#{@orig_tris} " \
        "bridge=#{@script_error ? "FAILED (#{@script_error})" : 'ok'}"
    end

    # Observer-independent selection watchdog: community reports say some
    # SketchUp 2025/2026 builds drop or never fire SelectionObserver events,
    # which left the dialog UI permanently disabled after selecting. Poll
    # the selection count cheaply instead of trusting events.
    SEL_POLL_INTERVAL = 1.5

    def start_selection_poll
      stop_selection_poll
      @poll_timer = UI.start_timer(SEL_POLL_INTERVAL, true) do
        begin
          next unless visible? && !@busy && !@closing
          sel = Sketchup.active_model.selection
          c = sel.respond_to?(:count) ? sel.count : -1
          refresh_selection(reset_strength: false) if c != @last_sel_count
        rescue StandardError
          nil
        end
      end
    end

    def stop_selection_poll
      UI.stop_timer(@poll_timer) if @poll_timer
      @poll_timer = nil
    end
    private :stop_selection_poll

    def attach_callbacks(dlg)
      dlg.add_action_callback('ready') do
        read_model_units
        # the JS side retries 'ready' until the bridge answers (the sketchup
        # object is injected asynchronously on some SketchUp builds); only
        # the FIRST one extracts, repeats just re-push the state
        unless @targets_extracted
          @targets_extracted = true
          refresh_selection(reset_strength: true)
        end
        push_state
        push_status('Select objects, then drag the slider.')
      end
      dlg.add_action_callback('preview')     { |_c, v| set_strength(v) }
      dlg.add_action_callback('nudge')       { |_c, d| nudge(d.to_i) }
      dlg.add_action_callback('replace')     { apply_replace }
      dlg.add_action_callback('cancel')      { cancel_preview }
      dlg.add_action_callback('flash')       { flash_preview }
      dlg.add_action_callback('rotate')      { |_c, axis| rotate(axis) }
      dlg.add_action_callback('unit')        { |_c, i| set_unit(i) }
      dlg.add_action_callback('toggle')      { |_c, k, on| toggle(k, on == true || on == 'true') }
      dlg.add_action_callback('mode')        { |_c, m| set_mode(m) }
      dlg.add_action_callback('targetCount') { |_c, n| set_target_count(n) }
      dlg.add_action_callback('tolerance')   { |_c, v| set_tolerance(v) }
      dlg.add_action_callback('zoomExtents') { zoom_extents }
      dlg.add_action_callback('zoomWindow')  { zoom_window }
      dlg.add_action_callback('close')       { @dlg&.close }
    end

    def read_model_units
      opts = Sketchup.active_model.options['UnitsOptions']
      @units = opts['LengthUnit'].to_i
    rescue StandardError
      @units = 0
    end

    def restore_and_focus
      @dlg.show
      push_state
      start_selection_poll
    end

    def stop_timers
      UI.stop_timer(@debounce) if @debounce
      UI.stop_timer(@timer) if @timer
      UI.stop_timer(@retry_timer) if @retry_timer
      @retry_timer = nil
      stop_hide_timer
      @debounce = nil
      @timer = nil
    end

    def cleanup
      @closing = true
      stop_timers
      stop_selection_poll
      @preview.clear
      @preview.detach
      begin
        m = @observed_model
        # detach from the model we actually observed (may no longer be the
        # active one) - never let this raise into the caller
        if @sel_observer && m && m.respond_to?(:selection) && m.respond_to?(:valid?) && m.valid?
          m.selection.remove_observer(@sel_observer)
        end
      rescue StandardError
        nil
      end
      @sel_observer = nil
      @observed_model = nil
      @dlg = nil
      @closing = false
    end
  end
end
