# `rs_int` e `rs_mem` — contrato de interface

Estações de reserva do estágio Issue. Guardam as instruções aceitas pelo
dispatch até que as duas fontes estejam prontas e a FU esteja livre, e então as
emitem, lendo os operandos do banco físico no mesmo ciclo.

| Módulo | Alimenta | Instruções | Entradas (padrão) | Seletores |
|---|---|---|---|---|
| `rs_int` | ALU R, ALU I e Branch Unit | `FU_ALU`, `FU_BRANCH` | 8 | 3 |
| `rs_mem` | AGU | `FU_AGU` | 4 | 1 |

A `rs_int` tem **um seletor por porta de FU**. As duas ALUs inteiras (decisão
18) são separadas por `alu_pipe_of(op, use_imm)`, não por `fu_of(op)`: a
operação sozinha não distingue, porque `add` e `addi` são as duas `ALU_ADD`.

Especificação: [`docs/rs/RS.md`](../../docs/rs/RS.md). Tipos das entradas
(`rs_int_entry_t`, `rs_mem_entry_t`): `rtl/dispatch/dispatch_pkg.sv`. Tipos
compartilhados (`fu_req_t`, `tag_t`, `xlen_t`, `fu_of`):
`rtl/execute/execute_pkg.sv`.

A organização em duas RS e os tamanhos são uma proposta ainda não registrada
em `Decisoes-de-Projeto` (ver Pendências).

## Parâmetros

| Parâmetro | `rs_int` | `rs_mem` | Significado |
|---|---|---|---|
| `W` | 3 | 3 | escritas por ciclo (largura do bundle) |
| `ENTRIES` | 8 | 4 | número de entradas |
| `WB_N` | 4 | 4 | barramentos de write-back: ALU R, Branch Unit, load, ALU I |

Larguras derivadas: `CNT_W = $clog2(ENTRIES + 1)` (contagem de livres, de 0 a
`ENTRIES`), `SLOT_W` (índice de slot) e `IDX_W` (índice de entrada).

## Portas

### Controle

| Porta | Dir. | Significado |
|---|---|---|
| `clk`, `reset` | entrada | `reset` síncrono, ativo-alto: esvazia a RS |
| `flush` | entrada | esvazia a RS na borda; no mesmo ciclo nenhuma requisição sai |

### Dispatch

| Porta | Dir. | Liga em | Significado |
|---|---|---|---|
| `wr[W]` | entrada | `int_wr` / `mem_wr` | o slot `k` traz uma instrução para esta RS |
| `wr_entry[W]` | entrada | `int_entry` / `mem_entry` | a entrada montada de cada slot |
| `free` | saída | `int_free` / `mem_free` | entradas livres no começo do ciclo |

### Barramentos de write-back

| Porta | Dir. | Significado |
|---|---|---|
| `wb_valid[WB_N]` | entrada | há um resultado no barramento `p` |
| `wb_tag[WB_N]` | entrada | tag escrita pelo barramento `p` |

São os mesmos sinais das portas `wb_*` do `PRFRename`, que precisa ser
instanciado com o mesmo `WB_N` (o padrão dele é 1).

`WB_N` conta quem **escreve registrador**. O ROB (`retire_team`) tem outra
contagem, de quem **termina instrução**: 5 portas de resposta, porque a AGU
também responde a ele (é o que fecha um store). Ligação no `core`:

| Origem | Barramento `wb[p]` (RS e `PRFRename`) | Resposta ao ROB |
|---|---|---|
| ALU R | 0 | 0 |
| Branch Unit | 1 | 1 |
| AGU | — (não acorda ninguém) | 2, **só stores e exceções** |
| Load (LSU) | 2 | 3 |
| ALU I | 3 | 4 |

A ALU I entrou no **fim** das duas listas de propósito: as portas 1, 2 e 3 do
ROB são amarradas ao papel dentro do `retire_team` (a do redirect e as de
exceção), e apensar deixa os índices existentes onde estavam. A porta 4 é de
conclusão simples, como a 0 — a ALU nunca gera exceção, então `XC_PORTS`
continua 3. As duas ALUs **não** compartilham barramento nem porta de ROB:
cada uma tem resultado todo ciclo, e compartilhar as limitaria a uma conclusão
por ciclo, que é exatamente o gargalo que a decisão 18 remove.

O `wb_valid[p]` é `resp_valid && wr_en`: um `beq` responde ao ROB, mas não
anuncia tag. A AGU **não** responde ao ROB por um load sem exceção: o ROB
marcaria o load como terminado antes de o dado voltar, e ele seria efetivado
com o registrador ainda sem valor. O load termina pela porta 3, com o dado.
O `tb/integration/backend_tb.sv` liga tudo assim e falha se a AGU responder
pelos loads.

### FU e portas de leitura do banco

`rs_int` tem três conjuntos, `alu_r_*`, `alu_i_*` e `br_*`; `rs_mem` tem um,
`agu_*`.

| Porta | Dir. | Significado |
|---|---|---|
| `*_req_valid` | saída | há uma instrução pronta para a FU |
| `*_req_ready` | entrada | a FU aceita; transferência na borda com os dois em 1 |
| `*_req` | saída | `fu_req_t` da instrução selecionada |
| `agu_req_lsq_idx`, `agu_req_color` | saída | só na `rs_mem`: `lsq_idx` e `color` da entrada selecionada, ao lado do `agu_req` (decisão 17). Vão para `req_lsq_idx`/`req_color` da `agu` |
| `*_read_tag[2]` | saída | tags das fontes 1 e 2 da instrução selecionada |
| `*_read_valid[2]` | entrada | não usada: sai sempre 1 na emissão (`RS.md`) |
| `*_read_data[2]` | entrada | valores lidos; vão para `src1` e `src2` do `fu_req_t` |

O conjunto `alu_i_*` é a exceção à tabela: `alu_i_read_tag`,
`alu_i_read_valid` e `alu_i_read_data` são **escalares**, não vetores de 2. O
pipeline I toma o segundo operando do `imm`, então lê só `src1`, e a RS entrega
`src2 = 0` no `fu_req_t` (a ALU I de todo modo o ignora).

Portas de leitura do `PRFRename` (`READ_N = 7`): 0 e 1 para `alu_r_*`, 2 e 3
para `br_*`, 4 e 5 para `agu_*`, 6 para `alu_i_*`.

## Comportamento

As entradas guardam só tags (decisão 16 da wiki). Todo ciclo:

| Etapa | Regra |
|---|---|
| Alocação | a k-ésima instrução com `wr = 1` ocupa a k-ésima entrada livre no começo do ciclo, contando da entrada 0 |
| Wakeup | uma fonte com `ready = 0` fica pronta na borda em que um barramento traz `wb_valid = 1` e a sua tag; vale também para a entrada escrita no mesmo ciclo |
| Seleção | RS INT: por porta de FU, a entrada pronta (`busy` e as duas fontes prontas) de menor índice. `fu_of(op)` separa inteiro de desvio e, entre as inteiras, `alu_pipe_of(op, use_imm)` separa tipo R de tipo I; cada entrada tem **um** destino possível, então os três conjuntos de prontos são disjuntos e os seletores não disputam entradas. RS MEM: um acesso por ciclo para a única AGU, loads primeiro e, entre iguais, o mais antigo pelo `age`. Os bits de pronto são os registrados, então quem acorda num ciclo só sai no seguinte |
| Emissão | as tags da entrada selecionada vão para `*_read_tag`; o `fu_req_t` sai no mesmo ciclo com `read_data`; na transferência a entrada fica livre |
| Livres | `free` conta `busy = 0` no começo do ciclo; a entrada liberada por uma emissão aparece no ciclo seguinte |
| Reset e flush | esvaziam todas as entradas, inclusive uma escrita do mesmo ciclo |

Campos do `fu_req_t`:

| Campo | `rs_int` | `rs_mem` |
|---|---|---|
| `src1`, `src2` | `read_data[0]`, `read_data[1]`; no `alu_i_*`, `read_data` e 0 | idem (store: base e dado; load: base e `x0`) |
| `op`, `imm`, `dst_tag`, `wr_en`, `age` | copiados da entrada | copiados da entrada |
| `use_imm`, `pc`, `pred_taken`, `pred_target` | copiados da entrada | 0 (a entrada não tem) |

Garantias para os vizinhos:

- No máximo uma requisição por FU por ciclo; uma requisição parada por
  `req_ready = 0` se mantém igual até ser aceita, e sai uma única vez.
- `req_ready = 0` numa porta **não** segura as outras: os seletores são
  independentes, então a ALU I continua emitindo com a ALU R parada e
  vice-versa (`rs_int_tb`, R17).
- Com `flush = 1`, nenhuma requisição sai naquele ciclo.
- O dispatch nunca manda mais instruções do que `free` (`int_free >= n_int`,
  `mem_free >= n_mem`); a RS não verifica isso.

## Pendências

Ver `docs/rs/RS.md`, "Pontos em aberto". As que mudam esta interface:

- **Organização e tamanhos** (item 0): proposta enviada ao grupo; falta o
  registro em `Decisoes-de-Projeto`.
- **Seleção pela mais antiga** (item 1): na RS INT a seleção continua pelo
  índice; a RS MEM já usa o `age`.
- **Flush seletivo** (item 3): exigiria uma entrada `flush_age`.
- **`pred_taken` / `pred_target`**: chegam em zero até o Fetch prever desvios.

## Testes

| Testbench | Casos | Verificações |
|---|---|---|
| `tb/unit/rs_int_tb.sv` | R1 a R18 | 125 |
| `tb/unit/rs_mem_tb.sv` | M1 a M15 | 107 |
| `tb/integration/backend_tb.sv` | programa de 42 instruções do Decode ao commit, com ALU, AGU, Rename e ROB reais | fluxo de commit inteiro |

Os dois cobrem reset, escrita e emissão com conferência dos campos, RS cheia,
tempo do wakeup, anúncio no mesmo ciclo da escrita, seleção,
back-pressure, `free` contado no começo do ciclo, alocação com buracos, flush
(com escrita e requisição parada no mesmo ciclo) e reuso de tag depois do
flush. O `rs_int_tb` cobre também duas fontes acordadas por barramentos
diferentes e ALU e Branch Unit emitindo no mesmo ciclo; o `rs_mem_tb`, os
campos de load e de store, o store esperando o dado e a seleção da RS MEM:
loads antes de stores (inclusive de um store mais antigo), o mais antigo entre
iguais, a volta do `age` e um store esperando enquanto chegam loads prontos.
No `rs_int_tb`, a seleção é pelo menor índice.

Dos dois pipelines inteiros (R14 a R18): as duas ALUs emitindo no mesmo ciclo,
cada uma com as suas portas de leitura; as três portas de FU emitindo no mesmo
ciclo; dependência entre os dois pipelines (o consumidor só sai no ciclo
seguinte ao wakeup); back-pressure num pipeline sem travar o outro, nos dois
sentidos; e `lui`, `auipc` e o link do `jal` caindo no pipeline I.

Níveis N2 e N3 (netlist do LibreLane sem atraso e com o SDF; ver o [README da raiz](../../README.md#níveis-de-simulação-n1-n2-e-n3)):
`make test T="rs_int rs_mem" LEVEL=3`, sobre os runs de `config-rs_int.json` e
`config-rs_mem.json`.
