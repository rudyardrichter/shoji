PREFIX ?= /usr/local
BINDIR := $(PREFIX)/bin
CONFIG_DIR := $(HOME)/.config/shoji
CONFIG := $(CONFIG_DIR)/config
RELEASE_BIN := .build/release/shoji
# A separate directory, because `-enable-testing` would rebuild the release shoji.
DEV_BUILD_DIR := .build/dev
DEV_BIN := $(DEV_BUILD_DIR)/release/dev

.PHONY: all build release dev-release run trace profile bench test profile-test check config install uninstall setup clean

all: build

## build: debug build
build:
	swift build

## release: optimized build of shoji
release:
	swift build -c release --product shoji

## dev-release: optimized build of the dev tool
dev-release:
	swift build -c release --product dev --scratch-path $(DEV_BUILD_DIR) -Xswiftc -enable-testing

## run: debug build and launch in the foreground (ctrl-c to quit)
run: build
	.build/debug/shoji

## trace: launch with verbose debug tracing, teeing the log to /tmp/shoji.log
trace: build
	.build/debug/shoji --debug 2>&1 | tee /tmp/shoji.log

## profile: release build, launch with per-command timing (ctrl-T for the report), log to /tmp/shoji-profile.log
profile: release
	.build/release/shoji --profile 2>&1 | tee /tmp/shoji-profile.log

## bench: measure raw window-system call costs per app (quit shoji first to include the visible ones)
bench: dev-release
	$(DEV_BIN) bench

## test: run the self-test; SUBJECTS="resize sessions" only runs those
test: build
	.build/debug/dev selftest $(SUBJECTS)

## profile-test: time shoji's own logic on the simulated window system
profile-test: dev-release
	SHOJI_PROFILE=1 $(DEV_BIN) selftest $(SUBJECTS)

## check: validate your config (falls back to config.example if none installed)
check: build
	@if [ -f "$(CONFIG)" ]; then \
		.build/debug/shoji --check -c "$(CONFIG)"; \
	else \
		echo "no $(CONFIG); checking config.example"; \
		.build/debug/shoji --check -c config.example; \
	fi

## config: install config.example to ~/.config/shoji/config (never overwrites)
config:
	@mkdir -p "$(CONFIG_DIR)"
	@if [ -f "$(CONFIG)" ]; then \
		echo "$(CONFIG) already exists, leaving it alone"; \
	else \
		cp config.example "$(CONFIG)"; \
		echo "installed $(CONFIG)"; \
	fi

## install: release build + copy binary to $(BINDIR) (may require sudo)
install: release
	install -d "$(BINDIR)"
	install "$(RELEASE_BIN)" "$(BINDIR)/shoji"
	@echo "installed $(BINDIR)/shoji"
	@echo "note: macOS ties the Accessibility grant to the binary; re-grant after reinstalling"

## uninstall: remove the installed binary (config is left in place)
uninstall:
	rm -f "$(BINDIR)/shoji"

## setup: install the binary and the config
setup: config install
	@echo
	@echo "done. start it with: shoji"
	@echo "grant Accessibility on first launch (System Settings > Privacy & Security > Accessibility)"

## clean: remove build artifacts
clean:
	swift package clean
	rm -rf .build

help:
	@grep -E '^## ' Makefile | sed 's/^## /  make /'
