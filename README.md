# Lumen

An ultra-fast, minimal native Linux image viewer written in **Zig** targeting **Wayland** (`wayland-client` + `xdg-shell` + `wayland-egl`) + **EGL** + **OpenGL ES 3.0** with **zero GTK, Qt, SDL, or GLFW dependencies**.

## Architecture

- **`build.zig` / `build.zig.zon`** — Generates Wayland protocol C bindings (`xdg-shell`, `viewporter`, `fractional-scale-v1`, `xdg-decoration-unstable-v1`, `pointer-gestures-unstable-v1`) during the build via `wayland-scanner` into `.zig-cache/`. Supports `-Dmock-decoders=true|false`, `-Davif=true`, and `-Djxl=true`.
- **`scripts/build-codecs.sh`** — Builds stripped static decode-only codec archives (`libturbojpeg.a`, `libpng16.a`, `libwebpdecoder.a`, `libwebpdemux.a`, ~2.4 MB total) with optional `dav1d` (`--avif`) and `libjxl` (`--jxl`), disabling CLI tools, tests, encoders, and docs.
- **`src/main.zig`** — CLI parsing, XDG state persistence, non-blocking `poll()` loop over Wayland fd + `eventfd` wake pipe, and instant header-first launch.
- **`src/wayland.zig` & `src/wl_gl_shim.c`** — Native Wayland client using `wayland-scanner`-generated protocol headers (`wl_seat` keyboard with `xkbcommon` + repeat, pointer drag/axis scroll, pinch gesture, `xdg_wm_base`/`xdg_toplevel`, SSD negotiation, fractional scale, clipboard via `wl_data_device`).
- **`src/gl_renderer.zig`** — Pure Zig orientation/zoom/tile math, embedded SDF font atlas generator, mapped `GL_PIXEL_UNPACK_BUFFER` texture upload, automatic `2048x2048` tiled fallback above `GL_MAX_TEXTURE_SIZE`, checkerboard alpha backdrop, cursor-anchored zoom (`f64` precision), and GLSL ES 3.00 EXIF/user rotation in the vertex shader (zero CPU pixel rotation).
- **`src/metadata.zig`** — Zero-allocation metadata parser extracting grouped **File & Image**, **Camera & Exposure (IFD0 + ExifIFD)**, **GPS (DMS → decimal degrees with privacy flag)**, **Extra Blocks (XMP, IPTC, ICC, text, COM)**, and **raw unknown tags** across JPEG, PNG, WebP, AVIF, and JXL. Cycle-safe and bounds-checked.
- **`src/metadata_strip.zig`** — Pure Zig lossless container-level metadata stripper for JPEG, PNG, and WebP (never re-encodes pixels). Supports `keep_icc` (default `true`) and `keep_orientation` (default `false`), recomputes/verifies PNG CRCs, syncs WebP `VP8X` feature flag bits and `RIFF` payload length, preserves original file permissions, calls `fsync`, and atomically renames a sibling temp file into place.
- **`src/decoder.zig` & `src/codecs_shim.c`** — Magic-byte sniffing (ignores misleading extensions), fast header-only probe (< 64 KB), two-stage progressive JPEG decode (`1/8 → 1/4 → 1/2 → 1/1` DCT scaling via TurboJPEG), direct RGBA8 output for PNG/WebP, and procedural mock backend when `-Dmock-decoders=true`.
- **`src/dir_scan.zig`** — Sibling image discovery with natural numeric sort (`img2.jpg` before `img10.jpg`), Unicode handling, dotfile filtering, symlink loop protection, and `name` / `mtime` / `size` sort modes.
- **`src/cache.zig`** — 4-slot sliding ring prefetch cache (`prev`, `current`, `next`, `next + 1`) with one `std.heap.ArenaAllocator` per slot (O(1) eviction), bounded 512 MiB budget, and worker pool with atomic `u64` generation-token cancellation.
- **`src/state.zig`** — XDG JSON state persistence at `$XDG_STATE_HOME/lumen/state.json` with corrupt-JSON recovery fallback.

## Controls

| Key / Input | Action |
|---|---|
| `Right` / `Space` / `j` | Next image (wraps around) |
| `Left` / `Backspace` / `k` | Previous image (wraps around) |
| `Home` / `End` | First / last image |
| Scroll / Pinch | Smooth zoom anchored to cursor position (scrolls inspector drawer when open) |
| Left-drag | Pan image |
| `1` / `0` / `f` | Toggle 100% native zoom / Reset fit-to-window |
| `r` / `Shift+r` | Rotate view +90° / −90° in shader space (file untouched) |
| `i` | Toggle compact summary card (with metadata byte count & GPS badge) |
| `Shift+i` | Toggle full scrollable metadata inspector (`PageUp`/`PageDown` scroll, `c` copies report) |
| `Shift+s` | Arm lossless metadata strip prompt (`Enter` confirm, `K` toggle keep ICC, `Esc` cancel) |
| `b` | Cycle backdrop (`dark` `#121214`, `light` `#f2f2f4`, GPU checkerboard) |
| `o` | Toggle auto-hiding floating pill OSD (1.8 s inactivity hide) |
| `F11` | Toggle fullscreen |
| `y` | Copy current file path to Wayland clipboard |
| `q` / `Esc` | Cancel active prompt/drawer, or exit cleanly with code 0 |

## CLI Usage

```bash
lumen <path>
lumen --sort name|mtime|size <path>
lumen --backdrop dark|light|checker <path>
lumen --metadata <path>
lumen --strip-metadata [--keep-icc | --no-keep-icc] [--keep-orientation] [--output <out_path>] <path>
lumen --benchmark <path> <iterations>
lumen --version
lumen --help
```

## Benchmarks (`4000×3000`, 12 MP, `ReleaseFast`)

Stripped `x86_64` binary size (`zig-out/bin/lumen`, static `libturbojpeg` + `libpng16` + `libwebpdecoder` + `libwebpdemux` bundled): **`1,476,960` bytes (1.41 MiB)** (down from `6,641,432` bytes unstripped).

| Format | Header Probe (median / p95) | Full Decode (median / p95) | Notes |
|---|---|---|---|
| **JPEG** | `0.016 ms` / `0.037 ms` | `82.671 ms` / `104.620 ms` | **1.92× faster** median vs. `159.097 ms` scalar baseline (SSE/SSE2/AVX2 SIMD via `nasm`) |
| **PNG** | `0.016 ms` / `0.034 ms` | `67.094 ms` / `81.187 ms` | Decode-only `libpng16` |
| **WebP** | `0.015 ms` / `0.031 ms` | `90.727 ms` / `110.803 ms` | Decode-only `libwebpdecoder` |

## Installing via Flatpak

Once GitHub Actions publishes the repository & release:

```bash
# Auto-updating GitHub Pages Flatpak repository
flatpak install --user https://Galactic721.github.io/lumen/lumen.flatpakref

# Or single-file bundle from GitHub Releases
flatpak install --user ./lumen-x86_64.flatpak
```

## Building Locally

Requires **Zig 0.17.1**, `wayland-scanner`, `wayland-client`, `wayland-egl`, `egl`, `glesv2`, `xkbcommon`, `zlib`, `cmake`, and `ninja`.

```bash
# 1. Build stripped static codecs (optional if system libturbojpeg/libpng/libwebp dev packages exist)
./scripts/build-codecs.sh

# 2. Run automated unit tests (mock and real codecs)
zig build test -Dmock-decoders=true --summary all
zig build test -Dmock-decoders=false --summary all

# 3. Build ReleaseFast binary
zig build -Doptimize=ReleaseFast -Dmock-decoders=false

# 4. Run end-to-end metadata strip, pixel-identity, and 4000x3000 benchmark checks
python3 scripts/verify_roundtrip.py ./zig-out/bin/lumen --bench
```

Optional codecs: pass `--avif` / `--jxl` to `scripts/build-codecs.sh` and `-Davif=true` / `-Djxl=true` to `zig build`.

## License

MIT
