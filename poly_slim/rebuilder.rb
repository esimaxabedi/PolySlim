# frozen_string_literal: true

# PolySlim - geometry rebuilder (v2: bulk mesh fill)
# Replaces the faces of a target with the decimated triangle soup:
#  - deletes old faces (+ nested groups/components whose geometry was absorbed)
#  - builds ONE PolygonMesh per target and creates every face with
#    Entities#fill_from_mesh, the importer-grade bulk path. Calling
#    add_face per triangle makes SketchUp run a geometry merge against
#    the surrounding model on every single call - that is what made Apply
#    take 10-15 minutes on dense models; fill_from_mesh does it in one pass.
#  - maps each created face back to its source triangle by exact corner
#    positions, restores front/back materials and layers
#  - replays texture UVs per corner from the EXACT per-corner capture the
#    extractor took from each source face's own mesh (target.face_uvs);
#    merged or moved corners take the nearest captured corner OF THE SAME
#    SOURCE FACE (no cross-face mixing) and the face's stored projection
#    transform remains the fallback; only faces whose material really
#    carries a texture get a UV pass
#  - orients each face like its original
#  - softens/smooths edges below a dihedral threshold - the dihedral is
#    computed in Ruby from the triangle normals, the API is touched only
#    for the edges that qualify
#  - cleans stray edges and removes isolated vertices
#
# Must run inside model.start_operation / commit_operation.

module PolySlim
  module Rebuilder
    module_function

    DEFAULT_SMOOTH_ANGLE = 30.0 # degrees

    # target      : Extractor::Target
    # out_verts   : [[x,y,z], ...] world space (from QemDecimator#result)
    # out_tris    : [[i, j, k, src_index], ...]
    # opts        : { smooth: true/false, smooth_angle: degrees }
    # Returns stats hash { faces_added:, cleaned:, isolated:, removed_entities: }
    def replace(target, out_verts, out_tris, opts = {})
      ents = target.entities
      inv  = target.inverse
      smooth_on = opts.fetch(:smooth, true)
      angle_rad = (opts.fetch(:smooth_angle, DEFAULT_SMOOTH_ANGLE)) * Math::PI / 180.0

      removed, scope = remove_old_geometry(target)

      # local-space corners, transformed once per vertex and shared by the
      # mesh, the face->triangle mapping and the smooth decisions
      lpts = out_verts.map { |v| to_pt(v).transform(inv) }
      npts = lpts.size
      mesh = Geom::PolygonMesh.new
      lpts.each { |p| mesh.add_point(p) }
      kept = []
      skipped_bad = 0
      out_tris.each do |a, b, c, src|
        meta = src && target.meta[src]
        next if meta.nil?
        # never let a malformed decimator result crash Apply: skip
        # triangles referencing vertices that are not in the mesh
        if a.negative? || b.negative? || c.negative? ||
           a >= npts || b >= npts || c >= npts
          skipped_bad += 1
          next
        end
        # single-precision safety: a sliver that is fine in double math can
        # collapse to duplicate/collinear corners in SketchUp, where
        # add_face / fill_from_mesh raise "Points are not planar" - drop it
        if tri_area2_pts(lpts[a], lpts[b], lpts[c]) <= MIN_TRI_AREA2
          skipped_bad += 1
          next
        end
        mesh.add_polygon([a + 1, b + 1, c + 1])
        kept.push([a, b, c, src])
      end

      before = ents.to_a
      fast = bulk_fill(ents, mesh)
      if fast.nil?
        # every bulk path failed - per-triangle fallback (slow on dense
        # models, but universally compatible). Surface the reason so the
        # user can report what their SketchUp build rejected.
        reason = last_fill_error || 'no faces created'
        warn("PolySlim: bulk mesh fill unavailable (#{reason}) - using add_face loop")
        st = replace_loop(target, out_verts, out_tris, opts, removed, scope)
        st[:fast_path] = 'loop'
        st[:fast_path_error] = reason
        return st
      end
      new_ents = ents.to_a - before
      new_faces = new_ents.grep(Sketchup::Face)

      map_faces(new_faces, kept, lpts, out_verts, target, inv)

      if smooth_on && !new_faces.empty?
        soft = smooth_keys(kept, lpts, angle_rad)
        unless soft.empty?
          new_faces.each do |f|
            f.edges.each do |e|
              ks = e.vertices.map { |v| pk(v.position) }.sort
              next unless soft.key?(ks)
              e.soft = true
              e.smooth = true
            end
          end
        end
      end

      stats = { faces_added: new_faces.size, removed_entities: removed }
      stats[:fast_path] = fast
      if fast != 'fill_from_mesh' && last_fill_error
        # a degraded bulk path: report why the primary fill was skipped
        stats[:fast_path_error] = last_fill_error
      end
      stats[:skipped_bad] = skipped_bad if skipped_bad.positive?
      stats.merge!(cleanup(ents, scope, new_ents))
      stats
    end

    # ------------------------------------------------------------ internals

    # SketchUp's documented signature is
    #   fill_from_mesh(mesh, weld_vertices, smooth_flags, f_material, b_material)
    # where smooth_flags is an Integer (PolygonMesh::NO_SMOOTH_OR_HIDE and
    # friends) and the materials are Material/String/nil. PolySlim <= 2.1.3
    # passed (mesh, false, false, false) - a boolean for both the flag word
    # and the front material. Some hosts tolerated it, but stricter builds
    # (SketchUp 2026) raise, silently pushing every Apply onto the slow
    # per-triangle loop: minutes of frozen UI on dense meshes. Try the
    # documented call first, then the legacy form, then the documented
    # add_faces_from_mesh alternative; remember why each attempt failed so
    # the UI can report it.
    SMOOTH_FLAGS =
      if defined?(Geom::PolygonMesh::NO_SMOOTH_OR_HIDE)
        Geom::PolygonMesh::NO_SMOOTH_OR_HIDE
      else
        0
      end

    def last_fill_error
      @last_fill_error
    end

    # runs the bulk-creation attempts in order; returns the name of the
    # attempt that produced geometry, or nil when all of them failed
    def bulk_fill(ents, mesh)
      @last_fill_error = nil
      attempts = [
        ['fill_from_mesh', -> { ents.fill_from_mesh(mesh, true, SMOOTH_FLAGS, nil, nil) }],
        ['fill_from_mesh(legacy)', -> { ents.fill_from_mesh(mesh, false, false, false) }],
        ['add_faces_from_mesh', -> { ents.add_faces_from_mesh(mesh, SMOOTH_FLAGS, nil, nil) }]
      ]
      attempts.each do |name, call|
        before = ents.to_a
        r = try_fill(call)
        created = ents.to_a - before
        # a partially-filled attempt still counts: retrying another bulk
        # path on top of it would duplicate the geometry
        return name if r || !created.empty?
        @last_fill_error ||= 'no faces created'
      end
      nil
    end

    def try_fill(call)
      call.call
    rescue StandardError, NoMethodError => e
      @last_fill_error = "#{e.class}: #{e.message}"
      nil
    end

    def to_pt(v)
      Geom::Point3d.new(v[0], v[1], v[2])
    end

    # SketchUp builds faces in single precision: a triangle that is fine in
    # double math (the kernel keeps area above 1e-10) can collapse to
    # duplicate or collinear corners after the transform, and then
    # add_face / fill_from_mesh raise "Points are not planar". Anything
    # thinner than a thousandth of a square unit never reaches SketchUp.
    MIN_TRI_AREA2 = 1.0e-6

    def tri_area2_pts(pa, pb, pc)
      ux = pb.x - pa.x; uy = pb.y - pa.y; uz = pb.z - pa.z
      wx = pc.x - pa.x; wy = pc.y - pa.y; wz = pc.z - pa.z
      nx = uy * wz - uz * wy
      ny = uz * wx - ux * wz
      nz = ux * wy - uy * wx
      nx * nx + ny * ny + nz * nz
    end

    # exact corner key - the face vertices are created from the very
    # Point3d objects pushed into the mesh, so float identity matching
    # between mesh points and face corners is safe here
    def pk(p)
      [p.x, p.y, p.z]
    end

    def clip(v)
      v < -1.0 ? -1.0 : (v > 1.0 ? 1.0 : v)
    end

    # assign materials/layers/UVs by mapping each new face back to its
    # source triangle via the three exact corner positions
    def map_faces(new_faces, kept, lpts, out_verts, target, inv)
      tri_map = {}
      kept.each do |a, b, c, src|
        ks = [pk(lpts[a]), pk(lpts[b]), pk(lpts[c])].sort
        (tri_map[ks] ||= []).push([src, a, b, c])
      end
      new_faces.each do |f|
        ks = f.vertices.map { |v| pk(v.position) }.sort
        rec = tri_map[ks]
        next if rec.nil?
        src, a, b, c = rec[0]
        meta = target.meta[src]
        next if meta.nil?
        # world corner lookup by exact local position (order independent)
        ka = pk(lpts[a]); kb = pk(lpts[b]); kc = pk(lpts[c])
        worlds = { ka => out_verts[a], kb => out_verts[b], kc => out_verts[c] }
        idxs   = { ka => a,          kb => b,          kc => c }
        apply_meta(f, meta, worlds, idxs, inv, target)
      end
    rescue StandardError
      nil
    end

    def apply_meta(face, meta, worlds, idxs, inv, target)
      front, back = meta[:front], meta[:back]
      n_local = Geom::Vector3d.new(meta[:normal][0], meta[:normal][1], meta[:normal][2]).transform(inv)
      if face.normal.x * n_local.x + face.normal.y * n_local.y + face.normal.z * n_local.z < 0.0
        face.reverse!
        front, back = back, front
      end
      face.material      = front if front
      face.back_material = back  if back
      face.layer         = meta[:layer] if meta[:layer]
      apply_uv(face, front, meta[:uvf], worlds, idxs, true, target, meta[:fid])
      apply_uv(face, back,  meta[:uvb], worlds, idxs, false, target, meta[:fid])
    rescue StandardError
      nil
    end

    # Positions the face's texture mapping from (point, uv) pairs.
    # Primary UV source: the extractor's EXACT per-corner capture from the
    # source face's own mesh (target.face_uvs, keyed by original weld
    # index) - surviving corners reproduce the original mapping precisely,
    # whatever way the texture was placed. Corners the decimator merged or
    # moved take the nearest captured corner OF THE SAME SOURCE FACE; the
    # face's stored projection transform is the last-resort fallback.
    # Skipped when the material carries no real texture - a plain color
    # needs no UV call.
    def apply_uv(face, mat, uvw, worlds, idxs, front, target, fid)
      return if mat.nil?
      return if mat.respond_to?(:texture) && mat.texture.nil?
      fmap = uv_face_map(target, fid, front)
      verts = target.verts
      pairs = []
      seen_pt = {}
      face.vertices.each do |v|
        pkey = pk(v.position)
        next if seen_pt.key?(pkey) # degenerate corner - one pair per point
        w = worlds[pkey]
        next if w.nil?
        seen_pt[pkey] = true
        uv = fmap && idxs[pkey] ? fmap[idxs[pkey]] : nil
        uv ||= nearest_uv(fmap, verts, w) if fmap
        unless uv
          return if uvw.nil?
          p = Geom::Point3d.new(w[0], w[1], w[2]).transform(uvw)
          uv = [p.x, p.y]
        end
        pairs.push(v.position, Geom::Point3d.new(uv[0], uv[1], 0))
      end
      # three full pairs define the projection - fewer give garbage
      face.position_material(mat, pairs, front) if pairs.size >= 6
    rescue StandardError
      nil
    end

    # per-source-face UV map for one side, or nil when unavailable
    def uv_face_map(target, fid, front)
      return nil if fid.nil?
      fuvs = target.face_uvs
      return nil if fuvs.nil? || fid < 0 || fid >= fuvs.size
      fuvs[fid][front ? :front : :back]
    rescue StandardError
      nil
    end

    # nearest captured corner's UV (linear scan - a face's corner count is
    # small); positions come from the target's original welded verts
    def nearest_uv(fmap, verts, w)
      return nil if fmap.nil? || fmap.empty?
      best = nil
      best_d = nil
      fmap.each do |k, uv|
        v = verts[k]
        next if v.nil?
        d = (v[0] - w[0])**2 + (v[1] - w[1])**2 + (v[2] - w[2])**2
        if best_d.nil? || d < best_d
          best_d = d
          best = uv
        end
      end
      best
    rescue StandardError
      nil
    end

    # dihedral decisions without API calls: unit normal per triangle, and
    # an interior edge qualifies when the angle between its two normals is
    # below the threshold. Returns the set of soft edge corner-key pairs.
    def smooth_keys(kept, lpts, angle_rad)
      tri_n = kept.map { |a, b, c, _s| tri_normal(lpts[a], lpts[b], lpts[c]) }
      emap = Hash.new { |h, k| h[k] = [] }
      kept.each_with_index do |(a, b, c, _s), i|
        [[a, b], [b, c], [c, a]].each do |p, q|
          emap[p < q ? [p, q] : [q, p]].push(i)
        end
      end
      soft = {}
      emap.each do |k, tris|
        next unless tris.size == 2
        n1 = tri_n[tris[0]]
        n2 = tri_n[tris[1]]
        next if n1.nil? || n2.nil?
        ang = Math.acos(clip(n1.x * n2.x + n1.y * n2.y + n1.z * n2.z))
        soft[[pk(lpts[k[0]]), pk(lpts[k[1]])].sort] = true if ang < angle_rad
      end
      soft
    rescue StandardError
      {}
    end

    def tri_normal(pa, pb, pc)
      ux = pb.x - pa.x; uy = pb.y - pa.y; uz = pb.z - pa.z
      vx = pc.x - pa.x; vy = pc.y - pa.y; vz = pc.z - pa.z
      nx = uy * vz - uz * vy
      ny = uz * vx - ux * vz
      nz = ux * vy - uy * vx
      len = Math.sqrt(nx * nx + ny * ny + nz * nz)
      return nil if len.zero?
      Geom::Vector3d.new(nx / len, ny / len, nz / len)
    end

    # Delete faces + absorbed nested containers + stray edges inside the
    # target's entities. For a loose-face target only the selected faces
    # (and edges they orphan) are removed - the rest of the model is left
    # untouched. Returns [removed_count, scope_edges].
    def remove_old_geometry(target)
      ents = target.entities
      if target.definition
        victims = []
        ents.grep(Sketchup::Face).each { |f| victims.push(f) }
        ents.grep(Sketchup::Group).each { |g| victims.push(g) }
        ents.grep(Sketchup::ComponentInstance).each { |c| victims.push(c) }
        ents.erase_entities(victims) unless victims.empty?
        # edges die together with their faces; only already-free edges
        # (and nothing else) need a second pass
        strays = ents.grep(Sketchup::Edge).select { |e| e.valid? && e.faces.empty? }
        ents.erase_entities(strays) unless strays.empty?
        [victims.size + strays.size, nil]
      else
        sources = target.sources || []
        scope = sources.flat_map(&:edges).uniq
        ents.erase_entities(sources) unless sources.empty?
        orphans = scope.select { |e| e.valid? && e.faces.empty? }
        ents.erase_entities(orphans) unless orphans.empty?
        [sources.size + orphans.size, scope.select(&:valid?)]
      end
    end

    # "Cleaning" = erase edges without faces; "Removing Isolated" =
    # erase vertices that lost all their edges. +scope+ limits the edge
    # search to edges captured with the target (nil = only the entities
    # this replace created, for group/component targets we own).
    def cleanup(ents, scope = nil, new_ents = nil)
      if scope.nil?
        strays = new_ents ? new_ents.grep(Sketchup::Edge).select { |e| e.faces.empty? } : []
        ents.erase_entities(strays) unless strays.empty?
        isolated = ents.grep(Sketchup::Vertex).select { |v| v.edges.empty? }
        ents.erase_entities(isolated) unless isolated.empty?
        { cleaned: strays.size, isolated: isolated.size }
      else
        strays = scope.select { |e| e.valid? && e.faces.empty? }
        cleaned = strays.size
        ents.erase_entities(strays) unless strays.empty?
        isolated = ents.grep(Sketchup::Vertex).select { |v| v.edges.empty? }
        isolated_count = isolated.size
        ents.erase_entities(isolated) unless isolated.empty?
        { cleaned: cleaned, isolated: isolated_count }
      end
    rescue StandardError
      { cleaned: 0, isolated: 0 }
    end

    # ---------------------------------------------------- fallback path

    # Fallback for hosts without Entities#fill_from_mesh: the original
    # per-triangle add_face loop (slow on dense models, but universally
    # compatible). Kept verbatim in behavior; returns the same stats.
    def replace_loop(target, out_verts, out_tris, opts, removed, scope)
      ents = target.entities
      inv  = target.inverse
      smooth_on = opts.fetch(:smooth, true)
      angle_rad = (opts.fetch(:smooth_angle, DEFAULT_SMOOTH_ANGLE)) * Math::PI / 180.0
      npts = out_verts.size
      new_faces = []
      skipped_bad = 0
      total = out_tris.size
      done = 0
      show_progress = Sketchup.respond_to?(:status_text=)
      out_tris.each do |t|
        done += 1
        if show_progress && (done % 1000).zero?
          Sketchup.status_text =
            format('PolySlim: rebuilding %d / %d faces (slow path)...', done, total)
        end
        a, b, c, src = t
        meta = target.meta[src]
        next if meta.nil?
        if a.negative? || b.negative? || c.negative? ||
           a >= npts || b >= npts || c >= npts
          skipped_bad += 1
          next
        end
        pa = to_pt(out_verts[a]).transform(inv)
        pb = to_pt(out_verts[b]).transform(inv)
        pc = to_pt(out_verts[c]).transform(inv)
        if tri_area2_pts(pa, pb, pc) <= MIN_TRI_AREA2
          skipped_bad += 1
          next
        end
        begin
          face = ents.add_face([pa, pb, pc])
        rescue StandardError => e
          # last line of defence: never let one bad triangle abort Apply
          skipped_bad += 1
          next
        end
        next if face.nil?
        worlds = [out_verts[a], out_verts[b], out_verts[c]]
        apply_meta_loop(face, meta, [[pa, pb, pc], worlds, [a, b, c]], inv, target)
        new_faces.push(face)
      end
      smooth_pass(new_faces, angle_rad) if smooth_on
      stats = { faces_added: new_faces.size, removed_entities: removed }
      stats[:skipped_bad] = skipped_bad if skipped_bad.positive?
      stats.merge!(cleanup(ents, scope, nil))
      stats
    end

    def apply_meta_loop(face, meta, pts, inv, target)
      front, back = meta[:front], meta[:back]
      n_local = Geom::Vector3d.new(meta[:normal][0], meta[:normal][1], meta[:normal][2]).transform(inv)
      if face.normal.x * n_local.x + face.normal.y * n_local.y + face.normal.z * n_local.z < 0.0
        face.reverse!
        front, back = back, front
      end
      face.material      = front if front
      face.back_material = back  if back
      face.layer         = meta[:layer] if meta[:layer]
      if pts
        apply_uv_loop(face, front, meta[:uvf], pts, true, target, meta[:fid])
        apply_uv_loop(face, back,  meta[:uvb], pts, false, target, meta[:fid])
      end
    rescue StandardError
      nil
    end

    def apply_uv_loop(face, mat, uvw, pts, front, target, fid)
      return if mat.nil?
      return if mat.respond_to?(:texture) && mat.texture.nil?
      local_pts, world_pts, idxs = pts
      fmap = uv_face_map(target, fid, front)
      verts = target.verts
      pairs = []
      local_pts.each_with_index do |p, k|
        w = world_pts[k]
        uv = fmap && idxs[k] ? fmap[idxs[k]] : nil
        uv ||= nearest_uv(fmap, verts, w) if fmap
        unless uv
          return if uvw.nil?
          pr = Geom::Point3d.new(w[0], w[1], w[2]).transform(uvw)
          uv = [pr.x, pr.y]
        end
        pairs.push(p, Geom::Point3d.new(uv[0], uv[1], 0))
      end
      face.position_material(mat, pairs, front)
    rescue StandardError
      nil
    end

    def smooth_pass(faces, angle_rad)
      seen = {}
      faces.each do |f|
        f.edges.each do |e|
          next if seen.key?(e)
          seen[e] = true
          fs = e.faces
          next unless fs.size == 2
          n1 = fs[0].normal
          n2 = fs[1].normal
          ang = Math.acos(clip(n1.x * n2.x + n1.y * n2.y + n1.z * n2.z))
          next unless ang < angle_rad
          e.soft   = true
          e.smooth = true
        end
      end
    rescue StandardError
      nil
    end
  end
end
