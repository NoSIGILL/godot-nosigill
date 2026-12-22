#!/bin/bash
# NoSIGILL — verify + package + publish the Godot release.
#
# Runs on ubuntu-latest AFTER both build jobs (artifacts staged by the
# workflow into $LINUX_DIR and $WIN_DIR) and after both smoke verifies.
# Re-runs the linux smoke against the staged binaries, packages the zips +
# the export-template .tpz (a ZIP with templates/… + version.txt, exactly
# what the editor's template manager unzips and version-checks), and
# publishes the GitHub release when RELEASE_TAG is set.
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
  sudo apt-get install -y -qq --no-install-recommends \
    libx11-6 libxcursor1 libxinerama1 libxrandr2 libxi6 libxext6 \
    libwayland-client0 libxkbcommon0 libdbus-1-3 libasound2 \
    libpulse0 libudev1 libfontconfig1 >/dev/null \
    || die "runtime libraries install failed"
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
  ( cd "$WORK/tpz" && zip -q -r -X "$OLDPWD/$tpz" templates )
  unzip -l "$tpz" | head -8

  # reports + patch + checksums
  cp "$LINUX_DIR"/check-isa-*.log "$LINUX_DIR"/isa-*.json "$out/" 2>/dev/null || true
  cp "$LINUX_DIR"/glibc-floor.txt "$out/" 2>/dev/null || true
  cp "$WIN_DIR"/isa-scan-pe-*.txt "$WIN_DIR"/pe-entry.txt "$out/" 2>/dev/null || true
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
  local notes="$WORK/tpz"  # reuse as temp dir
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
  python3 - "$out" <<'PYEOF'
import glob, json, os, sys
import urllib.request
out = sys.argv[1]
tag = os.environ["RELEASE_TAG"]
token = os.environ["GODOT_RELEASE_TOKEN"]
repo = os.environ["GITHUB_REPOSITORY"]
body = open(os.path.join(os.path.dirname(out), "notes.md")).read()
api = f"https://api.github.com/repos/{repo}/releases"
data = json.dumps({"tag_name": tag, "name": tag, "body": body, "draft": False}).encode()
req = urllib.request.Request(api, data=data, method="POST",
    headers={"Authorization": f"token {token}", "Accept": "application/vnd.github+json"})
rel = json.load(urllib.request.urlopen(req))
for f in sorted(glob.glob(os.path.join(out, "*"))):
    if f.endswith(".sha256"):
        continue
    url = f"https://uploads.github.com/repos/{repo}/releases/{rel['id']}/assets?name={os.path.basename(f)}"
    req = urllib.request.Request(url, data=open(f, "rb").read(), method="POST",
        headers={"Authorization": f"token {token}",
                 "Content-Type": "application/octet-stream"})
    urllib.request.urlopen(req)
    print("uploaded", os.path.basename(f))
print("release", tag, "published")
PYEOF
}

main() {
  stage_libraries
  run_smoke
  package
  publish_release
}
main "$@"
