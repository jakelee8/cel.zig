# Convenience entrypoints. build.zig remains the source of truth.

.PHONY: test test-conformance fuzz bench coverage

test:
	zig test src/cel.zig -lc

test-conformance:
	zig build test-conformance

fuzz:
	@test -n "$(TARGET)" || (echo "usage: make fuzz TARGET=lexer|parser|eval" && exit 1)
	zig build fuzz -Dfuzz-target=$(TARGET) --fuzz

bench:
	zig build
	./zig-out/bin/cel-perf

# Line coverage of src/ by the unit tests, the conformance cases that
# `zig build conformance-data` installs, and the fuzz smoke tests. Needs kcov. A
# failing test shows in the output, and the report still counts what ran.
KCOV = kcov --skip-solibs --include-path=$(CURDIR)/src coverage

coverage:
	rm -rf coverage
	mkdir -p coverage/bin
	zig test src/cel.zig -lc -fllvm --test-no-exec -femit-bin=coverage/bin/unit
	zig test -fllvm --dep cel -Mroot=test/fuzz.zig -Mcel=src/cel.zig -lc --test-no-exec -femit-bin=coverage/bin/fuzz
	-$(KCOV) coverage/bin/unit
	-$(KCOV) coverage/bin/fuzz
ifneq ($(wildcard zig-out/conformance/descriptors.json),)
	zig build-exe -fllvm --dep cel -Mroot=test/conformance.zig -Mcel=src/cel.zig -lc -femit-bin=coverage/bin/conformance
	-$(KCOV) coverage/bin/conformance zig-out/conformance/descriptors.json \
		$(filter-out %/descriptors.json,$(wildcard zig-out/conformance/*.json))
endif
	@python3 -c "import json; \
		d=json.load(open('coverage/kcov-merged/coverage.json')); \
		print(f'Coverage: {d[\"percent_covered\"]}% ({d[\"covered_lines\"]}/{d[\"total_lines\"]} lines)')"
	@echo "HTML report: coverage/index.html"
