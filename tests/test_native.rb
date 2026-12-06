# frozen_string_literal: true
# Parity + robustness tests for the native C++ decimator vs the pure-Ruby one.
# Prereq: build first (native/ext: ruby extconf.rb && make), then run:
#   ruby scripts/test_native.rb
# Skips (passes) with a note when the binary is missing - the plugin itself
# also degrades gracefully in that case.

require_relative '../download/PolySlim_source/poly_slim/qem.rb'
require_relative '../download/PolySlim_source/poly_slim/native.rb'

SO = '/home/z/my-project/download/PolySlim_source/native/ext/polyslim_native.so'
abort('SKIP: polyslim_native.so not built - run make in native/ext') unless File.exist?(SO)
require SO

def sphere_mesh(nu, nv, r)
  verts = []
  (0..nv).each do |j|
    phi = Math::PI * j / nv
    nu.times do |i|
      th = 2 * Math::PI * i / nu
      verts.push([r * Math.sin(phi) * Math.cos(th),
                  r * Math.sin(phi) * Math.sin(th),
                  r * Math.cos(phi)])
    end
  end
  tris = []
  (0...nv).each do |j|
    nu.times do |i|
      a = j * nu + i
      b = j * nu + (i + 1) % nu
      c = (j + 1) * nu + i
      d = (j + 1) * nu + (i + 1) % nu
      tris.push([a, b, d, 7], [a, d, c, 7])
    end
  end
  [verts, tris]
end

def mesh_volume(verts, tris)
  vol = 0.0
  tris.each do |t|
    a, b, c = verts[t[0]], verts[t[1]], verts[t[2]]
    vol += (a[0] * (b[1] * c[2] - b[2] * c[1]) -
            a[1] * (b[0] * c[2] - b[2] * c[0]) +
            a[2] * (b[0] * c[1] - b[1] * c[0])) / 6.0
  end
  vol.abs
end

failures = []
sv, st = sphere_mesh(40, 20, 10.0)
orig_vol = mesh_volume(sv, st)
orig_tags = st.map(&:last).uniq

# --- native one-shot ---
t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
nv, nt = PolySlim::Native.decimate(sv, st, target_tris: 150, max_shift: nil, protected: nil)
dt_ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000
faces_n = nt.size
verts_n = nv.size
vol_n = mesh_volume(nv, nt)
puts format('[native] %d -> %d tris, %d verts, %.0f ms', st.size, faces_n, verts_n, dt_ms)

failures.push('native did not reach target') unless faces_n <= 170
failures.push('native output empty or non-manifold-ish') if faces_n < 100
failures.push("native volume drift too big: #{vol_n} vs #{orig_vol}") unless ((vol_n - orig_vol) / orig_vol).abs < 0.15
bad_tags = nt.map { |_a, _b, _c, t| orig_tags.include?(t) ? 0 : 1 }.sum
failures.push("native lost tags: #{bad_tags}") unless bad_tags.zero?
nv.each { |v| failures.push('native NaN vert') if v.any? { |c| c.nan? || c.infinite? } }
nt.each { |t| failures.push('native degenerate tri') if t[0] == t[1] || t[1] == t[2] || t[0] == t[2] }
failures.push('native verts indices out of range') if nt.any? { |a, b, c, _t| a >= verts_n || b >= verts_n || c >= verts_n }

# --- Ruby stepper on the same mesh ---
d = PolySlim::QemDecimator.new(sv, st, target_tris: 150)
until d.finished?
  40.times do
    break if d.finished?
    d.step(15)
  end
end
rv, rt, _stats = d.result
puts format('[ruby  ] %d -> %d tris, %d verts', d.orig_tris, rt.size, rv.size)
failures.push("ruby/native face-count gap too wide: #{rt.size} vs #{faces_n}") if (rt.size - faces_n).abs > 60

# --- protected pairs: the strip's midline edge must survive the reduction ---
# open strip: 2 quads = 4 tris sharing one edge; protect the shared edge.
# The pair may "slide" to equivalent boundary vertices, but the strip must
# still be exactly 2 triangles joined by ONE shared (midline) edge.
pv = [[0, 0, 0], [1, 0, 0], [2, 0, 0], [0, 1, 0], [1, 1, 0], [2, 1, 0]]
pt = [[0, 1, 3, 0], [1, 4, 3, 0], [1, 2, 4, 1], [2, 5, 4, 1]]
midline_survives = lambda do |out|
  next false unless out.size == 2
  e = []
  out.each do |a, b, c, _t|
    e.push([a, b].sort, [b, c].sort, [c, a].sort)
  end
  e.tally.values.count(2) == 1 # exactly one shared edge pair
end
nvp, ntp = PolySlim::Native.decimate(pv, pt, target_tris: 2, max_shift: nil, protected: [[1, 4]])
failures.push('native: protected midline edge was removed') unless midline_survives.call(ntp)
puts "[native] protected strip -> #{ntp.size} tris (midline intact)" if midline_survives.call(ntp)

# --- ruby protected pairs parity check ---
dr = PolySlim::QemDecimator.new(pv, pt, target_tris: 2, protected: [[1, 4]])
dr.step(50.0) until dr.finished?
rvp, rtp, _s = dr.result
failures.push('ruby: protected midline edge was removed') unless midline_survives.call(rtp)

# --- regression (2.1.2): target >= live triangle count must be a safe
# no-op at the Ruby facade level (identity result, kernel never called)
begin
  nv2, nt2 = PolySlim::Native.decimate(pv, pt, target_tris: 4, max_shift: nil, protected: nil)
  failures.push('no-op target: mesh changed') unless nv2 == pv && nt2 == pt
  puts '[native] no-op target -> identity result'
rescue StandardError => e
  failures.push("no-op target raised: #{e.class}: #{e.message}")
end

# --- regression (2.1.2): direct kernel path with target >= live must not
# crash and must emit consistent indices (vlive/ver now initialised before
# the compute() early return)
begin
  ov, ot = PolySlim::Native::Ext.decimate(pv.flatten, pt.flatten,
                                          target_tris: 4, max_shift: 0,
                                          protected: [])
  nvv = ov.size / 3
  bad = ot.each_slice(4).any? { |a, b, c, _t| a >= nvv || b >= nvv || c >= nvv }
  failures.push("direct ext target>=live: bad indices (#{nvv} verts)") if bad
  failures.push('direct ext target>=live: tris lost') if ot.size / 4 != pt.size
  puts "[native] direct ext target>=live -> #{nvv} verts, #{ot.size / 4} tris (no crash)"
rescue StandardError => e
  failures.push("direct ext target>=live raised: #{e.class}: #{e.message}")
end

if failures.empty?
  puts 'ALL NATIVE TESTS PASSED'
else
  puts 'FAILURES:'
  failures.each { |f| puts "  - #{f}" }
  exit 1
end
