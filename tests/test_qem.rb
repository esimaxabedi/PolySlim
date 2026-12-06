# frozen_string_literal: true
# Standalone test for PolySlim::QemDecimator (no SketchUp needed).
# Run: ruby scripts/test_qem.rb

require_relative '../download/PolySlim_source/poly_slim/qem.rb'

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
      tris.push([a, b, d, 0], [a, d, c, 0])
    end
  end
  [verts, tris]
end

def cube_mesh(s)
  v = []
  [-s, s].each { |x| [-s, s].each { |y| [-s, s].each { |z| v.push([x, y, z]) } } }
  faces = [[0, 1, 3, 2], [4, 6, 7, 5], [0, 4, 5, 1],
           [2, 3, 7, 6], [0, 2, 6, 4], [1, 5, 7, 3]]
  tris = []
  faces.each_with_index { |(a, b, c, d), m| tris.push([a, b, c, m], [a, c, d, m]) }
  [v, tris]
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

def run_case(name, verts, tris, target)
  d = PolySlim::QemDecimator.new(verts, tris, target_tris: target)
  t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  # chunked stepping, like the plugin does
  until d.finished?
    20.times do
      break if d.finished?
      d.step(15)
    end
  end
  out_v, out_t, stats = d.result
  dt = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
  bad = 0
  out_v.each { |v| bad += 1 if v.any? { |c| c.nan? || c.infinite? } }
  out_t.each { |t| bad += 1 if t[0] == t[1] || t[1] == t[2] || t[0] == t[2] }
  puts format('[%s] %d -> %d tris (target %d), %d verts, %.0f ms, degenerate dropped %d, isolated %d, bad %d',
              name, d.orig_tris, out_t.size, target, out_v.size, dt * 1000,
              stats[:removed_degenerate], stats[:removed_isolated], bad)
  [out_v, out_t, bad]
end

sv, st = sphere_mesh(32, 16, 10.0)
orig_vol = mesh_volume(sv, st)
ov, ot, bad1 = run_case('sphere', sv, st, 250)
out_vol = mesh_volume(ov, ot)
rel = (out_vol - orig_vol).abs / orig_vol
puts format('  volume %.1f -> %.1f (rel err %.2f%%) %s', orig_vol, out_vol, rel * 100, rel < 0.10 ? 'OK' : 'FAIL')

cv, ct, bad2 = run_case('cube', *cube_mesh(5.0), 6)
bad3 = ot.count { |t| t[3] != 0 }
puts "  tag preserved: #{bad3.zero? ? 'OK' : 'FAIL'}"

if bad1.zero? && bad2.zero? && bad3.zero? && rel < 0.10 && ot.size > 100
  puts 'ALL RUBY QEM TESTS PASSED'
else
  puts 'FAILURES PRESENT'
  exit 1
end
