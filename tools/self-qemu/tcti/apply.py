#!/usr/bin/env python3
"""Add the TCTI backend (tcg/aarch64-tcti) to a QEMU 8.2.7 tree.

    apply.py <qemu-src>

Idempotent; files are only rewritten when their content changes, so ninja
does not rebuild what did not change.  After this, configure with
--enable-tcg-threaded-interpreter to build TCTI instead of the JIT.

The integration points follow UTM's TCTI patches (utmapp/qemu,
utm-edition-v8.0.0, MIT, Copyright (c) 2021 Kate Temkin), redone for 8.2.
"""
import pathlib
import subprocess
import sys
import tempfile

src = pathlib.Path(sys.argv[1])
here = pathlib.Path(__file__).resolve().parent


def put(path, data):
    path = pathlib.Path(path)
    if not path.exists() or path.read_bytes() != data:
        path.write_bytes(data)


def patch(rel, old, new, mark):
    p = src / rel
    t = p.read_text()
    if mark in t:
        return
    assert old in t, f"{rel}: anchor not found: {old[:60]!r}"
    p.write_text(t.replace(old, new, 1))


dst = src / "tcg/aarch64-tcti"
dst.mkdir(exist_ok=True)
for f in ("tcg-target.h", "tcg-target.c.inc", "tcg-target-con-set.h",
          "tcg-target-con-str.h", "tcg-target-reg-bits.h"):
    put(dst / f, (here / f).read_bytes())
with tempfile.TemporaryDirectory() as tmp:
    subprocess.run([sys.executable, str(here / "gen-gadgets.py"), tmp],
                   check=True, stdout=subprocess.DEVNULL)
    for f in ("tcti-gadgets.S", "tcti-gadgets.h"):
        put(dst / f, (pathlib.Path(tmp) / f).read_bytes())

# Build option.
patch("meson_options.txt",
      "option('tcg_interpreter',",
      "option('tcg_threaded_interpreter', type: 'boolean', value: false,\n"
      "       description: 'TCG with threaded gadget interpreter (TCTI, AArch64 hosts)')\n"
      "option('tcg_interpreter',",
      "tcg_threaded_interpreter")
patch("scripts/meson-buildoptions.sh",
      "    --enable-tcg-interpreter)",
      "    --enable-tcg-threaded-interpreter) printf \"%s\" -Dtcg_threaded_interpreter=true ;;\n"
      "    --disable-tcg-threaded-interpreter) printf \"%s\" -Dtcg_threaded_interpreter=false ;;\n"
      "    --enable-tcg-interpreter)",
      "tcg-threaded-interpreter")
patch("meson.build",
      "  if get_option('tcg_interpreter')\n    tcg_arch = 'tci'\n",
      "  if get_option('tcg_threaded_interpreter')\n"
      "    if host_arch != 'aarch64'\n"
      "      error('TCTI needs an AArch64 host')\n"
      "    endif\n"
      "    tcg_arch = 'aarch64-tcti'\n"
      "  elif get_option('tcg_interpreter')\n    tcg_arch = 'tci'\n",
      "aarch64-tcti")
patch("meson.build",
      "  config_host_data.set('CONFIG_TCG_INTERPRETER', tcg_arch == 'tci')\n",
      "  config_host_data.set('CONFIG_TCG_INTERPRETER', tcg_arch == 'tci')\n"
      "  config_host_data.set('CONFIG_TCG_THREADED_INTERPRETER', tcg_arch == 'aarch64-tcti')\n",
      "CONFIG_TCG_THREADED_INTERPRETER")
patch("tcg/meson.build",
      "if get_option('tcg_interpreter')",
      "if get_option('tcg_threaded_interpreter')\n"
      "  tcg_ss.add(files('aarch64-tcti/tcti-gadgets.S'))\n"
      "endif\n"
      "if get_option('tcg_interpreter')",
      "tcti-gadgets.S")

# The bytecode runner is a C function, as with TCI.
patch("include/tcg/tcg.h",
      "#ifdef CONFIG_TCG_INTERPRETER\nuintptr_t tcg_qemu_tb_exec(",
      "#if defined(CONFIG_TCG_INTERPRETER) || defined(CONFIG_TCG_THREADED_INTERPRETER)\n"
      "uintptr_t tcg_qemu_tb_exec(",
      "CONFIG_TCG_THREADED_INTERPRETER")
patch("include/exec/exec-all.h",
      "# define GETPC() tci_tb_ptr\n",
      "# define GETPC() tci_tb_ptr\n"
      "#elif defined(CONFIG_TCG_THREADED_INTERPRETER)\n"
      "extern __thread uintptr_t tcti_call_return_address;\n"
      "# define GETPC() tcti_call_return_address\n",
      "tcti_call_return_address")

# tcg.c: no prologue, no icache flush, NULL epilogue (goto_ptr 0 = exit).
p = src / "tcg/tcg.c"
t = p.read_text()
if "CONFIG_TCG_THREADED_INTERPRETER" not in t:
    keep = "#ifndef CONFIG_TCG_INTERPRETER\n/* Validate CPUTLBDescFast placement. */"
    assert keep in t
    t = t.replace(keep, "@@KEEP@@")
    n = t.count("#ifndef CONFIG_TCG_INTERPRETER\n")
    assert n == 5, n
    t = t.replace("#ifndef CONFIG_TCG_INTERPRETER\n",
                  "#if !defined(CONFIG_TCG_INTERPRETER) && "
                  "!defined(CONFIG_TCG_THREADED_INTERPRETER)\n")
    t = t.replace("@@KEEP@@", keep)
    p.write_text(t)

# region.c: the buffer holds data only; map it read/write like TCI's.
p = src / "tcg/region.c"
t = p.read_text()
if "CONFIG_TCG_THREADED_INTERPRETER" not in t:
    anchor = '#include "host/cpuinfo.h"\n'
    assert anchor in t
    t = t.replace(anchor, anchor +
                  "\n#ifdef CONFIG_TCG_THREADED_INTERPRETER\n"
                  "/* TCTI's buffer holds bytecode, never host code: map it like TCI's. */\n"
                  "#define CONFIG_TCG_INTERPRETER 1\n"
                  "#endif\n", 1)
    p.write_text(t)
