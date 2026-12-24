# Convenience entrypoints. build.zig remains the source of truth.

.PHONY: test test-conformance fuzz bench coverage

test:
	zig test src/cel.zig -lc

test-conformance:
	zig build test-conformance

fuzz:
	@test -n "$(TARGET)" || (echo "usage: make fuzz TARGET=lexer|parser|eval" && exit 1)
	zig test src/cel.zig -lc -ffuzz --test-filter "fuzz $(TARGET)"

bench:
	zig build
	./zig-out/bin/cel-perf

coverage:
	docker build -f Dockerfile.coverage -t cel-coverage . -q
	rm -rf coverage
	docker run --rm -v "$(PWD):/cel" cel-coverage bash -c '\
		set -e && \
		cd /cel && \
		echo "[1/6] Building unit test binary..." && \
		zig test src/cel.zig -lc --test-no-exec -femit-bin=bin_unit 2>/dev/null && \
		echo "[2/6] Running unit tests under kcov..." && \
		kcov --skip-solibs --include-pattern=/cel/src /cel/coverage bin_unit >/dev/null 2>&1; \
		if [ -d zig-out/conformance ]; then \
			echo "[3/6] Building conformance binary..." && \
			zig build-exe --dep cel -Mroot=test/conformance.zig -Mcel=src/cel.zig -lc -femit-bin=bin_conf 2>/dev/null && \
			echo "[4/6] Running 2771 conformance cases under kcov..." && \
			kcov --skip-solibs --include-pattern=/cel/src /cel/coverage bin_conf zig-out/conformance/descriptors.json \
				$$(ls zig-out/conformance/*.json | grep -v /descriptors.json) >/dev/null 2>&1; \
		else \
			echo "[3/6] Skipping conformance (run zig build conformance-data first)" && \
			echo "[4/6] Skipping conformance"; \
		fi && \
		echo "[5/6] Building fuzz smoke binary..." && \
		zig test --dep cel -Mroot=test/fuzz.zig -Mcel=src/cel.zig -lc --test-no-exec -femit-bin=bin_fuzz 2>/dev/null && \
		echo "[6/6] Running fuzz smoke tests under kcov..." && \
		kcov --skip-solibs --include-pattern=/cel/src /cel/coverage bin_fuzz >/dev/null 2>&1; \
		rm -f bin_unit bin_conf bin_fuzz'
	@python3 -c "import json,glob; \
		f=glob.glob('coverage/kcov-merged/coverage.json'); \
		f=f[0] if f else glob.glob('coverage/*/coverage.json')[0]; \
		d=json.load(open(f)); \
		print(f'Coverage: {d[\"percent_covered\"]}%% ({d[\"covered_lines\"]}/{d[\"total_lines\"]} lines)')"
	@echo "HTML report: open coverage/index.html"
