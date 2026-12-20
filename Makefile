# hostpilot - Makefile
#
#   make install [PREFIX=/usr/local] [DESTDIR=]   install to $(PREFIX)/share/hostpilot + $(PREFIX)/bin/hostpilot
#                                                 (+ the guides in $(PREFIX)/share/doc/hostpilot)
#   make uninstall [PREFIX=/usr/local]
#   make lint        shellcheck (docker koalaman/shellcheck:stable)
#   make lint-ps     PowerShell syntax check (docker mcr.microsoft.com/powershell)
#   make test        unit tests (no network)
#   make lab-up      start the docker test lab      make lab-down   stop it
#   make test-lab    integration tests against the lab

PREFIX  ?= /usr/local
DESTDIR ?=
SHAREDIR = $(DESTDIR)$(PREFIX)/share/hostpilot
DOCDIR   = $(DESTDIR)$(PREFIX)/share/doc/hostpilot
BINDIR   = $(DESTDIR)$(PREFIX)/bin

SHELLCHECK_IMAGE ?= koalaman/shellcheck:stable
PWSH_IMAGE       ?= mcr.microsoft.com/powershell:latest

SH_FILES = hostpilot $(wildcard lib/*.sh remote/linux/*.sh tests/*.sh tests/lab/*.sh)

.PHONY: help install uninstall lint lint-ps test test-lab lab-up lab-down check

help:
	@sed -n '3,11p' Makefile | sed 's/^# \{0,1\}//'

install:
	install -d "$(SHAREDIR)/lib" "$(SHAREDIR)/remote/linux" "$(SHAREDIR)/remote/windows" \
		"$(SHAREDIR)/config" "$(BINDIR)"
	install -m 755 hostpilot "$(SHAREDIR)/hostpilot"
	install -m 644 lib/*.sh "$(SHAREDIR)/lib/"
	install -m 644 remote/linux/*.sh "$(SHAREDIR)/remote/linux/"
	install -m 644 remote/windows/*.ps1 "$(SHAREDIR)/remote/windows/"
	install -m 644 config/hostpilot.conf.example config/hosts.conf.example "$(SHAREDIR)/config/"
	install -d "$(DOCDIR)/img"
	install -m 644 docs/*.md "$(DOCDIR)/"
	install -m 644 docs/img/* "$(DOCDIR)/img/"
	ln -sfn "$(PREFIX)/share/hostpilot/hostpilot" "$(BINDIR)/hostpilot"
	@echo "Installed. Run 'hostpilot init' to create your configuration."

uninstall:
	rm -f "$(BINDIR)/hostpilot"
	rm -rf "$(SHAREDIR)" "$(DOCDIR)"
	@echo "Removed. Your configuration (~/.config/hostpilot) and data (~/.local/share/hostpilot) were kept."

lint:
	docker run --rm -v "$(CURDIR):/mnt:ro" -w /mnt $(SHELLCHECK_IMAGE) -x $(SH_FILES)

# The files are streamed into the container (no bind mount: works with SELinux too).
lint-ps:
	tar -cf - remote/windows | docker run --rm -i $(PWSH_IMAGE) bash -c '\
		mkdir -p /w && tar -xf - -C /w && pwsh -NoProfile -NonInteractive -Command "\
		\$$failed = \$$false; \
		Get-ChildItem /w/remote/windows -Filter *.ps1 | ForEach-Object { \
			\$$t = \$$null; \$$e = \$$null; \
			[void][System.Management.Automation.Language.Parser]::ParseFile(\$$_.FullName, [ref]\$$t, [ref]\$$e); \
			if (\$$e.Count -gt 0) { \$$failed = \$$true; foreach (\$$x in \$$e) { Write-Output (\"FAIL {0}:{1}: {2}\" -f \$$_.Name, \$$x.Extent.StartLineNumber, \$$x.Message) } } \
			else { Write-Output (\"OK   {0}\" -f \$$_.Name) } }; \
		if (\$$failed) { exit 1 }"'

test:
	tests/run.sh unit

lab-up:
	tests/lab/lab.sh up

lab-down:
	tests/lab/lab.sh down

test-lab:
	tests/run.sh lab

check: lint lint-ps test
