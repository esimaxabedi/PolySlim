# frozen_string_literal: true

# extconf.rb - builds the PolySlim native decimator as a Ruby C extension.
#
#   cd native/ext && ruby extconf.rb && make
#
# Produces polyslim_native.so (Linux) / polyslim_native.dylib (macOS) /
# polyslim_native.so (Windows/MinGW) or .bundle. Copy the built binary next
# to poly_slim/ (the plugin loads it from its own directory) or anywhere on
# $LOAD_PATH. The plugin works without it: it falls back to the pure-Ruby
# decimator in poly_slim/qem.rb.

require 'mkmf'

have_header('ruby/thread.h') # needed for rb_thread_call_without_gvl

$CXXFLAGS ||= ''
CONFIG['CXXFLAGS'] = "#{CONFIG['CXXFLAGS']} -O2 -std=c++11"

dir_config('polyslim')
create_makefile('polyslim_native')
