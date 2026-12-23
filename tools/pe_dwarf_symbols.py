#!/usr/bin/env python3
"""pe_dwarf_symbols.py — function address map from the DWARF of a PE.

The godot mingw exes carry full DWARF (-gdwarf-5, debug_symbols=yes) but
no COFF symbol table, and `ld -Map` lists global symbols only — LTO
internalizes the whole engine, so the map holds ~280 CRT globals for a
209 MB binary and every engine hit attributes to the next global (run 16
windows: all 636 violations landed on `_tls_end`).

This script runs `objdump --dwarf=info` (binutils reads PEI natively;
use the mingw-prefixed objdump on linux) and emits "RVA<TAB>name" lines
for every DW_TAG_subprogram that has a low_pc — concrete functions with
inlined instances skipped. Feed the output to check_isa.py via
--symbols-file; those addresses take precedence over COFF/map symbols.

Usage:
  python3 pe_dwarf_symbols.py EXE [--objdump OBJDUMP] [-o OUT]
Writes to stdout unless -o is given.
"""

import argparse
import re
import subprocess
import sys

DW_AT_NAME = re.compile(
    r'DW_AT_name\s*:\s*(?:\(indirect string[^)]*\):\s*)?'
    r'(?:"([^"]*)"|([A-Za-z_][\w.:<>~$]*)\s*$)')
DW_AT_LINKAGE = re.compile(
    r"DW_AT_linkage_name\s*:\s*(?:\(indirect string[^)]*\):\s*)?"
    r'(?:"([^"]*)"|(\S+))')
DW_AT_LOW_PC = re.compile(r"DW_AT_low_pc\s*:\s*0x([0-9a-fA-F]+)")
DW_AT_ABSTRACT = re.compile(r"DW_AT_abstract_origin\s*:\s*<0x([0-9a-fA-F]+)>")
DW_AT_SPEC = re.compile(r"DW_AT_specification\s*:\s*<0x([0-9a-fA-F]+)>")
DW_TAG_SUB = re.compile(r"DW_TAG_subprogram")
# Indentation of the DW_TAG line tells the DIE nesting depth; attributes
# that belong to the subprogram share that depth.
TAG_LINE = re.compile(r"^\s*<(\d+)><[0-9a-f]+>")


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("binary")
    ap.add_argument("--objdump", default="objdump",
                    help="objdump binary (use x86_64-w64-mingw32-objdump "
                         "for PEs on a linux host)")
    ap.add_argument("-o", "--output", default="-")
    args = ap.parse_args()

DIE_OFF = re.compile(r"^\s*<\d+><([0-9a-f]+)>")


def _collect(stdout_lines):
    """One pass: return (instances, abstract) where instances is a list of
    (low_pc, origin_or_None, name_or_None) and abstract maps DIE offset →
    name. LTO lays out concrete instances BEFORE the abstract DIEs they
    reference (in a different CU), so the merge needs both passes."""
    instances = []
    abstract = {}       # DIE offset → name (declaration-only subprograms)
    refs = {}           # DIE offset → referenced DIE offset (origin/spec)
    depth = None          # depth of the subprogram DIE being collected
    collecting = False    # inside the subprogram's own attribute run
    name = None
    linkage = None
    low_pc = None
    origin = None         # DIE offset this instance inherits its name from
    spec = None
    cur_die = None

    def flush():
        if low_pc is not None:
            instances.append((low_pc, origin, name or linkage))
        else:
            if name is not None and cur_die is not None:
                abstract[cur_die] = name
            elif linkage is not None and cur_die is not None:
                abstract[cur_die] = linkage
            if cur_die is not None:
                if origin is not None:
                    refs[cur_die] = origin
                elif spec is not None:
                    refs[cur_die] = spec

    for line in stdout_lines:
        m = TAG_LINE.match(line)
        if m:
            if depth is not None and int(m.group(1)) <= depth:
                flush()
                depth = name = low_pc = origin = spec = None
                linkage = None
            # ANY new DIE (child or sibling) ends this DIE's attribute
            # run: children's DW_AT_low_pc/abstract_origin must not be
            # mistaken for the subprogram's own
            if not DW_TAG_SUB.search(line):
                collecting = False
                continue
            collecting = True
            depth = int(m.group(1))
            off = DIE_OFF.match(line)
            cur_die = int(off.group(1), 16) if off else None
            name = linkage = low_pc = origin = spec = None
            continue
        if depth is None or not collecting:
            continue
        m = DW_AT_LOW_PC.search(line)
        if m:
            low_pc = int(m.group(1), 16)
            continue
        m = DW_AT_ABSTRACT.search(line)
        if m:
            origin = int(m.group(1), 16)
            continue
        m = DW_AT_SPEC.search(line)
        if m:
            spec = int(m.group(1), 16)
            continue
        m = DW_AT_LINKAGE.search(line)
        if m and linkage is None:
            linkage = m.group(1) or m.group(2)
            continue
        m = DW_AT_NAME.search(line)
        if m and name is None:
            name = m.group(1) or m.group(2)
    flush()
    return instances, abstract, refs


def parse(stdout, out):
    """Emit 'rva<TAB>name' lines for concrete subprogram DIEs."""
    lines = stdout.readlines()
    instances, abstract, refs = _collect(lines)

    def resolve(off, hops=0):
        # instance → abstract_origin → (DW_AT_specification) → name.
        # LTO C++ lays these chains out across CUs, so refs/abstract are
        # global maps built in the same pass.
        if off is None or hops > 4:
            return None
        if off in abstract:
            return abstract[off]
        return resolve(refs.get(off), hops + 1)

    seen = set()
    n = 0
    for low_pc, origin, name in instances:
        final = name or resolve(origin)
        if final and 0x1000 <= low_pc < 0x80000000:
            key = (low_pc, final)
            if key not in seen:
                seen.add(key)
                out.write(f"{low_pc:x}\t{final}\n")
                n += 1
    return n


def _spawn(objdump, binary):
    """objdump with stderr captured (for the diagnostics path) and the
    pipe set up the parser expects."""
    return subprocess.Popen(
        [objdump, "--dwarf=info", binary],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        errors="replace", bufsize=1 << 20)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("binary")
    ap.add_argument("--objdump", default="objdump",
                    help="objdump binary (use x86_64-w64-mingw32-objdump "
                         "for PEs on a linux host). If it yields nothing, "
                         "the plain host objdump is tried too — its BFD "
                         "builds recognize pei-x86-64 even when the "
                         "mingw-prefixed one does not")
    ap.add_argument("-o", "--output", default="-")
    args = ap.parse_args()

    candidates = [args.objdump]
    if args.objdump != "objdump":
        candidates.append("objdump")

    out = sys.stdout if args.output == "-" else open(args.output, "w")
    n = 0
    last_err = ""
    for cand in candidates:
        try:
            proc = _spawn(cand, args.binary)
        except FileNotFoundError:
            sys.stderr.write(f"[dwarf-symbols] {cand}: not found\n")
            continue
        n = parse(proc.stdout, out)
        _, err = proc.communicate()
        if n > 0:
            if err.strip():
                sys.stderr.write(f"[dwarf-symbols] objdump stderr: "
                                 f"{err[:500]}\n")
            break
        # nothing parsed: dump why this candidate failed before trying the
        # next one (run 17: "0 functions" in 0.24 s with no explanation)
        last_err = err
        sys.stderr.write(f"[dwarf-symbols] {cand}: no functions "
                         f"(exit {proc.returncode})\n")
        if err.strip():
            sys.stderr.write(f"[dwarf-symbols] {cand} stderr: "
                             f"{err[:1000]}\n")
    if out is not sys.stdout:
        out.close()
    print(f"[dwarf-symbols] {n} functions", file=sys.stderr)


if __name__ == "__main__":
    main()
