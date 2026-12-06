# frozen_string_literal: true

# Load-time smoke test: loads the full PolySlim plugin against a stubbed
# SketchUp API and asserts both observers satisfy SketchUp's is_a?
# dispatch. Run once per stub variant:
#   ruby -I <stub_dir> scripts/smoke_load.rb <stub_variant>

STUB = ARGV[0] || 'unknown'
require 'sketchup.rb'
require 'extensions.rb'

PLUGIN = '/home/z/my-project/download/PolySlim_source/poly_slim.rb'
require PLUGIN

require '/home/z/my-project/download/PolySlim_source/poly_slim/main.rb'

failures = []

# 1. AppWatcher was registered and satisfies is_a? (SketchUp's dispatch check)
obs = Sketchup.observers
if obs.empty? || !obs.last.is_a?(Sketchup::AppObserver)
  failures.push("AppWatcher not registered / not is_a?(Sketchup::AppObserver)")
end

# 2. SelectionWatcher instantiable and satisfies is_a?
c = PolySlim::DialogController.new
sw = PolySlim::DialogController::SelectionWatcher
if sw.nil?
  failures.push('SelectionWatcher constant missing')
elsif !sw.new(c).is_a?(Sketchup::SelectionObserver)
  failures.push('SelectionWatcher not is_a?(Sketchup::SelectionObserver)')
end

# 3. AppWatcher callback runs without error (controller close/cleanup path)
begin
  app_obs = obs.last
  app_obs.onNewModel(nil)
  app_obs.onOpenModel(nil)
  app_obs.onQuitActiveModel
rescue StandardError => e
  failures.push("AppWatcher callbacks raised: #{e.class}: #{e.message}")
end

# 4. SelectionWatcher callback dispatch (controller has no dialog open)
begin
  sw.new(c).onSelectionBulkChange(nil)
  sw.new(c).onSelectionCleared(nil)
rescue StandardError => e
  failures.push("SelectionWatcher callbacks raised: #{e.class}: #{e.message}")
end

# 5. make_observer both-branch unit check (independent of the stub variant)
mod_base  = Module.new { def ping; :pong; end }
cls_base  = Class.new
from_mod  = PolySlim.make_observer(mod_base)
from_cls  = PolySlim.make_observer(cls_base)
failures.push('make_observer module branch') unless from_mod.new.is_a?(mod_base) && from_mod.new.ping == :pong
failures.push('make_observer class branch')  unless from_cls.new.is_a?(cls_base)

# 6. QEM sanity inside the same process
sv, st = *lambda do
  verts, tris = [], []
  nu, nv, r = 24, 12, 10.0
  (0..nv).each do |j|
    phi = Math::PI * j / nv
    nu.times do |i|
      th = 2 * Math::PI * i / nu
      verts.push([r * Math.sin(phi) * Math.cos(th), r * Math.sin(phi) * Math.sin(th), r * Math.cos(phi)])
    end
  end
  (0...nv).each do |j|
    nu.times do |i|
      a = j * nu + i
      b = j * nu + (i + 1) % nu
      cc = (j + 1) * nu + i
      d = (j + 1) * nu + (i + 1) % nu
      tris.push([a, b, d, 0], [a, d, cc, 0])
    end
  end
  [verts, tris]
end.call
dec = PolySlim::QemDecimator.new(sv, st, target_tris: 200)
dec.step(2000) until dec.finished?
_v, t2, _s = dec.result
qem_tris = t2.size
failures.push('QEM did not reduce') unless qem_tris <= 210 && qem_tris >= 150

# 7. dialog lifecycle against the FAITHFUL HtmlDialog stub (which has NO
#    `on` method, exactly like the real API): create -> focus -> OS-close
#    detection -> recreate
begin
  dc = PolySlim::DialogController.new
  dc.show
  d1 = dc.instance_variable_get(:@dlg)
  failures.push('dialog not created') unless d1
  dc.show
  d2 = dc.instance_variable_get(:@dlg)
  failures.push('show while open recreated dialog') unless d2.equal?(d1)
  d2.close # simulates the OS close button
  dc.notify_selection_changed # must be a no-op now, not crash
  dc.show # must lazily clean up and rebuild
  d3 = dc.instance_variable_get(:@dlg)
  failures.push('closed dialog not recreated') if d3.nil? || d3.equal?(d2)
  failures.push('selection observer missing after reopen') if dc.instance_variable_get(:@sel_observer).nil?
  dc.set_strength(35)
  failures.push('strength not set') unless dc.instance_variable_get(:@strength) == 35
rescue StandardError => e
  failures.push("dialog lifecycle raised: #{e.class}: #{e.message}")
end

# 8. Preview owner works in fallback (Tool) mode without the Overlay API
begin
  pv = PolySlim::Preview.new
  pv.attach
  failures.push('Preview fallback not using tool mode') unless pv.instance_variable_get(:@mode) == :tool
  pv.set_preview([], [])
  pv.banner = 'x'
  pv.sync_flags
  pv.clear
  pv.detach
  failures.push('Preview detach incomplete') unless pv.instance_variable_get(:@impl).nil?
rescue StandardError => e
  failures.push("Preview fallback raised: #{e.class}: #{e.message}")
end

# 9. THE USER-REPORTED BUG: selection made BEFORE opening the dialog.
#    On dialog ready the controller must refresh explicitly and enable the
#    slider (hasSelection=true in the pushed state).
begin
  face = Sketchup::Face.new(
    Sketchup::PolygonMesh.new(
      [Geom::Point3d.new(0, 0, 0), Geom::Point3d.new(10, 0, 0), Geom::Point3d.new(0, 10, 0)],
      [[1, 2, 3]]
    )
  )
  Sketchup.active_model.selection << face
  dc2 = PolySlim::DialogController.new
  dc2.show
  d = dc2.instance_variable_get(:@dlg)
  d.callbacks['ready'].call # fires in real SketchUp from the page load event
  failures.push('ready did not extract pre-open selection') unless dc2.instance_variable_get(:@orig_tris) == 1
  unless d.scripts.any? { |sc| sc.include?('"hasSelection":true') }
    failures.push('hasSelection not enabled in any pushed state')
  end
  # empty-selection path must show the guidance status, not stay silent
  Sketchup.active_model.selection.instance_variable_get(:@ents).clear
  dc2.notify_selection_changed
  UI.stop_timer(dc2.instance_variable_get(:@debounce)) if dc2.instance_variable_get(:@debounce)
  dc2.refresh_selection
  unless d.scripts.any? { |sc| sc.include?('Select objects') }
    failures.push('empty selection did not push guidance status')
  end
rescue StandardError => e
  failures.push("pre-open selection flow raised: #{e.class}: #{e.message}")
end

# 10. extractor fan triangulation: a triangle face must yield 1 tri, a quad 2
begin
  tri = Sketchup::Face.new(Sketchup::PolygonMesh.new(
    [Geom::Point3d.new(0, 0, 0), Geom::Point3d.new(10, 0, 0), Geom::Point3d.new(0, 10, 0)],
    [[1, 2, 3]]))
  quad = Sketchup::Face.new(Sketchup::PolygonMesh.new(
    [Geom::Point3d.new(0, 0, 0), Geom::Point3d.new(10, 0, 0), Geom::Point3d.new(10, 10, 0), Geom::Point3d.new(0, 10, 0)],
    [[1, 2, 3, 4]]))
  n = PolySlim::Extractor.extract([tri, quad]).sum(&:orig_tris)
  failures.push("fan triangulation wrong: expected 3 tris from tri+quad, got #{n}") unless n == 3
rescue StandardError => e
  failures.push("fan triangulation check raised: #{e.class}: #{e.message}")
end

# 11. FULL preview pipeline driven to completion - exercises decimate_tick's
#     progress math (orig_tris - live_tris) which previously crashed with
#     "nil can't be coerced into Integer" because the getter returned nil.
begin
  fan = Sketchup::Face.new(Sketchup::PolygonMesh.new(
    [Geom::Point3d.new(0, 0, 0), Geom::Point3d.new(10, 0, 0), Geom::Point3d.new(10, 10, 0),
     Geom::Point3d.new(0, 10, 0), Geom::Point3d.new(-5, 5, 0), Geom::Point3d.new(5, -5, 0)],
    [[1, 2, 3, 4, 5, 6]]))
  fan.material = Sketchup::Material.new
  fan.material.color = Sketchup::Color.new(200, 100, 50)
  Sketchup.active_model.selection << fan
  dc3 = PolySlim::DialogController.new
  dc3.show
  d3 = dc3.instance_variable_get(:@dlg)
  d3.callbacks['ready'].call
  # v2 defaults protect boundary/sharp/uvseam edges - a single face is all
  # boundary, so disable protection for this reduction test
  dc3.toggle('boundary', false)
  dc3.toggle('sharp', false)
  dc3.toggle('uvseam', false)
  tg0 = dc3.instance_variable_get(:@targets)[0]
  failures.push('protection options did not clear') unless tg0.nil? || tg0.protect.empty?
  dc3.set_strength(50)
  gen = dc3.instance_variable_get(:@gen)
  dc3.compute_preview(gen) # stub timers never fire; call the debounced step directly
  decs = dc3.instance_variable_get(:@decimators)
  failures.push('decimators not built for 6-gon fan') if decs.empty?
  decs.each { |_t, dd| failures.push('live_tris nil after construction') unless dd.live_tris.is_a?(Integer) }
  200.times { dc3.decimate_tick(gen) }
  res = dc3.instance_variable_get(:@results)
  failures.push('pipeline did not finish') if res.nil? || res.empty?
  faces_after = res.to_a.sum { |_v, tris, _s| tris.size }
  failures.push("decimation did not reduce below 4 tris: #{faces_after}") unless faces_after < 4
  failures.push('no setState pushed after pipeline') unless d3.scripts.any? { |sc| sc.include?('setState') }
  # material batching: build_batches must produce [Color(r,g,b,110), Point3d...]
  # (previously crashed with NoMethodError Material#[] from bad destructure)
  batches = dc3.build_batches
  failures.push('batches empty') if batches.empty?
  col, pts0 = batches[0]
  unless col.is_a?(Sketchup::Color) && col.red == 200 && col.green == 100 && col.blue == 50 && col.alpha == 110
    failures.push("batch color wrong: #{col.class} r=#{col.respond_to?(:red) ? col.red : '-'}")
  end
  failures.push('batch points missing') unless pts0.is_a?(Array) && !pts0.empty? && pts0.all? { |p| p.is_a?(Geom::Point3d) }
  # edge case: target >= existing tris must finish instantly with Integer live_tris
  q = PolySlim::QemDecimator.new([[0, 0, 0], [1, 0, 0], [0, 1, 0]], [[0, 1, 2, 0]],
                                 target_tris: 99, max_shift: nil)
  failures.push('already-at-target decimator broken') unless q.finished? && q.step(10.0) && q.live_tris == 1
rescue StandardError => e
  failures.push("pipeline drain raised: #{e.class}: #{e.message}")
end

# 12. UV projection capture + UV-seam / boundary protection
begin
  mat = Sketchup::Material.new
  mat.color = Sketchup::Color.new(120, 60, 30)
  pa = Sketchup::Face.new(Sketchup::PolygonMesh.new(
    [Geom::Point3d.new(0, 0, 0), Geom::Point3d.new(1, 0, 0), Geom::Point3d.new(1, 1, 0), Geom::Point3d.new(0, 1, 0)],
    [[1, 2, 3, 4]]))
  pb = Sketchup::Face.new(Sketchup::PolygonMesh.new(
    [Geom::Point3d.new(1, 0, 0), Geom::Point3d.new(2, 0, 0), Geom::Point3d.new(2, 1, 0), Geom::Point3d.new(1, 1, 0)],
    [[1, 2, 3, 4]]))
  pa.material = mat
  pb.material = mat
  pa.tex[mat] = [Geom::Transformation.new(1.0), nil]
  pb.tex[mat] = [Geom::Transformation.new(2.0), nil]
  # same material, different projections -> the shared edge is a UV seam
  t = PolySlim::Extractor.extract([pa, pb],
                                  protect: { boundary: false, sharp: 0.0, uvseam: true })[0]
  failures.push('uv front projection not captured') unless t.meta.all? { |m| !m[:uvf].nil? }
  failures.push('uv back projection should be nil') unless t.meta.all? { |m| m[:uvb].nil? }
  failures.push("uv seam not detected: #{t.protect.inspect}") unless t.protect.include?([1, 2])
  # boundary protection: border edges only - the two quad diagonals and the
  # shared edge are interior (2 adjacent triangles each)
  t2 = PolySlim::Extractor.extract([pa, pb],
                                   protect: { boundary: true, sharp: 0.0, uvseam: false })[0]
  failures.push("boundary protection wrong size: #{t2.protect.size}") unless t2.protect.size == 6
  failures.push('shared edge wrongly boundary-protected') if t2.protect.include?([1, 2])
rescue StandardError => e
  failures.push("uv/seam check raised: #{e.class}: #{e.message}")
end

# 13. count mode: target face count drives the reduction; Cancel resets
begin
  Sketchup.active_model.selection.instance_variable_get(:@ents).clear
  fan13 = Sketchup::Face.new(Sketchup::PolygonMesh.new(
    [Geom::Point3d.new(0, 0, 0), Geom::Point3d.new(10, 0, 0), Geom::Point3d.new(10, 10, 0),
     Geom::Point3d.new(0, 10, 0), Geom::Point3d.new(-5, 5, 0), Geom::Point3d.new(5, -5, 0)],
    [[1, 2, 3, 4, 5, 6]]))
  Sketchup.active_model.selection << fan13
  dc4 = PolySlim::DialogController.new
  dc4.show
  d4 = dc4.instance_variable_get(:@dlg)
  d4.callbacks['ready'].call
  dc4.toggle('boundary', false)
  dc4.toggle('sharp', false)
  dc4.toggle('uvseam', false)
  dc4.set_mode('count')
  failures.push('count mode not set') unless dc4.instance_variable_get(:@mode) == :count
  dc4.set_target_count(2)
  gen4 = dc4.instance_variable_get(:@gen)
  dc4.compute_preview(gen4)
  200.times { dc4.decimate_tick(gen4) }
  res4 = dc4.instance_variable_get(:@results)
  failures.push('count mode produced no results') if res4.nil? || res4.empty?
  faces4 = res4.to_a.sum { |_v, tris, _s| tris.size }
  failures.push("count mode did not reduce: #{faces4}") unless faces4 < 4
  dc4.cancel_preview
  failures.push('cancel left results') unless dc4.instance_variable_get(:@results).empty?
  failures.push('cancel left strength') unless dc4.instance_variable_get(:@strength).zero?
rescue StandardError => e
  failures.push("count/cancel flow raised: #{e.class}: #{e.message}")
end

# 14. shared definition: confirm dialog -> make unique -> replace path
begin
  Sketchup.active_model.selection.instance_variable_get(:@ents).clear
  defn = Sketchup::ComponentDefinition.new
  inner = Sketchup::Face.new(Sketchup::PolygonMesh.new(
    [Geom::Point3d.new(0, 0, 0), Geom::Point3d.new(1, 0, 0), Geom::Point3d.new(0, 1, 0)],
    [[1, 2, 3]]))
  defn.entities.push(inner)
  g = Sketchup::Group.new
  g.definition = defn
  g.transformation = Geom::Transformation.new
  defn.instances.push(g, Sketchup::Group.new) # shared by 2 instances
  Sketchup.active_model.selection << g
  dc5 = PolySlim::DialogController.new
  dc5.show
  d5 = dc5.instance_variable_get(:@dlg)
  d5.callbacks['ready'].call
  dc5.toggle('boundary', false)
  dc5.toggle('sharp', false)
  dc5.toggle('uvseam', false)
  dc5.set_strength(40)
  gen5 = dc5.instance_variable_get(:@gen)
  dc5.compute_preview(gen5)
  50.times { dc5.decimate_tick(gen5) }
  dc5.apply_replace # stub messagebox answers YES = make unique
  t5 = dc5.instance_variable_get(:@targets)[0]
  failures.push('shared definition not made unique') if t5.nil? || t5.definition.instances.size != 1
rescue StandardError => e
  failures.push("shared-instance flow raised: #{e.class}: #{e.message}")
end

# 15. native absent in stub -> Ruby path guaranteed; stats + mode in state
begin
  failures.push('native unexpectedly available in stub env') if PolySlim::Native.available?
  failures.push('Decimator did not refuse native on small mesh') if PolySlim::Decimator.native_worthwhile?(100)
  unless d3.scripts.any? { |sc| sc.include?('"vol0"') }
    failures.push('stats (vol0) missing from pushed state')
  end
  unless d3.scripts.any? { |sc| sc.include?('"mode":"percent"') }
    failures.push('mode missing from pushed state')
  end
rescue StandardError => e
  failures.push("native/stats check raised: #{e.class}: #{e.message}")
end

# 16. momentary preview: flash shows wireframe data even at 0% strength,
#     and the tool fallback is actually SELECTED (it only draws when active)
begin
  Sketchup.active_model.selection.instance_variable_get(:@ents).clear
  fan16 = Sketchup::Face.new(Sketchup::PolygonMesh.new(
    [Geom::Point3d.new(0, 0, 0), Geom::Point3d.new(10, 0, 0), Geom::Point3d.new(10, 10, 0),
     Geom::Point3d.new(0, 10, 0), Geom::Point3d.new(-5, 5, 0), Geom::Point3d.new(5, -5, 0)],
    [[1, 2, 3, 4, 5, 6]]))
  Sketchup.active_model.selection << fan16
  dc6 = PolySlim::DialogController.new
  dc6.show
  d6 = dc6.instance_variable_get(:@dlg)
  d6.callbacks['ready'].call
  dc6.flash_preview
  res6 = dc6.instance_variable_get(:@results)
  failures.push('flash built no preview data') if res6.to_a.empty?
  impl6 = dc6.preview.instance_variable_get(:@impl)
  failures.push('preview impl not attached') if impl6.nil?
  batches6 = impl6.instance_variable_get(:@tri_batches)
  failures.push('flash produced no triangle batches') if batches6.nil? || batches6.all? { |_c, pts| pts.empty? }
  lines6 = impl6.instance_variable_get(:@line_pts)
  failures.push('flash produced no wireframe lines') if lines6.nil? || lines6.empty?
  # tool fallback must be ACTIVE (attach/show select it) - the original bug
  failures.push('tool fallback not selected for drawing') unless Sketchup.active_model.active_tool.equal?(impl6)
  # hidden preview must deselect the tool again
  dc6.preview.hide
  failures.push('hidden preview left the tool active') unless Sketchup.active_model.active_tool.nil?
  # re-show must re-select
  dc6.preview.show
  failures.push('show did not re-select the tool') unless Sketchup.active_model.active_tool.equal?(impl6)
  # flash again after hide must reuse the data instantly
  dc6.preview.hide
  dc6.flash_preview
  failures.push('flash after hide lost data') unless dc6.preview.has_data?
rescue StandardError => e
  failures.push("flash check raised: #{e.class}: #{e.message}")
end

# 17. preview geometry cap: on a huge mesh the preview geometry must be
#     sampled evenly (no multi-second UI freeze after native reduction),
#     while small meshes keep full fidelity
begin
  verts17 = [[0, 0, 0], [1, 0, 0], [0, 1, 0]]
  big = [[verts17, (0...60_000).map { |i| [0, 1, 2, i % 4] },
          { removed_degenerate: 0, removed_isolated: 0 }]]
  dc7 = PolySlim::DialogController.new
  dc7.instance_variable_set(:@results, big)
  dc7.instance_variable_set(:@targets, [])
  cap = PolySlim::DialogController::PREVIEW_MAX_TRIS
  stride = dc7.send(:preview_stride)
  failures.push('no stride applied on 60k tris') unless stride > 1
  edges7 = dc7.build_lines.size / 2
  failures.push("lines not capped (#{edges7} edges for 60k tris)") unless edges7 <= cap * 3
  tri_pts7 = dc7.all_tri_points
  failures.push("tri points not capped (#{tri_pts7.size / 3} tris)") unless tri_pts7.size / 3 <= cap
  # small mesh: stride 1, nothing lost
  small = [[verts17, (0...10).map { |i| [0, 1, 2, i % 4] },
            { removed_degenerate: 0, removed_isolated: 0 }]]
  dc7.instance_variable_set(:@results, small)
  failures.push('small mesh got strided') unless dc7.send(:preview_stride) == 1
  failures.push('small mesh lines lost') if dc7.build_lines.empty?
rescue StandardError => e
  failures.push("cap check raised: #{e.class}: #{e.message}")
end

# 18. engine visibility: pushed state carries engine/nativeMin, diagnostics
#     reports the load truth (why C++ is or is not running)
begin
  Sketchup.active_model.selection.instance_variable_get(:@ents).clear
  fan18 = Sketchup::Face.new(Sketchup::PolygonMesh.new(
    [Geom::Point3d.new(0, 0, 0), Geom::Point3d.new(10, 0, 0), Geom::Point3d.new(10, 10, 0)],
    [[1, 2, 3]]))
  Sketchup.active_model.selection << fan18
  dc8 = PolySlim::DialogController.new
  dc8.show
  d8 = dc8.instance_variable_get(:@dlg)
  d8.callbacks['ready'].call
  unless d8.scripts.any? { |sc| sc.include?('"engine":"native"') || sc.include?('"engine":"ruby"') }
    failures.push('engine missing from pushed state')
  end
  failures.push('nativeMin missing from pushed state') unless d8.scripts.any? { |sc| sc.include?('"nativeMin":') }
  diag = PolySlim.diagnostics
  failures.push('diagnostics missing engine line') unless diag.include?('Native engine')
  failures.push('diagnostics missing threshold') unless diag.include?('triangles')
  # in this environment the shipped Windows binaries cannot load, so the
  # failure reason must be captured for diagnostics
  unless PolySlim::Native.available?
    failures.push('last_error not captured') if PolySlim::Native.last_error.nil?
  end
rescue StandardError => e
  failures.push("engine check raised: #{e.class}: #{e.message}")
end

# 19. mesh-based apply: Rebuilder.replace creates faces via fill_from_mesh
#     and maps each triangle's material by exact corner positions
begin
  ents19 = Sketchup.active_model.entities
  n19 = ents19.size
  ma19 = Sketchup::Material.new
  mb19 = Sketchup::Material.new
  meta19 = [
    { front: ma19, back: nil, layer: nil, normal: [0, 0, 1], uvf: nil, uvb: nil },
    { front: mb19, back: nil, layer: nil, normal: [0, 0, 1], uvf: nil, uvb: nil }
  ]
  tgt19 = PolySlim::Extractor::Target.new(
    nil, ents19, Geom::Transformation.new, nil,
    nil, nil, meta19, 2, 4, [], [])
  verts19 = [[0, 0, 0], [10, 0, 0], [0, 10, 0], [10, 10, 0]]
  tris19 = [[0, 1, 2, 0], [1, 3, 2, 1]]
  st19 = PolySlim::Rebuilder.replace(tgt19, verts19, tris19, smooth: true)
  failures.push("mesh apply: faces_added=#{st19[:faces_added]}") unless st19[:faces_added] == 2
  fs19 = ents19[n19, 2]
  mats19 = fs19.map(&:material)
  failures.push('mesh apply: materials not mapped per triangle') unless mats19.include?(ma19) && mats19.include?(mb19)
  failures.push('mesh apply: face without 3 corners') unless fs19.all? { |f| f.vertices.size == 3 }
  soft19 = PolySlim::Rebuilder.send(:smooth_keys,
    [[0, 1, 2, 0], [0, 1, 2, 1]],
    verts19.map { |v| Geom::Point3d.new(*v) },
    30.0 * Math::PI / 180.0)
  failures.push('mesh apply: smooth keys not a Hash') unless soft19.is_a?(Hash) && !soft19.empty?
rescue StandardError => e
  failures.push("mesh apply raised: #{e.class}: #{e.message}")
end

# 20. textured apply: per-vertex UV source feeds position_material with
#     three full point/uv pairs and the exact per-corner UVs
begin
  ents20 = Sketchup.active_model.entities
  n20 = ents20.size
  m20 = Sketchup::Material.new
  uvw20 = Geom::Transformation.new
  meta20 = [
    { front: m20, back: nil, layer: nil, normal: [0, 0, 1], uvf: uvw20, uvb: nil },
    { front: m20, back: nil, layer: nil, normal: [0, 0, 1], uvf: uvw20, uvb: nil }
  ]
  ov20 = [[0, 0, 0], [10, 0, 0], [0, 10, 0], [10, 10, 0]]
  tgt20 = PolySlim::Extractor::Target.new(
    nil, ents20, Geom::Transformation.new, nil,
    ov20, [[0, 1, 2, 0], [1, 3, 2, 1]], meta20, 2, 4, [], [])
  # output: one big tri whose corners coincide with original verts 0,1,2
  st20 = PolySlim::Rebuilder.replace(
    tgt20, [[0, 0, 0], [10, 0, 0], [0, 10, 0]], [[0, 1, 2, 0]], smooth: false)
  failures.push("uv apply: faces=#{st20[:faces_added]}") unless st20[:faces_added] == 1
  f20 = ents20[n20]
  lu = f20.last_uv
  failures.push('uv apply: position_material not called') if lu.nil?
  failures.push('uv apply: wrong material') unless !lu.nil? && lu[0].equal?(m20)
  failures.push('uv apply: expected 3 point/uv pairs') unless !lu.nil? && lu[1].size == 6
  failures.push('uv apply: expected front side') unless !lu.nil? && lu[2] == true
  unless lu.nil?
    uvs = lu[1].select.with_index { |_, i| i.odd? }
    failures.push('uv apply: corner uvs not per-vertex') unless uvs.map { |p| [p.x, p.y] } == [[0.0, 0.0], [10.0, 0.0], [0.0, 10.0]]
  end
rescue StandardError => e
  failures.push("uv apply raised: #{e.class}: #{e.message}")
end

# 21. observer dispatch hardening: lifecycle callbacks accept any argument
#     list (SU2025/2026 crash reports) and never raise into SketchUp's
#     dispatch loop; controller cleanup detaches from the stored model
begin
  aw = PolySlim::AppWatcher.new(PolySlim)
  aw.onNewModel(Sketchup.active_model)
  aw.onOpenModel(Sketchup.active_model)
  aw.onQuitActiveModel(Sketchup.active_model)
  aw.onNewModel # zero-arg dispatch must also be safe
  if PolySlim::DialogController::SelectionWatcher
    sw = PolySlim::DialogController::SelectionWatcher.new(nil)
    sw.onSelectionBulkChange(nil) # nil owner - rescue must swallow
  end
  ctl = PolySlim::DialogController.new
  ctl.send(:cleanup)
rescue StandardError => e
  failures.push("observer dispatch raised: #{e.class}: #{e.message}")
end

# 22. dialog bridge hardening: show runs without the ready callback, the
#     state report exposes dialog/targets/bridge, timers are wired, and
#     cleanup clears the dialog state
begin
  ctl22 = PolySlim::DialogController.new
  ctl22.show
  rep = ctl22.state_report
  unless rep.include?('dialog=open') && rep.include?('bridge=ok') && rep.include?('targets=')
    failures.push("bridge: report=#{rep}")
  end
  ctl22.close
  ctl22.send(:cleanup)
  failures.push('bridge: cleanup did not clear dialog') unless ctl22.state_report.include?('dialog=none')
rescue StandardError => e
  failures.push("bridge raised: #{e.class}: #{e.message}")
end

# 23. UV projection composition (the 2.0.7 texture scale/position bug):
#     world_uv must map world -> parent (t.inverse) BEFORE projecting
#     (proj) - the product order is proj * t.inverse (SketchUp applies the
#     right operand first). With a scale-2 parent and a projection that
#     translates UVs by (100, 5), world point (10, 0, 0) must project to
#     (105, 5). The 2.0.7 order (t.inverse * proj) landed at (55, 2.5) -
#     the resized / displaced texture the user saw in transformed groups.
begin
  t23 = Geom::Transformation.new(2.0)                            # parent scales x2
  p23 = Geom::Transformation.new(Geom::Vector3d.new(100, 5, 0))  # UV = pt + (100, 5)
  m23 = Sketchup::Material.new
  f23 = Sketchup::Face.new
  f23.material = m23
  f23.tex[m23] = [p23, nil]
  wv = PolySlim::Extractor.world_uv(f23, m23, true, t23)
  failures.push('uv order: world_uv returned nil') if wv.nil?
  unless wv.nil?
    uv23 = wv.transform(Geom::Point3d.new(10, 0, 0))
    unless (uv23.x - 105.0).abs < 1e-6 && (uv23.y - 5.0).abs < 1e-6
      failures.push("uv order: world (10,0,0) must project to (105,5), got (#{uv23.x}, #{uv23.y})")
    end
  end
  nb = PolySlim::Extractor.world_uv(f23, nil, false, t23)
  failures.push('uv order: nil material must give nil projection') unless nb.nil?
rescue StandardError => e
  failures.push("uv order raised: #{e.class}: #{e.message}")
end

# 24. exact UV replay (the pillow fix): per-corner UVs captured from the
#     source face's own mesh (uv_at) must reach position_material VERBATIM,
#     independent of the projection transform. The 2.1.0-and-earlier path
#     re-derived UVs from get_texture_projection, which is unreliable for
#     some materials (e.g. the Enscape "Material-10" pillow) - textures
#     then fell back to default physical tiling (dense repeat).
begin
  m24 = Sketchup::Material.new
  mesh24 = Sketchup::PolygonMesh.new(
    [Geom::Point3d.new(0, 0, 0), Geom::Point3d.new(10, 0, 0),
     Geom::Point3d.new(10, 10, 0), Geom::Point3d.new(0, 10, 0)],
    [[1, 2, 3, 4]])
  # UVs deliberately DIFFERENT from the (x, y) affine projection: 0..5
  mesh24.uvq_front = [[0, 0, 1], [5, 0, 1], [5, 5, 1], [0, 5, 1]]
  f24 = Sketchup::Face.new(mesh24)
  f24.material = m24
  f24.tex[m24] = [Geom::Transformation.new(Geom::Vector3d.new(100, 100, 0)), nil]
  tgt24 = PolySlim::Extractor.extract([f24],
                                      protect: { boundary: false, sharp: 0.0, uvseam: false })[0]
  failures.push('uv exact: extraction empty') if tgt24.nil? || tgt24.tris.empty?
  unless tgt24.nil?
    fm24 = tgt24.face_uvs[0][:front]
    unless fm24 == { 0 => [0, 0], 1 => [5, 0], 2 => [5, 5], 3 => [0, 5] }
      failures.push("uv exact: capture wrong: #{fm24.inspect}")
    end
    failures.push('uv exact: back map should be empty') unless tgt24.face_uvs[0][:back].empty?
    # 0% decimation: output = original verts/tris -> rebuild replays UVs
    ents24 = Sketchup.active_model.entities
    base24 = ents24.size
    st24 = PolySlim::Rebuilder.replace(
      tgt24, tgt24.verts.map(&:dup), tgt24.tris.map(&:dup), smooth: false)
    failures.push("uv exact: faces=#{st24[:faces_added]}") unless st24[:faces_added] == 2
    got24 = []
    ents24.to_a[base24..].grep(Sketchup::Face).each do |ff|
      lu = ff.last_uv
      next if lu.nil?
      failures.push('uv exact: wrong material') unless lu[0].equal?(m24)
      lu[1].each_slice(2) { |_pt, uv| got24.push([uv.x, uv.y]) }
    end
    # two fan triangles: (p1,p2,p3) and (p1,p3,p4) - exact multiset
    want24 = [[0, 0], [5, 0], [5, 5], [0, 0], [5, 5], [0, 5]].sort_by { |a| [a[0], a[1]] }
    failures.push("uv exact: replayed #{got24.sort.inspect}") unless got24.sort_by { |a| [a[0], a[1]] } == want24
    # nearest-within-face for a corner missing from the map
    nu = PolySlim::Rebuilder.send(:nearest_uv, fm24, tgt24.verts, [0.4, 0.2, 0])
    failures.push("uv exact: nearest=#{nu.inspect}") unless nu == [0, 0]
  end
rescue StandardError => e
  failures.push("uv exact raised: #{e.class}: #{e.message}")
end

# 25. rebuilder skip guard: a malformed decimator result (triangle
#     referencing a vertex outside the mesh) must not crash Apply - the
#     bad triangle is skipped and reported in stats[:skipped_bad]. This is
#     the "point index N out of range" crash the user hit in 2.1.1.
begin
  ents25 = Sketchup.active_model.entities
  m25 = Sketchup::Material.new
  meta25 = [{ front: m25, back: nil, layer: nil, normal: [0, 0, 1], uvf: nil, uvb: nil }]
  # vert 3 is 1e-5 off the [0,1] edge: triangle [0,1,3] has area^2 = 1e-8,
  # below MIN_TRI_AREA2 - it must be dropped before it reaches SketchUp
  # ("Points are not planar" crash the user hit in 2.1.2)
  ov25 = [[0, 0, 0], [10, 0, 0], [0, 10, 0], [0, 1e-5, 0]]
  tris25 = [[0, 1, 99, 0], [0, 2, 1, 0], [0, 1, 3, 0]]
  tgt25 = PolySlim::Extractor::Target.new(
    nil, ents25, Geom::Transformation.new, nil,
    ov25, tris25, meta25, 3, 4, [], [], nil)
  st25 = PolySlim::Rebuilder.replace(
    tgt25, ov25.map(&:dup), tris25, smooth: false)
  unless st25[:faces_added] == 1 && st25[:skipped_bad] == 2
    failures.push("skip guard: faces=#{st25[:faces_added]} skipped=#{st25[:skipped_bad].inspect}")
  end
  # same input through the per-triangle fallback loop (mesh fill broken)
  ents25.define_singleton_method(:fill_from_mesh) { |*_a| raise ArgumentError, 'stub: mesh fill disabled' }
  st25b = PolySlim::Rebuilder.replace(
    tgt25, ov25.map(&:dup), tris25, smooth: false)
  unless st25b[:faces_added] == 1 && st25b[:skipped_bad] == 2
    failures.push("loop guard: faces=#{st25b[:faces_added]} skipped=#{st25b[:skipped_bad].inspect}")
  end
  ents25.singleton_class.send(:remove_method, :fill_from_mesh)
rescue StandardError => e
  failures.push("skip/loop guard raised: #{e.class}: #{e.message}")
end

# 26. bulk fill ladder: the documented fill_from_mesh call works; when it
#     raises (e.g. strict hosts rejecting the old boolean-flags call),
#     add_faces_from_mesh takes over; when every bulk path fails, the
#     per-triangle loop runs and reports the reason in the stats.
begin
  ents26 = Sketchup::Entities.new
  m26 = Sketchup::Material.new
  meta26 = [{ front: m26, back: nil, layer: nil, normal: [0, 0, 1], uvf: nil, uvb: nil }]
  ov26 = [[0, 0, 0], [10, 0, 0], [0, 10, 0]]
  tris26 = [[0, 2, 1, 0]]
  tgt26 = PolySlim::Extractor::Target.new(
    nil, ents26, Geom::Transformation.new, nil,
    ov26, tris26, meta26, 1, 3, [], [], nil)
  st26 = PolySlim::Rebuilder.replace(tgt26, ov26.map(&:dup), tris26, smooth: false)
  unless st26[:faces_added] == 1 && st26[:fast_path] == 'fill_from_mesh'
    failures.push("fill ladder A: faces=#{st26[:faces_added]} path=#{st26[:fast_path].inspect}")
  end
  # strict host: documented call raises TypeError -> add_faces_from_mesh
  ents26.define_singleton_method(:fill_from_mesh) { |*_a| raise TypeError, 'stub: bad flags' }
  st26b = PolySlim::Rebuilder.replace(tgt26, ov26.map(&:dup), tris26, smooth: false)
  unless st26b[:faces_added] == 1 && st26b[:fast_path] == 'add_faces_from_mesh' &&
         st26b[:fast_path_error]
    failures.push("fill ladder B: faces=#{st26b[:faces_added]} path=#{st26b[:fast_path].inspect} err=#{st26b[:fast_path_error].inspect}")
  end
  # everything bulk is broken -> loop path, with the reason surfaced
  ents26.define_singleton_method(:add_faces_from_mesh) { |*_a| raise TypeError, 'stub: no bulk' }
  st26c = PolySlim::Rebuilder.replace(tgt26, ov26.map(&:dup), tris26, smooth: false)
  unless st26c[:faces_added] == 1 && st26c[:fast_path] == 'loop' &&
         st26c[:fast_path_error].to_s.include?('stub')
    failures.push("fill ladder C: faces=#{st26c[:faces_added]} path=#{st26c[:fast_path].inspect} err=#{st26c[:fast_path_error].inspect}")
  end
rescue StandardError => e
  failures.push("fill ladder raised: #{e.class}: #{e.message}")
end

if failures.empty?
  puts "SMOKE OK [#{STUB}] - load, observers, lifecycle, pre-open selection, UV/protection, uv order, uv exact, skip guard, sliver guard, fill ladder, count mode, cancel, shared-instance, native fallback, stats, momentary flash, preview cap, engine visibility, mesh apply, textured apply, observer safety, dialog bridge, QEM (#{qem_tris} tris)"
else
  puts "SMOKE FAIL [#{STUB}]:"
  failures.each { |f| puts "  - #{f}" }
  exit 1
end
