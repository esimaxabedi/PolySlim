# PolySlim

**Free** polygon reduction (decimation) plugin for **SketchUp**. PolySlim reduces the
triangle/face count of SketchUp entities while preserving the overall shape, using a native C++
extension for fast Quadric Error Metric (QEM) simplification, with a Ruby UI and an HTML dialog.

## Download

Grab the latest installable build (`.rbz`) from the releases page:

- **Latest release (v2.1.6):** [PolySlim-2.1.6.rbz](https://github.com/esimaxabedi/PolySlim/releases/download/v2.1.6/PolySlim-2.1.6.rbz)
- **All releases:** https://github.com/esimaxabedi/PolySlim/releases

To install: SketchUp → **Window → Extension Manager → Install Extension**, then select the `.rbz` file.

> PolySlim is under active development; new versions are published as tagged releases.

## A free alternative to Skimp

PolySlim is **free** and works similarly — in purpose and workflow — to **Skimp**, the popular
**paid** polygon-reduction plugin for SketchUp by mind.sight.studios. Both tools let you lower the
face/triangle count of SketchUp geometry while keeping the overall shape, which is useful for
optimizing heavy models, imports, and 3D-print/real-time/VR scenes. If you have used Skimp, you
already know the idea; PolySlim brings the same kind of fast decimation to SketchUp at no cost.

PolySlim is an **independent project** and is not affiliated with, sponsored, or endorsed by
Skimp or mind.sight.studios. "Skimp" is a trademark of its respective owner and is mentioned here
only for comparison.

## Features

- **QEM-based decimation** — target a specific reduction ratio or triangle count.
- **Native acceleration** — a compiled C++ extension (`native/ext/polyslim_native.cpp`)
  provides the heavy math; prebuilt binaries are included for Ruby 3.1–3.4.
- **Live preview overlay** — see the simplified result before committing.
- **HTML dialog UI** for selecting entities and tuning reduction parameters.

## Layout

```
poly_slim.rb              # SketchUp extension entry point (registers the extension)
poly_slim/
  main.rb                 # command/toolbar registration
  dialog.rb               # HtmlDialog controller
  html/dialog.html        # dialog front-end
  overlay.rb              # live preview overlay drawing
  extractor.rb            # geometry extraction from SketchUp entities
  qem.rb                  # Quadric Error Metric simplification (Ruby side)
  rebuilder.rb            # rebuilds SketchUp entities from simplified meshes
  native.rb               # loads the compiled native extension
  stats.rb                # reduction statistics
  compat.rb               # SketchUp version compatibility helpers
  polyslim_native_ruby3x.so  # prebuilt native binaries (Ruby 3.1–3.4)
  icons/                  # toolbar/menu icons
native/
  ext/polyslim_native.cpp # native extension source
  ext/extconf.rb          # Ruby extension build config
  CMakeLists.txt          # CMake build for the native extension
tests/                    # smoke + unit tests (run against SketchUp API stubs)
.github/workflows/        # CI to build native binaries
```

## Installation

1. Download the latest `.rbz` release.
2. In SketchUp: **Window → Extension Manager → Install Extension**, select the `.rbz`.
3. PolySlim appears in the toolbar / **Extensions** menu.

## Building the native extension

Prebuilt `.so` binaries are included for common SketchUp Ruby versions. To build from source:

```bash
cd native
cmake -B build
cmake --build build
```

Or via the Ruby extension config:

```bash
cd native/ext
ruby extconf.rb && make
```

CI (`.github/workflows/build-native.yml`) builds the native binaries automatically.

## Running tests

```bash
ruby tests/smoke_load.rb
ruby tests/test_qem.rb
ruby tests/test_native.rb
ruby tests/test_scenarios.rb
```

Tests run against lightweight SketchUp API stubs in `tests/su_stub_new` and `tests/su_stub_old`,
so no SketchUp installation is required.

## Requirements

- SketchUp 2021 or later
- Ruby 3.1–3.4 (native binaries provided)
