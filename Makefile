# SPDX-License-Identifier: MIT
.PHONY: help doctor setup macos ios-se ios-27 touch4 test run-nano6 run-nano7 sync check-sync

help:
	@echo "Anachronano targets:"
	@echo "  make doctor       Check macOS/Xcode/Homebrew build prerequisites"
	@echo "  make setup        Interactive wizard: enter DFU, decrypt IPSW, build firmware folder"
	@echo "  make macos        Build macOS qemu-system-arm + Anachronano.app"
	@echo "  make ios-se       Build iOS 15–27 dual JIT+TCTI NanoOnSE.tipa (TrollStore) & NanoOnSE.ipa (LiveContainer/sideload)"
	@echo "  make ios-27       Build iOS 15–27 pure TCTI Anachronano-iOS27.ipa (LiveContainer/sideload) & .tipa (TrollStore)"
	@echo "  make touch4       Build iPod touch 4 (iOS 5.1 armv7) NanoOnTouch4.app"
	@echo "  make run-nano6    Launch iPod nano 6G on macOS"
	@echo "  make run-nano7    Launch iPod nano 7G on macOS"
	@echo "  make test         Run host unit tests"

doctor:
	@./anachronano doctor

setup:
	@./anachronano setup

macos:
	@./anachronano build macos

ios-se:
	@./anachronano build ios-se

ios-27:
	@./anachronano build ios-27 $(if $(UDID),--udid $(UDID),)

touch4:
	@./anachronano build touch4

run-nano6:
	@./anachronano run --model nano6

run-nano7:
	@./anachronano run --model nano7

test:
	@./anachronano test

sync:
	@python3 tools/sync-ecosystem.py

check-sync:
	@python3 tools/sync-ecosystem.py --check
