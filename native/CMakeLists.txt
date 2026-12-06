# PolySlim native decimator - CMake build (alternative to extconf.rb/mkmf).
#
# Builds a Ruby C extension without relying on the Ruby build system:
#   cmake -B build -S . -DRUBY_INCLUDE_DIR=/path/to/ruby/include
#   cmake --build build
#
# Requires the Ruby development headers of the target Ruby (for SketchUp
# 2027 that is Ruby 3.2). Copy the produced module next to poly_slim/.

cmake_minimum_required(VERSION 3.12)
project(polyslim_native CXX)

set(CMAKE_CXX_STANDARD 11)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

if(NOT RUBY_INCLUDE_DIR)
  find_package(Ruby QUIET)
  if(RUBY_INCLUDE_DIRS)
    set(RUBY_INCLUDE_DIR ${RUBY_INCLUDE_DIRS})
  endif()
endif()

if(NOT RUBY_INCLUDE_DIR)
  message(FATAL_ERROR "Set -DRUBY_INCLUDE_DIR=/path/to/ruby-x.y.z/include (Ruby dev headers)")
endif()

add_library(polyslim_native SHARED ext/polyslim_native.cpp)
target_include_directories(polyslim_native PRIVATE ${RUBY_INCLUDE_DIR})
target_compile_definitions(polyslim_native PRIVATE NOMINMAX)
if(WIN32)
  # Ruby on Windows exports its symbols from x64-msvcrt-ruby*.dll
  target_link_libraries(polyslim_native PRIVATE ${RUBY_STATIC_LIB})
  set_target_properties(polyslim_native PROPERTIES PREFIX "")
  set_target_properties(polyslim_native PROPERTIES OUTPUT_NAME "polyslim_native")
else()
  # On Linux/macOS the running interpreter already provides libruby:
  # leave the module unresolved and let it bind at require time.
  set_target_properties(polyslim_native PROPERTIES LINK_FLAGS "-shared")
  set_target_properties(polyslim_native PROPERTIES PREFIX "lib")
endif()
