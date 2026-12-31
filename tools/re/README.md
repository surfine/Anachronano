# nano 6 RetailOS (osos) 靜態逆向工具

重現步驟的筆記（`RE-NANO6-RETAILOS-2026-12-13.md`）只留在本機，未隨倉庫發布。

- `wrap_elf.py`：把剝除 0x800 IMG1 標頭的 osos payload 包成 ELF(ARM, base 0x08000000)，供 Ghidra/REA 載入。
- `ExportOsos.py`：Ghidra headless postScript，匯出 functions.json / strings.json(+xrefs)。

產物（大檔）在 build/nano6-exp/re/（gitignore），不入庫。
