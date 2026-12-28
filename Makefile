define n


endef

.EXPORT_ALL_VARIABLES:

NAME=StartupFolder
BETA=
DELTAS=5

ifeq (, $(VERSION))
VERSION=$(shell rg -o --no-filename 'MARKETING_VERSION = ([^;]+).+' -r '$$1' *.xcodeproj/project.pbxproj | head -1 | sd 'b\d+' '')
endif

ifneq (, $(BETA))
FULL_VERSION:=$(VERSION)b$(BETA)
else
FULL_VERSION:=$(VERSION)
endif

RELEASE_NOTES_FILES := $(wildcard ReleaseNotes/*.md)
# Browsers keep release.css for about 12 days, so pages link it with a hash of the live copy and
# load a new stylesheet as soon as they are rebuilt.
RELEASE_CSS_URL := https://files.lowtechguys.com/release.css
RELEASE_CSS = $(RELEASE_CSS_URL)?v=$(shell curl -fsS $(RELEASE_CSS_URL) | md5 -q | cut -c1-8)
ENV=Release
# Sparkle's generate_appcast ships as an SPM binary artifact, not on PATH. Resolve
# the newest one from the resolved SwiftPM artifacts, falling back to PATH.
GENERATE_APPCAST=$(or $(shell ls -t $$HOME/Library/Developer/Xcode/DerivedData/$(NAME)-*/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast 2>/dev/null | head -1),generate_appcast)
# The Sparkle signing key comes from 1Password on stdin. Each Sparkle update ships a new generate_appcast
# that the keychain item does not trust, and its password prompt blocks an unattended release.
SPARKLE_KEY=Scripts/op-env.sh op read -n "op://Agent/Sparkle ed25519 update key/credential"

.PHONY: build dmg upload upload-dmgs upload-deltas upload-notes release setversion appcast

print-%  : ; @echo $* = $($*)

build: SHELL=fish
build:
	make-app --build --devid --dmg -s $(NAME) -c Release --version $(FULL_VERSION)
	xcp /tmp/apps/$(NAME)-$(FULL_VERSION).dmg Releases/

dmg: SHELL=fish
dmg:
	make-app --dmg -s $(NAME) -c Release --version $(FULL_VERSION) /tmp/apps/$(NAME).app
	xcp /tmp/apps/$(NAME)-$(FULL_VERSION).dmg Releases/

# Each upload opens its own SSH connection instead of joining a shared one, which can be stale
# or busy with forwarded traffic, and gives up when the server stops answering instead of
# hanging. DMGs and deltas are compressed already, so only the text files are compressed.
UPLOAD_SSH=ssh -o ControlMaster=no -o ControlPath=none -o ClearAllForwardings=yes -o Compression=no -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4
UPLOAD_RSYNC=rsync -a --partial-dir=.rsync-partial -e "$(UPLOAD_SSH)"

# The DMGs, the deltas and the notes go up in parallel, the appcast last so it never points
# at a file that isn't there yet. StartupFolder.dmg is the same file as the release DMG, so the
# server links it instead of receiving it twice.
upload:
	$(MAKE) -j3 upload-dmgs upload-deltas upload-notes
ifeq (, $(BETA))
	$(UPLOAD_SSH) hetzner 'cd /static/lowtechguys/releases && ln -f $(NAME)-$(VERSION).dmg .$(NAME).dmg && mv -f .$(NAME).dmg $(NAME).dmg'
endif
	$(UPLOAD_RSYNC) -vz Releases/appcast.xml hetzner:/static/lowtechguys/startupfolder/
	cfcli -d lowtechguys.com purge

upload-dmgs:
	$(UPLOAD_RSYNC) --progress $(filter-out Releases/$(NAME).dmg,$(wildcard Releases/*.dmg)) hetzner:/static/lowtechguys/releases/
upload-deltas:
	$(if $(wildcard Releases/*.delta),$(UPLOAD_RSYNC) -v $(wildcard Releases/*.delta) hetzner:/static/lowtechguys/releases/)
upload-notes:
	$(UPLOAD_RSYNC) -vz Releases/*.html hetzner:/static/lowtechguys/ReleaseNotes/

release:
	gh release create v$(VERSION) -F ReleaseNotes/$(VERSION).md "Releases/$(NAME)-$(VERSION).dmg#$(NAME).dmg"
	git fetch --tags

appcast: Releases/$(NAME)-$(FULL_VERSION).html
	rm Releases/$(NAME).dmg || true
ifneq (, $(BETA))
	rm Releases/$(NAME)$(FULL_VERSION)*.delta >/dev/null 2>/dev/null || true
	$(SPARKLE_KEY) | $(GENERATE_APPCAST) --ed-key-file - --channel beta --maximum-versions 10 --maximum-deltas $(DELTAS) --link "https://lowtechguys.com/startupfolder" --full-release-notes-url "https://github.com/FuzzyIdeas/$(NAME)/releases" --release-notes-url-prefix https://files.lowtechguys.com/ReleaseNotes/ --download-url-prefix "https://files.lowtechguys.com/releases/" -o Releases/appcast.xml Releases
else
	rm Releases/$(NAME)$(FULL_VERSION)*.delta >/dev/null 2>/dev/null || true
	rm Releases/$(NAME)-*b*.dmg >/dev/null 2>/dev/null || true
	rm Releases/$(NAME)*b*.delta >/dev/null 2>/dev/null || true
	$(SPARKLE_KEY) | $(GENERATE_APPCAST) --ed-key-file - --maximum-versions 10 --maximum-deltas $(DELTAS) --link "https://lowtechguys.com/startupfolder" --full-release-notes-url "https://github.com/FuzzyIdeas/$(NAME)/releases" --release-notes-url-prefix https://files.lowtechguys.com/ReleaseNotes/ --download-url-prefix "https://files.lowtechguys.com/releases/" -o Releases/appcast.xml Releases
	cp Releases/$(NAME)-$(FULL_VERSION).dmg Releases/$(NAME).dmg
endif


setversion: OLD_VERSION=$(shell rg -o --no-filename 'MARKETING_VERSION = ([^;]+).+' -r '$$1' *.xcodeproj/project.pbxproj | head -1)
setversion: SHELL=fish
setversion:
ifneq (, $(FULL_VERSION))
	sdfk '((?:CURRENT_PROJECT|MARKETING)_VERSION) = $(OLD_VERSION);' '$$1 = $(FULL_VERSION);'
endif

# Slash-separated older versions to append to this release's HTML notes,
# each under a "## From v<version>" heading (e.g. INCLUDE_RELEASES=1.1.5/1.2.0).
INCLUDE_RELEASES=

Releases/$(NAME)-%.html: ReleaseNotes/$(VERSION)*.md
	@echo Compiling $^ to $@
ifneq (, $(BETA))
	{ cat $(shell ls -t ReleaseNotes/$(VERSION)*.md); for v in $(subst /, ,$(INCLUDE_RELEASES)); do echo; echo "## From v$$v"; echo; cat "ReleaseNotes/$$v.md"; done; } | pandoc -f gfm --section-divs -o $@ --standalone --metadata title="$(NAME) $(FULL_VERSION) - Release Notes" --css "$(RELEASE_CSS)"
else
	{ cat ReleaseNotes/$(VERSION).md; for v in $(subst /, ,$(INCLUDE_RELEASES)); do echo; echo "## From v$$v"; echo; cat "ReleaseNotes/$$v.md"; done; } | pandoc -f gfm --section-divs -o $@ --standalone --metadata title="$(NAME) $(FULL_VERSION) - Release Notes" --css "$(RELEASE_CSS)"
endif

.PHONY: hooks
hooks:
	@ln -sf "$(CURDIR)/.pre-commit.sh" .git/hooks/pre-commit && echo "pre-commit hook installed -> .pre-commit.sh"
