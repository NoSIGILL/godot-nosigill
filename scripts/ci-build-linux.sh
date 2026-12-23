#!/bin/bash
# NoSIGILL — Godot linux-x64 build at the plain x86-64 (SSE2) ISA floor.
#
# Runs inside the ubuntu:22.04 container (same glibc floor as the official
# 4.8 linux builds, measured on the official binary: GLIBC_2.34).
# Produces the editor and the release export template, scans every
# executable-section instruction against the floor, smokes the editor
# headlessly and stages stripped binaries + reports into .nosigill/out.
set -euo pipefail

GODOT_REF="${GODOT_REF:-4.8-stable}"
GODOT_SHA256="74132e9628bb6ca0875109f10db5ac919b7e458b35d532f09e26a3194146021d"

WORK="${WORK:-$PWD/.nosigill}"
REPO_DIR="${REPO_DIR:-$PWD}"
mkdir -p "$WORK"
log() { printf '\033[1;34m== %s ==\033[0m\n' "$*"; }
die() { printf '\033[1;31mwin-linux: %s\033[0m\n' "$*" >&2; exit 1; }
df_h() { df -h "$PWD" | tail -n 1 | awk '{print "  disk: "$3" used, "$4" free"}'; }

stage_deps() {
  log "install build dependencies (ubuntu 22.04: GCC 11 = the minimum Godot allows)"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq >/dev/null
  apt-get install -y -qq --no-install-recommends \
    build-essential pkg-config python3-pip ca-certificates curl \
    libx11-dev libxcursor-dev libxinerama-dev libxrandr-dev libxi-dev \
    libxext-dev libwayland-dev libxkbcommon-dev libdbus-1-dev \
    libasound2-dev libpulse-dev libudev-dev libfontconfig1-dev >/dev/null
  command -v g++ >/dev/null || die "g++ not found"
  g++ --version | head -1
  # 24.04+ marks the system python externally-managed (PEP 668); older pips
  # don't know --break-system-packages — try the plain install first
  pip3 install --quiet scons capstone pyelftools zstandard 2>/dev/null \
    || pip3 install --quiet --break-system-packages scons capstone pyelftools zstandard
  command -v scons >/dev/null || die "scons not found"
  scons --version 2>/dev/null | head -2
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

  log "apply the NoSIGILL patch (SSE2 floor; drop the built-in SSE4.2 checks)"
  for p in ${REPO_DIR}/patches/*.patch; do
    patch -p1 -d "$src" < "$p" || die "patch $p failed to apply"
  done
  df_h
}

stage_build() {
  local src="$WORK/src"
  cd "$src"
  export BUILD_NAME=nosigill
  local opts="production=yes debug_symbols=yes separate_debug_symbols=no arch=x86_64"
  local nproc
  nproc=$(nproc)

  log "build the editor (release, tools) — this is the long one"
  scons platform=linuxbsd target=editor $opts -j"$nproc" \
    > "$WORK/build-linux-editor.log" 2>&1 \
    || { tail -n 60 "$WORK/build-linux-editor.log" >&2; die "editor build failed"; }
  ls -la bin/

  log "build the release export template"
  scons platform=linuxbsd target=template_release $opts -j"$nproc" \
    > "$WORK/build-linux-template.log" 2>&1 \
    || { tail -n 60 "$WORK/build-linux-template.log" >&2; die "template build failed"; }
  df_h

  log "ISA scan against the ${ISA_FLOOR:-sse2} floor (gate: allowlisted runtime-dispatched kernels only)"
  local out="$WORK/out"
  rm -rf "$out" && mkdir -p "$out"
  # reports go to $WORK/*.log FIRST: the failure artifact upload grabs
  # .nosigill/*.log, so a red gate still delivers the attributed report.
  # timeout: a healthy scan is minutes on 4 runners; a hang must fail
  # fast (run 7 burned its whole 200-min budget silently).
  for b in bin/godot.linuxbsd.editor.x86_64 bin/godot.linuxbsd.template_release.x86_64; do
    timeout 60m python3 -u ${REPO_DIR}/tools/check_isa.py "$b" \
      --floor "${ISA_FLOOR:-sse2}" \
      --allowlist ${REPO_DIR}/allowlist/allowlist-nosigill-x64.txt \
      --allow "TZCNT/LZCNT,XGETBV" \
      --max-shown 60 --json "$WORK/isa-$(basename "$b").json" \
      2>&1 | tee "$WORK/check-isa-$(basename "$b").log" \
      || die "ISA floor violations or scan timeout in $b (see .nosigill/check-isa-$(basename "$b").log)"
  done

  log "smoke: editor headless --version + script + template --version"
  bin/godot.linuxbsd.editor.x86_64 --headless --version
  mkdir -p "$WORK/smoke" && cd "$WORK/smoke"
  cat > smoke.gd <<'EOF'
extends SceneTree
func _init():
	var v = 0
	for i in range(1000):
		v += i
	var expect = 1000 * 999 / 2
	print("NoSIGILL godot smoke: ", v, " (expect ", expect, ")")
	quit(0 if v == expect else 1)
EOF
  "$WORK/src/bin/godot.linuxbsd.editor.x86_64" --headless --script smoke.gd
  "$WORK/src/bin/godot.linuxbsd.template_release.x86_64" --headless --version

  log "stage stripped binaries + reports"
  cd "$WORK/src"
  for b in bin/godot.linuxbsd.editor.x86_64 bin/godot.linuxbsd.template_release.x86_64; do
    objcopy --strip-all "$b" "$out/$(basename "$b")"
  done
  cp "$WORK"/check-isa-*.log "$WORK"/isa-*.json "$out/"
  cp ${REPO_DIR}/patches/*.patch "$out/" || true
  # glibc floor as actually built (must match the official 2.34)
  { echo "glibc floor:"; objdump -T "$out/godot.linuxbsd.editor.x86_64" | grep -oE 'GLIBC_[0-9.]+' | sort -Vu | tail -3; } > "$out/glibc-floor.txt"
  cat "$out/glibc-floor.txt"
  ls -la "$out"
  df_h
}

main() {
  stage_deps
  stage_source
  stage_build
}
main "$@"
