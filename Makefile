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

# Simulation levels, as in classes 03 and 04 of docs/multiplicador-aulas. N1
# is the RTL on Verilator, always run. LEVEL=2 adds N2: the same testbench on
# Icarus over the LibreLane netlist, with the functional cell models (no
# delay). LEVEL=3 also adds N3: the netlist with the cell models that have
# delays (specify blocks) and the SDF of the slowest corner, the one the STA
# signs off. Only the tests in GATE_TESTS have N2 and N3.
#
# N3 runs without -ginterconnect (the class command has it): the cells get the
# delays of the SDF (IOPATH), the wires none. Icarus 13 applies the INTERCONNECT
# delays in the time unit of the testbench (100 ns, see below), not in the 1 ns
# of the SDF: measured on fetch, the 0.291 ns wire from the clk port to the
# clock tree became 29.1 ns at a 100 ns unit and 2.91 ns at 10 ns, and the
# clock reached the flops after the testbench had read the outputs. The class
# testbench ran at 1 ns, where the factor is 1. The wires are a few tens of ps
# (a few hundred at most); their effect stays with the STA.
#
# The testbench is compiled with -DGATE: the netlist has no parameters, so the
# DUT instance drops its #(...) there, and the testbench values must be the
# synthesized ones. With -DUSE_SDF it annotates the SDF (`$sdf_annotate`), as
# the class testbench does. The testbenches have no `timescale; Icarus runs
# them at 100 ns per unit (+timescale+ in a command file), so every #1 step is
# far longer than any path delay of the netlist (a few ns). N3 checks the logic
# with the real delays, but on a 1 us clock (#5 per half period); setup at the
# 50 ns target stays with the STA.
LEVEL ?= 1
ifeq ($(filter $(LEVEL),1 2 3),)
$(error LEVEL must be 1, 2 or 3, not '$(LEVEL)')
endif
GATE_TESTS := PipeFifo completion decode dispatch agu alu fetch rs_int rs_mem data_mem \
              load_buffer load_pipe store_buffer PRFRenameBundle core_isa

# The sky130 cell models of the PDK version LibreLane uses (resolved.json of
# any run), and the copy with delays: patch_sky130_delays.py of class 04,
# without rewiring the ports (Icarus 13 needs only the specify fix).
PDK_VERSION := 8afc8346a57fe1ab7934ba5a6056ea8b43078e71
CELLS       := $(PDK_ROOT)/ciel/sky130/versions/$(PDK_VERSION)/sky130A/libs.ref/sky130_fd_sc_hd/verilog
SPECIFY_LIB := $(BUILD)/sky130_fd_sc_hd__so_specify.v
$(SPECIFY_LIB): scripts/patch_sky130_delays.py | $(BUILD)
	python3 $< $(CELLS)/sky130_fd_sc_hd.v $@ --sem-religar > $@.log

# The netlist of the newest run (the run folders end in a timestamp), and the
# SDF next to it. A test whose netlist module is not the test name, or comes
# from another config, sets NETLIST_<test>.
newest  = $(lastword $(sort $(wildcard $(1))))
NETLIST = $(or $(NETLIST_$@),$(call newest,rtl/*/runs/*/final/nl/$@.nl.v))
SDF     = $(subst /nl/,/sdf/max_ss_100C_1v60/,$(NETLIST:.nl.v=__max_ss_100C_1v60.sdf))

# Per test: GATE_FILES_<test> are extra sources (RTL the testbench instantiates
# besides the DUT, models of macros), GATE_DEFS_<test> extra defines (-D...),
# GATE_PARAMS_<test> the parameter sets to run, one parameter each, only ones
# that leave the DUT as synthesized.
NETLIST_data_mem     = $(call newest,rtl/memory/runs/*/final/nl/data_mem_sram.nl.v)
GATE_FILES_data_mem  := rtl/memory/sky130/sky130_sram_2kbyte_1rw1r_32x512_8.v
GATE_DEFS_data_mem   := -DDATA_MEM_SRAM
GATE_PARAMS_data_mem := $(PARAMS_data_mem)
GATE_FILES_load_pipe  := rtl/memory/data_mem.sv
GATE_PARAMS_load_pipe := $(PARAMS_load_pipe)
# PRFRenameBundle_tb uses 37 PRF entries and 2 write ports, not the 64 and 1 of
# rtl/rename/config.json: config-tb.json synthesizes PRFRename with its values.
NETLIST_PRFRenameBundle = $(call newest,rtl/rename/runs/config-tb_*/final/nl/PRFRename.nl.v)
# The whole core: N2 only (N3 of 120 thousand cells takes hours), on four
# short programs (hazards, store_memory, prog_sum_array, prog_memcpy), its
# data memory in RTL. Without a finished run, the netlist of the synthesis
# step: N2 checks only the logic, which synthesis already fixed.
NETLIST_core_isa = $(or $(call newest,rtl/core/runs/*/final/nl/core.nl.v),\
                        $(call newest,rtl/core/runs/*/*-yosys-synthesis/core.nl.v))
GATE_FILES_core_isa  := rtl/memory/data_mem.sv
GATE_PARAMS_core_isa := PROG=5 PROG=10 PROG=23 PROG=24
# Tests without N3. The core: see above. data_mem: the SDF gives the SRAM
# macro IOPATH delays, but its OpenRAM model has no specify block to take
# them, and Icarus 13 aborts (NULL handle passed to vpi_scan).
NO_N3 := core_isa data_mem

# N2 and N3 of one test, for each set in GATE_PARAMS_<test>: compile with
# iverilog, run with vvp in the build folder (the SDF log lands there), check
# for PASS. $(1) = 2 or 3, $(2) = the iverilog options of that level.
# File order matters. The testbench comes before any `timescale, so it takes
# the default of timescale.cf (100 ns). The netlist comes after the cell
# libraries, so it inherits their `timescale 1ns/1ps, the unit of the SDF.
define gate_sim
set -e; [ -n "$(NETLIST)" ] || { echo "$@ N$(1): no LibreLane run has its netlist"; exit 1; }; \
	for p in $(or $(GATE_PARAMS_$@),none); do \
	  flag=$$( [ $$p = none ] || echo "-P$@_tb.$$p" ); \
	  name="$@ N$(1)$$( [ $$p = none ] || echo " ($$p)")"; \
	  dir=$(BUILD)/$@_n$(1)_$$(echo $$p | tr '=' '_'); mkdir -p $$dir; \
	  echo '+timescale+100ns/1ps' > $$dir/timescale.cf; \
	  iverilog -g2012 -c $$dir/timescale.cf -DGATE $(2) $(GATE_DEFS_$@) $$flag -s $@_tb -o $$dir/sim.vvp \
	    $(PKGS) $< $(CELLS)/primitives.v $(if $(filter 3,$(1)),$(SPECIFY_LIB),$(CELLS)/sky130_fd_sc_hd.v) \
	    $(NETLIST) $(GATE_FILES_$@) > $$dir.log 2>&1 \
	    || { grep -v warning $$dir.log | head -20; echo "$$name BUILD FAIL"; exit 1; }; \
	  out=$$(cd $$dir && vvp -n sim.vvp 2>&1) || true; \
	  echo "$$out" | grep -q PASS || { echo "$$out" | grep -v WARNING | tail -20; echo "$$name FAIL"; exit 1; }; \
	  echo "$$name: $$(echo "$$out" | grep PASS | tail -1)"; \
	done
endef

GATE = $(filter $@,$(GATE_TESTS))
$(TESTS): %: %_tb.sv $(RTL) | $(BUILD) $(if $(filter 3,$(LEVEL)),$(SPECIFY_LIB))
	@set -e; for p in $(or $(PARAMS_$@),none); do \
	  flag=$$( [ $$p = none ] || echo "$$p" | tr ',' '\n' | sed 's/^/-G/' | tr '\n' ' ' ); \
	  dir=$(BUILD)/$@_$$(echo $$p | tr ',=' '__'); \
	  $(VSIM) --top-module $@_tb $$flag --Mdir $$dir -o sim $(RTL) $< > $$dir.log 2>&1 \
	    || { cat $$dir.log; echo "$@ ($$p) BUILD FAIL"; exit 1; }; \
	  out=$$($$dir/sim 2>&1) || true; \
	  echo "$$out" | grep -q PASS || { echo "$$out"; echo "$@ ($$p) FAIL"; exit 1; }; \
	  echo "$@ N1$$( [ $$p = none ] || echo " ($$p)"): $$(echo "$$out" | grep PASS | tail -1)"; \
	done
	@$(if $(GATE),$(if $(filter 2 3,$(LEVEL)),$(call gate_sim,2,-DFUNCTIONAL -DUNIT_DELAY=#0)))
	@$(if $(GATE),$(if $(filter 3,$(LEVEL)),$(if $(filter-out $(NO_N3),$@),$(call gate_sim,3,-gspecify -DUSE_SDF -DSDF_FILE='"$(CURDIR)/$(SDF)"'))))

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
