#!/bin/bash
# NoSIGILL — Godot windows-x64 build at the plain x86-64 (SSE2) ISA floor.
#
# Cross-compiled from the same ubuntu:22.04 container with MinGW-w64
# (the toolchain family the official Windows builds themselves use:
# godot-build-scripts passes use_mingw=yes). d3d12=no: the D3D12 driver is
# off — the target hardware runs the Compatibility (GL 3.3 / ANGLE-class)
# renderer, and D3D12 would require Win10 + the mesa SDK anyway. ANGLE and
# accesskit stay off (their optional SDK paths are absent; native WGL/GL is
# the default). Produces the editor (+ its console wrapper) and the release
# export template, scans every code section of the PEs, stages binaries.
set -euo pipefail

GODOT_REF="${GODOT_REF:-4.8-stable}"
GODOT_SHA256="74132e9628bb6ca0875109f10db5ac919b7e458b35d532f09e26a3194146021d"

WORK="${WORK:-$PWD/.nosigill}"
REPO_DIR="${REPO_DIR:-$PWD}"
mkdir -p "$WORK"
log() { printf '\033[1;35m== %s ==\033[0m\n' "$*"; }
die() { printf '\033[1;31mwin-cross: %s\033[0m\n' "$*" >&2; exit 1; }
df_h() { df -h "$PWD" | tail -n 1 | awk '{print "  disk: "$3" used, "$4" free"}'; }

stage_deps() {
  log "install build dependencies (mingw-w64 cross toolchain)"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq >/dev/null
  apt-get install -y -qq --no-install-recommends \
    build-essential pkg-config python3-pip ca-certificates curl git mingw-w64 >/dev/null
  # godot requires the posix-threads mingw variant; ubuntu defaults to win32
  update-alternatives --set x86_64-w64-mingw32-g++ /usr/bin/x86_64-w64-mingw32-g++-posix
  update-alternatives --set x86_64-w64-mingw32-gcc /usr/bin/x86_64-w64-mingw32-gcc-posix
  x86_64-w64-mingw32-gcc --version | head -1
  # 24.04+ marks the system python externally-managed (PEP 668); older pips
  # don't know --break-system-packages — try the plain install first
  pip3 install --quiet scons capstone pefile zstandard 2>/dev/null \
    || pip3 install --quiet --break-system-packages scons capstone pefile zstandard
  command -v scons >/dev/null || die "scons not found"
  df_h
}

stage_source() {
  log "fetch godot $GODOT_REF (pinned tarball + sha256)"
  local tgz="$WORK/godot-$GODOT_REF.tar.gz"
  if [ ! -f "$tgz" ]; then
    curl -fsSL --retry 5 -o "$tgz.partial" \
      "https://github.com/godotengine/godot/archive/refs/tags/$GODOT_REF.tar.gz" \
      || die "godot source download failed"
    echo "$GODOT_SHA256  $tgz.partial" | sha256sum --check --quiet \
      || die "godot source sha256 mismatch"
    mv "$tgz.partial" "$tgz"
  fi
  echo "$GODOT_SHA256  $tgz" | sha256sum --check --quiet

  local src="$WORK/src"
  rm -rf "$src" && mkdir -p "$src"
  tar -xzf "$tgz" -C "$src" --strip-components=1 || die "extraction failed"

  log "apply the NoSIGILL patch (SSE2 floor; drop the SSE4.2 entry-point shim)"
  for p in ${REPO_DIR}/patches/*.patch; do
    patch -p1 -d "$src" < "$p" || die "patch $p failed to apply"
  done
  df_h
}

stage_angle() {
  # ANGLE (OpenGL ES -> D3D11): the user's 4.8 log shows a native-WGL editor
  # with an empty 3D viewport / invisible gizmos on ATI RS (HD 4xxx, Catalyst
  # GL 3.3). Upstream force_angle_on_devices includes "Radeon HD 4" for
  # exactly this reason — but ANGLE only compiles in when the
  # godot-angle-static libs are present; our CI never installed them, so
  # detect.py silently compiled ANGLE out and the editor fell back to
  # native Catalyst GL.
  #
  # The official prebuilts (chromium/8118.1) are built with -msse4.2
  # (godot-angle-static SConstruct): an objdump audit shows SSE3/SSSE3/
  # SSE4.1/SSE4.2 across 30+ objects of libANGLE and the whole libGLES
  # entry-point layer — linking them would SIGILL the editor on the
  # pre-Nehalem CPUs this build targets. So build ANGLE from source at our
  # floor: the only arch-specific flag there is that same -msse4.2, flipped
  # to plain SSE2 (the implied x86-64 baseline, same as the rest of this
  # build).
  #
  # Layout notes (learned the hard way, run 12):
  #  - angle/ is a git submodule pinned to the chromium/8118 branch — a
  #    plain --depth 1 clone leaves it empty; recurse.
  #  - update_angle.sh generates angle_commit.h / ANGLEShaderProgramVersion.h
  #    and applies godot-patches/*.diff inside angle/.
  #  - godot-tools/targets.py takes optimize= (speed default), not target=.
  log "build ANGLE from source at the SSE2 floor (godot-angle-static)"
  local gas="$WORK/godot-angle-static"
  if [ ! -d "$gas/.git" ]; then
    git clone -q https://github.com/godotengine/godot-angle-static.git "$gas" \
      || die "clone godot-angle-static failed"
  fi
  # angle/ is a submodule; plain `submodule update --init` is NOT recursive,
  # which is exactly what we want — ANGLE's own nested submodules include
  # Google-internal test suites (third_party/gles1_conform etc. on
  # chrome-internal.googlesource.com, no anonymous access) that nothing we
  # compile needs (file_list is src/** only). Validated locally: the three
  # top-level submodules init anonymously from github googlesource mirrors.
  (cd "$gas" \
    && git checkout -q . \
    && git submodule update --init --checkout -- angle third_party/zlib third_party/astc-encoder/src \
    && git log --oneline -1) || die "angle source checkout failed"
  # the one arch-specific flag in the whole build: -msse4.2 -> plain SSE2
  sed -i 's/env.Append(CCFLAGS=\["-msse4.2"\])/env.Append(CCFLAGS=["-msse2"])/' "$gas/SConstruct"
  grep -n '\["-msse2"\]' "$gas/SConstruct" | head -2
  # generated headers + godot-patches, from the packaging repo's own script
  (cd "$gas" && bash update_angle.sh) > "$WORK/build-angle-prep.log" 2>&1 \
    || { tail -40 "$WORK/build-angle-prep.log" >&2; die "ANGLE prep (update_angle.sh) failed"; }
  rm -rf "$gas/bin" && mkdir -p "$gas/bin"
  # tools resolve from PATH: godot-tools/windows.py builds "x86_64" +
  # "-w64-mingw32-g++" when mingw_prefix is empty
  (cd "$gas" && scons platform=windows arch=x86_64 optimize=speed use_mingw=yes -j"$(nproc)" \
      > "$WORK/build-angle.log" 2>&1) \
    || { tail -60 "$WORK/build-angle.log" >&2; die "ANGLE build failed"; }
  ls -la "$gas/bin/"
  # the .a naming Godot's detect.py expects: bin/build_deps/angle contains
  # libANGLE.windows.x86_64.a etc. (angle_libs base dir; the -x86_64-gcc
  # probe misses, the plain angle/ dir hits => ANGLE_ENABLED)
  local deps="$WORK/src/bin/build_deps"
  rm -rf "$deps/angle" && mkdir -p "$deps/angle"
  cp "$gas"/bin/lib*.windows.x86_64.a "$deps/angle/"
  ls -la "$deps/angle/"
  df_h
}

stage_build() {
  local src="$WORK/src"
  cd "$src"
  export BUILD_NAME=nosigill
  # linkflags: -Wl,-Map emits a linker map — the COFF symbol table normally
  # survives mingw release links, but the map (read as <bin>.map) is the
  # gate's symbol fallback if a future strip drops it. One path per target:
  # scons reuses $opts verbatim, so the map lands next to its own binary.
  local common="production=yes debug_symbols=yes separate_debug_symbols=no arch=x86_64 use_mingw=yes d3d12=no angle=yes"
  local nproc
  nproc=$(nproc)

  log "cross-build the editor (release, tools; ANGLE enabled)"
  scons platform=windows target=editor $common \
      linkflags="-Wl,-Map,bin/godot.windows.editor.x86_64.exe.map" -j"$nproc" \
    > "$WORK/build-win-editor.log" 2>&1 \
    || { tail -n 60 "$WORK/build-win-editor.log" >&2; die "windows editor build failed"; }
  ls -la bin/

  log "cross-build the release export template"
  scons platform=windows target=template_release $common \
      linkflags="-Wl,-Map,bin/godot.windows.template_release.x86_64.exe.map" -j"$nproc" \
    > "$WORK/build-win-template.log" 2>&1 \
    || { tail -n 60 "$WORK/build-win-template.log" >&2; die "windows template build failed"; }
  df_h

  log "ISA scan the exes against the ${ISA_FLOOR:-sse2} floor (gate)"
  local out="$WORK/out"
  rm -rf "$out" && mkdir -p "$out"
  for b in bin/godot.windows.editor.x86_64.exe bin/godot.windows.template_release.x86_64.exe; do
    local tag
    tag=$(basename "$b" .exe)
    # Symbol attribution for the gate: the exe carries full DWARF
    # (debug_symbols=yes) but no COFF table, and the ld map lists exported
    # globals only — LTO internalizes the engine, so map-only scanning
    # attributed every hit to `_tls_end` (run 16). pe_dwarf_symbols.py
    # walks the DWARF (mingw objdump) for the real function map.
    local symfile="$WORK/$tag.symbols"
    # diagnostics first: does the exe carry DWARF sections at all, and
    # does the mingw objdump even recognize the PEI container? (run 17:
    # extraction returned "0 functions" in 0.24 s on a 209 MB exe)
    # No `| head` anywhere: under pipefail a SIGPIPE from a closed pipe
    # reader killed the whole gate step with exit 141 (run 18).
    {
      echo "== objdump version =="
      x86_64-w64-mingw32-objdump --version 2>&1 | sed -n '1p'
      echo "== sections =="
      x86_64-w64-mingw32-objdump -h "$b" 2>&1 | grep -E "debug|Idx|file format" || true
      echo "== dwarf info head =="
      x86_64-w64-mingw32-objdump --dwarf=info "$b" 2>&1 | sed -n '1,5p'
    } > "$WORK/dwarf-diag-$tag.txt" 2>&1
    python3 ${REPO_DIR}/tools/pe_dwarf_symbols.py "$b" \
      --objdump x86_64-w64-mingw32-objdump -o "$symfile" \
      || die "DWARF symbol extraction failed for $b"
    nsym=$(wc -l < "$symfile")
    echo "$tag: $nsym DWARF symbols extracted"
    if [ "$nsym" -lt 1000 ]; then
      # a 209 MB LTO exe has tens of thousands of functions; near-zero
      # means the DWARF path is broken — dump the diagnostics and keep
      # going (the gate still falls back to COFF/map attribution)
      cat "$WORK/dwarf-diag-$tag.txt"
    fi
    if python3 -u ${REPO_DIR}/tools/check_isa.py "$b" \
        --symbols-file "$symfile" \
        --floor "${ISA_FLOOR:-sse2}" \
        --allowlist ${REPO_DIR}/allowlist/allowlist-nosigill-x64.txt \
        --allow "TZCNT/LZCNT,XGETBV" --max-shown 60 \
        --json "$WORK/isa-$tag.json" \
        > "$WORK/isa-$tag.txt" 2>&1; then
      tail -6 "$WORK/isa-$tag.txt"
    else
      # the whole report: the violations section sits above the last lines
      cat "$WORK/isa-$tag.txt"
      die "ISA floor violations in $b"
    fi
  done

  log "verify the PE entry point is the normal CRT entry (the SSE4.2 shim is gone)"
  objdump -x bin/godot.windows.editor.x86_64.exe | grep -i "entry point" | tee "$WORK/pe-entry.txt" || true

  log "stage stripped binaries + reports"
  # debug_symbols=yes keeps the symbol table for review; the shipped exes
  # are stripped copies (like the official releases)
  objcopy --strip-all bin/godot.windows.editor.x86_64.exe "$out/godot.windows.editor.x86_64.exe"
  [ -f bin/godot.windows.editor.x86_64.console.exe ] && \
    objcopy --strip-all bin/godot.windows.editor.x86_64.console.exe "$out/godot.windows.editor.x86_64.console.exe" || true
  objcopy --strip-all bin/godot.windows.template_release.x86_64.exe "$out/godot.windows.template_release.x86_64.exe"
  cp "$WORK"/isa-*.txt "$WORK"/isa-*.json "$WORK"/pe-entry.txt "$out/" 2>/dev/null || true
  cp "$WORK"/build-angle.log "$out/" 2>/dev/null || true
  cp ${REPO_DIR}/patches/*.patch "$out/" || true
  ls -la "$out"
  df_h
}

main() {
  stage_deps
  stage_source
  stage_angle
  stage_build
}
main "$@"
