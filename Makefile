.DEFAULT_GOAL := build

OUT_DIR ?= dist
INSTALL_DIR ?= $(HOME)/.local/bin
export TARGET VERSION OUT_DIR INSTALL_DIR HARNESS_BUILDBERTH

.PHONY: build build-berth dist package dist-all install clean help

build build-berth dist dist-all install:
	@bash tool/package.sh $@

package: dist

clean:
	@set -e; out="$${OUT_DIR:-dist}"; \
		rm -f -- "$$out/harness" "$$out/harness.exe" "$$out/SHA256SUMS" \
			"$$out"/harness-linux-* "$$out"/harness-macos-*.tar.gz "$$out"/harness-windows-*.zip; \
		rmdir -- "$$out" 2>/dev/null || :

help:
	@printf '%s\n' \
		'make [build]  Build a standalone binary using BuildBerth when available' \
	  'make build-berth  Alias for make build' \
		'make dist     Package one target and update SHA256SUMS (alias: package)' \
		'make dist-all Package the native target and supported Linux cross-targets' \
		'make install  Build and install the native binary' \
		'make clean    Remove packaging outputs from OUT_DIR' \
		'' \
		'HARNESS_BUILDBERTH=0  Build in the current checkout' \
		'TARGET       Target for build or dist, e.g. linux-x64 (default: native)' \
		'VERSION      Override the version from the CLI pubspec and Git' \
		'OUT_DIR      Binary and archive directory (default: dist)' \
		'INSTALL_DIR  Installation directory (default: ~/.local/bin)'
