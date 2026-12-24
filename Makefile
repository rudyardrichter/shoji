PREFIX ?= /usr/local
BINDIR := $(PREFIX)/bin
CONFIG_DIR := $(HOME)/.config/shoji
CONFIG := $(CONFIG_DIR)/config
RELEASE_BIN := .build/release/shoji
# A separate directory, because `-enable-testing` would rebuild the release shoji.
DEV_BUILD_DIR := .build/dev
DEV_BIN := $(DEV_BUILD_DIR)/release/dev

APP_DIR ?= /Applications
APP := .build/Shoji.app
VERSION = $(shell /usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" app/Info.plist)
# The Developer ID certificate if there is one, or else an ad-hoc signature. macOS
# asks for Accessibility again after each rebuild with an ad-hoc signature.
SIGN_ID ?= $(or $(shell security find-identity -v -p codesigning | awk '/Developer ID Application/ {print $$2; exit}'),-)
# The name under which `xcrun notarytool store-credentials` saved your Apple login.
NOTARY_PROFILE ?= shoji

.PHONY: all build release dev-release run trace profile bench test profile-test check app dist config install install-cli uninstall setup clean help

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

# $(1) is the program, and $(2) is the extra options for codesign.
define bundle
	rm -rf "$(APP)"
	install -d "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	install "$(1)" "$(APP)/Contents/MacOS/shoji"
	install -m 644 app/Info.plist "$(APP)/Contents/Info.plist"
	install -m 644 app/Shoji.icns config.example LICENSE "$(APP)/Contents/Resources"
	codesign --force --sign "$(SIGN_ID)" $(2) "$(APP)"
endef

## app: build Shoji.app in .build
app: release
	$(call bundle,$(RELEASE_BIN),)

## dist: build, sign and notarize Shoji.app for Apple silicon and Intel, and zip it
dist:
	@test "$(SIGN_ID)" != "-" || { echo "make dist requires a Developer ID Application certificate"; exit 1; }
	swift build -c release --product shoji --arch arm64 --arch x86_64
	$(call bundle,.build/apple/Products/Release/shoji,--options runtime --timestamp)
	ditto -c -k --keepParent "$(APP)" .build/notarize.zip
	xcrun notarytool submit .build/notarize.zip --keychain-profile "$(NOTARY_PROFILE)" --wait
	xcrun stapler staple "$(APP)"
	rm -f .build/notarize.zip
	ditto -c -k --keepParent "$(APP)" ".build/Shoji-$(VERSION).zip"
	@echo "built .build/Shoji-$(VERSION).zip"

## install: build Shoji.app and copy it to $(APP_DIR)
install: app
	rm -rf "$(APP_DIR)/Shoji.app"
	ditto "$(APP)" "$(APP_DIR)/Shoji.app"
	@echo "installed $(APP_DIR)/Shoji.app"

## install-cli: link the `shoji` command in $(BINDIR) to the installed app (may require sudo)
install-cli:
	install -d "$(BINDIR)"
	ln -sf "$(APP_DIR)/Shoji.app/Contents/MacOS/shoji" "$(BINDIR)/shoji"
	@echo "linked $(BINDIR)/shoji"

## uninstall: remove the app and the command (config is left in place)
uninstall:
	rm -rf "$(APP_DIR)/Shoji.app"
	rm -f "$(BINDIR)/shoji"

## setup: install the app and the config
setup: config install
	@echo
	@echo "done. open Shoji from $(APP_DIR), then turn it on in"
	@echo "System Settings > Privacy & Security > Accessibility"

## clean: remove build artifacts
clean:
	swift package clean
	rm -rf .build

help:
	@grep -E '^## ' Makefile | sed 's/^## /  make /'
