#!/bin/bash
# NoSIGILL — verify + package + publish the Godot release.
#
# Runs on ubuntu-latest AFTER both build jobs (artifacts staged by the
# workflow into $LINUX_DIR and $WIN_DIR) and after both smoke verifies.
# Re-runs the linux smoke against the staged binaries, packages the zips +
# the export-template .tpz (a ZIP with templates/… + version.txt, exactly
# what the editor's template manager unzips and version-checks), and
# publishes the GitHub release when RELEASE_TAG is set. Idempotent: an
# existing release is edited and every asset re-uploaded with --clobber.
set -euo pipefail

GODOT_REF="${GODOT_REF:-4.8-stable}"
RELEASE_TAG="${RELEASE_TAG:-}"
LINUX_DIR="${LINUX_DIR:-artifact-linux}"
WIN_DIR="${WIN_DIR:-artifact-windows}"
case "$LINUX_DIR" in /*) ;; *) LINUX_DIR="$PWD/$LINUX_DIR";; esac
case "$WIN_DIR" in /*) ;; *) WIN_DIR="$PWD/$WIN_DIR";; esac
WORK="${WORK:-$PWD/.nosigill}"

log() { printf '\033[1;32m== %s ==\033[0m\n' "$*"; }
die() { printf '\033[1;31mverify: %s\033[0m\n' "$*" >&2; exit 1; }

stage_libraries() {
  log "install runtime libraries for the linux editor"
  export DEBIAN_FRONTEND=noninteractive
  sudo apt-get update -qq >/dev/null
  # ubuntu 24.04+ renamed several runtime libs in the t64 time_t
  # transition (libasound2 → libasound2t64): try the plain name first,
  # then its t64 twin
  local pkgs=( libx11-6 libxcursor1 libxinerama1 libxrandr2 libxi6 libxext6
               libwayland-client0 libxkbcommon0 libdbus-1-3
               libpulse0 libudev1 libfontconfig1 )
  if ! sudo apt-get install -y -qq --no-install-recommends \
       "${pkgs[@]}" libasound2 >/dev/null 2>&1; then
    log "libasound2 has no installation candidate — retrying as libasound2t64"
    sudo apt-get install -y -qq --no-install-recommends \
      "${pkgs[@]}" libasound2t64 >/dev/null \
      || die "runtime libraries install failed"
  fi
}

run_smoke() {
  log "smoke the staged linux editor + template (headless)"
  local editor="$LINUX_DIR/godot.linuxbsd.editor.x86_64"
  local template="$LINUX_DIR/godot.linuxbsd.template_release.x86_64"
  [ -f "$editor" ] || die "$editor missing"
  [ -f "$template" ] || die "$template missing"
  chmod +x "$editor" "$template"

  "$editor" --headless --version
  mkdir -p "$WORK/smoke"
  cat > "$WORK/smoke/smoke.gd" <<'EOF'
extends SceneTree
func _init():
	var v = 0
	for i in range(1000):
		v += i
	var expect = 1000 * 999 / 2
	print("NoSIGILL godot release smoke: ", v, " (expect ", expect, ")")
	quit(0 if v == expect else 1)
EOF
  ( cd "$WORK/smoke" && "$editor" --headless --script smoke.gd )
  "$template" --headless --version
}

package() {
  log "package release assets"
  local out="$WORK/release"
  rm -rf "$out" && mkdir -p "$out"
  local v="4.8.stable.nosigill"

  local linux_zip="$out/godot-$GODOT_REF-nosigill-linux-x64.zip"
  zip -q -X -j "$linux_zip" \
    "$LINUX_DIR/godot.linuxbsd.editor.x86_64" \
    "$LINUX_DIR/godot.linuxbsd.template_release.x86_64"

  if [ -d "$WIN_DIR" ]; then
    local win_zip="$out/godot-$GODOT_REF-nosigill-windows-x64.zip"
    local win_files=( "$WIN_DIR/godot.windows.editor.x86_64.exe"
                      "$WIN_DIR/godot.windows.template_release.x86_64.exe" )
    [ -f "$WIN_DIR/godot.windows.editor.x86_64.console.exe" ] \
      && win_files+=( "$WIN_DIR/godot.windows.editor.x86_64.console.exe" )
    zip -q -X -j "$win_zip" "${win_files[@]}"
  fi

  # export templates .tpz: a zip with templates/ + version.txt; the editor's
  # template manager validates version.txt against its own version string
  # (major.minor[.patch].status[.module_config] — ours: 4.8.stable.nosigill)
  local tpz="$out/godot-$GODOT_REF-nosigill-export-templates.tpz"
  rm -rf "$WORK/tpz" && mkdir -p "$WORK/tpz/templates"
  cp "$LINUX_DIR/godot.linuxbsd.template_release.x86_64" "$WORK/tpz/templates/"
  if [ -f "$WIN_DIR/godot.windows.template_release.x86_64.exe" ]; then
    cp "$WIN_DIR/godot.windows.template_release.x86_64.exe" "$WORK/tpz/templates/"
  fi
  printf '%s\n' "$v" > "$WORK/tpz/templates/version.txt"
  # $tpz is absolute — no "$OLDPWD/" prefix (that concatenated two absolute
  # paths and wrote the zip nowhere)
  ( cd "$WORK/tpz" && zip -q -r -X "$tpz" templates )
  unzip -l "$tpz" | head -8

  # reports + patch + checksums
  cp "$LINUX_DIR"/check-isa-*.log "$LINUX_DIR"/isa-*.json "$out/" 2>/dev/null || true
  cp "$LINUX_DIR"/glibc-floor.txt "$out/" 2>/dev/null || true
  # windows ISA reports are named isa-godot.windows.* (the old
  # isa-scan-pe-* glob never matched anything); pe-entry.txt is only
  # written on a failed entry-point check — an empty one means "passed",
  # don't stage it (it would upload as a 0-byte asset + orphan checksum)
  cp "$WIN_DIR"/isa-godot.windows.*.txt "$WIN_DIR"/isa-godot.windows.*.json "$out/" 2>/dev/null || true
  [ -s "$WIN_DIR/pe-entry.txt" ] && cp "$WIN_DIR/pe-entry.txt" "$out/" || true
  cp "$LINUX_DIR"/*.patch "$out/" 2>/dev/null \
    || cp "$WIN_DIR"/*.patch "$out/" 2>/dev/null || true
  ( cd "$out" && for f in *; do
      case "$f" in *.sha256) continue;; esac
      [ -f "$f" ] && sha256sum "$f" > "$f.sha256"
    done )
  ls -la "$out"
}

publish_release() {
  [ -n "$RELEASE_TAG" ] || { log "RELEASE_TAG empty — packaging only, no release publish"; return; }
  log "publish release $RELEASE_TAG"
  local out="$WORK/release"
  cat > "$WORK/notes.md" <<EOF
Godot Engine $GODOT_REF с уровнем инструкций x86-64 (SSE2) — работает на CPU без SSE4.2 (официальные сборки с 4.5 требуют SSE4.2 и закрываются при старте). Включает фикс запуска Compatibility-рендерера (OpenGL 3.3) на старых драйверах ATI/AMD (Radeon HD 3000/4000).

## Требования
- CPU: любой x86-64 (Core 2, K8, Pentium D)
- GPU: OpenGL 3.3 для Compatibility-рендерера; без Vulkan/D3D12 редактор переключается на него автоматически
- Linux x64: glibc ≥ $(grep -oE 'GLIBC_[0-9.]+' "$LINUX_DIR/glibc-floor.txt" 2>/dev/null | sort -Vu | tail -1 | sed 's/GLIBC_//' || echo 2.34)

## Файлы
- linux-x64: редактор + релизный шаблон
- windows-x64: редактор (+console.exe) + релизный шаблон
- export-templates.tpz — установка: Editor → Manage Export Templates → Install from file (версия 4.8.stable.nosigill)
- sha256 и отчёты проверки — рядом

## Патчи (3 шт., приложены)
1. уровень инструкций x86-64 (SSE2) вместо SSE4.2, встроенные проверки SSE4.2 удалены
2. размеры массивов шейдера сцены как знаковые константы — фикс Catalyst HD 3000/4000
3. служебный сборочный

## Проверка
- полный скан инструкций бинарей: ничего новее SSE2 вне рантайм-переключаемых ядер (zstd, mbedtls)
- запуск редактора и шаблона на Linux и Windows (--headless, GDScript-тест)

---

Часть проекта [NoSIGILL](https://github.com/NoSIGILL) — борьбы с искусственным устареванием процессоров и других комплектующих ПК.
EOF
  export GH_TOKEN="${GODOT_RELEASE_TOKEN:-${GITHUB_TOKEN:-}}"
  gh release create "$RELEASE_TAG" \
      --repo "$GITHUB_REPOSITORY" --target main \
      --title "$RELEASE_TAG" --notes-file "$WORK/notes.md" 2>/dev/null \
    || gh release edit "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" \
      --title "$RELEASE_TAG" --notes-file "$WORK/notes.md"
  # upload assets one by one: gh dies with "HTTP 400: Bad Content-Length"
  # on zero-byte files, and a partial glob upload is hard to reason about
  local f
  for f in "$out"/*; do
    [ -f "$f" ] || continue
    [ -s "$f" ] || { log "skip empty $(basename "$f")"; continue; }
    gh release upload "$RELEASE_TAG" "$f" --repo "$GITHUB_REPOSITORY" --clobber
    echo "  uploaded $(basename "$f")"
  done
  gh release view "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" --json assets \
    --jq '.assets[].name'
}

main() {
  stage_libraries
  run_smoke
  package
  publish_release
}
main "$@"
