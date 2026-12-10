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
