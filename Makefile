# Flayer — convenience targets (macOS, Command Line Tools only)
BUILD_DIR ?= .build
SWIFT ?= swift
FLAGS := --build-system native

.PHONY: build release test test-parallel run app clean

build:
	$(SWIFT) build $(FLAGS)

release:
	$(SWIFT) build -c release $(FLAGS)

# Command Line Tools ship Testing.framework outside the default search path.
TEST_FRAMEWORKS := /Library/Developer/CommandLineTools/Library/Developer/Frameworks

# The gate runs one test at a time. With tests in parallel inside one process, a test's wall time
# includes its wait for the shared main actor, so its time bounds measure the queue, not the code.
test:
	$(SWIFT) test $(FLAGS) --no-parallel \
		-Xswiftc -F$(TEST_FRAMEWORKS) \
		-Xlinker -F$(TEST_FRAMEWORKS) \
		-Xlinker -rpath -Xlinker $(TEST_FRAMEWORKS)

# The same suite with tests in parallel: quicker, informational only (docs/BUILD.md).
test-parallel:
	$(SWIFT) test $(FLAGS) \
		-Xswiftc -F$(TEST_FRAMEWORKS) \
		-Xlinker -F$(TEST_FRAMEWORKS) \
		-Xlinker -rpath -Xlinker $(TEST_FRAMEWORKS)

run: build
	$(SWIFT) run $(FLAGS) Flayer

app: release
	./scripts/build-app.sh release

clean:
	rm -rf .build .app-bundle