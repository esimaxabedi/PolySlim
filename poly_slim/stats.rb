# frozen_string_literal: true

# PolySlim - mesh statistics.
# Signed-volume estimate via the divergence theorem (sum of oriented
# tetrahedra), used for the before/after numbers in the dialog.
# Accurate for closed manifolds; for open meshes it is a rough estimate
# (documented limitation).

module PolySlim
  module Stats
    module_function

    # verts: [[x,y,z], ...]  tris: [[a,b,c,tag], ...]
    # Returns |sum(dot(a, cross(b, c)) / 6)| in cubic model units (inches).
    def volume(verts, tris)
      vol = 0.0
      tris.each do |t|
        a = verts[t[0]]
        b = verts[t[1]]
        c = verts[t[2]]
        next if a.nil? || b.nil? || c.nil?
        vol += (a[0] * (b[1] * c[2] - b[2] * c[1]) -
                a[1] * (b[0] * c[2] - b[2] * c[0]) +
                a[2] * (b[0] * c[1] - b[1] * c[0])) / 6.0
      end
      vol.abs
    rescue StandardError
      0.0
    end

    # Cubic inches -> the selected display unit.
    FACTORS = {
      0 => [1.0, 'in³'],           # inches
      1 => [1.0 / 1728.0, 'ft³'],  # feet
      2 => [25.4**3, 'mm³'],       # millimeters
      3 => [2.54**3, 'cm³'],       # centimeters
      4 => [0.0254**3, 'm³']       # meters
    }.freeze

    def format_volume(cubic_inches, unit_index)
      factor, label = FACTORS[unit_index] || FACTORS[0]
      v = cubic_inches * factor
      if v >= 1000.0
        format('%.3g %s', v, label)
      else
        format('%.4g %s', v, label)
      end
    rescue StandardError
      '?'
    end
  end
end
