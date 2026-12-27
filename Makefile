.PHONY: build release test run check app install cert sign clean

# Certificate used to sign builds; `make cert` creates it.
IDENTITY ?= briarWM-dev
APPDIR ?= /Applications

# Build the debug binary.
build:
	swift build

# Optimized build.
release:
	swift build -c release

# Run the unit tests (uses swift-testing; no Xcode required).
test:
	swift test

# Build and run in the foreground (Ctrl-C to stop).
run: build
	.build/debug/briarWM

# Validate a config file without launching the WM.
#   make check                       # checks ~/.config/briarWM/config.yaml
#   make check CONFIG=config.example.yaml
check: build
	.build/debug/briarWM --check-config $(CONFIG)

# Build .build/briarWM.app: release binary, icon, Info.plist, signature.
app:
	IDENTITY="$(IDENTITY)" scripts/build-app.sh

# Copy the app to /Applications (or APPDIR=~/Applications). Quit briarWM first.
install: app
	rm -rf "$(APPDIR)/briarWM.app"
	ditto .build/briarWM.app "$(APPDIR)/briarWM.app"
	@echo "installed $(APPDIR)/briarWM.app"

# One-time setup: create the self-signed certificate that `make app` and `make sign` use, so
# the Accessibility grant survives rebuilds.
cert:
	IDENTITY="$(IDENTITY)" scripts/make-cert.sh

# Sign the debug binary with that certificate, for people who run it with `make run`.
sign: build
	codesign --force --sign "$(IDENTITY)" .build/debug/briarWM
	@echo "signed; the Accessibility grant should now persist across rebuilds"

clean:
	swift package clean
	rm -rf .build
