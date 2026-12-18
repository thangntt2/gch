PREFIX_APP ?= $(HOME)/Applications
BIN_DIR    ?= $(HOME)/.local/bin
CONFIG_DIR ?= $(HOME)/.config/gch

.PHONY: build test app pkg run install examples clean

build:
	swift build --disable-sandbox

test:
	swift test --disable-sandbox

app:
	scripts/bundle.sh release

# Installer package: build/gch-<version>.pkg (GCH_VERSION=x.y.z make pkg)
pkg:
	scripts/package.sh

# Run the bundled app in the foreground (logs to the terminal).
run: app
	build/gch.app/Contents/MacOS/gch app

# Installs the app and links the `gch` CLI (same binary) into $(BIN_DIR).
install: app examples
	mkdir -p "$(PREFIX_APP)" "$(BIN_DIR)"
	rm -rf "$(PREFIX_APP)/gch.app"
	cp -R build/gch.app "$(PREFIX_APP)/gch.app"
	ln -sf "$(PREFIX_APP)/gch.app/Contents/MacOS/gch" "$(BIN_DIR)/gch"
	@echo "installed $(PREFIX_APP)/gch.app and $(BIN_DIR)/gch — try: gch status"

# Copy example transforms/scripts next to the config (never overwrites).
examples:
	mkdir -p "$(CONFIG_DIR)/transforms"
	cp -n examples/transforms/*.jq "$(CONFIG_DIR)/transforms/" 2>/dev/null || true
	mkdir -p "$(CONFIG_DIR)/scripts"
	cp -n examples/scripts/*.sh "$(CONFIG_DIR)/scripts/" 2>/dev/null || true

clean:
	rm -rf .build build
