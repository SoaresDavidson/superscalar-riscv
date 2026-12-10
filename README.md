# Superscalar RISC-V

Núcleo RV32IM superescalar dinâmico (fora de ordem) em SystemVerilog, baseado
em Shen & Lipasti, *Modern Processor Design*. A especificação de cada etapa
fica na [wiki](superscalar-riscv.wiki/Home.md) e as decisões de projeto em
[Decisoes-de-Projeto](superscalar-riscv.wiki/Decisoes-de-Projeto.md).

## Estrutura

| Pasta | Conteúdo |
| --- | --- |
| `rtl/<bloco>/` | RTL sintetizável, uma pasta por bloco do pipeline |
| `tb/unit/` | Testbenches auto-verificáveis, um por módulo |
| `tb/integration/` | Testbenches de vários módulos ligados (até o core inteiro) |
| `docs/desenho_caminho_dados/` | Diagramas do caminho de dados (draw.io) |
| `superscalar-riscv.wiki/` | Wiki do projeto (repositório git separado) |

## Requisitos

- [Verilator](https://www.veripool.org/verilator/) 5.054, para `make test` e
  `make lint`. O CI e o `Dockerfile` usam a imagem oficial
  `verilator/verilator:v5.054`. O pacote do Ubuntu 26.04 (5.032) simula errado
  o monitor do `core_tb` e do `backend_tb`.
- um compilador C++ (`g++`): o Verilator gera C++ e compila um binário por
  testbench
- GNU Make

## Compilando e testando com o Makefile

Todos os comandos são executados na raiz do repositório. Para aprender a
ferramenta em si, veja o tutorial [Make](superscalar-riscv.wiki/Makefile.md)
na wiki.

| Comando | O que faz |
| --- | --- |
| `make test` | Roda **todos** os testbenches (unitários e de integração) |
| `make test-unit` | Roda só os de `tb/unit/` |
| `make test-integration` | Roda só os de `tb/integration/` |
| `make test T=register_rename` | Roda só um testbench |
| `make test T="register_rename rob"` | Roda uma lista de testbenches |
| `make register_rename` | Atalho: o nome do teste também é um alvo |
| `make test-sram` | Roda o `data_mem_tb` sobre as macros SRAM do sky130 (modelo da macro em `rtl/memory/sky130/`) |
| `make test LEVEL=2` / `LEVEL=3` | Além do N1 (RTL), roda o N2 (netlist do LibreLane, sem atraso) e, com `LEVEL=3`, o N3 (netlist com o SDF). Ver [Níveis de simulação](#níveis-de-simulação-n1-n2-e-n3) |
| `make lint` | Verifica todo o RTL com o Verilator |
| `make clean` | Apaga a pasta `build/` com os binários de simulação gerados |

Um teste que passa imprime `PASS`. Se algum falhar, o `make` para, imprime
`<teste> (<parâmetros>) FAIL` e termina com código de saída diferente de zero.

### Adicionando um teste

O Makefile descobre os testes pelos nomes dos arquivos, sem lista manual:

- todo arquivo `.sv` dentro de `rtl/` entra na compilação;
- cada `tb/unit/<nome>_tb.sv` ou `tb/integration/<nome>_tb.sv` vira um teste
  chamado `<nome>`; o nome não pode se repetir entre as duas pastas;
- o módulo de topo do testbench precisa se chamar `<nome>_tb`;
- o testbench imprime `PASS` no final e chama `$fatal` quando uma verificação
  falha.

O Verilator simula com dois estados: não existe `x`, e um registrador sem
reset começa em 0. Um teste não pode usar `x` como "não importa" nem esperar
`x` numa comparação com `===`. Mude as entradas do DUT longe da borda do
clock (depois de um `#1` ou na borda de descida): uma entrada que muda no
mesmo instante da borda de subida é uma corrida, e o resultado depende do
simulador.

Exemplo: criar `tb/unit/rob_tb.sv` com `module rob_tb;` já faz
`make test T=rob` funcionar.

### Níveis de simulação (N1, N2 e N3)

Os níveis são os das aulas 03 e 04 de `docs/multiplicador-aulas/`. Cada nível
roda o mesmo testbench; muda o que fica no lugar do DUT.

| Nível | Comando | DUT | Simulador |
|---|---|---|---|
| N1 | `make test` | RTL | Verilator |
| N2 | `make test LEVEL=2` | netlist do LibreLane com os modelos funcionais das células (`-DFUNCTIONAL`), sem atraso | Icarus |
| N3 | `make test LEVEL=3` | a mesma netlist, com os modelos de célula com `specify` e o SDF do corner `max_ss_100C_1v60` (o mesmo do STA) | Icarus (`-gspecify`) |

`LEVEL=3` roda N1, N2 e N3, nessa ordem, e para no primeiro que falhar.
Exemplo, um bloco nos três níveis:

```sh
make test T=store_buffer LEVEL=3
```

O N2 e o N3 são os comandos da aula, montados na regra de teste do Makefile
(`make -n T=store_buffer LEVEL=3` mostra cada um):

```sh
iverilog -g2012 -DGATE -DFUNCTIONAL -DUNIT_DELAY=#0 ... <testbench> $CELLS/primitives.v $CELLS/sky130_fd_sc_hd.v <netlist>
iverilog -g2012 -DGATE -gspecify -DUSE_SDF -DSDF_FILE='"<sdf>"' ... <testbench> $CELLS/primitives.v build/sky130_fd_sc_hd__so_specify.v <netlist>
```

- A netlist é a do run mais novo do bloco,
  `rtl/<bloco>/runs/<run>/final/nl/<módulo>.nl.v` (o nome do run termina na
  data, então o último em ordem alfabética é o mais novo). O SDF fica no
  mesmo run, em `final/sdf/max_ss_100C_1v60/`.
- Diferente da aula, o N3 roda sem `-ginterconnect`: as células recebem os
  atrasos do SDF (`IOPATH`), e os fios ficam sem atraso. O Icarus 13 aplica
  os atrasos de fio (`INTERCONNECT`) na unidade de tempo do testbench, e não
  no 1 ns do SDF. Medido no fetch: o fio de 0,291 ns da porta `clk` até a
  árvore de clock virou 29,1 ns com o testbench em 100 ns e 2,91 ns com ele em
  10 ns, e o clock chegava aos flops depois de o testbench ler as saídas. Na
  aula o testbench era em 1 ns, onde o fator é 1. Os fios aqui têm dezenas de
  ps (centenas, no máximo); o efeito deles fica com o STA.
- `build/sky130_fd_sc_hd__so_specify.v` é a biblioteca de células com a
  correção do `specify` da aula 04, gerada uma vez por
  `scripts/patch_sky130_delays.py`, sem religar as portas (o Icarus 13 só
  precisa da correção do `specify`).
- Pré-requisitos: Icarus Verilog 13, `python3`, o PDK sky130 em `~/.ciel` (o
  mesmo que o LibreLane usa; outra pasta vai em `PDK_ROOT`) e um run do
  LibreLane do bloco.

Só os testes da lista `GATE_TESTS` do Makefile têm N2 e N3; os outros rodam só
o N1. Para pôr um teste no N2 e no N3:

- o testbench é compilado com `-DGATE`. A netlist não tem parâmetros, então a
  instância do DUT perde o `#(...)` dentro de um `` `ifdef GATE ``, e os
  valores do testbench têm de ser os da síntese. Um conjunto de `PARAMS_<teste>`
  que muda o DUT não serve; um que muda só o testbench (o `MODE` do
  `data_mem_tb`) vai em `GATE_PARAMS_<teste>`;
- o testbench chama o `$sdf_annotate` dentro de `` `ifdef USE_SDF ``, como o
  da aula;
- no N3, um modelo do testbench que muda uma entrada do DUT na borda do clock
  (a memória de instruções do `fetch_tb`, o `data_mem` do `load_pipe_tb`)
  responde 10 ns depois (`#0.1`), o atraso de entrada que o STA supõe. Na
  própria borda, a entrada nova chegaria aos flops antes do clock, que passa
  pela árvore de clock: uma violação de hold do testbench, não do circuito;
- a netlist achata a hierarquia e os structs: um sinal interno lido como
  `dut.x` deixa de existir. O testbench precisa conferir só as portas, ou
  deixar essa parte fora com `` `ifndef GATE ``;
- o que muda de um teste para outro fica em variáveis do Makefile:
  `NETLIST_<teste>` (netlist de outro módulo ou de outro config),
  `GATE_FILES_<teste>` (RTL que o testbench instancia além do DUT, modelo de
  macro), `GATE_DEFS_<teste>` e `GATE_PARAMS_<teste>`.

Tempo: os testbenches não têm `` `timescale ``; o `iverilog` recebe
`+timescale+100ns/1ps` num arquivo de comandos (`-c`), então cada `#1` do
testbench vale 100 ns, bem mais que qualquer caminho da netlist (poucos ns), e
o clock dos testbenches (`#5` por meio período) fica em 1 us. O N3 confere a
lógica com os atrasos reais, mas num clock mais lento que o de 50 ns: o setup
no período alvo fica com o STA do LibreLane. A netlist vem depois das
bibliotecas de células na linha de comando e herda delas o
`` `timescale 1ns/1ps ``, a unidade do SDF.

O N3 leva de alguns segundos a 20 minutos por teste, quase todo na anotação
do SDF; rode vários com `-j`.

O core tem só o N2, com quatro programas curtos do `core_isa_tb`
(`GATE_PARAMS_core_isa`). Sem acesso aos barramentos internos, ele confere a
ordem dos commits e a memória de dados no fim, mas não os valores dos
registradores. O `data_mem` (sobre o `data_mem_sram`) também fica só no N2:
o modelo da macro SRAM não tem bloco `specify`, e o Icarus aborta ao anotar o
SDF dela. O `retire_team_tb` fica só no N1: ele lê
`dut.retire_commit_valid`, que não existe na netlist.

### Docker

Para não instalar as ferramentas na máquina, use a imagem do `Dockerfile`, que
é a mesma do CI (Verilator 5.054, g++ e make). Construa uma vez:

```sh
docker build -t superscalar-riscv .
```

e rode os alvos do Makefile com o repositório montado em `/work`:

```sh
docker run --rm -v "$PWD":/work superscalar-riscv            # make test
docker run --rm -v "$PWD":/work superscalar-riscv make lint
docker run --rm -it -v "$PWD":/work superscalar-riscv bash   # shell no container
```

### Síntese física (LibreLane)

`make librelane` roda o LibreLane 3.0.17 dentro da imagem oficial
(`Dockerfile.librelane`). A máquina precisa só de docker e de um PDK baixado pelo
Ciel em `~/.ciel` (outro caminho: `make librelane PDK_ROOT=/caminho`).

Sem argumentos, `make librelane` roda o exemplo `spm` do LibreLane em
`build/spm`, só para conferir que o flow e o PDK funcionam. O topo
`rtl/core` ainda não tem config: a Branch Unit e o Memory não existem e
aparecem nele como portas. Para rodar o flow de um bloco, passe a config dele, com caminho a
partir da raiz do repositório:

```sh
make librelane                                     # exemplo spm
make librelane LIBRELANE_CONFIG=rtl/rename/config.json   # bloco de rename
make librelane-all -j4                             # todas as configs rtl/*/config*.json
make -s librelane-status                           # progresso da última rodada de cada config
make librelane-watch                               # o mesmo, ao vivo e navegável (j/k, Enter abre os logs, x roda a config)
make librelane-watch LIBRELANE_CONFIGS='rtl/memory/config-*.json'  # só algumas configs
make librelane-run/rtl/rename/config.json LIBRELANE_TAG=util25 \
  LIBRELANE_FLAGS='--to OpenROAD.GlobalRouting -c FP_CORE_UTIL=25'  # só até o roteamento global, com um valor trocado
```

Os resultados ficam em `runs/`, ao lado da config.
