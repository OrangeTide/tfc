FPC = fpc
FPCFLAGS =

# Install location. Override with PREFIX=... on the make command line.
# On operating systems that support it, default to an XDG-style user path
# under $HOME/.local. Windows has no such convention, so use its
# per-user application data directory instead. Fall back to /usr/local.
ifeq ($(OS),Windows_NT)
    PREFIX ?= $(LOCALAPPDATA)/tfc
else
    UNAME_S := $(shell uname -s 2>/dev/null)
    ifneq ($(filter Linux Darwin FreeBSD NetBSD OpenBSD DragonFly GNU%,$(UNAME_S)),)
        PREFIX ?= $(HOME)/.local
    else
        PREFIX ?= /usr/local
    endif
endif

# DESTDIR supports staged installs for packaging.
DESTDIR ?=
BINDIR ?= $(PREFIX)/bin
DATADIR ?= $(PREFIX)/share/tfc
DOCDIR ?= $(PREFIX)/share/doc/tfc
APPDIR ?= $(PREFIX)/share/applications
ICONDIR ?= $(PREFIX)/share/icons/hicolor

INSTALL = install

# Install a freedesktop launcher and icon on Linux and the BSDs. macOS and
# Windows do not use .desktop files, so skip it there.
ifneq ($(filter Linux FreeBSD NetBSD OpenBSD DragonFly GNU%,$(UNAME_S)),)
    INSTALL_DESKTOP = install-desktop
    UNINSTALL_DESKTOP = uninstall-desktop
endif

# Optional baked-in Forth library. `make tfc LIB=yourlib.fth` amalgamates the
# file into the binary, compiled at startup after the prelude, so a rebundled
# tfc boots with those words. Plain `make tfc` builds a vanilla interpreter.
# userlib.inc is generated and gitignored: when no LIB is given the build writes
# an empty stub, so a fresh checkout needs no library and nothing generated is
# committed. Return to vanilla with `make clean` (which removes userlib.inc).
# A library line over 255 characters is truncated (ProcessLine takes a
# ShortString, as the prelude does); keep source lines within that.
LIB ?=

ifeq ($(strip $(LIB)),)
userlib.inc:
	@printf '%s\n' '{ No user library baked in; make LIB=yourlib.fth to add one }' ';' > $@
else
.PHONY: userlib.inc
userlib.inc:
	@sed -e 's/\r$$//' -e "s/'/''/g" -e "s/.*/BakeLine('&');/" '$(LIB)' > $@
	@echo "Baked $(LIB) into tfc."
endif

# The release version is kept in the VERSION file, the single source of truth.
# version.inc is a generated Pascal const included by tfc.pas; it is gitignored,
# so a fresh checkout regenerates it from VERSION and nothing generated is
# committed. Bump the release by editing VERSION. The language milestone (v1/v2)
# is separate and lives in tfc.pas.
version.inc: VERSION
	@printf "  TFC_RELEASE = '%s';\n" "$$(tr -d ' \t\r\n' < VERSION)" > $@

# The engine lives in the tfcengine unit; tfc.pas is the thin CLI front end.
# FPC compiles the used unit automatically. userlib.inc is included by the unit.
tfc: tfc.pas tfcengine.pas tfctypes.pas userlib.inc version.inc
	$(FPC) $(FPCFLAGS) tfc.pas

# tfcengine1 is the frozen v1 engine snapshot; tfc1.pas is its front end. It is
# kept buildable and tested while the live tfcengine evolves into the typed v2.
# It shares the generated userlib.inc and version.inc with tfc.
tfc1: tfc1.pas tfcengine1.pas userlib.inc version.inc
	$(FPC) $(FPCFLAGS) tfc1.pas

# The tfc v2 static type checker lives in the tfctypes unit; tctest is its
# standalone test driver. It has no dependency on the v1 engine.
tctest: tctest.pas tfctypes.pas
	$(FPC) $(FPCFLAGS) tctest.pas

# The v1 torture suite runs against the frozen tfc1; the v2 engine smoke test
# runs against the live tfc; the v2 type checker runs its own standalone driver.
# run.sh and run2.sh honor a TFC environment variable for the binary.
check: tfc tfc1 tctest
	@TFC=./tfc1 sh tests/run.sh
	@TFC=./tfc sh tests/run2.sh
	@TFC=./tfc sh tests/faults.sh
	@./tctest

# Baked-library path (make tfc LIB=...). Separate from check because it rebuilds
# tfc; it leaves a vanilla build when done.
check-bake:
	@sh tests/bake.sh

install: tfc $(INSTALL_DESKTOP)
	$(INSTALL) -d $(DESTDIR)$(BINDIR)
	$(INSTALL) -m 755 tfc $(DESTDIR)$(BINDIR)/tfc
	$(INSTALL) -d $(DESTDIR)$(DATADIR)
	$(INSTALL) -m 644 linalg.fth $(DESTDIR)$(DATADIR)/linalg.fth
	$(INSTALL) -d $(DESTDIR)$(DOCDIR)
	$(INSTALL) -m 644 tfc.md $(DESTDIR)$(DOCDIR)/tfc.md

# Launcher and icon for freedesktop (Linux/BSD) environments. The Exec line is
# rewritten to the installed binary so it works regardless of PATH or PREFIX.
install-desktop:
	$(INSTALL) -d $(DESTDIR)$(APPDIR)
	sed 's|^Exec=tfc|Exec=$(BINDIR)/tfc|' packaging/tfc.desktop \
	    > $(DESTDIR)$(APPDIR)/tfc.desktop
	chmod 644 $(DESTDIR)$(APPDIR)/tfc.desktop
	$(INSTALL) -d $(DESTDIR)$(ICONDIR)/scalable/apps
	$(INSTALL) -m 644 packaging/tfc.svg $(DESTDIR)$(ICONDIR)/scalable/apps/tfc.svg
	$(INSTALL) -d $(DESTDIR)$(ICONDIR)/256x256/apps
	$(INSTALL) -m 644 packaging/tfc.png $(DESTDIR)$(ICONDIR)/256x256/apps/tfc.png

uninstall: $(UNINSTALL_DESKTOP)
	rm -f $(DESTDIR)$(BINDIR)/tfc
	rm -f $(DESTDIR)$(DATADIR)/linalg.fth
	rm -f $(DESTDIR)$(DOCDIR)/tfc.md
	-rmdir $(DESTDIR)$(DATADIR) $(DESTDIR)$(DOCDIR)

uninstall-desktop:
	rm -f $(DESTDIR)$(APPDIR)/tfc.desktop
	rm -f $(DESTDIR)$(ICONDIR)/scalable/apps/tfc.svg
	rm -f $(DESTDIR)$(ICONDIR)/256x256/apps/tfc.png

# The raster icon and Windows .ico are generated from the SVG but committed to
# the repository, so a fresh checkout already has them. The SVG is an order-only
# prerequisite: these rules only run when the target file is missing, not when
# git gives the SVG a newer timestamp. Edit the SVG, then run `make regen-icons`
# (or delete the files) to rebuild. Needs ImageMagick (convert) and icoutils.
icons: packaging/tfc.png packaging/tfc.ico

packaging/tfc.png: | packaging/tfc.svg
	convert -background none packaging/tfc.svg -resize 256x256 $@

packaging/tfc.ico: | packaging/tfc.svg
	for s in 16 32 48 256; do \
	    convert -background none packaging/tfc.svg -resize $${s}x$${s} packaging/tmp-$$s.png; \
	done
	icotool -c -o $@ \
	    packaging/tmp-16.png packaging/tmp-32.png packaging/tmp-48.png packaging/tmp-256.png
	rm -f packaging/tmp-*.png

regen-icons:
	rm -f packaging/tfc.png packaging/tfc.ico
	$(MAKE) icons

clean:
	rm -f tfc tfc.o tfcengine.o tfcengine.ppu userlib.inc version.inc
	rm -f tctest tctest.o tfctypes.o tfctypes.ppu
	rm -f tfc1 tfc1.o tfcengine1.o tfcengine1.ppu

.PHONY: check clean install install-desktop uninstall uninstall-desktop icons regen-icons
