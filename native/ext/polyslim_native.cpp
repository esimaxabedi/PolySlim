/*
 * PolySlim native decimator - Ruby C extension
 *
 * Implements the same quadric edge-collapse (QEM, Garland & Heckbert 1997)
 * semantics as the pure-Ruby fallback in poly_slim/qem.rb, compiled:
 *
 *   PolySlim::Native.decimate(verts, tris, opts) -> [new_verts, new_tris]
 *
 *     verts : flat Float array  [x0,y0,z0, x1,y1,z1, ...]
 *     tris  : flat Integer array [a,b,c,tag, a,b,c,tag, ...]  (0-based indices)
 *     opts  : { target_tris: Integer,
 *               max_shift:   Float   (0 disables the collapse-shift guard),
 *               protected:   flat Integer array [vi,vj, vi,vj, ...] - pairs of
 *                            vertex indices whose edge must not be collapsed }
 *
 *     returns [new_verts_flat, new_tris_flat]; tris keep their original tag.
 *
 * Design notes
 *   - The heavy compute works on plain C++ buffers. All Ruby values are
 *     marshalled in BEFORE compute and results are marshalled out AFTER,
 *     so the whole compute runs with the global VM lock released
 *     (rb_thread_call_without_gvl): SketchUp's UI thread stays responsive
 *     while a large model decimates. No Ruby API is touched inside.
 *   - No dependency on the SketchUp C SDK - plain Ruby/mkmf only.
 *   - Collapses honour the mesh link condition (no non-manifold edges),
 *     reject fold-overs, respect the max shift guard and never collapse
 *     protected (boundary / sharp / UV-seam) edges.
 */

#include <ruby.h>
#include <ruby/thread.h>
#include <vector>
#include <cmath>
#include <algorithm>

namespace {

constexpr double PS_EPS = 1e-10;

struct Entry {
  double cost;
  int i, j;
  int veri, verj;
  double ox, oy, oz;
  bool operator<(const Entry& o) const { return cost > o.cost; } // min-heap
};

struct Mesh {
  int nv = 0;
  int nt = 0;
  std::vector<double> vx, vy, vz;
  std::vector<int> ta, tb, tc;
  std::vector<long long> tg;
  std::vector<char> tdead;
  std::vector<char> vlive;
  std::vector<int> ver;
  std::vector<std::vector<int> > vtris;
  std::vector<double> q;            // nv * 10 quadrics
  std::vector<double> tnx, tny, tnz;
  long long live_tris = 0;
  long long orig_tris = 0;
  int target = 0;
  double max_shift = 0.0;           // <= 0 disables
  std::vector<long long> prot;      // sorted pair codes
  std::vector<Entry> heap;
};

inline long long key64(int a, int b) {
  if (a > b) { int t = a; a = b; b = t; }
  return (static_cast<long long>(a) << 32) | static_cast<unsigned int>(b);
}

inline bool is_protected(const Mesh& m, int i, int j) {
  return std::binary_search(m.prot.begin(), m.prot.end(), key64(i, j));
}

inline double tri_area2(const Mesh& m, int a, int b, int c) {
  const double ux = m.vx[b] - m.vx[a], uy = m.vy[b] - m.vy[a], uz = m.vz[b] - m.vz[a];
  const double wx = m.vx[c] - m.vx[a], wy = m.vy[c] - m.vy[a], wz = m.vz[c] - m.vz[a];
  const double nx = uy * wz - uz * wy;
  const double ny = uz * wx - ux * wz;
  const double nz = ux * wy - uy * wx;
  return nx * nx + ny * ny + nz * nz;
}

inline void tri_normal(const Mesh& m, int a, int b, int c, double out[3]) {
  const double ux = m.vx[b] - m.vx[a], uy = m.vy[b] - m.vy[a], uz = m.vz[b] - m.vz[a];
  const double wx = m.vx[c] - m.vx[a], wy = m.vy[c] - m.vy[a], wz = m.vz[c] - m.vz[a];
  double nx = uy * wz - uz * wy;
  double ny = uz * wx - ux * wz;
  double nz = ux * wy - uy * wx;
  const double len = std::sqrt(nx * nx + ny * ny + nz * nz);
  if (len <= PS_EPS) { out[0] = 0.0; out[1] = 0.0; out[2] = 1.0; return; }
  out[0] = nx / len; out[1] = ny / len; out[2] = nz / len;
}

inline void plane_q(double nx, double ny, double nz, double d, double w, double out[10]) {
  out[0] = nx * nx * w;  out[1] = nx * ny * w; out[2] = nx * nz * w; out[3] = nx * d * w;
  out[4] = ny * ny * w;  out[5] = ny * nz * w; out[6] = ny * d * w;
  out[7] = nz * nz * w;  out[8] = nz * d * w;
  out[9] = d * d * w;
}

inline double quad_cost(const double q[10], double x, double y, double z) {
  return q[0] * x * x + 2 * q[1] * x * y + 2 * q[2] * x * z + 2 * q[3] * x +
         q[4] * y * y + 2 * q[5] * y * z + 2 * q[6] * y +
         q[7] * z * z + 2 * q[8] * z + q[9];
}

/* Optimal point for the sum of two quadrics; falls back to midpoint or the
 * endpoints when the linear system is singular (same policy as qem.rb). */
bool optimal_point(const double q[10], const double pi[3], const double pj[3], double out[3]) {
  const double a11 = q[0], a12 = q[1], a13 = q[2], a14 = q[3];
  const double a22 = q[4], a23 = q[5], a24 = q[6];
  const double a33 = q[7], a34 = q[8];
  const double b1 = -a14, b2 = -a24, b3 = -a34;
  const double det = a11 * (a22 * a33 - a23 * a23) -
                     a12 * (a12 * a33 - a23 * a13) +
                     a13 * (a12 * a23 - a22 * a13);
  if (std::fabs(det) > 1e-9) {
    out[0] = (b1 * (a22 * a33 - a23 * a23) -
              a12 * (b2 * a33 - a23 * b3) +
              a13 * (b2 * a23 - a22 * b3)) / det;
    out[1] = (a11 * (b2 * a33 - a23 * b3) -
              b1 * (a12 * a33 - a23 * a13) +
              a13 * (a12 * b3 - b2 * a13)) / det;
    out[2] = (a11 * (a22 * b3 - b2 * a23) -
              a12 * (a12 * b3 - b2 * a13) +
              b1 * (a12 * a23 - a22 * a13)) / det;
    return true;
  }
  const double cands[3][3] = {
    { 0.5 * (pi[0] + pj[0]), 0.5 * (pi[1] + pj[1]), 0.5 * (pi[2] + pj[2]) },
    { pi[0], pi[1], pi[2] },
    { pj[0], pj[1], pj[2] }
  };
  bool found = false;
  double best = 0.0;
  for (int c = 0; c < 3; ++c) {
    const double v = quad_cost(q, cands[c][0], cands[c][1], cands[c][2]);
    if (std::isnan(v)) continue;
    if (!found || v < best) { best = v; out[0] = cands[c][0]; out[1] = cands[c][1]; out[2] = cands[c][2]; found = true; }
  }
  return found;
}

/* evaluate edge (i, j): returns false when the pair must not be queued. */
bool evaluate(const Mesh& m, int i, int j, Entry& e) {
  const double q[10] = {
    m.q[i * 10 + 0] + m.q[j * 10 + 0], m.q[i * 10 + 1] + m.q[j * 10 + 1],
    m.q[i * 10 + 2] + m.q[j * 10 + 2], m.q[i * 10 + 3] + m.q[j * 10 + 3],
    m.q[i * 10 + 4] + m.q[j * 10 + 4], m.q[i * 10 + 5] + m.q[j * 10 + 5],
    m.q[i * 10 + 6] + m.q[j * 10 + 6], m.q[i * 10 + 7] + m.q[j * 10 + 7],
    m.q[i * 10 + 8] + m.q[j * 10 + 8], m.q[i * 10 + 9] + m.q[j * 10 + 9]
  };
  const double pi[3] = { m.vx[i], m.vy[i], m.vz[i] };
  const double pj[3] = { m.vx[j], m.vy[j], m.vz[j] };
  double p[3];
  if (!optimal_point(q, pi, pj, p)) return false;
  double cost = quad_cost(q, p[0], p[1], p[2]);
  if (std::isnan(cost) || std::isinf(cost)) return false;
  if (cost < 0.0) cost = 0.0;
  e.cost = cost;
  e.i = i; e.j = j;
  e.veri = m.ver[i]; e.verj = m.ver[j];
  e.ox = p[0]; e.oy = p[1]; e.oz = p[2];
  return true;
}

void heap_push(Mesh& m, const Entry& e) {
  m.heap.push_back(e);
  std::push_heap(m.heap.begin(), m.heap.end());
}

bool heap_pop(Mesh& m, Entry& out) {
  if (m.heap.empty()) return false;
  std::pop_heap(m.heap.begin(), m.heap.end());
  out = m.heap.back();
  m.heap.pop_back();
  return true;
}

void build_topology(Mesh& m) {
  m.vtris.assign(m.nv, std::vector<int>());
  m.tdead.assign(m.nt, 0);
  /* compact() reads vlive/ver even when compute() early-returns
   * (target >= live_tris) - they MUST be initialised here, before any
   * possible early return, or compact() indexes an empty vector */
  m.vlive.assign(m.nv, 1);
  m.ver.assign(m.nv, 0);
  m.tnx.assign(m.nt, 0.0);
  m.tny.assign(m.nt, 0.0);
  m.tnz.assign(m.nt, 0.0);
  m.live_tris = 0;
  for (int t = 0; t < m.nt; ++t) {
    const int a = m.ta[t], b = m.tb[t], c = m.tc[t];
    if (a < 0 || b < 0 || c < 0 || a >= m.nv || b >= m.nv || c >= m.nv) { m.tdead[t] = 1; continue; }
    if (a == b || b == c || a == c) { m.tdead[t] = 1; continue; }
    if (tri_area2(m, a, b, c) <= PS_EPS) { m.tdead[t] = 1; continue; }
    m.vtris[a].push_back(t);
    m.vtris[b].push_back(t);
    m.vtris[c].push_back(t);
    m.live_tris++;
  }
  m.orig_tris = m.live_tris;
}

void build_quadrics(Mesh& m) {
  m.q.assign(static_cast<size_t>(m.nv) * 10, 0.0);

  /* edge -> tri count, to find boundary edges */
  std::vector<long long> edges;
  edges.reserve(static_cast<size_t>(m.live_tris) * 3);
  for (int t = 0; t < m.nt; ++t) {
    if (m.tdead[t]) continue;
    const int a = m.ta[t], b = m.tb[t], c = m.tc[t];
    double n[3];
    tri_normal(m, a, b, c, n);
    m.tnx[t] = n[0]; m.tny[t] = n[1]; m.tnz[t] = n[2];
    const double area = std::sqrt(tri_area2(m, a, b, c) * 0.25);
    if (area <= PS_EPS) continue;
    const double d = -(n[0] * m.vx[a] + n[1] * m.vy[a] + n[2] * m.vz[a]);
    double qq[10];
    plane_q(n[0], n[1], n[2], d, area, qq);
    const int vs[3] = { a, b, c };
    for (int k = 0; k < 3; ++k)
      for (int i = 0; i < 10; ++i) m.q[static_cast<size_t>(vs[k]) * 10 + i] += qq[i];
    edges.push_back(key64(a, b));
    edges.push_back(key64(b, c));
    edges.push_back(key64(c, a));
  }
  std::sort(edges.begin(), edges.end());

  /* boundary constraint planes (keep open borders from rounding off) */
  for (size_t idx = 0; idx < edges.size(); ) {
    size_t run = idx;
    while (run < edges.size() && edges[run] == edges[idx]) ++run;
    if (run - idx == 1) {
      const long long code = edges[idx];
      const int a = static_cast<int>(code >> 32);
      const int b = static_cast<int>(code & 0xffffffffLL);
      /* find the single tri containing this edge */
      int ti = -1;
      const int va[2] = { a, b };
      for (int k = 0; k < 2 && ti < 0; ++k) {
        const std::vector<int>& vt = m.vtris[va[k]];
        for (size_t s = 0; s < vt.size(); ++s) {
          const int t = vt[s];
          if (m.tdead[t]) continue;
          const int x = m.ta[t], y = m.tb[t], z = m.tc[t];
          if ((x == a && (y == b || z == b)) || (y == a && (x == b || z == b)) ||
              (z == a && (x == b || y == b))) { ti = t; break; }
        }
      }
      if (ti >= 0) {
        const double fx = m.vx[a] - m.vx[b];
        const double fy = m.vy[a] - m.vy[b];
        const double fz = m.vz[a] - m.vz[b];
        const double len = std::sqrt(fx * fx + fy * fy + fz * fz);
        if (len > PS_EPS) {
          double n[3] = { m.tnx[ti], m.tny[ti], m.tnz[ti] };
          double bn[3];
          bn[0] = (fy / len) * n[2] - (fz / len) * n[1];
          bn[1] = (fz / len) * n[0] - (fx / len) * n[2];
          bn[2] = (fx / len) * n[1] - (fy / len) * n[0];
          const double nl = std::sqrt(bn[0] * bn[0] + bn[1] * bn[1] + bn[2] * bn[2]);
          if (nl > PS_EPS) {
            bn[0] /= nl; bn[1] /= nl; bn[2] /= nl;
            const double d = -(bn[0] * m.vx[a] + bn[1] * m.vy[a] + bn[2] * m.vz[a]);
            double qq[10];
            plane_q(bn[0], bn[1], bn[2], d, len * len * 100.0, qq);
            for (int i = 0; i < 10; ++i) {
              m.q[static_cast<size_t>(a) * 10 + i] += qq[i];
              m.q[static_cast<size_t>(b) * 10 + i] += qq[i];
            }
          }
        }
      }
    }
    idx = run;
  }
}

void seed_pairs(Mesh& m) {
  std::vector<long long> seen;
  for (int t = 0; t < m.nt; ++t) {
    if (m.tdead[t]) continue;
    seen.push_back(key64(m.ta[t], m.tb[t]));
    seen.push_back(key64(m.tb[t], m.tc[t]));
    seen.push_back(key64(m.tc[t], m.ta[t]));
  }
  std::sort(seen.begin(), seen.end());
  seen.erase(std::unique(seen.begin(), seen.end()), seen.end());
  for (size_t k = 0; k < seen.size(); ++k) {
    const int a = static_cast<int>(seen[k] >> 32);
    const int b = static_cast<int>(seen[k] & 0xffffffffLL);
    if (a == b || is_protected(m, a, b)) continue;
    Entry e;
    if (evaluate(m, a, b, e)) heap_push(m, e);
  }
}

void neighbors(const Mesh& m, int v, std::vector<int>& out) {
  out.clear();
  const std::vector<int>& vt = m.vtris[v];
  for (size_t s = 0; s < vt.size(); ++s) {
    const int t = vt[s];
    if (m.tdead[t]) continue;
    const int a = m.ta[t], b = m.tb[t], c = m.tc[t];
    if (a != v) out.push_back(a);
    if (b != v) out.push_back(b);
    if (c != v) out.push_back(c);
  }
  std::sort(out.begin(), out.end());
  out.erase(std::unique(out.begin(), out.end()), out.end());
}

bool do_collapse(Mesh& m, int i, int j, double ox, double oy, double oz) {
  /* shared triangles between i and j */
  std::vector<int> shared;
  {
    const std::vector<int>& vt = m.vtris[i];
    for (size_t s = 0; s < vt.size(); ++s) {
      const int t = vt[s];
      if (m.tdead[t]) continue;
      if (m.ta[t] == j || m.tb[t] == j || m.tc[t] == j) shared.push_back(t);
    }
  }
  if (shared.empty() || shared.size() > 2) return false;

  /* protected edges: a collapse may not remove any triangle edge that is
   * protected, other than the collapsed pair itself (the pair (i,j) is
   * rejected earlier in collapse_next). Dying (shared) triangles carry the
   * protected edges away - forbid those collapses. Remapped edges on
   * surviving triangles only slide along, which keeps boundaries usable. */
  if (!m.prot.empty()) {
    for (size_t s = 0; s < shared.size(); ++s) {
      const int t = shared[s];
      const int vs[3] = { m.ta[t], m.tb[t], m.tc[t] };
      for (int k = 0; k < 3; ++k) {
        const int x = vs[k], y = vs[(k + 1) % 3];
        if ((x == i && y == j) || (x == j && y == i)) continue;
        if (is_protected(m, x, y)) return false;
      }
    }
  }

  /* link condition: common neighbours must be exactly the opposite
   * vertices of the shared triangles (manifold preservation) */
  std::vector<int> ni, nj;
  neighbors(m, i, ni);
  neighbors(m, j, nj);
  int common = 0;
  for (size_t a = 0; a < nj.size(); ++a)
    if (std::binary_search(ni.begin(), ni.end(), nj[a])) ++common;
  const int expected = (shared.size() == 2) ? 2 : 1;
  if (common > expected) return false;

  /* collapse-shift guard */
  if (m.max_shift > 0.0) {
    const double dx = ox - m.vx[j], dy = oy - m.vy[j], dz = oz - m.vz[j];
    if (dx * dx + dy * dy + dz * dz > m.max_shift * m.max_shift) return false;
  }

  /* fold-over / degenerate check on surviving triangles */
  std::vector<int> affected;
  {
    std::vector<int> tmp;
    tmp.reserve(m.vtris[i].size() + m.vtris[j].size());
    for (size_t s = 0; s < m.vtris[i].size(); ++s) if (!m.tdead[m.vtris[i][s]]) tmp.push_back(m.vtris[i][s]);
    for (size_t s = 0; s < m.vtris[j].size(); ++s) if (!m.tdead[m.vtris[j][s]]) tmp.push_back(m.vtris[j][s]);
    std::sort(tmp.begin(), tmp.end());
    tmp.erase(std::unique(tmp.begin(), tmp.end()), tmp.end());
    for (size_t s = 0; s < tmp.size(); ++s)
      if (std::find(shared.begin(), shared.end(), tmp[s]) == shared.end()) affected.push_back(tmp[s]);
  }
  for (size_t s = 0; s < affected.size(); ++s) {
    const int t = affected[s];
    int na = m.ta[t], nb = m.tb[t], nc = m.tc[t];
    if (na == j) na = i;
    if (nb == j) nb = i;
    if (nc == j) nc = i;
    if (tri_area2(m, na, nb, nc) <= PS_EPS * 4) return false;
    double nn[3], pn[3];
    tri_normal(m, na, nb, nc, nn);
    tri_normal(m, m.ta[t], m.tb[t], m.tc[t], pn); /* fresh pre-move normal */
    if (nn[0] * pn[0] + nn[1] * pn[1] + nn[2] * pn[2] < 0.0) return false;
  }

  /* commit */
  m.vx[i] = ox; m.vy[i] = oy; m.vz[i] = oz;
  for (int k = 0; k < 10; ++k) m.q[static_cast<size_t>(i) * 10 + k] += m.q[static_cast<size_t>(j) * 10 + k];
  m.vlive[j] = 0;
  m.ver[i] += 1;
  m.ver[j] += 1;
  for (size_t s = 0; s < shared.size(); ++s) {
    m.tdead[shared[s]] = 1;
    m.live_tris--;
  }
  for (size_t s = 0; s < m.vtris[j].size(); ++s) {
    const int t = m.vtris[j][s];
    if (m.tdead[t]) continue;
    int a = m.ta[t], b = m.tb[t], c = m.tc[t];
    if (a == j) a = i;
    if (b == j) b = i;
    if (c == j) c = i;
    m.ta[t] = a; m.tb[t] = b; m.tc[t] = c;
    if (a == b || b == c || a == c) {
      m.tdead[t] = 1;
      m.live_tris--;
    }
  }
  /* i's adjacency = its own surviving tris + j's surviving tris */
  std::vector<int> keep;
  keep.reserve(m.vtris[i].size() + m.vtris[j].size());
  for (size_t s = 0; s < m.vtris[i].size(); ++s)
    if (!m.tdead[m.vtris[i][s]]) keep.push_back(m.vtris[i][s]);
  for (size_t s = 0; s < m.vtris[j].size(); ++s)
    if (!m.tdead[m.vtris[j][s]]) keep.push_back(m.vtris[j][s]);
  std::sort(keep.begin(), keep.end());
  keep.erase(std::unique(keep.begin(), keep.end()), keep.end());
  m.vtris[i].swap(keep);
  m.vtris[j].clear();

  /* new candidate pairs around i (never across protected edges) */
  neighbors(m, i, ni);
  for (size_t s = 0; s < ni.size(); ++s) {
    const int v = ni[s];
    if (v == i || is_protected(m, i, v)) continue;
    Entry e;
    if (evaluate(m, i, v, e)) heap_push(m, e);
  }
  return true;
}

void collapse_next(Mesh& m) {
  Entry e;
  while (heap_pop(m, e)) {
    if (e.veri != m.ver[e.i] || e.verj != m.ver[e.j]) continue;
    if (!m.vlive[e.i] || !m.vlive[e.j]) continue;
    bool adjacent = false;
    const std::vector<int>& vt = m.vtris[e.i];
    for (size_t s = 0; s < vt.size(); ++s) {
      const int t = vt[s];
      if (m.tdead[t]) continue;
      if (m.ta[t] == e.j || m.tb[t] == e.j || m.tc[t] == e.j) { adjacent = true; break; }
    }
    if (!adjacent) continue;
    do_collapse(m, e.i, e.j, e.ox, e.oy, e.oz);
    return;
  }
}

void compute(Mesh& m) {
  build_topology(m);
  if (m.target <= 0 || m.live_tris <= static_cast<long long>(m.target)) return;
  build_quadrics(m);
  seed_pairs(m);
  while (m.live_tris > static_cast<long long>(m.target) && !m.heap.empty())
    collapse_next(m);
}

void compact(const Mesh& m, std::vector<double>& ov, std::vector<long long>& ot) {
  std::vector<int> vmap(m.nv, -1);
  int nout = 0;
  for (int v = 0; v < m.nv; ++v) {
    if (!m.vlive[v]) continue;
    vmap[v] = nout++;
    ov.push_back(m.vx[v]); ov.push_back(m.vy[v]); ov.push_back(m.vz[v]);
  }
  for (int t = 0; t < m.nt; ++t) {
    if (m.tdead[t]) continue;
    const int a = vmap[m.ta[t]], b = vmap[m.tb[t]], c = vmap[m.tc[t]];
    if (a < 0 || b < 0 || c < 0 || a == b || b == c || a == c) continue;
    if (tri_area2(m, m.ta[t], m.tb[t], m.tc[t]) <= PS_EPS) continue;
    ot.push_back(a); ot.push_back(b); ot.push_back(c); ot.push_back(m.tg[t]);
  }
}

struct Job { Mesh* m; };
void* compute_tramp(void* p) { compute(*(static_cast<Job*>(p)->m)); return NULL; }

/* ---------------- Ruby marshalling ---------------- */

static void flat_doubles(VALUE arr, std::vector<double>& out) {
  Check_Type(arr, T_ARRAY);
  const long n = RARRAY_LEN(arr);
  out.resize(static_cast<size_t>(n));
  for (long i = 0; i < n; ++i) out[static_cast<size_t>(i)] = NUM2DBL(rb_ary_entry(arr, i));
}

} // namespace

extern "C" {

static VALUE ps_native_decimate(int argc, VALUE* argv, VALUE self) {
  VALUE verts, tris, opts;
  rb_scan_args(argc, argv, "21", &verts, &tris, &opts);
  if (NIL_P(opts)) opts = rb_hash_new();

  Check_Type(verts, T_ARRAY);
  Check_Type(tris, T_ARRAY);

  Mesh m;
  std::vector<double> vf;
  flat_doubles(verts, vf);
  if (vf.size() % 3 != 0 || vf.empty())
    rb_raise(rb_eArgError, "verts must be a flat [x,y,z,...] array");
  m.nv = static_cast<int>(vf.size() / 3);
  m.vx.resize(m.nv); m.vy.resize(m.nv); m.vz.resize(m.nv);
  for (int i = 0; i < m.nv; ++i) {
    m.vx[i] = vf[i * 3 + 0];
    m.vy[i] = vf[i * 3 + 1];
    m.vz[i] = vf[i * 3 + 2];
  }

  const long ntl = RARRAY_LEN(tris);
  if (ntl % 4 != 0 || ntl == 0)
    rb_raise(rb_eArgError, "tris must be a flat [a,b,c,tag,...] array");
  m.nt = static_cast<int>(ntl / 4);
  m.ta.resize(m.nt); m.tb.resize(m.nt); m.tc.resize(m.nt); m.tg.resize(m.nt);
  for (long i = 0; i < ntl; ++i) {
    const VALUE v = rb_ary_entry(tris, i);
    const long x = NUM2LONG(v);
    const int slot = static_cast<int>(i % 4);
    const int t = static_cast<int>(i / 4);
    if (slot == 3) m.tg[t] = static_cast<long long>(x);
    else if (slot == 0) m.ta[t] = static_cast<int>(x);
    else if (slot == 1) m.tb[t] = static_cast<int>(x);
    else m.tc[t] = static_cast<int>(x);
  }

  const VALUE vtarget = rb_hash_aref(opts, ID2SYM(rb_intern("target_tris")));
  m.target = NIL_P(vtarget) ? 0 : NUM2INT(vtarget);
  const VALUE vshift = rb_hash_aref(opts, ID2SYM(rb_intern("max_shift")));
  m.max_shift = NIL_P(vshift) ? 0.0 : NUM2DBL(vshift);

  const VALUE vprot = rb_hash_aref(opts, ID2SYM(rb_intern("protected")));
  if (!NIL_P(vprot)) {
    Check_Type(vprot, T_ARRAY);
    const long np = RARRAY_LEN(vprot);
    m.prot.reserve(static_cast<size_t>(np / 2));
    for (long i = 0; i + 1 < np; i += 2)
      m.prot.push_back(key64(NUM2INT(rb_ary_entry(vprot, i)), NUM2INT(rb_ary_entry(vprot, i + 1))));
    std::sort(m.prot.begin(), m.prot.end());
    m.prot.erase(std::unique(m.prot.begin(), m.prot.end()), m.prot.end());
  }

  /* heavy compute with the VM lock released: SketchUp's UI stays responsive */
  Job job; job.m = &m;
  rb_thread_call_without_gvl(compute_tramp, &job, NULL, NULL);

  std::vector<double> ov;
  std::vector<long long> ot;
  compact(m, ov, ot);

  VALUE out_v = rb_ary_new_capa(static_cast<long>(ov.size()));
  for (size_t i = 0; i < ov.size(); ++i) rb_ary_push(out_v, DBL2NUM(ov[i]));
  VALUE out_t = rb_ary_new_capa(static_cast<long>(ot.size()));
  for (size_t i = 0; i < ot.size(); ++i) rb_ary_push(out_t, LL2NUM(ot[i]));

  (void)self;
  return rb_ary_new3(2, out_v, out_t);
}

VALUE ps_native_module()
{
  VALUE root = rb_define_module("PolySlim");
  VALUE nat = rb_define_module_under(root, "Native");
  VALUE ext = rb_define_module_under(nat, "Ext");
  rb_define_module_function(ext, "decimate", RUBY_METHOD_FUNC(ps_native_decimate), -1);
  rb_define_const(nat, "VERSION", rb_str_new_cstr("1.0.0"));
  return nat;
}

} // extern "C"

extern "C" void Init_polyslim_native() { ps_native_module(); }
