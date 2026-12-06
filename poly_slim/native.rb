# frozen_string_literal: true

# PolySlim - native decimator facade.
#
# PolySlim::Native wraps the compiled C++ extension (native/ext/). When the
# binary is not built, everything transparently falls back to the pure-Ruby
# QEM decimator (qem.rb) - the plugin is fully functional either way.
#
# PolySlim::Decimator is the single entry point the dialog uses:
#   Decimator.run(verts, tris, target_tris:, max_shift:, protected:) ->
#     [verts, tris]   (verts = [[x,y,z],...], tris = [[a,b,c,tag],...])

module PolySlim
  module Native
    module_function

    # Load order: plugin directory first, then $LOAD_PATH. The check stays
    # lazy (require is idempotent) so the binary may also be loaded by the
    # host after this file has been required.
    def available?
      require File.join(PolySlim.dir, variant_name)
      @last_error = nil
      true
    rescue LoadError, StandardError => e
      # remember WHY the kernel is not running - diagnostics shows this
      @last_error = "#{e.class}: #{e.message}"
      ok = defined?(PolySlim::Native::Ext) ? true : false
      warn("PolySlim: native decimator unavailable (#{e.class}: #{e.message}) - using Ruby fallback") if !ok && ENV['POLYSLIM_DEBUG']
      ok
    end

    def last_error
      @last_error
    end

    # The prebuilt Windows binaries ship one variant per Ruby minor ABI.
    # SketchUp 2024+ embeds UCRT Rubies whose DLL keeps the RubyInstaller
    # name (x64-ucrt-ruby3xx.dll), so RubyInstaller-built extensions load.
    # The host picks the variant by RUBY_VERSION at runtime, so no
    # SketchUp-version table is needed here.
    def variant_name
      m = RUBY_VERSION.match(/^(\d+)\.(\d+)/)
      names = []
      names.push("polyslim_native_ruby#{m[1]}#{m[2]}") if m
      names.push('polyslim_native')
      names.each do |name|
        %w[.so .bundle .dll].each do |ext|
          return name if File.exist?(File.join(PolySlim.dir, name + ext))
        end
      end
      'polyslim_native'
    end

    def version
      return nil unless available?
      Native::VERSION.to_s
    end

    # verts: [[x,y,z],...]  tris: [[a,b,c,tag],...]
    # protected: [[vi,vj],...] (may be nil)
    # Returns [verts, tris] in the same nested shapes.
    def decimate(verts, tris, target_tris:, max_shift: nil, protected: nil)
      raise 'native decimator not loaded' unless available?
      # no-op target: never hand this to the kernel. Older binary builds
      # read uninitialised state when target >= live triangle count and
      # can take the host down - the identity result is correct anyway.
      return [verts.map(&:dup), tris.map(&:dup)] if
        target_tris.nil? || target_tris >= tris.size
      vf = verts.flatten
      tf = []
      tris.each { |a, b, c, tag| tf.push(a, b, c, tag) }
      pf = []
      (protected || []).each { |p, q| pf.push(p, q) }
      opts = { target_tris: target_tris, max_shift: max_shift || 0, protected: pf }
      nvf, ntf = Ext.decimate(vf, tf, opts)
      nverts = nvf.each_slice(3).to_a
      ntris = ntf.each_slice(4).map { |a, b, c, t| [a, b, c, t] }
      validate_result!(nverts, ntris)
      [nverts, ntris]
    end

    # A malformed kernel result must never reach the rebuilder (its mesh
    # builder raises "point index N out of range" on bad corner indices).
    # Any violation raises - the dialog then falls back to the Ruby
    # stepper, so Apply always completes with a correct mesh.
    def validate_result!(nverts, ntris)
      raise 'native result: ragged vert rows' if nverts.any? { |v| v.size != 3 }
      raise 'native result: ragged tri rows'  if ntris.any? { |t| t.size != 4 }
      raise 'native result: non-finite vertex' if
        nverts.any? { |x, y, z| !(x.finite? && y.finite? && z.finite?) }
      nv = nverts.size
      return unless ntris.any? { |a, b, c, _t|
        a.negative? || b.negative? || c.negative? ||
        a >= nv || b >= nv || c >= nv
      }
      raise "native result: triangle index out of range (#{nv} verts)"
    end
  end

  module Decimator
    # Meshes at or above this triangle count use the native path when it is
    # available (one-shot, GVL released, non-freezing). Smaller meshes keep
    # the chunked Ruby stepper so the viewport shows the animated preview.
    NATIVE_MIN_TRIS = 1_500

    module_function

    def native_worthwhile?(tri_count)
      Native.available? && tri_count >= NATIVE_MIN_TRIS
    end

    # One-shot decimation used for the native fast path. Never raises:
    # on any failure it returns nil so the caller can fall back to Ruby.
    def run_native(verts, tris, target_tris:, max_shift:, protected:)
      Native.decimate(verts, tris,
                      target_tris: target_tris,
                      max_shift: max_shift,
                      protected: protected)
    rescue StandardError => e
      warn("PolySlim: native decimate failed (#{e.class}: #{e.message})")
      nil
    end
  end
end
