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
    build-essential pkg-config python3-pip ca-certificates curl mingw-w64 >/dev/null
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

stage_build() {
  local src="$WORK/src"
  cd "$src"
  export BUILD_NAME=nosigill
  local opts="production=yes debug_symbols=yes separate_debug_symbols=no arch=x86_64 use_mingw=yes d3d12=no"
  local nproc
  nproc=$(nproc)

  log "cross-build the editor (release, tools)"
  scons platform=windows target=editor $opts -j"$nproc" \
    > "$WORK/build-win-editor.log" 2>&1 \
    || { tail -n 60 "$WORK/build-win-editor.log" >&2; die "windows editor build failed"; }
  ls -la bin/

  log "cross-build the release export template"
  scons platform=windows target=template_release $opts -j"$nproc" \
    > "$WORK/build-win-template.log" 2>&1 \
    || { tail -n 60 "$WORK/build-win-template.log" >&2; die "windows template build failed"; }
  df_h

  log "PE ISA scan (informational; compare with the official 4.8 baseline)"
  local out="$WORK/out"
  rm -rf "$out" && mkdir -p "$out"
  for b in bin/godot.windows.editor.x86_64.exe bin/godot.windows.template_release.x86_64.exe; do
    python3 ${REPO_DIR}/tools/scan_pe_isa.py "$b" \
      | tee "$WORK/isa-scan-pe-$(basename "$b" .exe).txt"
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
  cp "$WORK"/isa-scan-pe-*.txt "$WORK"/pe-entry.txt "$out/"
  cp ${REPO_DIR}/patches/0001-x86-64-sse2-floor.patch "$out/" || true
  ls -la "$out"
  df_h
}

main() {
  stage_deps
  stage_source
  stage_build
}
main "$@"
