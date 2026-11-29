# SPDX-License-Identifier: GPL-3.0-only
# SPDX-FileCopyrightText: 2026 ugfugl.io

.DEFAULT_GOAL := help

# Multiple Xcode actions share DerivedData; independent checks still run in parallel.
ifneq ($(word 2,$(filter app test test-build test-run,$(MAKECMDGOALS))),)
.NOTPARALLEL:
endif
CONFIG ?= Debug
DESTINATION ?= generic/platform=tvOS Simulator
# Named device; pass TEST_DESTINATION=... with a booted Apple TV Simulator.
TEST_DESTINATION ?= generic/platform=tvOS Simulator
TEST_FLAGS ?=
DERIVED ?= $(CURDIR)/build/DerivedData
PROJECT := Glimmer.xcodeproj
SCHEME ?= Glimmer-tvOS
XCODE = xcodebuild -project "$(PROJECT)" -scheme "$(SCHEME)" -configuration "$(CONFIG)" \
	-derivedDataPath "$(DERIVED)" CODE_SIGNING_ALLOWED=NO \
	SWIFT_SUPPRESS_WARNINGS=NO SWIFT_TREAT_WARNINGS_AS_ERRORS=YES GCC_TREAT_WARNINGS_AS_ERRORS=YES

.PHONY: help app test test-build test-run check
help:
	@printf '%s\n' 'Develop' '  app          Compile the unsigned Apple TV Simulator app' \
	  'Test' '  test         Build and run Apple TV Simulator tests' \
	  '  test-build   Build reusable Apple TV Simulator test products' \
	  '  test-run     Run tests without rebuilding' \
	  'Check' '  check        Run the shared repository checks'

app:
	$(XCODE) -destination '$(DESTINATION)' build

test:
	$(XCODE) -destination '$(TEST_DESTINATION)' -parallel-testing-enabled NO $(TEST_FLAGS) test

test-build:
	$(XCODE) -destination '$(TEST_DESTINATION)' -showBuildTimingSummary $(TEST_FLAGS) build-for-testing

# Keep the scheme's coverage context while reusing build-for-testing products.
test-run:
	$(XCODE) test-without-building -destination '$(TEST_DESTINATION)' \
	  -parallel-testing-enabled NO $(TEST_FLAGS)

check:
	@$(MAKE) -C .. check
