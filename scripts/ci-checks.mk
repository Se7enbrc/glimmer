# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: 2026 ugfugl.io

.PHONY: check check-portable check-macos check-hooks check-boundaries test-scripts

check: check-hooks check-boundaries test-scripts

check-hooks:
	@GLIMMER_SECRET_SCAN_ALL_FILES=1 $(TOOLS) hk check --all
	@scripts/check-spdx.sh

.PHONY: check-package-boundary check-project-boundaries check-macos-tools
check-boundaries: check-package-boundary check-project-boundaries

check-package-boundary:
	@if [ -f Package.swift ] || [ -d GlimmerEngine ]; then $(TOOLS) python3 scripts/check-engine-boundary.py --package-only; fi

check-project-boundaries:
	@if [ -f Package.swift ] || [ -d GlimmerEngine ]; then $(TOOLS) python3 scripts/check-engine-boundary.py --projects-only; fi
	@if [ -f Package.swift ] || [ -d GlimmerEngine ]; then $(TOOLS) python3 scripts/check-ios-boundary.py; fi
	@if [ -f tvOS/Glimmer.xcodeproj/project.pbxproj ]; then $(TOOLS) python3 scripts/check-tvos-boundary.py; fi

check-portable:
	@$(TOOLS) actionlint
	@scripts/check-spdx.sh
	@$(MAKE) test-scripts TEST_PLATFORM=portable

check-macos: check-package-boundary check-macos-tools

check-macos-tools: check-project-boundaries
	@$(TOOLS) hk check --all --step swiftlint
	@$(MAKE) test-scripts TEST_PLATFORM=macos

TEST_PLATFORM ?= all
test-scripts:
	$(if $(COVERAGE),@rm -rf $(DERIVED)/coverage/python && mkdir -p $(DERIVED)/coverage/python)
	@$(TOOLS) $(if $(COVERAGE),$(COVERAGE_PY) run --rcfile=scripts/tests/coveragerc,python3) scripts/test-scripts.py $(TEST_PLATFORM)
	$(if $(COVERAGE),@$(TOOLS) python3 scripts/coverage-report.py python)
