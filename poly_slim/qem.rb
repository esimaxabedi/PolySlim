# frozen_string_literal: true

# PolySlim - QEM mesh decimator
# Quadric Error Metric (Garland & Heckbert) greedy edge-collapse decimator.
# Pure Ruby, zero external dependencies - testable outside SketchUp.
#
# Mesh convention:
#   verts : Array of [x, y, z] positions
#   tris  : Array of [i, j, k, tag] vertex-index triangles. +tag+ is any Integer
#           the caller wants carried through decimation (used for per-triangle
#           material / layer / original-normal lookup on rebuild).
#
# Tombstoned (deleted) vertices/triangles are kept in place for speed and
# compacted once, at the end, by #result.

module PolySlim
  class QemDecimator
    EPS = 1e-10

    attr_reader :orig_tris, :live_tris, :orig_verts, :live_verts

    # target_tris: stop collapsing once live triangle count <= target_tris.
    # max_shift:   reject a collapse that moves a vertex farther than this
    #              (model units) - protects small features. nil disables.
    # protected:   array of vertex-index pairs [[vi,vj],...] whose edges must
    #              never be collapsed (boundary / sharp / UV-seam edges).
    def initialize(verts, tris, target_tris:, max_shift: nil, protected: nil)
      @pos        = verts.map { |v| [v[0].to_f, v[1].to_f, v[2].to_f] }
      @tri        = tris.map { |t| [t[0], t[1], t[2]] }
      @tag        = tris.map { |t| t[3] }
      @tnx = Array.new(@tri.size, 0.0)   # current normals (lazy)
      @tny = Array.new(@tri.size, 0.0)
      @tnz = Array.new(@tri.size, 0.0)
      @tarea = Array.new(@tri.size, 0.0)

      @orig_tris  = @tri.size
      @orig_verts = @pos.size
      @target     = target_tris
      @max_shift  = max_shift

      @live_tris = @orig_tris
      @live_vert = @orig_verts

      @protected = nil
      if protected
        @protected = {}
        protected.each { |p, q| @protected[p < q ? [p, q] : [q, p]] = true }
      end

      @q         = Array.new(@pos.size) { Array.new(10, 0.0) }
      @live      = Array.new(@pos.size, true)
      @ver       = Array.new(@pos.size, 0)
      @vtris     = Array.new(@pos.size) { [] }
      @tnorm_ok  = Array.new(@tri.size, false)

      @heap = []          # binary min-heap: [cost, vi, vj, ver_i, ver_j, ox, oy, oz]
      @collapsed = 0

      build_adjacency
      build_quadrics
      seed_pairs
    end

    # ------------------------------------------------------------------ API

    # Process collapses for ~budget_ms milliseconds. Returns true when done.
    def step(budget_ms = 40.0)
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      budget = budget_ms / 1000.0
      until finished?
        collapse_next
        if Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0 > budget
          return finished?
        end
      end
      true
    end

    def finished?
      @live_tris <= @target || @heap.empty?
    end

    def progress
      return 1.0 if @orig_tris <= @target
      done = @orig_tris - @live_tris
      full = @orig_tris - @target
      p = done.to_f / full
      p < 0.0 ? 0.0 : (p > 1.0 ? 1.0 : p)
    end

    # Compact tombstones, drop degenerate triangles and isolated vertices.
    # Returns [verts, tris, stats] where tris keep +tag+ and
    # stats = { removed_degenerate:, removed_isolated: }
    def result
      vmap = Array.new(@pos.size, -1)
      verts = []
      @pos.each_index do |i|
        next unless @live[i]
        vmap[i] = verts.size
        verts.push(@pos[i])
      end
      tris = []
      removed_degenerate = 0
      @tri.each_index do |t|
        next unless @tri[t]
        a, b, c = @tri[t]
        if a == b || b == c || a == c || tri_area2(@pos[a], @pos[b], @pos[c]) <= EPS
          removed_degenerate += 1
          next
        end
        va, vb, vc = vmap[a], vmap[b], vmap[c]
        if va.negative? || vb.negative? || vc.negative?
          # stale corner pointing at a compacted-away vertex - drop the
          # triangle rather than emit an index the rebuilder cannot map
          removed_degenerate += 1
          next
        end
        tris.push([va, vb, vc, @tag[t]])
      end
      [verts, tris, { removed_degenerate: removed_degenerate,
                      removed_isolated:   @orig_verts - verts.size }]
    end

    # ------------------------------------------------------------- internals

    private

    def build_adjacency
      @tri.each_with_index do |t, ti|
        a, b, c = t
        next if a == b || b == c || a == c
        @vtris[a].push(ti)
        @vtris[b].push(ti)
        @vtris[c].push(ti)
      end
    end

    def build_quadrics
      # edge -> [tri, ...] to find boundary edges
      edges = Hash.new { |h, k| h[k] = [] }
      @tri.each_with_index do |t, ti|
        a, b, c = t
        next if a == b || b == c || a == c
        n = tri_normal(@pos[a], @pos[b], @pos[c])
        @tnx[ti], @tny[ti], @tnz[ti] = n
        @tarea[ti] = Math.sqrt(tri_area2(@pos[a], @pos[b], @pos[c]) * 0.25)
        @tnorm_ok[ti] = true
        area = @tarea[ti]
        next if area <= EPS
        nx, ny, nz = n
        d = -(nx * @pos[a][0] + ny * @pos[a][1] + nz * @pos[a][2])
        q = plane_q(nx, ny, nz, d, area)
        [a, b, c].each do |v|
          10.times { |k| @q[v][k] += q[k] }
        end
        edges[key(a, b)].push(ti)
        edges[key(b, c)].push(ti)
        edges[key(c, a)].push(ti)
      end
      # boundary constraint planes (keeps open borders from rounding off)
      edges.each do |k, ts|
        next unless ts.size == 1
        a, b = k
        ti = ts[0]
        pa, pb, pc = @tri[ti]
        opp = pa == a ? pb : pa
        fx = @pos[a][0] - @pos[b][0]
        fy = @pos[a][1] - @pos[b][1]
        fz = @pos[a][2] - @pos[b][2]
        len = Math.sqrt(fx * fx + fy * fy + fz * fz)
        next if len <= EPS
        fx /= len; fy /= len; fz /= len
        # plane normal: edge direction x face normal
        nx = fy * @tnz[ti] - fz * @tny[ti]
        ny = fz * @tnx[ti] - fx * @tnz[ti]
        nz = fx * @tny[ti] - fy * @tnx[ti]
        nl = Math.sqrt(nx * nx + ny * ny + nz * nz)
        next if nl <= EPS
        nx /= nl; ny /= nl; nz /= nl
        d = -(nx * @pos[a][0] + ny * @pos[a][1] + nz * @pos[a][2])
        w = len * len * 100.0
        q = plane_q(nx, ny, nz, d, w)
        @q[a].each_index { |kk| @q[a][kk] += q[kk] }
        @q[b].each_index { |kk| @q[b][kk] += q[kk] }
      end
    end

    def plane_q(nx, ny, nz, d, w)
      [nx * nx, nx * ny, nx * nz, nx * d,
       ny * ny, ny * nz, ny * d,
       nz * nz, nz * d,
       d * d].map { |v| v * w }
    end

    def seed_pairs
      seen = {}
      @tri.each do |t|
        a, b, c = t
        next if a == b || b == c || a == c
        seen[key(a, b)] = true
        seen[key(b, c)] = true
        seen[key(c, a)] = true
      end
      seen.each_key { |k| push_pair(k[0], k[1]) }
    end

    def key(a, b)
      a < b ? [a, b] : [b, a]
    end

    # optimal collapse point + cost for edge (i, j)
    def evaluate(i, j)
      q = Array.new(10, 0.0)
      10.times { |k| q[k] = @q[i][k] + @q[j][k] }
      ox, oy, oz, ok = optimal_point(q, @pos[i], @pos[j])
      return nil unless ok
      cost = quad_cost(q, ox, oy, oz)
      return nil if cost.nan? || cost.infinite?
      [cost < 0.0 ? 0.0 : cost, ox, oy, oz]
    end

    # Solve for the point minimizing v'Qv; fall back to midpoint / endpoints.
    def optimal_point(q, pi, pj)
      a11, a12, a13, a14, a22, a23, a24, a33, a34, _a44 = q
      b1 = -a14; b2 = -a24; b3 = -a34
      det = a11 * (a22 * a33 - a23 * a23) -
            a12 * (a12 * a33 - a23 * a13) +
            a13 * (a12 * a23 - a22 * a13)
      if det.abs > 1e-9
        x = (b1 * (a22 * a33 - a23 * a23) -
             a12 * (b2 * a33 - a23 * b3) +
             a13 * (b2 * a23 - a22 * b3)) / det
        y = (a11 * (b2 * a33 - a23 * b3) -
             b1 * (a12 * a33 - a23 * a13) +
             a13 * (a12 * b3 - b2 * a13)) / det
        z = (a11 * (a22 * b3 - b2 * a23) -
             a12 * (a12 * b3 - b2 * a13) +
             b1 * (a12 * a23 - a22 * a13)) / det
        return x, y, z, true
      end
      # singular - try the cheaper of midpoint / endpoints
      cands = [[(pi[0] + pj[0]) * 0.5, (pi[1] + pj[1]) * 0.5, (pi[2] + pj[2]) * 0.5], pi, pj]
      best = nil; best_c = nil
      cands.each do |p|
        c = quad_cost(q, p[0], p[1], p[2])
        next if c.nan?
        best, best_c = p, c if best_c.nil? || c < best_c
      end
      best ? [best[0], best[1], best[2], true] : [0.0, 0.0, 0.0, false]
    end

    def quad_cost(q, x, y, z)
      q0, q1, q2, q3, q4, q5, q6, q7, q8, q9 = q
      (q0 * x * x + 2 * q1 * x * y + 2 * q2 * x * z + 2 * q3 * x +
       q4 * y * y + 2 * q5 * y * z + 2 * q6 * y +
       q7 * z * z + 2 * q8 * z + q9)
    end

    def push_pair(i, j)
      return if i == j
      return if @protected&.key?(key(i, j))
      k = key(i, j)
      ev = evaluate(i, j)
      return unless ev
      cost, ox, oy, oz = ev
      heap_push([cost, k[0], k[1], @ver[k[0]], @ver[k[1]], ox, oy, oz])
    end

    # ------------------------------------------------------------- min-heap

    def heap_push(item)
      @heap.push(item)
      i = @heap.size - 1
      while i > 0
        p = (i - 1) >> 1
        break if @heap[p][0] <= @heap[i][0]
        @heap[p], @heap[i] = @heap[i], @heap[p]
        i = p
      end
    end

    def heap_pop
      n = @heap.size
      return nil if n.zero?
      top = @heap[0]
      last = @heap.pop
      unless @heap.empty?
        @heap[0] = last
        i = 0
        loop do
          l = 2 * i + 1
          r = l + 1
          m = i
          m = l if l < @heap.size && @heap[l][0] < @heap[m][0]
          m = r if r < @heap.size && @heap[r][0] < @heap[m][0]
          break if m == i
          @heap[m], @heap[i] = @heap[i], @heap[m]
          i = m
        end
      end
      top
    end

    def collapse_next
      entry = nil
      loop do
        entry = heap_pop
        return if entry.nil?
        cost, i, j, vi, vj, ox, oy, oz = entry
        break if valid_entry?(i, j, vi, vj, cost)
        entry = nil
      end
      return unless entry
      _c, i, j, _vi, _vj, ox, oy, oz = entry
      do_collapse(i, j, ox, oy, oz)
    end

    def valid_entry?(i, j, vi, vj, _cost)
      return false unless @live[i] && @live[j]
      return false if vi != @ver[i] || vj != @ver[j]
      # still adjacent?
      @vtris[i].each { |t| return true if @tri[t] && (@tri[t][0] == j || @tri[t][1] == j || @tri[t][2] == j) }
      false
    end

    def do_collapse(i, j, ox, oy, oz)
      # link condition: common neighbours must be exactly the opposite
      # vertices of the shared triangles (manifold preservation)
      shared = []
      @vtris[i].each { |t| shared.push(t) if @tri[t] && (@tri[t][0] == j || @tri[t][1] == j || @tri[t][2] == j) }
      return if shared.empty? || shared.size > 2
      # protected edges: a collapse may not remove any triangle edge that is
      # protected, other than the collapsed pair itself. Dying (shared)
      # triangles carry protected edges away - forbid those collapses.
      if @protected
        shared.each do |t|
          a, b, c = @tri[t]
          [[a, b], [b, c], [c, a]].each do |e|
            next if (e[0] == i && e[1] == j) || (e[0] == j && e[1] == i)
            return if @protected.key?(e[0] < e[1] ? e : [e[1], e[0]])
          end
        end
      end
      ni = neighbors(i)
      nj = neighbors(j)
      common = 0
      nj.each { |v| common += 1 if ni[v] }
      expected = shared.size == 2 ? 2 : 1
      return if common > expected

      # fold-over / degenerate check on surviving triangles
      dx = ox - @pos[j][0]; dy = oy - @pos[j][1]; dz = oz - @pos[j][2]
      unless @max_shift.nil?
        return if dx * dx + dy * dy + dz * dz > @max_shift * @max_shift
      end
      affected = {}
      @vtris[i].each { |t| affected[t] = true if @tri[t] }
      @vtris[j].each { |t| affected[t] = true if @tri[t] }
      shared.each { |t| affected.delete(t) }
      affected.each_key do |t|
        a, b, c = @tri[t]
        na, nb, nc = a, b, c
        na = i if na == j
        nb = i if nb == j
        nc = i if nc == j
        ox2 = tri_area2(@pos[na], @pos[nb], @pos[nc])
        return if ox2 <= EPS * 4
        nx, ny, nz = tri_normal(@pos[na], @pos[nb], @pos[nc])
        pnx, pny, pnz = tri_normal(@pos[a], @pos[b], @pos[c])
        dot = nx * pnx + ny * pny + nz * pnz
        return if dot < 0.0
      end

      # commit
      @pos[i] = [ox, oy, oz]
      @q[i] = Array.new(10) { |k| @q[i][k] + @q[j][k] }
      @live[j] = false
      @live_vert -= 1
      @ver[i] += 1
      @ver[j] += 1
      shared.each do |t|
        @tri[t] = nil
        @live_tris -= 1
      end
      @vtris[j].each do |t|
        next unless @tri[t]
        a, b, c = @tri[t]
        a = i if a == j
        b = i if b == j
        c = i if c == j
        @tri[t] = [a, b, c]
        if a == b || b == c || a == c
          @tri[t] = nil
          @live_tris -= 1
        else
          @vtris[i].push(t)
          @tnorm_ok[t] = false
        end
      end
      @vtris[j] = []
      @vtris[i].reject! { |t| @tri[t].nil? }
      @collapsed += 1
      # refresh normals of affected tris lazily
      affected.each_key { |t| @tnorm_ok[t] = false }
      # new candidate pairs around i
      ni = neighbors(i)
      ni.each_key { |v| push_pair(i, v) }
    end

    # hash-set of neighbour vertices of v (from live triangles)
    def neighbors(v)
      h = {}
      @vtris[v].each do |t|
        next unless @tri[t]
        a, b, c = @tri[t]
        h[a] = true if a != v
        h[b] = true if b != v
        h[c] = true if c != v
      end
      h
    end

    def tri_normal(pa, pb, pc)
      ux = pb[0] - pa[0]; uy = pb[1] - pa[1]; uz = pb[2] - pa[2]
      vx = pc[0] - pa[0]; vy = pc[1] - pa[1]; vz = pc[2] - pa[2]
      nx = uy * vz - uz * vy
      ny = uz * vx - ux * vz
      nz = ux * vy - uy * vx
      len = Math.sqrt(nx * nx + ny * ny + nz * nz)
      return [0.0, 0.0, 1.0] if len <= EPS
      [nx / len, ny / len, nz / len]
    end

    def tri_area2(pa, pb, pc)
      ux = pb[0] - pa[0]; uy = pb[1] - pa[1]; uz = pb[2] - pa[2]
      vx = pc[0] - pa[0]; vy = pc[1] - pa[1]; vz = pc[2] - pa[2]
      nx = uy * vz - uz * vy
      ny = uz * vx - ux * vz
      nz = ux * vy - uy * vx
      nx * nx + ny * ny + nz * nz
    end
  end
end
