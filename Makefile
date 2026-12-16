# Temperature & Fan App - spec section 10:
#
#   make          zig build + swift build + assemble .app + ad-hoc codesign
#   make test     Zig unit tests
#   make probe    milestone M0: sensor-probe CLI (verifies the SMC keys)
#   make run      build, then run with synthetic sensors (THERMO_MOCK=1,
#                 writes history-mock.sqlite - never the real history)
#   make clean    remove every build product
#
# CONFIG=debug builds a debug Swift package (default is release).
# The Zig core defaults to ReleaseSafe; ZIG_FLAGS=-Doptimize=Debug builds a
# debug core, and ZIG=/path/to/zig selects another compiler.

ZIG       ?= zig
ZIG_FLAGS ?=
APP       := ThermoMonitor
CONFIG    ?= release
BUNDLE    := dist/$(APP).app
SWIFT_BIN := $(shell swift build --package-path app -c $(CONFIG) --show-bin-path)

.PHONY: all core app bundle test probe run clean

all: bundle

# Zig builds incrementally, so always invoke it: this way a changed ZIG or
# ZIG_FLAGS is not hidden by a stale timestamp on libcore.a.
core:
	$(ZIG) build $(ZIG_FLAGS)

# The Swift package imports its own copy of the C ABI header; keep it in sync.
app/Sources/CCore/include/core.h: core/include/core.h
	cp core/include/core.h app/Sources/CCore/include/core.h

app: core app/Sources/CCore/include/core.h
	swift build --package-path app -c $(CONFIG)

bundle: app
	rm -rf "$(BUNDLE)"
	mkdir -p "$(BUNDLE)/Contents/MacOS"
	cp "$(SWIFT_BIN)/$(APP)" "$(BUNDLE)/Contents/MacOS/$(APP)"
	cp app/Info.plist "$(BUNDLE)/Contents/Info.plist"
	printf 'APPL????' > "$(BUNDLE)/Contents/PkgInfo"
	codesign --force --sign - "$(BUNDLE)"
	@echo "Built $(BUNDLE) (ad-hoc signed)"

test:
	$(ZIG) build $(ZIG_FLAGS) test

probe:
	$(ZIG) build $(ZIG_FLAGS) probe

# Runs in the menu bar only (LSUIElement): no Dock icon, Quit from the
# status item's right-click menu.
run: bundle
	THERMO_MOCK=1 nohup "$(BUNDLE)/Contents/MacOS/$(APP)" >/dev/null 2>&1 &

clean:
	rm -rf zig-out .zig-cache app/.build dist
