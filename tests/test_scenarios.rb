# frozen_string_literal: true

# PolySlim scenario tests - the five sample cases from the spec:
#   1. low-poly model            (a cube: 12 tris)
#   2. planar / projection model (a flat grid of quads)
#   3. nested components         (group > group > faces)
#   4. shared component          (one definition, several instances)
#   5. textured model            (material + UV projections)
#
# Each scenario runs through the real pipeline pieces (Extractor -> QEM ->
# Stats -> Rebuilder) against the stubbed SketchUp API. Run:
#   ruby -I tmp/su_stub_new scripts/test_scenarios.rb [SU2027]
#   ruby -I tmp/su_stub_old scripts/test_scenarios.rb [SU2020]

STUB = ARGV[0] || 'unknown'
require 'sketchup.rb'
require 'extensions.rb'
require '/home/z/my-project/download/PolySlim_source/poly_slim.rb'
require '/home/z/my-project/download/PolySlim_source/poly_slim/main.rb'

$failures = []

def check(label, ok, detail = '')
  puts format('  %-42s %s %s', label, ok ? 'PASS' : 'FAIL', detail)
  $failures.push(label) unless ok
end

def quad_face(points)
  Sketchup::Face.new(Sketchup::PolygonMesh.new(
    points.map { |p| Geom::Point3d.new(*p) }, [[1, 2, 3, 4]]))
end

def hexa_face(cx, cy, size)
  pts = [[-1, 0], [-0.5, 0.87], [0.5, 0.87], [1, 0], [0.5, -0.87], [-0.5, -0.87]]
  Sketchup::Face.new(Sketchup::PolygonMesh.new(
    pts.map { |dx, dy| Geom::Point3d.new(cx + dx * size, cy + dy * size, 0) },
    [[1, 2, 3, 4, 5, 6]]))
end

def drain(dc, gen, ticks = 300)
  dc.compute_preview(gen)
  ticks.times { dc.decimate_tick(gen) }
end

# ---------------------------------------------------------------- scenario 1
puts '[1] low-poly model (closed box: 6 quads = 12 tris)'
begin
  w, h, z = 10.0, 10.0, 5.0
  box = [
    quad_face([[0, 0, 0], [w, 0, 0], [w, h, 0], [0, h, 0]]),      # bottom
    quad_face([[0, 0, z], [0, h, z], [w, h, z], [w, 0, z]]),      # top
    quad_face([[0, 0, 0], [0, h, 0], [w, h, 0], [w, 0, 0]]),      # front... (any winding)
    quad_face([[0, 0, z], [w, 0, z], [w, 0, 0], [0, 0, 0]]),      # side y=0
    quad_face([[0, h, 0], [0, h, z], [w, h, z], [w, h, 0]]),      # side y=h
    quad_face([[w, 0, 0], [w, 0, z], [w, h, z], [w, h, 0]])       # side x=w
  ]
  targets = PolySlim::Extractor.extract(box, protect: { boundary: false, sharp: 0.0, uvseam: false })
  tris = targets.sum(&:orig_tris)
  check('extracts 12 tris from 6 quads', tris == 12, "got #{tris}")
  verts_n = targets.sum(&:orig_verts)
  check('corners welded (8 verts)', verts_n == 8, "got #{verts_n}")
  vol = PolySlim::Stats.volume(targets[0].verts, targets[0].tris)
  check('stats volume computed', vol > 0, "vol=#{vol.round(1)}")
  t = targets[0]
  out_v, out_t = PolySlim::Decimator.run_native(t.verts, t.tris, target_tris: 8,
                                                max_shift: nil, protected: t.protect) ||
                 nil
  # native may be unavailable in the stub -> use Ruby
  if out_v.nil?
    d = PolySlim::QemDecimator.new(t.verts, t.tris, target_tris: 8)
    d.step(2000) until d.finished?
    out_v, out_t, _s = d.result
  end
  check('reduces toward target count', out_t.size <= 10, "got #{out_t.size}")
rescue StandardError => e
  check('scenario 1 crashed', false, "#{e.class}: #{e.message}")
end

# ---------------------------------------------------------------- scenario 2
puts '[2] planar / projection model (flat grid)'
begin
  grid = []
  2.times do |i|
    2.times do |j|
      x0 = i * 10; y0 = j * 10
      grid.push(quad_face([[x0, y0, 0], [x0 + 10, y0, 0], [x0 + 10, y0 + 10, 0], [x0, y0 + 10, 0]]))
    end
  end
  targets = PolySlim::Extractor.extract(grid, protect: { boundary: true, sharp: 0.0, uvseam: false })
  # 4 quads = 8 tris; boundary edges (outer ring) must be protected
  check('grid extracted', targets.sum(&:orig_tris) == 8)
  prot = targets[0].protect
  check('boundary ring protected (8 edges)', prot.size == 8, "got #{prot.size}")
  # a fully-protected flat plate cannot collapse -> reduction must be a no-op
  d = PolySlim::QemDecimator.new(targets[0].verts, targets[0].tris,
                                 target_tris: 2, protected: targets[0].protect)
  d.step(2000) until d.finished?
  _v, rt, _s = d.result
  check('protected plate keeps its faces', rt.size == 8, "got #{rt.size}")
rescue StandardError => e
  check('scenario 2 crashed', false, "#{e.class}: #{e.message}")
end

# ---------------------------------------------------------------- scenario 3
puts '[3] nested components (group > group > faces)'
begin
  inner_def = Sketchup::ComponentDefinition.new
  inner_def.entities.push(hexa_face(0, 0, 5.0))
  inner_group = Sketchup::Group.new
  inner_group.definition = inner_def
  inner_group.transformation = Geom::Transformation.new
  outer_def = Sketchup::ComponentDefinition.new
  outer_def.entities.push(inner_group, hexa_face(30, 0, 5.0))
  outer = Sketchup::Group.new
  outer.definition = outer_def
  outer.transformation = Geom::Transformation.new
  targets = PolySlim::Extractor.extract([outer], protect: { boundary: false, sharp: 0.0, uvseam: false })
  tris = targets.sum(&:orig_tris)
  check('nested geometry flattened (8 tris)', tris == 8, "got #{tris}")
  check('target keeps outer definition', targets[0].definition.equal?(outer_def))
rescue StandardError => e
  check('scenario 3 crashed', false, "#{e.class}: #{e.message}")
end

# ---------------------------------------------------------------- scenario 4
puts '[4] shared component (1 definition, 3 instances)'
begin
  defn = Sketchup::ComponentDefinition.new
  defn.entities.push(hexa_face(0, 0, 5.0))
  insts = 3.times.map { Sketchup::Group.new.tap { |g| g.definition = defn; g.transformation = Geom::Transformation.new } }
  defn.instances.push(*insts)
  targets = PolySlim::Extractor.extract([insts.first], protect: { boundary: false, sharp: 0.0, uvseam: false })
  check('deduped to one target', targets.size == 1)
  check('shared definition detected', targets[0].definition.instances.size == 3)
  # dialog flow: messagebox answers YES -> make unique before replace
  Sketchup.active_model.selection << insts.first
  dc = PolySlim::DialogController.new
  dc.show
  dc.instance_variable_get(:@dlg).callbacks['ready'].call
  ok = dc.send(:resolve_shared_definitions)
  check('make-unique flow ran', ok == true && targets[0].entity.definition.instances.size == 1)
rescue StandardError => e
  check('scenario 4 crashed', false, "#{e.class}: #{e.message}")
end

# ---------------------------------------------------------------- scenario 5
puts '[5] textured model (material + UV projections + seam)'
begin
  mat = Sketchup::Material.new
  mat.color = Sketchup::Color.new(90, 140, 200)
  fa = quad_face([[0, 0, 0], [10, 0, 0], [10, 10, 0], [0, 10, 0]])
  fb = quad_face([[10, 0, 0], [20, 0, 0], [20, 10, 0], [10, 10, 0]])
  fa.material = mat
  fb.material = mat
  fa.tex[mat] = [Geom::Transformation.new(1.0), nil]
  fb.tex[mat] = [Geom::Transformation.new(2.0), nil] # different UV layout
  targets = PolySlim::Extractor.extract([fa, fb],
                                        protect: { boundary: true, sharp: 0.0, uvseam: true })
  t = targets[0]
  check('uv projections captured', t.meta.all? { |m| !m[:uvf].nil? })
  check('texture seam edge protected', t.protect.include?([1, 2]) || t.protect.include?([2, 1]))
  d = PolySlim::QemDecimator.new(t.verts, t.tris, target_tris: 4, protected: t.protect)
  d.step(2000) until d.finished?
  ov, ot, _s = d.result
  check('textured mesh decimated with seams intact', ot.size >= 4 && ot.size <= 6, "got #{ot.size}")
  # every surviving tri still references a valid original meta (tag) -> UV reprojection possible
  check('tags intact for UV re-projection', ot.all? { |_a, _b, _c, s| !t.meta[s].nil? })
rescue StandardError => e
  check('scenario 5 crashed', false, "#{e.class}: #{e.message}")
end

puts
if $failures.empty?
  puts "ALL SCENARIOS PASSED [#{STUB}]"
else
  puts "SCENARIO FAILURES [#{STUB}]: #{$failures.join(', ')}"
  exit 1
end
