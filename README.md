# godot-nosigill

Пересборки **Godot Engine** для x86-64 CPU **без требования SSE4.2** — чтобы движок
запускался на машинах 2003–2008 годов (Intel Core 2, AMD K8), где официальные
сборки с версии 4.5 сразу завершаются с сообщением «A CPU with SSE4.2 instruction
set support is required» (SIGILL там даже не успевает случиться — Godot сам
проверяет CPU на старте).

Здесь же — ответ на главный вопрос выбора версии: **Compatibility-рендерер
(OpenGL 3.3-класс, включая путь через ANGLE) НЕ удаляли**. Он есть и в последнем
стабильном релизе **4.8-stable (10.12.2026)**, и в master; ни в одном релизе 4.x он
не удалён и не помечен к удалению. Поэтому пересобирается именно последняя
стабильная версия — 4.8-stable.

## Почему официальные сборки не работают на старых CPU

Начиная с 4.5 Godot на x86-64 десктопах собирается с флагами
`-msse4.2 -mpopcnt` (MSVC: `/d2archSSE42`) — компилятору разрешено
автовекторизовать в SSE4.2/SSSE3/POPCNT везде. Замер официального бинаря
4.8-stable: 526 `pblendvb`, 1390 `pshufb`, 185 `popcnt`, 182 `ptest` на
~28 млн инструкций. Плюс две встроенные проверки:

- **Linux**: CPUID-проверка в `platform/linuxbsd/godot_linuxbsd.cpp` — окно
  zenity/kdialog/xmessage и `abort()`;
- **Windows**: entry-point шима `platform/windows/cpu_feature_validation.c`
  (линкер-флаг `/ENTRY:ShimMainCRTStartup`) — MessageBox и выход.

## Что делает патч

[`patches/0001-x86-64-sse2-floor.patch`](patches/0001-x86-64-sse2-floor.patch)
— три места:

1. `SConstruct`: x86_64-флаги `-msse4.2 -mpopcnt` / `/d2archSSE42` убраны —
   автovекторизация остаётся на базовом уровне x86-64 (SSE2). Это ровно тот же
   ISA-пол, который у официальных 32-битных сборок Godot, которые апстрим
   продолжает поддерживать (там `-msse2`).
2. Удалена CPUID-проверка в `main()` на Linux.
3. Убран entry-point-шим на Windows — нормальная точка входа CRT.

SIMD-библиотеки (libwebp, zstd, meshoptimizer, Jolt) degradation-безопасны: их
SSE4.1+/AVX-ядра включаются макросами компилятора (`__SSE4_1__`, `__AVX2__`), а
не ручными флагами, поэтому без `-msse4.2` они компилируются пустыми и
диспетчеризация выбирает SSE2/скалярные пути. Проверено по исходникам 4.8
(`modules/webp/SCsub` — SSE4.1/AVX2-файлы libwebp; `Jolt/Core/Core.h` —
`JPH_USE_SSE4_*` авто-включаются только от `__SSE4_1__`/`__AVX__`).

## Что собирается

- **Linux x64** (glibc): редактор `godot.linuxbsd.editor.x86_64` + релизный
  шаблон экспорта `godot.linuxbsd.template_release.x86_64`. Сборка в контейнере
  `ubuntu:22.04` — это тот же glibc-пол, что у официальных сборок (замер по
  символам официального бинаря: **GLIBC_2.34**). GCC 11 — минимум, который
  допускает сам Godot.
- **Windows x64**: редактор `godot.windows.editor.x86_64.exe` (+ консольный
  вариант `…console.exe`) и шаблон `godot.windows.template_release.x64.exe`.
  Кросс-сборка MinGW-w64 из того же контейнера — официальный
  godot-build-scripts тоже собирает Windows MinGW-компилятором.
  `d3d12=no` (D3D12 не нужен: целевые машины — Win7-класс с GL 3.3;
  D3D12 требует Win10 и отдельного mesa-SDK), ANGLE/accesskit не вшиваются
  (нативный WGL/GL — путь по умолчанию; ANGLE-статик-либы можно добавить
  позже `angle_libs=…`).
- **Export-шаблоны**: `.tpz` (это ZIP с `templates/` + `version.txt` =
  `4.8.stable.nosigill`) — ставится в редакторе через
  Editor → Manage Export Templates → Install from file.

Версия у бинарников: `4.8.stable.nosigill` (`BUILD_NAME=nosigill`; без .git хэш
не подставляется — строка детерминирована между редактором и шаблонами).

## Верификация перед релизом

1. **Полный ISA-скан** каждого бинаря против пола SSE2
   ([`tools/check_isa.py`](tools/check_isa.py), capstone, ~30 млн инструкций,
   атрибуция по символам): post-SSE2 допускаются только в символах из
   [`allowlist/allowlist-nosigill-x64.txt`](allowlist/allowlist-nosigill-x64.txt)
   (runtime-CPUID-гейты, проверенные по исходникам). Пол = x86-64 (SSE2) +
   CMPXCHG16B.
2. **PE-скан** windows-бинарей (`tools/scan_pe_isa.py`, информационный) +
   проверка, что точка входа PE — нормальная CRT (шима больше нет).
3. **Smoke на живых раннерах**: `--headless --version`, редактор
   `--headless --script` (GDScript-вычисление с проверкой результата),
   `--headless --quit`, `--version` шаблона — Linux и Windows.
4. Замер фактического glibc-пола по символам бинаря (публикуется в релизе).

## Скачать

Готовые сборки — на вкладке [Releases](../../releases):

- `godot-4.8-stable-nosigill-linux-x64.zip` — редактор + шаблон (Linux, glibc 2.34);
- `godot-4.8-stable-nosigill-windows-x64.zip` — редактор (+console) + шаблон;
- `godot-4.8-stable-nosigill-export-templates.tpz` — шаблоны экспорта для менеджера;
- sha256, ISA-отчёты (check-isa / isa-scan-pe / glibc-floor) и патч — рядом.

## Запустить сборку самому

Actions → **build** → *Run workflow*:

- `godot_ref` — тег godotengine/godot (по умолчанию `4.8-stable`);
- `release_tag` — тег релиза (например `godot-4.8-stable-nosigill.1`);
  пусто — только собрать и проверить (артефакт останется в run).

Полный прогон ~1–2 часа (компиляция Godot: редактор + шаблон, две платформы
параллельно).

## Ограничения

- Только Linux x64 (glibc) и Windows x64. macOS/i386/arm — нет.
- Renderer: Compatibility (GL 3.3-класс) — рабочий путь для старых GPU;
  Vulkan-драйвер собран как обычно (но на старых машинах рассчитывать стоит
  именно на Compatibility). D3D12 и бандл ANGLE не включены (см. выше).
- Mono/.NET-сборки не собираются (обычная C++-сборка).

## Связанный проект

[bun-nosigill](https://github.com/NoSIGILL/bun-nosigill) — то же самое для Bun
(SSE2-пол, Linux + Windows).
