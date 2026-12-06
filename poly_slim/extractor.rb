# frozen_string_literal: true

# PolySlim - selection extractor (v2)
# Turns the current selection into "targets": one entry per top-level
# Group / ComponentInstance definition (deduped - a definition shared by
# several instances is extracted once) plus one entry for loose faces.
#
# Each target carries:
#   entity     : the top-level entity (Group / ComponentInstance / nil for loose)
#   entities   : the Entities collection the simplified faces are rebuilt into
#   inverse    : world -> local transformation of that entities collection
#   verts      : welded world-space vertices [[x,y,z], ...]
#   tris       : [[i, j, k, src_index], ...]
#   meta       : per src_index hash { front:, back:, layer:, normal:, uvf:,
#                uvb:, fid: } (material objects, layer, original world
#                normal, the per-face UV projection transforms for
#                front/back materials - kept as FALLBACK - and the index
#                of this triangle's source face in target.face_uvs)
#   face_uvs   : per source face { front: {weld_idx => [u,v]}, back: {} } -
#                the EXACT per-corner UVs captured from the face's own mesh
#                (what SketchUp actually renders), keyed by welded vertex
#   protect    : [[vi,vj], ...] edges the decimator must not remove
#                (boundary / sharp-crease / UV-seam edges, per user options)
#
# UV strategy: the primary UV source is the EXACT per-corner capture from
# face.mesh (uv_at) - independent of how the texture was placed (projection,
# per-face anchor, projected photo). The projection transforms (uvf/uvb) are
# kept only as a fallback for corners the mesh could not provide.

module PolySlim
  module Extractor
    WELD_SCALE = 10_000 # 1e-4 inch welding tolerance (~2.5 micron)

    Target = Struct.new(:entity, :entities, :inverse, :definition,
                        :verts, :tris, :meta, :orig_tris, :orig_verts,
                        :protect, :sources, :face_uvs)

    module_function

    # selection: Sketchup::Selection (or array of entities)
    # protect:   { boundary: bool, sharp: Float degrees (0 = off), uvseam: bool }
    # Returns array of Target. May be empty.
    def extract(selection, protect: {})
      model = Sketchup.active_model
      targets = []
      by_def = {}
      loose_faces = []

      sel_entities = selection.respond_to?(:each) ? selection.to_a : [selection]
      sel_entities.each do |e|
        case e
        when Sketchup::Group, Sketchup::ComponentInstance
          defn = e.definition
          next if by_def.key?(defn)
          by_def[defn] = true
          targets.push(build_target(e, defn.entities, e.transformation, defn, nil, protect))
        when Sketchup::Face
          loose_faces.push(e)
        # images, texts, guides... are ignored
        end
      end

      unless loose_faces.empty?
        ents = model.active_entities
        targets.push(build_target(nil, ents, Geom::Transformation.new, nil, loose_faces, protect))
      end
      targets
    end

    def build_target(entity, ents, root_t, defn, faces, protect)
      verts = []
      vindex = {}
      tris = []
      meta = []
      face_uvs = []

      collect = lambda do |container, t|
        container.grep(Sketchup::Face).each { |f| add_face(f, t, verts, vindex, tris, meta, face_uvs) }
        container.grep(Sketchup::Group).each { |g| collect.call(g.definition.entities, t * g.transformation) }
        container.grep(Sketchup::ComponentInstance).each { |c| collect.call(c.definition.entities, t * c.transformation) }
      end

      if faces
        # loose faces live directly in `ents` coordinate space (root_t = IDENTITY)
        faces.each { |f| add_face(f, root_t, verts, vindex, tris, meta, face_uvs) }
      else
        collect.call(ents, root_t)
      end

      pairs = protected_pairs(verts, tris, meta, protect)
      Target.new(entity, ents, root_t.inverse, defn, verts, tris, meta,
                 tris.size, verts.size, pairs, faces, face_uvs)
    end

    # Adds one SketchUp face's triangles (world space) to the welded lists.
    def add_face(face, t, verts, vindex, tris, meta, face_uvs)
      front = face.material
      back  = face.back_material
      layer = face.layer
      # projection transforms kept as FALLBACK only - see capture_uv below
      uvf   = world_uv(face, front, true, t)
      uvb   = world_uv(face, back, false, t)
      mesh = face.mesh
      return if mesh.nil?
      pts = mesh.points
      fid = face_uvs.size
      face_uvs.push(front: {}, back: {})
      mesh.polygons.each do |poly|
        next unless poly.length >= 3
        # fan-triangulate: (v0, vk, vk+1) for k = 1..length-2
        # (k starting at 1 - k=0 would build the degenerate (v0, v0, v1))
        (1...poly.length - 1).each do |k|
          ia = poly[0] - 1
          ib = poly[k] - 1
          ic = poly[k + 1] - 1
          next if ia < 0 || ib < 0 || ic < 0
          pa = pts[ia].transform(t)
          pb = pts[ib].transform(t)
          pc = pts[ic].transform(t)
          a = weld(pa, verts, vindex)
          b = weld(pb, verts, vindex)
          c = weld(pc, verts, vindex)
          next if a == b || b == c || a == c
          capture_uv(face_uvs[fid][:front], mesh, ia + 1, true, a)
          capture_uv(face_uvs[fid][:front], mesh, ib + 1, true, b)
          capture_uv(face_uvs[fid][:front], mesh, ic + 1, true, c)
          capture_uv(face_uvs[fid][:back], mesh, ia + 1, false, a)
          capture_uv(face_uvs[fid][:back], mesh, ib + 1, false, b)
          capture_uv(face_uvs[fid][:back], mesh, ic + 1, false, c)
          n = tri_normal(pa, pb, pc)
          meta.push(front: front, back: back, layer: layer, normal: n,
                    uvf: uvf, uvb: uvb, fid: fid)
          tris.push([a, b, c, meta.size - 1])
        end
      end
    rescue StandardError
      # unreadable face (rare) - skip it rather than fail the whole pass
      nil
    end

    # Exact per-corner UV from the face's own mesh - the coordinates
    # SketchUp itself renders, whatever way the texture was placed.
    # uv_at returns nil on failure; a z (w) of 0 marks an untextured slot.
    # For perspective-projected textures (w != 1) the API returns u*w, v*w.
    def capture_uv(map, mesh, index, front, weld_idx)
      return if map.key?(weld_idx)
      uvq = mesh.uv_at(index, front)
      return if uvq.nil?
      z = uvq.z
      return if z.nil? || z.zero?
      map[weld_idx] = z == 1 ? [uvq.x, uvq.y] : [uvq.x / z, uvq.y / z]
    rescue StandardError
      nil
    end

    # UV projection transform of a face for one material side, or nil when
    # the material has no texture (or the API is unavailable).
    def uv_projection(face, mat, front)
      return nil if mat.nil?
      face.get_texture_projection(mat, front)
    rescue StandardError
      nil
    end

    # world-space -> texture-space transform for one face side.
    #
    # The raw projection returned by get_texture_projection maps the face's
    # PARENT space to texture space. SketchUp composes `a * b` by applying
    # b FIRST (it is a matrix product), so the parent inverse must sit on
    # the RIGHT: applied to a world point the product runs t.inverse
    # (world -> parent) and then proj (parent -> UV).
    #
    # Through 2.0.7 the product was inverted (t.inverse * proj): world
    # points went straight into the projection and the UV result was then
    # mangled by the parent inverse. Loose faces (identity parent) and
    # uniformly scaled, unrotated groups were unaffected, which hid the
    # bug - textures inside moved / rotated / non-uniformly scaled groups
    # came out resized and displaced.
    def world_uv(face, mat, front, t)
      proj = uv_projection(face, mat, front)
      return nil if proj.nil?
      proj * t.inverse
    rescue StandardError
      nil
    end

    # Detects edges the decimator must not remove, per the user's options.
    #   boundary - edges with a single adjacent triangle (open mesh border)
    #   sharp    - crease edges whose adjacent triangle normals differ more
    #              than the given angle (degrees; 0 disables)
    #   uvseam   - edges where the two adjacent triangles have a different
    #              front material or a different UV projection (texture seam)
    # Returns [[vi,vj], ...]
    def protected_pairs(verts, tris, meta, protect)
      return [] if tris.empty?
      boundary_on = protect.fetch(:boundary, true)
      sharp_deg = protect.fetch(:sharp, 35.0).to_f
      uvseam = protect.fetch(:uvseam, true)
      return [] if !boundary_on && sharp_deg <= 0.0 && !uvseam

      edge_tris = Hash.new { |h, k| h[k] = [] }
      tris.each_with_index do |t, ti|
        a, b, c = t
        edge_tris[key(a, b)].push(ti)
        edge_tris[key(b, c)].push(ti)
        edge_tris[key(c, a)].push(ti)
      end

      out = []
      edge_tris.each do |pair, ts|
        p, q = pair
        if ts.size == 1
          out.push([p, q]) if boundary_on
        elsif ts.size == 2
          m1 = meta[tris[ts[0]][3]]
          m2 = meta[tris[ts[1]][3]]
          if uvseam && uv_seam?(m1, m2)
            out.push([p, q])
          elsif sharp_deg.positive?
            n1 = m1[:normal]
            n2 = m2[:normal]
            dot = n1[0] * n2[0] + n1[1] * n2[1] + n1[2] * n2[2]
            dot = [[dot, 1.0].max, -1.0].min
            crease = Math.acos(dot) # angle between the two triangle normals
            out.push([p, q]) if crease > sharp_deg * Math::PI / 180.0
          end
        end
      end
      out.uniq
    end

    def uv_seam?(m1, m2)
      return true unless m1[:front].equal?(m2[:front])
      f1 = m1[:uvf]
      f2 = m2[:uvf]
      return true if f1.nil? != f2.nil?
      return false if f1.nil?
      f1.to_a != f2.to_a
    end

    def weld(pt, verts, vindex)
      key = [(pt.x * WELD_SCALE).round, (pt.y * WELD_SCALE).round, (pt.z * WELD_SCALE).round]
      i = vindex[key]
      return i if i
      vindex[key] = verts.size
      verts.push([pt.x, pt.y, pt.z])
      verts.size - 1
    end

    def key(a, b)
      a < b ? [a, b] : [b, a]
    end

    def tri_normal(pa, pb, pc)
      ux = pb.x - pa.x; uy = pb.y - pa.y; uz = pb.z - pa.z
      vx = pc.x - pa.x; vy = pc.y - pa.y; vz = pc.z - pa.z
      nx = uy * vz - uz * vy
      ny = uz * vx - ux * vz
      nz = ux * vy - uy * vx
      len = Math.sqrt(nx * nx + ny * ny + nz * nz)
      len <= 1e-12 ? [0.0, 0.0, 1.0] : [nx / len, ny / len, nz / len]
    end
  end
end
