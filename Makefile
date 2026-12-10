# Builds Beacon.app with the command-line toolchain; no Xcode project needed.
APP     := build/Beacon.app
BIN     := $(APP)/Contents/MacOS/Beacon
SOURCES := $(wildcard Beacon/*.swift)
ARCH    := $(shell uname -m)
# macOS ties the Accessibility and folder-access grants to the code signature.
# An ad-hoc signature ("-") changes on every build, so those grants have to be
# given again after each rebuild; a real identity keeps them. If the keychain
# holds an "Apple Development" identity it is used automatically, otherwise
# the build falls back to ad-hoc. To choose one yourself:
#   make install SIGN="Apple Development: ..."
SIGN    ?= $(or $(shell security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development[^"]*\)".*/\1/p' | head -1),-)

.PHONY: build run install icon test clean

build: $(BIN)

$(BIN): $(SOURCES) Beacon/Info.plist Beacon/AppIcon.icns
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	swiftc -O -wmo -parse-as-library -swift-version 6 \
		-target $(ARCH)-apple-macos14.0 $(SOURCES) -o $(BIN)
	cp Beacon/Info.plist $(APP)/Contents/Info.plist
	cp Beacon/AppIcon.icns $(APP)/Contents/Resources/AppIcon.icns
	codesign --force --sign "$(SIGN)" $(APP)

# Regenerates Beacon/AppIcon.icns. With no argument it draws the built-in
# design; to use your own square PNG (1024x1024 is best):
#   make icon SRC=path/to/artwork.png
icon:
	rm -rf build/AppIcon.iconset
	swift tools/make-icon.swift build/AppIcon.iconset $(SRC)
	iconutil -c icns build/AppIcon.iconset -o Beacon/AppIcon.icns

# Builds a copy with the self-test compiled in and drives the launcher with
# synthetic key presses (sent inside the process; no permissions needed).
# The panel flashes on screen for about a second.
test:
	mkdir -p build/test
	swiftc -O -D SELFTEST -parse-as-library -swift-version 6 \
		-target $(ARCH)-apple-macos14.0 $(SOURCES) tools/SelfTest.swift -o build/test/Beacon
	build/test/Beacon --selftest -doubleTapKey off

run: build
	open $(APP)

install: build
	rm -rf /Applications/Beacon.app
	cp -R $(APP) /Applications/Beacon.app

clean:
	rm -rf build
