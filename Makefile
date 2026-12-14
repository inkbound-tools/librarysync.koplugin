SHELL := /usr/bin/env bash

PLUGIN  := librarysync.koplugin
VERSION := $(shell sed -n 's/.*version = "\(.*\)".*/\1/p' lua/_meta.lua)
BUILD   := build
STAGE   := $(BUILD)/$(PLUGIN)
ZIP     := $(BUILD)/$(PLUGIN)-$(VERSION).zip

.PHONY: all lint test translations-check verify package check-package ci version clean

all: verify package

lint:
	@command -v luacheck >/dev/null 2>&1 || { \
	    echo "luacheck is not installed, and lint cannot pass without it."; \
	    exit 1; \
	}
	@luacheck lua

test:
	@luajit spec/test_util_and_manifest.lua
	@python3 -m unittest discover -s server -p 'test_*.py'
	@python3 spec/test_e2e_sync.py

translations-check:
	@command -v msgfmt >/dev/null 2>&1 || { echo "msgfmt is required to check translations" >&2; exit 1; }
	@for catalogue in lua/locale/*.po; do msgfmt --check -o /dev/null "$$catalogue" || exit 1; done

verify: lint test translations-check

package: $(ZIP)

$(ZIP): $(shell find lua -type f)
	@rm -rf $(STAGE) $(BUILD)/*.zip
	@mkdir -p $(STAGE)
	@cp -r lua/. $(STAGE)/
	@cd $(BUILD) && zip -qr $(notdir $(ZIP)) $(PLUGIN)
	@rm -rf $(STAGE)
	@echo "built $(ZIP)"

check-package: package
	@set -euo pipefail; \
	unzip -tq $(ZIP); \
	unzip -Z1 $(ZIP) > $(BUILD)/contents.txt; \
	grep -q '$(PLUGIN)/main.lua' $(BUILD)/contents.txt \
	    || { echo "$(ZIP) has no main.lua in it" >&2; exit 1; }; \
	grep -q '$(PLUGIN)/_meta.lua' $(BUILD)/contents.txt \
	    || { echo "$(ZIP) has no _meta.lua in it" >&2; exit 1; }; \
	grep -q '$(PLUGIN)/locale/' $(BUILD)/contents.txt \
	    || { echo "$(ZIP) has no translations in it" >&2; exit 1; }; \
	for catalogue in lua/locale/*.po; do \
	    entry='$(PLUGIN)/locale/'"$${catalogue##*/}"; \
	    grep -Fxq "$$entry" $(BUILD)/contents.txt \
	        || { echo "$(ZIP) is missing $$entry" >&2; exit 1; }; \
	done; \
	! grep -q '$(PLUGIN)/spec/' $(BUILD)/contents.txt \
	    || { echo "$(ZIP) carries test files" >&2; exit 1; }; \
	echo "$(ZIP) checks out"

ci: verify check-package

version:
	@echo $(VERSION)

clean:
	@rm -rf $(BUILD)
