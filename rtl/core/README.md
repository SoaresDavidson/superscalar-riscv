# `core` — topo do processador

Liga todos os blocos que já existem, o Memory inclusive (`store_buffer`,
`load_buffer`, `load_pipe`) e a Branch Unit. Ficam como porta do `core` as
memórias de instruções e de dados. Um testbench faz o papel delas.

```
fetch -> PipeFifo -> decode -> dispatch -> PRFRename -> rs_int -> alu R (src1, src2)
                                                     -> rs_int -> alu I (src1, imm)
                                                     -> rs_int -> branch_unit -> redirect ao ROB
                                                     -> rs_mem -> agu -> store_buffer, load_buffer
                                                                      -> load_pipe -> (porta da memória de dados)
                                        -> retire_team (ROB) -> commit -> PRFRename, store_buffer, load_buffer
alu R / alu I / branch_unit / agu / load_pipe -> completion -> PRFRename, RS, ROB
```

A memória de dados fica fora, como a de instruções: na síntese entra no lugar
dela o `data_mem_sram` (duas macros SRAM do sky130), e na simulação o
`data_mem`.

Tipos: `rtl/execute/execute_pkg.sv` e `rtl/dispatch/dispatch_pkg.sv`.

## Parâmetros

| Parâmetro | Padrão | Significado |
|---|---|---|
| `W` | 3 | largura; o `retire_team` exige 3 |
| `RESET_PC` | `0` | PC depois do reset (repassado ao `fetch`; valor ainda não decidido) |
| `FQ_DEPTH` | 4 | bundles no `PipeFifo` entre Fetch e Decode |
| `DEEP2` | 0 | variante do `retire_team` |

Contagens internas fixas: 4 barramentos de write-back, 7 portas de leitura do
PRF (0-1 ALU R, 2-3 Branch Unit, 4-5 AGU, 6 ALU I) e 5 portas de resposta do
ROB. Tabela de ligação em `rtl/issue/README.md`.

As duas ALUs inteiras (decisão 18) são a mesma `alu` com `IMM_ONLY` diferente:
`u_alu_r` lê `src1` e `src2`, `u_alu_i` lê só `src1` e toma o segundo operando
do `imm`, então duas instruções inteiras executam no mesmo ciclo. A `rs_int`
escolhe o pipeline com `alu_pipe_of(op, use_imm)` e tem um seletor para cada.
Medido no `core_tb`: 238 para 196 ciclos com memória de 1 ciclo.

## Portas

### Memória de instruções

| Porta | Dir. | Significado |
|---|---|---|
| `imem_addr[W]` | saída | endereço de cada slot (o `imem_addr` do `fetch`) |
| `imem_rdata[W]` | entrada | instrução do endereço do ciclo anterior (memória síncrona) |

### Memória de dados

As portas do `data_mem` (`rtl/memory/README.md`), com o prefixo `dmem_`. A
leitura vem do `load_pipe`; a escrita, do `store_buffer`.

| Porta | Dir. | Significado |
|---|---|---|
| `dmem_rd_valid`, `dmem_rd_addr` | saída | pedido de leitura, endereço alinhado em 8 bytes |
| `dmem_rd_ready` | entrada | a memória aceita a leitura |
| `dmem_rd_resp_valid`, `dmem_rd_resp_data` | entrada | a palavra lida, L ciclos depois do aceite |
| `dmem_wr_valid`, `dmem_wr` (`dmem_wr_t`: `addr`, `data`, `strb`, do `memory_pkg`) | saída | escrita de um store que saiu do store buffer |
| `dmem_wr_ready` | entrada | a memória aceita a escrita |

### Violação de ordem de memória

Não há porta. As saídas `viol_valid`/`viol_age` do `load_buffer` (um store
executou depois de um load mais novo que leu os mesmos bytes) vão direto às
entradas de mesmo nome do `retire_team`, por fios internos do `core`. O ROB
marca a entrada do store e, no commit dele, descarta tudo que é mais novo e
manda o Fetch para `pc_do_store + 4`, sem trap (decisão 17). Uma violação é um
evento normal; os testbenches só a contam, lendo `u_core.viol_valid` por
hierarquia.

### Observação

| Porta | Dir. | Significado |
|---|---|---|
| `commit_valid[W]`, `commit_rd[W]`, `commit_tag[W]` | saída | commits de registrador, em ordem de programa |
| `rob_empty` | saída | ROB vazio |

## Comportamento

- **Fetch -> Decode** passa por um `PipeFifo`, com o bundle empacotado como
  `{slot_valid, pc, inst}`. A FIFO esvazia no flush do ROB e no redirect do
  Decode (`JAL`), porque os bundles atrás do `JAL` estão no caminho errado.
- **Flush** é o do `retire_team` e é total: Decode, Dispatch, rename, as duas
  RS e a FIFO esvaziam, e o Fetch segue o `be_redirect_pc`. As FUs só têm
  flush seletivo por idade, então o `core` bloqueia pedidos novos durante o
  flush (`req_valid && !flush`) e liga `flush_age = 0`. Nenhum pedido entra
  numa FU no ciclo do flush, o `completion` descarta o que sai dela nesse
  ciclo, e o registrador de saída esvazia na borda.
- **Memory**: o Dispatch reserva as entradas dos dois buffers (`sb_*`,
  `lb_*`) e o índice e a cor seguem com a uop até a AGU. Um store vai ao
  `store_buffer` (e à checagem de violação do `load_buffer`) no ciclo em que
  sai da AGU, menos no ciclo do flush. Um load vai ao `load_pipe`, que pode
  recusá-lo: o `resp_ready` da AGU é `!agu_is_load || agu_ready` do
  `load_pipe` (o `completion` está sempre pronto). Um load com exceção é
  aceito pelo `load_pipe` e responde ao ROB pela porta 2 do `completion`. O
  `st_commit`/`ld_commit` do ROB libera as entradas, e o `lsu_ready` vem do
  `store_buffer` (sempre 1).
- **CSR**: sem instruções de CSR executando ainda. `mtvec_wr_*` e `csr_rd_*`
  do `retire_team` estão desligados, e `rob_sys_kind` é 0 (o `uop_t` não
  carrega o tipo de instrução de sistema).

## Pendências

- **Branch Unit**: o `redirect` vai ao ROB, que faz o flush total quando o
  desvio chega à cabeça. O redirect antecipado ao Fetch e o flush seletivo por
  `redirect.age` ficam para depois; as RS só têm flush total (Issue, item 3).
- **Violação de ordem de memória**: o flush é total, então refaz também as
  instruções corretas entre o store e o load. Recomeçar no PC do load espera
  o flush seletivo por idade (decisão 17).
- **`fence`**: o `sb_empty` do `store_buffer` fica desligado (decisão 9, em
  aberto).
- **`out_slot_kill`** do Decode fica desligado: os slots mortos já chegam com
  `uop.valid = 0` (rtl/decode/README.md).

## Teste

```sh
make test T=core   # tb/integration/core_tb.sv, DEEP2 = 0 e 1, MEM_LAT = 1, 5 e 50
```

O testbench liga um `data_mem` com latência de leitura `MEM_LAT` às portas
`dmem_*` e roda um programa buscado pelo Fetch, em seções:

1. ALU: dependências dentro do bundle, mesmo registrador como fonte e destino,
   `x0` como destino, estouro de 32 bits.
   Em seguida, uma violação de ordem de memória: um `SD` cujo dado sai de uma
   cadeia de 9 operações de ALU e um `LD` mais novo do mesmo endereço, com a
   base pronta. O `LD` executa antes e lê o valor velho; quando o `SD`
   executa, o `load_buffer` acusa a violação, e o commit do `SD` faz flush e
   busca o `LD` de novo, que então lê o valor do store.
2. Loads de todos os tamanhos e sinais, load para `x0` e load cujo endereço
   vem de outro load.
3. Uma barreira: um registrador soma todos os valores lidos.
4. Store seguido de load no mesmo endereço. A base do load sai de contas de
   ALU sobre o dado do store, então o store executa antes. Um load mais
   antigo e lento segura o commit dos stores: um load recebe o dado por
   forwarding, e outro, coberto só em parte por um `SB`, espera o store sair
   e é reemitido.
5. O mesmo padrão com 15 loads para `x0` esperando um `SB`: enchem o load
   buffer.
6. 14 stores de todos os tamanhos, mais do que o store buffer comporta.
7. Uma cadeia longa de ALU.
8. Um `LD` desalinhado. A exceção faz o ROB dar flush e mandar o Fetch para o
   `mtvec`. As instruções atrás do `LD`, loads inclusive, estão em voo e não
   podem fazer commit; o handler lê `x20`, que uma delas sobrescreveu de forma
   especulativa, e isso confere que o rename voltou ao mapeamento do commit e
   reusou as tags liberadas.

O testbench compara o fluxo de commit (registrador e valor) com um modelo de
referência e confere loads e stores no commit, um flush para o `mtvec` e os
de violação para o PC seguinte ao `SD` (e nenhum outro destino), nenhum
commit depois do handler, o Fetch seguindo adiante e a memória de dados final
contra a referência. Também exige que os casos tenham acontecido: a violação e
o flush dela, forwarding, load reemitido e back-pressure. Com `MEM_LAT >= 20`, exige ainda load buffer e store buffer
cheios e uma leitura em voo no flush; com memória rápida os loads terminam
antes de encher o buffer.

Não há rodada com latência 0: o `data_mem` é síncrono, com latência mínima 1.

### Suíte de ISA

```sh
make test-isa      # tb/isa/core_isa_tb.sv, DEEP2 = 0 e 1
```

Roda 25 programas curtos, um por recurso do RV64I, cada um a partir do reset,
e compara com um modelo de referência RV64I escrito no próprio testbench:
fluxo de commit (registrador e valor), nenhum commit depois do fim do programa
ou de um trap, contagem de loads e stores e conteúdo final da memória de
dados. Um programa que falha não interrompe os outros: o relatório no fim
lista todos, com o motivo de cada falha. Um programa que fica 400 ciclos sem
commit é dado como travado, e a mensagem aponta a primeira instrução depois
do último commit.

A suíte falha de propósito enquanto faltar RTL, por isso fica fora do
`make test` e do CI. Hoje passam 23 de 25. As falhas são:

| Programas | Motivo |
|---|---|
| `ecall`, `ebreak` | o ROB faz commit de `ECALL`/`EBREAK` como instrução comum (`rob_sys_kind` = 0) |

Para `ECALL` e `EBREAK`, a suíte só exige o que o RV64I fixa: nem a instrução
nem as seguintes fazem commit. Para onde o core vai depois do trap (handler ou
parada) depende da decisão 10, que está em aberto, e não é conferido.

O core tem o nível N2 (netlist do LibreLane com as células sem atraso; ver o
[README da raiz](../../README.md#níveis-de-simulação-n1-n2-e-n3)) e não o N3, que levaria horas com 120 mil células:
`make test T=core_isa LEVEL=2` roda quatro programas curtos do `core_isa_tb`
(`hazards`, `store_memory`, `prog_sum_array` e `prog_memcpy`) sobre a netlist,
com `RESET_PC = 0`, o valor padrão com que ela foi sintetizada. Sem os
barramentos internos, o testbench confere a ordem dos commits (o `rd` de cada
um) e a memória de dados no fim, mas não os valores dos registradores nem a
contagem de loads e stores. Sem um run terminado, o N2 usa a netlist da etapa
de síntese. Enquanto o N1 do `core_isa` falhar em `ecall` e `ebreak`, o `make`
para antes do N2; limite o N1 a um programa que passa:
`make test T=core_isa LEVEL=2 PARAMS_core_isa=PROG=23`.
