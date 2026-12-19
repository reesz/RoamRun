APP_NAME = RoamRun
BUNDLE = $(APP_NAME).app
BINARY = .build/release/$(APP_NAME)
VERSION = $(shell /usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Info.plist)
DMG = $(APP_NAME)-$(VERSION).dmg

# Distribution: make dmg SIGN_ID="Developer ID Application: Name (TEAMID)" NOTARY_PROFILE=<profile>
# (profile from: xcrun notarytool store-credentials <profile>). Defaults to ad-hoc, no notarization.
# A build to run here (not a dmg) is signed with an Apple Development certificate when the
# keychain holds one: device control keeps a key in the Keychain, which asks about an ad-hoc
# build anew after every rebuild — and about a build signed with another certificate.
ifeq ($(origin SIGN_ID),undefined)
ifeq ($(filter dmg release-dmg,$(MAKECMDGOALS)),)
SIGN_ID := $(or $(shell security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -1),-)
# One found here, not asked for: where it can't sign (no screen to allow its key on), ad hoc does.
SIGN_FOUND := $(filter-out -,$(firstword $(SIGN_ID)))
endif
endif
SIGN_ID ?= -
NOTARY_PROFILE ?=
SIGN_FLAGS = --force --options runtime $(if $(filter -,$(SIGN_ID))$(findstring Apple Development,$(SIGN_ID)),,--timestamp)

.PHONY: all build app run dmg release-dmg release-lib icon install-cli test clean device-lib device-probe licenses audit roamrunctl-archives lint-ja page-check format

all: app

# xcrun pins Xcode's toolchain and its macOS SDK, the one `app` stamps; a swiftly `swift`
# first in PATH breaks the build.
# SNAPSHOT=1 compiles in the MB_SNAPSHOT screenshot mode (dev only; never in a dmg).
build: device-lib
	xcrun --sdk macosx swift build -c release $(if $(SNAPSHOT),-Xswiftc -DSNAPSHOT)

app: build
	rm -rf $(BUNDLE)
	mkdir -p $(BUNDLE)/Contents/MacOS
	# SwiftPM records the deployment target (13.0) as the SDK version, which
	# makes macOS run the app in compatibility mode — no Liquid Glass. Stamp
	# the real SDK version; the minimum OS stays 13.0.
	sdk=$$(xcrun --sdk macosx --show-sdk-version) && [ -n "$$sdk" ] \
		|| { echo "couldn't read the macOS SDK version (xcrun --sdk macosx --show-sdk-version)" >&2; exit 1; }; \
	xcrun vtool -set-build-version macos 13.0 $$sdk -replace \
		-output $(BUNDLE)/Contents/MacOS/$(APP_NAME) $(BINARY)
	cp Info.plist $(BUNDLE)/Contents/Info.plist
	mkdir -p $(BUNDLE)/Contents/Resources
	cp Resources/AppIcon.icns Resources/deploy-ios-bridge $(BUNDLE)/Contents/Resources/
	cp skills/roamrun/SKILL.md $(BUNDLE)/Contents/Resources/roamrun-skill.md
	cp THIRD-PARTY-LICENSES.txt $(BUNDLE)/Contents/Resources/
	codesign -s "$(SIGN_ID)" $(SIGN_FLAGS) $(BUNDLE) $(if $(SIGN_FOUND),|| { echo "couldn't sign with $(SIGN_ID): signing ad hoc"; codesign -s - --force --options runtime $(BUNDLE); })
	@echo "Built $(BUNDLE)"

# Pure logic only (parsers, ownership rules); the bridge itself needs a real iPhone.
# The Japanese documents through textlint (scripts/lint-ja.sh says what it sees and what it can't).
lint-ja:
	scripts/lint-ja.sh

# view's page in a headless Chromium, its server and decoder made up (scripts/page-check.sh says what it installs).
page-check:
	scripts/page-check.sh

# The Swift sources through SwiftFormat (.swiftformat says how), for development: CI doesn't run it.
# The version is pinned and fetched into .build once, checked against its SHA-256.
SWIFTFORMAT_VERSION = 0.64.0
SWIFTFORMAT_SHA256 = 95ea62625d0b898a7af870293311ae6f09e4a3147ecd900593687e4b9ab2fd98
SWIFTFORMAT = .build/swiftformat-$(SWIFTFORMAT_VERSION)/swiftformat
$(SWIFTFORMAT):
	mkdir -p $(@D)
	curl -sSfL -o $(@D)/swiftformat.zip https://github.com/nicklockwood/SwiftFormat/releases/download/$(SWIFTFORMAT_VERSION)/swiftformat.zip
	echo "$(SWIFTFORMAT_SHA256)  $(@D)/swiftformat.zip" | shasum -a 256 -c -
	unzip -oq $(@D)/swiftformat.zip -d $(@D) && rm $(@D)/swiftformat.zip

format: $(SWIFTFORMAT)
	# Closure bodies first: once wrap has broken a long closure at its arguments, they aren't split.
	$(SWIFTFORMAT) . --rules wrapClosureBodies,indent,trailingSpace
	$(SWIFTFORMAT) .

test: device-lib
	cd Rust/RoamRunDevice && $(CARGO) test --locked --target-dir $(CURDIR)/.build/device
	xcrun swift test

# Device control: RoamRun's own Rust library over idevice (pinned in its Cargo.toml and
# Cargo.lock), for macOS. Needs Rust 1.88+: with rustup, the one rust-toolchain.toml there
# names is fetched and used, whichever cargo is first in PATH (Homebrew's doesn't read that file);
# without, that cargo. CARGO= picks another.
RUST = $(shell sed -n 's/^channel = "\(.*\)"/\1/p' Rust/RoamRunDevice/rust-toolchain.toml)
RUSTUP_CARGO = rustup run --install $(RUST) cargo
CARGO ?= $(if $(shell command -v rustup),$(RUSTUP_CARGO),cargo)
device-lib:
	# The C objects idevice's crypto brings get the app's deployment target; setting
	# MACOSX_DEPLOYMENT_TARGET instead also reaches the proc-macro dylibs, which then don't load.
	cd Rust/RoamRunDevice && CFLAGS_aarch64_apple_darwin="-mmacosx-version-min=13.0" \
		$(CARGO) build --release --locked --target-dir $(CURDIR)/.build/device
	# SwiftPM's older build system (Xcode 26's) doesn't link again for a changed library alone:
	# what an older one was linked into is removed, so that it is. By its time, not newer-than:
	# cargo puts an older build back with its own time.
	@now=$$(/usr/bin/stat -f %Fm .build/device/release/libroamrun_device.a); \
	if [ "$$now" != "$$(cat .build/device/linked 2>/dev/null)" ]; then \
		rm -rf .build/*/debug/RoamRun .build/*/release/RoamRun .build/*/debug/DeviceProbe .build/*/release/DeviceProbe \
			.build/*/debug/RoamRunPackageTests.xctest .build/*/release/RoamRunPackageTests.xctest; \
		echo "$$now" > .build/device/linked; \
	fi

# The licenses of the crates that library is built from, which the app carries: made anew
# whenever Cargo.lock changes (CI checks it is current).
licenses: device-lib
	cd Rust/RoamRunDevice && $(CARGO) metadata --format-version 1 --locked --filter-platform aarch64-apple-darwin \
		| $(CURDIR)/scripts/third-party-licenses.py > $(CURDIR)/THIRD-PARTY-LICENSES.txt
	# roamrunctl's, for every system it is built for: its archives carry this file.
	cd Rust/roamrunctl && $(CARGO) fetch --locked && $(CARGO) metadata --format-version 1 --locked \
		| $(CURDIR)/scripts/third-party-licenses.py roamrunctl > THIRD-PARTY-LICENSES.txt

# The crates both Cargo.lock files pin, against the published advisories (asks api.osv.dev).
audit:
	scripts/audit-crates.py

# Links it into a Swift executable. With no arguments it only says what it is; with
# <device ip> <RemotePairing port> <pairing file> it verifies the pairing, opens a tunnel
# and lists the services device control needs. No input is sent to the device.
device-probe: device-lib
	xcrun swift run -c release DeviceProbe $(ARGS)

run: app
	open $(BUNDLE)

dmg: app
	@if [ -n "$(SNAPSHOT)" ]; then echo "SNAPSHOT builds are for development only"; exit 1; fi
	@if [ -n "$(NOTARY_PROFILE)" ] && [ "$(SIGN_ID)" = "-" ]; then echo "NOTARY_PROFILE needs SIGN_ID (a Developer ID Application identity)"; exit 1; fi
ifneq ($(NOTARY_PROFILE),)
	# The app gets its own ticket too: a Homebrew install never opens the dmg, and
	# a stapled app passes Gatekeeper even offline.
	ditto -c -k --keepParent $(BUNDLE) $(APP_NAME)-notarize.zip
	xcrun notarytool submit $(APP_NAME)-notarize.zip --keychain-profile $(NOTARY_PROFILE) --wait
	rm -f $(APP_NAME)-notarize.zip
	xcrun stapler staple $(BUNDLE)
endif
	rm -rf dmg-root $(DMG)
	mkdir dmg-root
	cp -R $(BUNDLE) dmg-root/
	ln -s /Applications dmg-root/Applications
	hdiutil create -volname $(APP_NAME) -srcfolder dmg-root -ov -format UDZO $(DMG)
	rm -rf dmg-root
ifneq ($(SIGN_ID),-)
	codesign -s "$(SIGN_ID)" --timestamp $(DMG)
endif
ifneq ($(NOTARY_PROFILE),)
	xcrun notarytool submit $(DMG) --keychain-profile $(NOTARY_PROFILE) --wait
	xcrun stapler staple $(DMG)
endif
	@echo "Built $(DMG)"

# A release: always Developer ID signed and notarized, or it fails. `make dmg` alone
# stays the ad-hoc developer build. The short name works while the keychain holds one
# Developer ID Application identity; else pass RELEASE_SIGN_ID with the full name.
RELEASE_SIGN_ID ?= Developer ID Application
RELEASE_NOTARY_PROFILE ?= roamrun-notary
# Built under a -pending name; the release name appears only once every check passed.
PENDING_DMG = $(APP_NAME)-$(VERSION)-pending.dmg
# A release's is that Rust, as in CI, and nothing else: what was built says which it came from
# (RUSTC can be set to another).
release-lib:
	$(MAKE) device-lib CARGO="$(RUSTUP_CARGO)"
	@want=$$(rustup run --install $(RUST) rustc -vV | sed -n 's/^commit-hash: //p'); \
	built=$$(strings -a .build/device/release/libroamrun_device.a | grep -oE 'rustc/[0-9a-f]{40}' | cut -d/ -f2 | sort -u); \
	[ -n "$$want" ] && [ "$$built" = "$$want" ] || { \
		echo "the device library isn't built by Rust $(RUST) alone (wanted $$want, found: $$built)"; exit 1; }
# The tag must name the commit the dmg is built from (AGENTS.md), so it needs git to say which.
release-dmg:
	@git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { \
		echo "not a git checkout — release from a fresh clone (AGENTS.md)"; exit 1; }
	@if [ -n "$$(git status --porcelain)" ]; then \
		echo "working tree has uncommitted changes — release from a fresh clone (AGENTS.md)"; exit 1; fi
	@t=$$(git rev-parse -q --verify "refs/tags/v$(VERSION)^{commit}"); \
	if [ -n "$$t" ] && [ "$$t" != "$$(git rev-parse HEAD)" ]; then \
		echo "tag v$(VERSION) is on $$t, not on HEAD — check out that commit or bump the version"; exit 1; fi
	rm -f $(DMG) $(PENDING_DMG)
	$(MAKE) release-lib
	$(MAKE) dmg CARGO="$(RUSTUP_CARGO)" DMG="$(PENDING_DMG)" SIGN_ID="$(RELEASE_SIGN_ID)" NOTARY_PROFILE="$(RELEASE_NOTARY_PROFILE)"
	xcrun stapler validate $(BUNDLE)
	xcrun stapler validate $(PENDING_DMG)
	spctl -a -vv -t exec $(BUNDLE) 2>&1 | grep -q "source=Notarized Developer ID"
	mv $(PENDING_DMG) $(DMG)
	@echo "Release $(DMG) is signed, notarized and stapled, built from $$(git rev-parse HEAD) (gh release create --target)"

# Whether this release branch can go into main (AGENTS.md): pushed as it is here, main in it, a version
# and a build number above main's, not out yet, and no pull request left open into it (GitHub would
# point those at main). Prints the merge, of this very commit.
.PHONY: release-ready
PLIST_OF = git show $(1):Info.plist | plutil -extract $(2) raw -
release-ready:
	@git fetch -q origin +refs/heads/main:refs/remotes/origin/main +refs/heads/release/$(VERSION):refs/remotes/origin/release/$(VERSION) \
		|| { echo "couldn't fetch main and release/$(VERSION) (the version in Info.plist here)"; exit 1; }
	@[ "$$(git rev-parse HEAD)" = "$$(git rev-parse origin/release/$(VERSION))" ] && [ -z "$$(git status --porcelain -uno)" ] \
		|| { echo "what is checked out isn't release/$(VERSION) as it is on GitHub"; exit 1; }
	@git merge-base --is-ancestor origin/main HEAD \
		|| { echo "main isn't in release/$(VERSION): merge it in, and check again what it touches"; exit 1; }
	@tag=$$(git ls-remote origin refs/tags/v$(VERSION)) && [ -z "$$tag" ] || { echo "v$(VERSION) is out"; exit 1; }
	@main=$$($(call PLIST_OF,origin/main,CFBundleShortVersionString)) && [ -n "$$main" ] \
		&& [ "$$(printf '%s\n' "$$main" "$(VERSION)" | sort -V | tail -1)" = "$(VERSION)" ] \
		|| { echo "main is at $$main already, and release/$(VERSION) has that in it"; exit 1; }
	@here=$$($(call PLIST_OF,HEAD,CFBundleVersion)) && main=$$($(call PLIST_OF,origin/main,CFBundleVersion)) && [ "$$here" -gt "$$main" ] \
		|| { echo "CFBundleVersion $$here must be above main's, $$main"; exit 1; }
	@open=$$(gh pr list --base release/$(VERSION) --json number --jq '.[].number') && [ -z "$$open" ] \
		|| { echo "pull requests open into release/$(VERSION), or gh didn't answer:" $$open; exit 1; }
	@echo "release/$(VERSION) can go into main, once CI has passed:"
	@echo "gh pr ready release/$(VERSION); gh pr merge release/$(VERSION) --merge --match-head-commit $$(git rev-parse HEAD)"

# roamrunctl's archives for a release: the ones CI built from this very commit (Linux, Windows,
# macOS), and their checksums. Only a push to main's run: a pull request's builds its merge with the base,
# not this commit, and the weekly one none. CI keeps them 14 days: after that, run the commit's CI again.
roamrunctl-archives:
	@run=$$(gh run list --workflow CI --branch main --commit $$(git rev-parse HEAD) --event push --status success --json databaseId --jq '.[0].databaseId // empty'); \
	[ -n "$$run" ] || { echo "no CI run of a push to main has passed for $$(git rev-parse HEAD) yet (a release is built from a commit on main)"; exit 1; }; \
	rm -rf roamrunctl-dist && gh run download $$run --pattern 'roamrunctl-*' --dir roamrunctl-dist
	cd roamrunctl-dist && for d in */; do mv "$$d"* . && rmdir "$$d"; done \
		&& ls roamrunctl-linux-x86_64.tar.gz roamrunctl-linux-aarch64.tar.gz roamrunctl-windows-x86_64.zip roamrunctl-windows-aarch64.zip \
			roamrunctl-macos-aarch64.tar.gz roamrunctl-macos-x86_64.tar.gz >/dev/null \
		&& shasum -a 256 roamrunctl-*.tar.gz roamrunctl-*.zip > roamrunctl-SHA256SUMS
	@ls roamrunctl-dist; echo "These go into the release with the dmg: gh release create v$(VERSION) RoamRun-$(VERSION).dmg roamrunctl-dist/* …"

# `roamrun` on PATH, pointing into the app bundle (one binary for app + CLI).
BINDIR ?= /usr/local/bin
install-cli: app
	@t="$(BINDIR)/roamrun"; \
	if { [ -e "$$t" ] || [ -L "$$t" ]; } && ! { [ -L "$$t" ] && readlink "$$t" | grep -q '/RoamRun$$'; }; then \
		echo "$$t exists and is not a RoamRun link — not touching it"; exit 1; fi
	@[ -d "$(BINDIR)" ] || { echo "$(BINDIR) doesn't exist — create it (sudo mkdir -p $(BINDIR)) or pass BINDIR=$$HOME/bin"; exit 1; }
	ln -sfh "$(CURDIR)/$(BUNDLE)/Contents/MacOS/$(APP_NAME)" "$(BINDIR)/roamrun"
	@echo "Installed $(BINDIR)/roamrun"

# Regenerate Resources/AppIcon.icns from scripts/make-icon.swift.
icon:
	rm -rf .build/AppIcon.iconset
	xcrun swift scripts/make-icon.swift .build/AppIcon.iconset
	iconutil -c icns .build/AppIcon.iconset -o Resources/AppIcon.icns
	mkdir -p docs
	cp .build/AppIcon.iconset/icon_256x256@2x.png docs/images/icon.png

clean:
	rm -rf .build $(BUNDLE) dmg-root $(APP_NAME)-*.dmg $(APP_NAME)-notarize.zip
