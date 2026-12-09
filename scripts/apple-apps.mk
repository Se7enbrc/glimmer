# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: 2026 ugfugl.io

.PHONY: ios-app ios-test ios-device tvos-app tvos-test tvos-device tvos-build-tests verify-all ci-parity
ios-app:
	@$(MAKE) -C iOS app

ios-test:
	@$(MAKE) -C iOS test

ios-device:
	@$(MAKE) -C iOS app CONFIG=Release DESTINATION='generic/platform=iOS'

tvos-app:
	@$(MAKE) -C tvOS app

tvos-device:
	@$(MAKE) -C tvOS app CONFIG=Release DESTINATION='generic/platform=tvOS'

# TVOS_TEST_DRIVER set (M4): the pinned compiler builds, the host-matched XCTest drives test-run.
tvos-test:
	@dest="$(TVOS_DESTINATION)"; [ -n "$$dest" ] || dest=$$(scripts/ci-tvos-simulator.sh) || exit 1; \
	if [ -n "$(TVOS_TEST_DRIVER)" ]; then \
	  $(MAKE) -C tvOS test-build && \
	    $(MAKE) -C tvOS test-run TEST_DESTINATION="$$dest" DEVELOPER_DIR="$(TVOS_TEST_DRIVER)"; \
	else \
	  $(MAKE) -C tvOS test TEST_DESTINATION="$$dest"; \
	fi

tvos-build-tests:
	@$(MAKE) -C tvOS test-build

verify-all: verify
	@if [ -f Package.swift ]; then swift test -Xswiftc -warnings-as-errors; fi
	@if [ -f iOS/Makefile ]; then $(MAKE) ios-test TEST_FLAGS= && $(MAKE) ios-device; fi

ci-parity:
	@scripts/ci-parity.sh

.PHONY: ios-touch-journeys
ios-touch-journeys:
	@scripts/ios-touch-journeys.sh

.PHONY: mac-controller-journeys
mac-controller-journeys:
	@scripts/mac-controller-journeys.sh

.PHONY: ci-local
ci-local:
	@$(TOOLS) python3 scripts/ci-local.py $(SHARD) $(CI_TEST_FLAGS)
