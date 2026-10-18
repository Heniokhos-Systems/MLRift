# MLRift compiler (built on KernRift)
# Usage:
#   make              - build the compiler (self-hosts from build/mlrc)
#   make test         - run test suite
#   make install      - install to ~/.local/bin/mlrc
#   make dist         - create distribution binaries for all platforms
#   make clean        - remove build artifacts
#   make bootstrap    - verify self-host fixed point
#   make doc-check    - run the docs/LANGUAGE.md gates against build/mlrc

INSTALL_DIR ?= $(HOME)/.local/bin
DIST_DIR = dist

SRCS = src/lexer.mlr src/ast.mlr src/parser.mlr src/codegen.mlr \
       src/codegen_aarch64.mlr src/ir.mlr src/ir_aarch64.mlr src/ir_hip.mlr src/ir_riscv.mlr src/codegen_riscv.mlr \
       src/ir_xtensa.mlr src/codegen_xtensa.mlr \
       src/format_macho.mlr src/format_pe.mlr src/format_hip.mlr src/format_amdgpu.mlr src/format_amdgpu_megakernel.mlr src/format_amdgpu_general.mlr src/format_ptx.mlr src/format_elf_dyn.mlr src/dyn_sym_registry.mlr \
       src/format_archive.mlr src/format_android.mlr src/bcj.mlr src/analysis.mlr src/inliner.mlr src/living.mlr \
       std/sha256.mlr src/format_espimage.mlr \
       src/runtime.mlr src/formatter.mlr src/x86_len_tables.mlr src/main.mlr

.PHONY: all build mlr-runner test install dist clean bootstrap doc-check

all: build mlr-runner

build: build/mlrc

# Build the .mlrbo runner. runner.mlr references filter_aarch64_bcj /
# filter_x86_64_bcj from bcj.mlr, so the two must be concatenated before
# compile — otherwise the runner builds with unresolved BCJ calls and
# silently corrupts every extracted slice (entry-point bytes get
# clobbered, slice bus-errors at startup on the device).
#
# `mlr` is a shell wrapper (packaging/mlr.sh) that catches exit-120 from
# mlr-bin and runs the slice mlr-bin wrote to the wrapper's own per-run file
# ($MLR_EXEC_FALLBACK) — needed on Termux/Android
# where raw execve from app data dirs is SELinux-denied. Other hosts hit
# the wrapper's `exit $status` line as a no-op since the runner exec's
# the slice directly.
mlr-runner: build/mlr build/mlr-bin

build/mlr-runner.mlr: src/runner.mlr src/bcj.mlr
	@mkdir -p build
	cat src/runner.mlr src/bcj.mlr > build/mlr-runner.mlr

build/mlr-bin: build/mlr-runner.mlr build/mlrc
	./build/mlrc --arch=x86_64 build/mlr-runner.mlr -o build/mlr-bin
	chmod +x build/mlr-bin
	@echo "Built build/mlr-bin (host-native runner binary)"

build/mlr: packaging/mlr.sh
	@mkdir -p build
	cp packaging/mlr.sh build/mlr
	chmod +x build/mlr
	@echo "Built build/mlr (shell wrapper for mlr-bin)"

# $(SRCS) is the files src/main.mlr's `import` lines name, in the same order
# (no count here: it goes stale whenever a file is added), followed by
# main.mlr itself -- so `mlrc src/main.mlr` (the import system, no cat) and this
# concatenation compile to byte-identical output, and the suite's
# lip_selfhost_via_imports row checks both halves of that sentence. (Until the
# lexer-import-fixes branch main.mlr imported only 15 of its 30 and a direct
# `mlrc src/main.mlr` failed ("use of undeclared identifier"); this comment claimed
# otherwise.) Adding a source file means adding it in BOTH places.
#
# main.mlr's own `import` lines are dead text once concatenated, and they land
# MID-FILE, past the leading run that import_process() reads. They were
# tolerated only because the parser used to discard a stray top-level `import`
# without a word; it now rejects one (ported from KernRift), because that
# silence is what made a misplaced import present itself as "undefined
# function" at the use site, and a missing one compile clean. The anchored
# pattern matches only column-0 `import "`, which in $(SRCS) is exactly those
# lines -- an indented or otherwise-shaped import would survive the filter and
# then fail the build loudly, which is the outcome we want.
build/mlrc.mlr: $(SRCS)
	@mkdir -p build
	cat $(SRCS) | grep -v '^import "' > build/mlrc.mlr

# Self-compile. build/mlrc is committed as the bootstrap.
build/mlrc: build/mlrc.mlr
	@if [ ! -x build/mlrc ]; then \
		echo "build/mlrc not found — clone must include the committed bootstrap."; \
		exit 1; \
	fi
	./build/mlrc --arch=x86_64 build/mlrc.mlr -o build/mlrc.new
	mv build/mlrc.new build/mlrc
	chmod +x build/mlrc

# Run test suite
# - Refused up front if the checkout path contains whitespace: the suite
#   passes paths unquoted in hundreds of places and does not support it
#   (tests/run_tests.sh refuses it too; its scratch root is checked there).
# - MLRC_RAW is build/mlrc itself, by absolute path: the compiler under test
#   with no flags injected, for the rows that pass their own flags (the
#   lexer / import-scanner parity block). Those rows use MLRC_RAW, else $MLRC
#   when it is a bare compiler binary, and fail when neither is one; they never
#   fall back to a build/ compiler on their own.
test: build/mlrc
	@echo "=== Running MLRift test suite ==="
	@case "$(CURDIR)" in *[[:space:]]*) echo "error: make test: the checkout path '$(CURDIR)' contains whitespace, which the suite does not support; move the checkout" >&2; exit 2 ;; esac; \
	 t="build/mlrc-test.$$$$"; \
	 printf '%s\n' '#!/bin/bash' 'exec "$${0%/*}/mlrc" --arch=x86_64 "$$@"' > "$$t" && chmod +x "$$t" && mv -f "$$t" build/mlrc-test || exit 1; \
	 MLRC="$(CURDIR)/build/mlrc-test" MLRC_RAW="$(CURDIR)/build/mlrc" bash tests/run_tests.sh

# Verify self-host fixed point (stage3 == stage4)
bootstrap: build/mlrc
	@echo "=== Bootstrap verification ==="
	@. tests/helpers/test_tmp.sh && R=$$(mlr_test_root "$(CURDIR)") && B=$$(mktemp -d "$$R/mlrc_bs.XXXXXX") || exit 2; trap 'rm -rf "$$B"' EXIT; \
	 cp build/mlrc.mlr "$$B/src.mlr"; ./build/mlrc --arch=x86_64 "$$B/src.mlr" -o "$$B/mlrc3" 2>/dev/null; chmod +x "$$B/mlrc3" 2>/dev/null; \
	 "$$B/mlrc3" --arch=x86_64 "$$B/src.mlr" -o "$$B/mlrc4" 2>/dev/null; \
	 if [ -s "$$B/mlrc3" ] && cmp -s "$$B/mlrc3" "$$B/mlrc4"; then echo "PASS: fixed point at $$(wc -c < "$$B/mlrc3") bytes"; else echo "FAIL: stage3 != stage4"; exit 1; fi

# docs/LANGUAGE.md gates: every labelled fence compiled and run against
# build/mlrc (scripts/doc_fence_check.py; needs python3, objdump,
# llvm-objdump, qemu-aarch64 or qemu-aarch64-static, and an arm64 binfmt
# handler), then the preservation ledger. HOME is a scratch directory whose
# .local/share/mlrift/std is this tree's std, so the fences import the std
# under test (an installed /usr/local/share/mlrift or /usr/share/mlrift
# would be found first). scripts/byte_identity_x4.sh --check is not part of
# this: its baseline moves with every intended codegen change.
doc-check: build/mlrc build/mlr build/mlr-bin
	@. tests/helpers/test_tmp.sh && R=$$(mlr_test_root "$(CURDIR)") && H=$$(mktemp -d "$$R/mlrc_doc.XXXXXX") || exit 2; trap 'rm -rf "$$H"' EXIT; \
	 mkdir -p "$$H/.local/share/mlrift" "$$H/t" && ln -s "$(CURDIR)/std" "$$H/.local/share/mlrift/std" || exit 2; \
	 HOME="$$H" XDG_CONFIG_HOME="$$H" TMPDIR="$$H/t" python3 -I scripts/doc_fence_check.py && \
	 python3 -I scripts/doc_preservation_ledger.py --check docs/LANGUAGE.md

# Install as "mlrc" in INSTALL_DIR
install: build/mlrc
	@mkdir -p $(INSTALL_DIR)
	cp build/mlrc $(INSTALL_DIR)/mlrc
	chmod +x $(INSTALL_DIR)/mlrc
	@echo "Installed: $(INSTALL_DIR)/mlrc"
	@echo "Ensure $(INSTALL_DIR) is in your PATH"

# Distribution binaries
dist: build/mlrc
	@mkdir -p $(DIST_DIR)
	@echo "=== Building distribution ==="
	cp build/mlrc $(DIST_DIR)/mlrc-linux-x86_64
	chmod +x $(DIST_DIR)/mlrc-linux-x86_64
	@echo "  mlrc-linux-x86_64"
	./build/mlrc --arch=arm64 build/mlrc.mlr -o $(DIST_DIR)/mlrc-linux-arm64 2>/dev/null
	chmod +x $(DIST_DIR)/mlrc-linux-arm64
	@echo "  mlrc-linux-arm64"
	./build/mlrc --arch=x86_64 --emit=pe build/mlrc.mlr -o $(DIST_DIR)/mlrc-windows-x86_64.exe 2>/dev/null
	@echo "  mlrc-windows-x86_64.exe"
	./build/mlrc --arch=arm64 --emit=pe build/mlrc.mlr -o $(DIST_DIR)/mlrc-windows-arm64.exe 2>/dev/null
	@echo "  mlrc-windows-arm64.exe"
	./build/mlrc build/mlrc.mlr -o $(DIST_DIR)/mlrc.mlrbo 2>/dev/null
	@echo "  mlrc.mlrbo (fat binary, 8 slices)"
	cp build/mlrc.mlr $(DIST_DIR)/mlrc-source.mlr
	@echo "  mlrc-source.mlr"
	@echo ""
	@ls -la $(DIST_DIR)/
	@echo "=== Distribution complete ==="

clean:
	rm -f build/mlrc.new build/mlrc.mlr
	rm -rf $(DIST_DIR)
	rm -f a.out output.elf test_input.mlr
	rm -f *.elf *.out
	@echo "Cleaned (build/mlrc preserved — committed bootstrap)."
