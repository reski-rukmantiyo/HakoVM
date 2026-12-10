BIN := .build/release/hako

.PHONY: build sign test redteam bench install clean kernel
build:
	swift build -c release --product hako
	$(MAKE) sign

sign:
	codesign --force --sign - --timestamp=none --entitlements=signing/vz.entitlements $(BIN)

test:
	swift test
	python3 hooks/test_hook.py

# Needs a Mac that can boot VMs and a `py-deps` commit; see the script header.
redteam: build
	HAKO_BIN=$(CURDIR)/$(BIN) scripts/redteam.sh

clean:
	rm -rf .build

bench: build
	.build/release/hako bench --execs 20

install: build
	mkdir -p $(HOME)/.local/bin
	install -m 755 $(BIN) $(HOME)/.local/bin/hako
	codesign --force --sign - --timestamp=none --entitlements=signing/vz.entitlements $(HOME)/.local/bin/hako
	@echo "installed to $(HOME)/.local/bin/hako"

# Guest kernel, built in a Linux container (Docker or Apple's `container`).
# Output: kernel/dist/vmlinux-arm64. See kernel/README.md.
KRUN ?= $(shell command -v docker || command -v container)
kernel:
	$(KRUN) run --rm --cpus 8 --memory 8g -v $(CURDIR):/src -w /src ubuntu:24.04 bash -c '\
	  apt-get update -q && apt-get install -y -q --no-install-recommends bc bison flex gcc make libc6-dev \
	    libelf-dev libssl-dev dwarves cpio python3 xz-utils gnupg curl ca-certificates dirmngr >/dev/null && \
	  kernel/build.sh kernel/dist'
