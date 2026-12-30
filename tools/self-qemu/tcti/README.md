# TCTI: threaded interpreter for the self-use app

Without a debugger, iOS will not let the app create executable memory, so the
JIT cannot run. TCI (QEMU's bytecode interpreter) works but decodes every
operation in one big C loop. TCTI instead compiles each TCG operation into the
address of a small pre-assembled host routine (a "gadget"), followed by that
operation's constants. Each gadget ends by jumping straight to the next one, so
there is no decode step, and TCG registers stay in host registers.

Source: `tcg/aarch64-tcti` in UTM's QEMU fork
(<https://github.com/utmapp/qemu>, tag `utm-edition-v8.0.0`),
Copyright (c) 2021 Kate Temkin, MIT licence (`LICENSE.UTM-TCTI`).
Ported here to the QEMU 8.2 backend interface. Differences from UTM:

- `gen-gadgets.py` writes assembly (`tcti-gadgets.S`) directly instead of C
  naked functions; it assembles in a few seconds.
- env and the TCG frame live in callee-saved x19/x20, so a helper call needs
  no register save/restore; `exit_tb` returns through x21.
- setcond/movcond are a flag-setting `cmp` gadget followed by `cset`/`csel`.
- Guest memory gadgets use the 8.2 `helper_*_mmu` ABI, take the TLB table
  offset from the bytecode, and have fast paths for 1 KiB and 4 KiB guest
  pages (this machine runs with 1 KiB pages).
- No vector ops.

Files:

| File | Role |
|---|---|
| `gen-gadgets.py` | generates `tcti-gadgets.S` / `.h` |
| `tcg-target*.h`, `tcg-target.c.inc` | the backend |
| `apply.py` | adds `tcg/aarch64-tcti` and the integration points to a QEMU 8.2.7 tree (run by `../apply-se.py`) |

Build both backends with `bash tools/se/build-qemu.sh`. The SE app uses
TCTI when the JIT mapping probe fails or `Documents/nano/force-tcti` exists.
A Mac build for checking: configure the patched tree with
`--enable-tcg-threaded-interpreter`.

Switches (environment): `NANO_TCTI_SLOWMEM=1` sends every guest memory
access through the C helpers; `NANO_TCTI_DEBUG=1` prints the first
accesses that cannot use a fast path.
