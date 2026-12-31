# Contributing to Anachronano

## Legal and firmware rules

- Never commit Apple firmware, boot ROM dumps, decrypted images (`.dec`), NAND images (`.n7pg`, `.n6pg`, `.n6nz`, `.bin`), `.ipsw` archives, `.tipa` or `.ipa` packages, or signing files (`.mobileprovision`, `.p12`).
- Never commit device serial numbers, UDIDs, ECIDs, or local host paths.
- Keep license boundaries intact. Original code uses MIT (`LICENSE`). QEMU machine models and QEMU patches under `src/coldboot-machine-20261201/` and `src/coldboot-patches/` use GPL-2.0-or-later (`licenses/README.md`).

## Before opening a pull request

1. Run `./anachronano test` on macOS and confirm all host tests and Python syntax checks pass.
2. To add a community plugin slot to the iPhone SE and iPod touch 4 app, write a JSON descriptor under `plugins/<name>.json` (see [docs/ecosystem.md](docs/ecosystem.md)) instead of hardcoding project paths in the UI.
3. Update both English (`*.md`) and Simplified Chinese (`*.zh-CN.md`) pages when you change user-facing documentation.
