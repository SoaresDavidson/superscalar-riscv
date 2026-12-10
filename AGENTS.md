# Superscalar RISC-V

Dynamic (out-of-order) superscalar RV64I core in SystemVerilog, built from
Shen & Lipasti, *Modern Processor Design: Fundamentals of Superscalar
Processors*. The book is the conceptual reference; the wiki is the spec.

## Sources of truth, in order

1. `../superscalar-riscv.wiki/Decisoes-de-Projeto.md` — decided and open design
   choices. Do not decide an item marked "em aberto"; stop and ask.
2. `../superscalar-riscv.wiki/<Stage>.md` — behavior of each stage (Fetch, Decode,
   Register-Rename, Dispatch, Issue, Execute, Memory, Completion, Retirement,
   Branch-Prediction, Pipeline-Control).
3. `rtl/<block>/README.md` — the interface contract of an implemented block.
4. Book chapters: 4 (superscalar organization), 5.1 (instruction flow, branch
   prediction), 5.2 (register data flow: rename, reservation stations, ROB),
   5.3 (memory data flow: load/store queues, disambiguation).

When code and wiki disagree, report it instead of silently picking one.

## Fixed parameters

- ISA: RV64I, no multiplier, no divider, no C extension (decided at the
  alignment meeting; wiki decisions 1 and 11). Instruction table and RV64
  encodings in `../superscalar-riscv.wiki/ISA-RV64.md`. Instructions are 32 bits,
  the six formats are the same as RV32, with 32 registers (5-bit specifiers).
- Data width vs instruction width are independent: the DATA is 64 bits, the
  INSTRUCTION is 32 bits. `XLEN = 64` is a module parameter, never a hard-coded
  64 or 32. Registers, PC, immediates (sign-extended to `XLEN`), ALU, AGU and
  branch compare all use `XLEN`. RV64 adds the `W` instructions (`ADDW`,
  `SLLIW`, ...: operate on the low 32 bits, sign-extend the result), `LD`/`SD`/
  `LWU`, and 6-bit `shamt`. There is no MUL/DIV functional unit.
- Width: 3 instructions per cycle for fetch, decode, dispatch and retire.
  Width is a module parameter, never a hard-coded 3.
- Register rename: the core uses the **unified PRF** variant in `rtl/rename/`
  (wiki decision 14). New blocks still talk to rename only in tags, never in
  physical-register indices, so the rest of the pipeline stays variant-agnostic.

- Decode <-> Execute interface: the micro-operation types the Decode
  produces and the Execute consumes live in a single package,
  `rtl/execute/execute_pkg.sv`. That is where `uop_t` lives; there is no
  `rtl/core_pkg.sv` any more. Do not create a second package for the
  same information — two packages both declared `ALU_ADD`, `ALU_SUB`,
  `ALU_SLL`... and Dispatch, which needs both at once, collided. Changing
  those types is a contract change between the two stages: agree it with both
  owners and update the wiki Execute page and the block READMEs in the same
  commit.
- Three widths with similar names, never interchangeable: `REG_W` = 5 is an
  ARCHITECTURAL register `x0`-`x31`; `TAG_W` = `$clog2(PRF_ENTRIES)` is a
  PHYSICAL register, which is what the FUs and the CDB carry; `AGE_W` is a
  position in program order. A destination field on a functional unit is a
  tag, never an architectural number.

## Layout

- `rtl/<block>/` — synthesizable RTL, one directory per pipeline block.
- `tb/unit/<name>_tb.sv` — self-checking unit testbench for module `<name>`.
- `tb/integration/<name>_tb.sv` — self-checking testbench of several blocks
  wired together.
- `tb/isa/<name>_tb.sv` — programs run on the whole core against a reference
  ISA model. Expected to fail while blocks are missing, so it stays out of
  `make test` and CI. Test names are unique across the three folders.
- `docs/desenho_caminho_dados/` — draw.io datapath diagrams.
- `../superscalar-riscv.wiki/` — separate git repository (the GitHub wiki),
  cloned as a sibling of this repo, outside it.
- `docsDecode/` — drafts of wiki pages for the Decode stage, to be moved into
  the wiki repo later. Git-ignored here.

## Commands

- `make test` — every unit and integration testbench, simulated with
  Verilator (requires `verilator` and `g++`); `make test-unit` /
  `make test-integration` / `make test-isa` — one suite; `make test T=decode`
  — one test.
- `make test LEVEL=2` / `LEVEL=3` — after N1, also N2 (the same testbench on
  Icarus over the newest LibreLane netlist, no delays) and N3 (that netlist
  with its SDF), for the tests in `GATE_TESTS`. Commands as in classes 03 and
  04 of `docs/multiplicador-aulas/`; see the README section "Níveis de
  simulação". Testbenches compile with `-DGATE` (the DUT instance drops its
  `#(...)`) and annotate the SDF under `` `ifdef USE_SDF ``.
- `make lint` — Verilator lint over all RTL (requires `verilator`).
- `make test-sram` — `data_mem_tb` over `data_mem_sram` and the sky130 SRAM
  macro model (an OpenRAM copy in `rtl/memory/sky130/`, patched for Icarus earlier).
  `rtl/*/sky130/` folders are outside the RTL list of `make test` and
  `make lint`.
- A test with several parameter sets lists them in `PARAMS_<name>` in the
  Makefile.
- The editor lints too, through `.vscode/settings.json`, and it lints **one
  file at a time** — so that file prepends the package explicitly:
  `verilog.linting.verilator.arguments` ends with
  `rtl/execute/execute_pkg.sv`. **Renaming or moving the package means
  editing that line in the same change**, or every file that imports it
  reports `Package/class 'execute_pkg' not found` followed by a cascade of
  bogus `syntax error, unexpected output` / `unexpected assign` — the port
  types are unknown, so the parser derails. `make lint` keeps passing the
  whole time, because the Makefile passes the package first. After editing
  that setting, reload the VS Code window: the extension reads it at load and
  re-lints a file on save.
- `make lint` covers RTL only, never `tb/`. The editor does lint testbenches
  with `-Wall`, so warnings can show up there that `make lint` never reports.

## RTL conventions

- SystemVerilog that Verilator and slang (LibreLane) accept. `always_ff` for state,
  `always_comb` for logic, `logic` everywhere; no latches.
- Synchronous active-high `reset`; `flush` cancels speculative state.
- Handshakes are `valid`/`ready`; a transfer happens when both are high.
- `x0` never allocates a tag and always reads 0.
- Identifiers and code comments in English; docs and wiki in Portuguese.

### Simulation: Verilator (measured, not guessed)

`make test` builds each testbench with Verilator (`--binary --timing`), the
same tool `make lint` and LibreLane already use. CI and the `Dockerfile` run
the official image `verilator/verilator:v5.054`; use that version locally
too. The Ubuntu 26.04 package (5.032) is NOT enough: it loses a flag set
inside the `always @(negedge clk)` monitor of core_tb and backend_tb (adding
a `$display` in the same `if` makes it work again), so their coverage checks
fail while the core itself runs the same cycles.

- **Two states, no `x`.** A register without reset starts at 0. A testbench
  cannot use `x` as "don't care" (decode_tb marks the fields it checks in a
  `care` mask instead) nor expect `x` with `===`. A missing reset that Icarus
  showed as `x` passes silently here: write the reset.
- **Drive inputs away from the clock edge.** An input that changes in the
  same time step as `posedge clk` is a race, and Verilator and Icarus resolve
  it differently. Change inputs after `#1` past the edge or on `negedge`, and
  let a continuous `assign` settle (`#1`) before a task reads its output: a
  task that sets `x = 1` and reads `assign y = !x` in the same step sees the
  old `y`. Keep the clock period longer than the `#1` steps a testbench takes
  between two edges.
- **Warnings stop the build.** Tests build with `-Wno-WIDTH` only (width
  slips in testbench code; `make lint` checks the RTL with `-Wall`). A
  branch that never runs still elaborates: an out-of-range select there
  reports `SELRANGE` (decode_tb at `WIDTH = 1`); turn it off in that file
  with `/* verilator lint_off SELRANGE */`, not in the Makefile.
- **A case statement has one `default`.** Icarus took the first of two;
  Verilator rejects the file.
- Each parameter set builds in its own folder under `build/`; Verilator skips
  the C++ rebuild when its inputs did not change.

Older RTL still carries workarounds for Icarus 12/13 limits that Verilator
does not have: struct fields copied to wires through `assign` before an
`always_*` reads them, `s = arr[i]; s.field` instead of `arr[i].field`, no
`break`, no `inside`, explicit casts on enums from `?:`. New code does not
need them; there is no need to remove them either.

Width casts, not bit-selects: `PB'(k)`. Implicit truncation (`p = k`) fails
`make lint` with Verilator `WIDTHTRUNC`.

## Toolchain note

The core has **no multiplier and no divider** (decisions 1 and 11), so
`-march=rv64i` is the string to build test programs with. With `rv64im` gcc
assumes `MUL`/`DIV`/`REM` exist and emits them for any `*`, `/` or `%`; the
Decode marks every `funct7 = 0000001` encoding illegal, so such a binary traps
instead of running. Test programs must avoid multiplication and division, and
the test flow should scan the binary for those opcodes before running.

## Workflow

- Specify before building: the stage's wiki page must describe the interface
  and behavior before the RTL is written.
- Write the testbench first. It must print `PASS` at the end and call `$fatal`
  on any failed check; never rely on inspecting waveforms.
- A block is done only when `make test` passes. Report failures with output.
- Cover the out-of-order hazards explicitly: same register as source and
  destination, dependencies inside one bundle, full structures (back-pressure),
  flush while results are in flight, and tag reuse after flush.
- Changing a module interface means updating its README and wiki page in the
  same change.
- Final verification (decision 13, reopened): the RV32I scalar pipeline can no
  longer be the reference, since this core is RV64I. A dedicated RV64I reference
  model (an ISA simulator such as Spike, or equivalent) is needed and is not
  decided yet. Do not rely on decision 13 until the group picks a reference.
