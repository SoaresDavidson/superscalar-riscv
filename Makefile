# Each testbench is tb/<suite>/<name>_tb.sv (suites: unit, integration) and
# compiles against every file in rtl/. A testbench signals success by printing
# "PASS" and failure through $fatal. Test names must be unique across suites.

# Packages come first: Verilator resolves `import` in command-line order, so a
# consumer compiled before its package is an error. Both lists are
# sorted, because the order `find` returns is not stable. execute_pkg goes
# before every other package, because the others import it (dispatch_pkg would
# otherwise sort ahead of it).
BASE_PKG := rtl/execute/execute_pkg.sv
# LibreLane writes its runs (netlists included) into rtl/<block>/runs/: those
# .v files redeclare the RTL modules, so every runs/ folder is skipped. So is
# every sky130/ folder: those blocks instantiate PDK macros (SRAM), built only
# by `make test-sram`, with the macro model kept in that folder.
SKIP_RUNS := \( -path '*/runs' -o -path '*/sky130' \) -prune -o
PKGS   := $(BASE_PKG) $(filter-out $(BASE_PKG),$(shell find rtl $(SKIP_RUNS) -name '*_pkg.sv' -print | sort))
MODS   := $(shell find rtl $(SKIP_RUNS) \( -name '*.sv' -o -name '*.v' \) ! -name '*_pkg.sv' -print | sort)
RTL    := $(PKGS) $(MODS)
SUITES := unit integration isa
BUILD  := build

suite_tests = $(patsubst tb/$(1)/%_tb.sv,%,$(wildcard tb/$(1)/*_tb.sv))
UNIT_TESTS        := $(call suite_tests,unit)
INTEGRATION_TESTS := $(call suite_tests,integration)
# The isa suite runs programs the core cannot execute yet (no Branch Unit, no
# store data path), so it is expected to fail for now and stays out of
# `make test` and CI. Run it with `make test-isa` or `make test T=core_isa`.
ISA_TESTS         := $(call suite_tests,isa)
TESTS := $(UNIT_TESTS) $(INTEGRATION_TESTS) $(ISA_TESTS)

vpath %_tb.sv $(addprefix tb/,$(SUITES))

# Parameter sets a testbench must pass; a test without an entry runs once.
# A set with several parameters joins them with commas: DEEP2=0,MEM_LAT=5.
# No PARAMS_register_rename: there is no `register_rename` test. The rename
# tests are PRFRename and PRFRenameBundle, and they take no parameter sets --
# PRFRename_tb fixes W = 1 and PRFRenameBundle_tb fixes W = 3, WB_N = 2.
# The ALU is one module for both integer pipelines (decision 18): IMM_ONLY=0
# is the R pipeline (src2 or imm), IMM_ONLY=1 the I pipeline (imm only).
PARAMS_alu := IMM_ONLY=0 IMM_ONLY=1
PARAMS_decode := WIDTH=1 WIDTH=2 WIDTH=3 WIDTH=4
PARAMS_PipeFifo := DEPTH=1 DEPTH=2 DEPTH=3 DEPTH=4 DEPTH=8
PARAMS_retire_team := DEEP2=0 DEEP2=1
PARAMS_backend := DEEP2=0 DEEP2=1
PARAMS_core := $(foreach d,0 1,$(foreach l,1 5 50,DEEP2=$(d),MEM_LAT=$(l)))
PARAMS_core_isa := DEEP2=0 DEEP2=1
PARAMS_fetch := WIDTH=1 WIDTH=2 WIDTH=3 WIDTH=4
PARAMS_data_mem := MODE=0 MODE=1 MODE=2
PARAMS_load_pipe := MODE=0 MODE=1 MODE=2

T ?= $(UNIT_TESTS) $(INTEGRATION_TESTS)

# Physical design runs inside the LibreLane image (Dockerfile.librelane); the host
# needs only docker and a Ciel PDK folder. LIBRELANE_CONFIG picks the block's
# config, relative to the repository root. Without it, the target runs the
# LibreLane `spm` example in build/spm: a check that the flow and the PDK work.
# The core top (rtl/core/config.json) flattens every block it instantiates;
# Branch Unit, Memory and instruction memory are still I/O pins of the die.
LIBRELANE_IMAGE  := superscalar-riscv-librelane
LIBRELANE_CONFIG ?=
PDK_ROOT   ?= $(HOME)/.ciel
LIBRELANE_ARGS   := $(if $(LIBRELANE_CONFIG),/work/$(LIBRELANE_CONFIG),--run-example spm)
LIBRELANE_RUN    := docker run --rm --user "$$(id -u):$$(id -g)" -e HOME=/tmp \
	  -e PDK_ROOT=/pdk -v "$(PDK_ROOT)":/pdk -v "$(CURDIR)":/work

# librelane-all runs every rtl/*/config*.json, one LibreLane per config; with -jN,
# N at once. Each run lands in runs/ next to its config. Two configs share a
# folder (execute/, issue/), so the run tag carries the config name, plus one
# timestamp per make invocation so no run overwrites an older one.
LIBRELANE_CONFIGS := $(wildcard rtl/*/config*.json)
LIBRELANE_STAMP   := $(shell date +%Y-%m-%d_%H-%M-%S)

# Extra LibreLane options for librelane-run/%, and a suffix for the run tag so
# runs of one config with different options do not collide. A sweep stops at
# global routing and changes one value, e.g.
#   make librelane-run/rtl/rename/config.json LIBRELANE_TAG=util25 \
#     LIBRELANE_FLAGS='--to OpenROAD.GlobalRouting -c FP_CORE_UTIL=25'
# then reads the "Final congestion report" in the run's globalrouting log.
LIBRELANE_FLAGS ?=
LIBRELANE_TAG   ?=

.PHONY: test test-unit test-integration test-isa test-sram lint librelane librelane-image librelane-all librelane-status librelane-watch clean $(TESTS)
.PHONY: $(LIBRELANE_CONFIGS:%=librelane-run/%)

test: $(T)
test-unit: $(UNIT_TESTS)
test-integration: $(INTEGRATION_TESTS)
test-isa: $(ISA_TESTS)

# Simulation: Verilator builds each testbench into a binary. --timing runs
# the testbenches' delays and event controls. Verilator simulates two states:
# a register without reset starts at 0, never x, so a check written as
# `!== 1'b1` does not catch an x. -Wno-WIDTH: width warnings in testbench
# code do not stop the build (`make lint` checks the RTL with -Wall); every
# other warning does. Each parameter set builds in its own folder under
# build/, so a rerun recompiles only what changed. The build log shows only
# when the build fails.
VSIM := verilator --binary --timing -j 0 -Wno-WIDTH -Irtl

$(TESTS): %: %_tb.sv $(RTL) | $(BUILD)
	@set -e; for p in $(or $(PARAMS_$@),none); do \
	  flag=$$( [ $$p = none ] || echo "$$p" | tr ',' '\n' | sed 's/^/-G/' | tr '\n' ' ' ); \
	  dir=$(BUILD)/$@_$$(echo $$p | tr ',=' '__'); \
	  $(VSIM) --top-module $@_tb $$flag --Mdir $$dir -o sim $(RTL) $< > $$dir.log 2>&1 \
	    || { cat $$dir.log; echo "$@ ($$p) BUILD FAIL"; exit 1; }; \
	  out=$$($$dir/sim 2>&1) || true; echo "$$out"; \
	  echo "$$out" | grep -q PASS || { echo "$@ ($$p) FAIL"; exit 1; }; \
	done

# data_mem_tb over data_mem_sram and the OpenRAM model of the sky130 SRAM
# macro, copied into rtl/memory/sky130/ (patched for Icarus earlier, see its
# header). Kept out of `make test`: the model's #delays need the testbench to
# sample away from the clock edge, which only data_mem_tb does.
SRAM_SIM := rtl/memory/sky130/data_mem_sram.sv rtl/memory/sky130/sky130_sram_2kbyte_1rw1r_32x512_8.v
test-sram: tb/unit/data_mem_tb.sv $(RTL) $(SRAM_SIM) | $(BUILD)
	@$(VSIM) --top-module data_mem_tb -DDATA_MEM_SRAM --Mdir $(BUILD)/data_mem_sram -o sim \
	  $(RTL) $(SRAM_SIM) $< > $(BUILD)/data_mem_sram.log 2>&1 \
	  || { cat $(BUILD)/data_mem_sram.log; echo "test-sram BUILD FAIL"; exit 1; }
	@out=$$($(BUILD)/data_mem_sram/sim 2>&1) || true; echo "$$out"; \
	  echo "$$out" | grep -q PASS || { echo "test-sram FAIL"; exit 1; }

# Every pipeline block is its own top module until a core top exists, so
# MULTITOP ("you probably forgot --top-module") is expected here and is the
# only warning silenced. Verilator still elaborates and lints EVERY top: a
# defect in any block fails this target.
lint:
	verilator --lint-only -Wall -Wno-MULTITOP -Irtl $(RTL)

# Runs as the host user so the outputs in runs/ are not owned by root.
# --run-example refuses to overwrite an existing copy, hence the rm.
# -it gives the container a terminal, so LibreLane prints its log in color.
# Only this target has it: docker refuses -it when stdin is not a terminal,
# which is the case for librelane-run/% under -j or from librelane-watch.
librelane: librelane-image | $(BUILD)
	$(if $(LIBRELANE_CONFIG),,rm -rf $(BUILD)/spm)
	$(LIBRELANE_RUN) -it -w /work/$(BUILD) $(LIBRELANE_IMAGE) librelane $(LIBRELANE_ARGS)

# A separate target so that, under -j, the image is built once before any run.
librelane-image:
	docker build -f Dockerfile.librelane -t $(LIBRELANE_IMAGE) .

librelane-all: $(LIBRELANE_CONFIGS:%=librelane-run/%)

# The console output is discarded: LibreLane already writes it to flow.log in
# the run folder (and each step's log to its own folder). Only a failure
# before the run folder exists (bad JSON, missing file, docker error) is lost;
# rerun that config alone with `make librelane LIBRELANE_CONFIG=...` to see it.
$(LIBRELANE_CONFIGS:%=librelane-run/%): librelane-run/%: librelane-image
	@echo "librelane: $* started"
	@$(LIBRELANE_RUN) -w /work $(LIBRELANE_IMAGE) librelane --hide-progress-bar \
	  --run-tag $(basename $(notdir $*))_$(LIBRELANE_STAMP)$(LIBRELANE_TAG:%=_%) $(LIBRELANE_FLAGS) \
	  /work/$* > /dev/null 2>&1 \
	  && echo "librelane: $* OK" \
	  || { echo "librelane: $* FAIL, see $(dir $*)runs/$(basename $(notdir $*))_$(LIBRELANE_STAMP)$(LIBRELANE_TAG:%=_%)/flow.log"; exit 1; }

# Progress of the latest run of each config: steps done and the current step.
# A full Classic run of these configs creates 74 step folders (80 steps, 6
# gated off), so the total is approximate for a config with other RUN_* flags.
# A run killed midway keeps showing "running". For a live view, use
# librelane-watch below.
LIBRELANE_STEPS := 74
librelane-status:
	@for c in $(LIBRELANE_CONFIGS); do \
	  r=$$(ls -td $$(dirname $$c)/runs/$$(basename $$c .json)_*/ 2>/dev/null | head -1); \
	  if [ -z "$$r" ]; then s="not run"; n=0; step=-; else \
	    n=$$(find $$r -maxdepth 1 -name '[0-9]*-*' | wc -l); \
	    step=$$(ls $$r | grep -E '^[0-9]+-' | sort -n | tail -1 | cut -d- -f2-); \
	    if tail -1 $$r/flow.log 2>/dev/null | grep -q 'Flow complete'; then s=done; \
	    elif [ -s $$r/error.log ]; then s=FAIL; else s=running; fi; \
	  fi; \
	  printf '%-30s %-8s %3s/%s  %s\n' $$c "$$s" $$n $(LIBRELANE_STEPS) "$$step"; \
	done

# Same states as librelane-status, refreshed live, with colors: move with the
# vim keys (j/k, gg/G, C-d/C-u) and press Enter or l on a config to list the
# logs of its latest run, then Enter/l to open one in less (f follows it).
# x runs the selected config (librelane-run/<config>, after a y/N prompt).
# s stops the run of the selected config (docker stop, after a y/N prompt).
# Only some configs: make librelane-watch LIBRELANE_CONFIGS='rtl/memory/config-*.json'
librelane-watch:
	@python3 scripts/librelane_watch.py --steps $(LIBRELANE_STEPS) $(LIBRELANE_CONFIGS)

$(BUILD):
	mkdir -p $@

clean:
	rm -rf $(BUILD)
