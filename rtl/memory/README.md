# `memory` — contrato de interface

Blocos do Memory (decisão 17; especificação na wiki, `Memory.md`): o
`store_buffer`, o `load_buffer`, o caminho do load (`load_pipe`) e a memória
de dados (`data_mem`, e `data_mem_sram` para a síntese). O `core` instancia
o `store_buffer`, o `load_buffer` e o `load_pipe`; a memória de dados fica
fora, nas portas `dmem_*` do `core` (`rtl/core/README.md`).

## `memory_pkg`

Structs que trafegam entre os blocos do Memory. Cada um é só a carga útil:
`valid`/`ready` continuam portas separadas, como no `fu_resp_t`.

| Tipo | Campos | Liga |
|---|---|---|
| `ld_info_t` | `idx`, `addr`, `op`, `color`, `dst_tag`, `age` | `load_buffer` → `load_pipe` (reemissão) |
| `fw_req_t` | `addr`, `op`, `color` | `load_pipe` → `store_buffer` (busca) |
| `fw_resp_t` | `match`, `full`, `data`, `idx` | `store_buffer` → `load_pipe` (resposta, combinacional) |
| `ld_ex_t` | `ld` (`ld_info_t`), `fw` (`fw_resp_t`) | `load_pipe` → `load_buffer`; o `load_buffer` não lê `fw.data` |
| `st_chk_t` | `addr`, `op`, `age` | store que saiu da AGU → `load_buffer` (violação); o `core` monta a partir do `agu_resp` |
| `dmem_wr_t` | `addr`, `data`, `strb` | `store_buffer` → `data_mem`/`data_mem_sram`, pelas portas `dmem_wr*` do `core` |

Funções usadas pelos blocos do Memory, escritas uma vez: `byte_mask` (bytes da
palavra que um acesso toca), `lane` (dado deslocado para esses bytes), `dw_of`
(número da palavra de 64 bits), `load_extract` (resultado do load a partir da
palavra: desloca, corta pelo tamanho e estende o sinal ou completa com zeros)
e, por tipo de ponteiro, `sb_ptr_idx`/
`sb_ptr_dist` e `lb_ptr_idx`/`lb_ptr_dist` (índice sem o bit de volta e
distância entre dois ponteiros). Os tipos básicos (`sb_ptr_t`, `lsq_idx_t`,
...) e os tamanhos continuam no `execute_pkg`.

## `store_buffer`

Guarda os stores que ainda não gravaram na memória, em ordem de programa.
Cada entrada passa por *livre* → *reservada* (Dispatch) → *finished* (AGU de
store) → *completed* (commit do ROB) → *livre* (gravada na memória). Detalhes
e a tabela de portas: wiki `Memory.md`, "Store buffer: interface do bloco".

### Parâmetros

| Parâmetro | Padrão | Significado |
|---|---|---|
| `W` | 3 | largura do bundle: reservas e commits por ciclo |

`SB_ENTRIES` (12), `SB_PTR_W` e o tipo `sb_ptr_t` vêm do `execute_pkg`. Os
ponteiros contam o índice módulo 12 e têm um bit de volta (`sb_ptr_add`,
`sb_ptr_prev`).

### Portas

| Grupo | Portas |
|---|---|
| Controle | `clk`, `reset`, `flush` |
| Dispatch | `sb_alloc[W]` (entrada); `sb_free`, `sb_tail` (saída) |
| AGU (store) | `st_valid`, `st_resp`, `st_data`, `st_op`, `st_idx` (entrada) |
| ROB | `st_commit[W]` (entrada); `lsu_ready` (saída, sempre 1) |
| Memória de dados | `wr_valid`, `wr` (`dmem_wr_t`) (saída); `wr_ready` (entrada) |
| Load buffer | `ret_valid`, `ret_idx` (saída): o store que saiu no ciclo |
| Busca do load | `fw_req` (`fw_req_t`, entrada); `fw_resp` (`fw_resp_t`, saída, combinacional) |
| `fence` | `sb_empty` (saída) |

### Garantias

- A AGU nunca espera pelo store buffer: a reserva no Dispatch garante o lugar.
- Uma resposta com exceção não preenche a entrada; ela fica *reservada*, não
  aparece na busca e é liberada pelo flush do trap.
- O commit só move o ponteiro `commit_ptr`; a escrita na memória sai do `head`, uma
  por ciclo, quando `wr_ready = 1`. O `retire_team` faz commit de no máximo
  um store por ciclo, mas o buffer conta todos os bits de `st_commit`.
- `wr.addr` é alinhado em 8 bytes, `wr.data` já traz os bytes na posição e
  `wr.strb` marca os bytes gravados.
- A entrada (`sb_ent_t`) guarda o store na forma que a busca e a escrita usam:
  `dw` (número da palavra de 64 bits), `mask` (bytes gravados) e `lane` (dado
  deslocado para esses bytes). A AGU calcula os três uma vez, na escrita da
  entrada, e o buffer não guarda o endereço de byte nem o `op`.
- No flush, as entradas *reservada* e *finished* voltam a *livre* e o `tail`
  recua para o `commit_ptr`. As *completed* ficam e continuam visíveis para os
  loads. Um `st_commit` do mesmo ciclo é aplicado antes do flush.
- A busca considera as entradas *finished* e *completed* do `head` até a cor
  do load e devolve o store mais novo que se sobrepõe a ele (`fw_resp.idx`).
  `fw_resp.full` diz se esse store cobre todos os bytes do load; só então
  `fw_resp.data` serve como dado. Uma cor que já saiu do buffer não seleciona
  nada.
- A busca testa todas as entradas em paralelo e escolhe o store mais novo sem
  percorrer as entradas em ordem: uma entrada vence quando nenhuma outra que
  também se sobrepõe ao load é mais nova que ela. Saber se uma entrada é mais
  nova que outra depende só do `head`, não do load, e a resposta sai por um mux
  AND-OR. Antes, um laço guardava o melhor store até então e comparava cada
  entrada com ele; isso punha 12 comparadores e muxes em série, e era o caminho
  crítico do bloco no LibreLane.

## `load_buffer`

Guarda cada load do Dispatch até o commit, em ordem de programa. Cada entrada
passa por *livre* → *reservada* (Dispatch) → *finished* (leu o dado, da
memória ou por forwarding) ou *esperando* (um store mais antigo cobre só parte
dos bytes) → *livre* (commit). Não lê a memória nem devolve o dado: recebe o
resultado de cada execução e decide se o load termina ou espera. Tabela de
portas: wiki `Memory.md`, "Load buffer: interface do bloco".

### Parâmetros

| Parâmetro | Padrão | Significado |
|---|---|---|
| `W` | 3 | largura do bundle: reservas e commits por ciclo |

`LB_ENTRIES` (16), `LB_PTR_W` e o tipo `lb_ptr_t` vêm do `execute_pkg`.

### Portas

| Grupo | Portas |
|---|---|
| Controle | `clk`, `reset`, `flush` |
| Dispatch | `lb_alloc[W]` (entrada); `lb_free`, `lb_tail` (saída) |
| Execução do load | `ex_valid`, `ex` (`ld_ex_t`) (entrada); `ex_done` (saída) |
| Store que saiu | `ret_valid`, `ret_idx` (entrada, do `store_buffer`) |
| Reemissão | `reissue_valid`, `reissue` (`ld_info_t`) (saída); `reissue_ready` (entrada) |
| Execução do store | `sx_valid`, `sx` (`st_chk_t`) (entrada) |
| Violação | `viol_valid`, `viol_age` (saída, combinacional) |
| ROB | `ld_commit[W]` (entrada) |

### Garantias

- `ex_done = 0` só com cobertura parcial (`ex.fw.match && !ex.fw.full`): o load
  passa a *esperando* pelo store `ex.fw.idx`. Se esse store sai no mesmo ciclo,
  o load já fica pronto para reemissão.
- Um load *esperando* só acorda com o store certo: `ret_idx` precisa casar com
  índice e bit de volta.
- A reemissão oferece o load pronto mais antigo. Aceito, ele volta
  a *reservada* até executar de novo pela porta de execução. Nada é oferecido
  no ciclo do flush.
- "Mais antigo" é o reservado primeiro: o buffer é alocado em ordem de
  programa, então essa ordem coincide com o `age`. A escolha usa uma matriz de
  idade, sem subtração de `age`: um bit por par de entradas (`N*(N-1)/2`, 120
  para 16 entradas), "a entrada i é mais antiga que a j". A reserva de uma
  entrada escreve todos os pares dela: é mais nova que toda entrada já no
  buffer e, no mesmo ciclo, o slot menor é o mais antigo. Commit e flush não
  mexem na matriz; os bits de uma entrada livre ficam velhos, a seleção os
  ignora (só olha entradas prontas) e a próxima reserva os reescreve. A
  vencedora é `pronta[i] & AND_j(!pronta[j] | mais_antiga[i][j])`, um one-hot
  que escolhe a entrada inteira por AND-OR. Cada entrada guarda o load como
  executou, num `ld_info_t` (`idx`, `addr`, `op`, `color`, `dst_tag`, `age`),
  e `reissue` é esse struct. O `idx` guardado é o próprio ponteiro da
  entrada, com o bit de volta, que não muda enquanto ela está em uso.
- A violação compara o store que executa com os loads *finished* mais novos
  que ele e com o load que termina no mesmo ciclo. Loads *reservada* ou
  *esperando* não entram: ainda não leram nada.
- No `core`, `viol_valid`/`viol_age` vão às entradas de mesmo nome do
  `retire_team`, que marca o store e faz o flush no commit dele, com o Fetch
  recomeçando em `pc_do_store + 4` (decisão 17). O `core` não os expõe em
  porta; os testbenches leem `u_core.viol_valid` por hierarquia.
- No flush, todas as entradas sem commit voltam a *livre*, e o `tail` vai para
  o `head` (depois do `ld_commit` do mesmo ciclo).

## `data_mem`

Memória de dados de simulação: 1R1W, palavra de 64 bits, little-endian,
*byte enable* na escrita, conteúdo inicial por `$readmemh`. Tabela de portas e
contrato: wiki `Memory.md`, "Memória de dados síncrona".

| Parâmetro | Padrão | Significado |
|---|---|---|
| `LAT` | 1 | latência da leitura, em ciclos (≥ 1) |
| `DEPTH` | 512 | palavras de 64 bits (512 = 4 KB, como as macros) |
| `STALL_PCT` | 0 | porcentagem de ciclos com `rd_ready = 0`, ao acaso (testes) |
| `INIT_FILE` | `""` | arquivo do `$readmemh`, uma palavra por linha |

| Grupo | Portas |
|---|---|
| Controle | `clk`, `reset` |
| Leitura | `rd_valid`, `rd_addr` (entrada); `rd_ready`, `rd_resp_valid`, `rd_resp_data` (saída) |
| Escrita | `wr_valid`, `wr` (`dmem_wr_t`) (entrada); `wr_ready` (saída) |

### Garantias

- A leitura aceita numa borda responde `LAT` ciclos depois, em ordem, sem
  `ready`. Fora do ciclo da resposta, `rd_resp_data` é `x`, como na macro:
  quem pediu guarda o dado.
- A palavra é lida na borda do aceite: uma escrita aceita antes aparece, uma
  aceita na mesma borda não.
- Leitura e escrita na mesma linha no mesmo ciclo: a escrita espera
  (`wr_ready = 0`) e a leitura passa.
- Os endereços dão a volta: só os bits de índice que cabem em `DEPTH` contam.

## `data_mem_sram` (`sky130/`)

As mesmas portas de `data_mem` sobre duas macros
`sky130_sram_2kbyte_1rw1r_32x512_8` (bytes 0 a 3 numa, 4 a 7 na outra; 512
palavras, 4 KB, índice `addr[11:3]`). Latência 1, `rd_ready` sempre 1. A porta
0 da macro só escreve, a porta 1 só lê. Fora da síntese, a instância recebe
`VERBOSE = 0` para o modelo não imprimir cada acesso.

A pasta `sky130/` também guarda uma cópia do modelo Verilog da macro (OpenRAM,
do PDK sky130 na Ciel), com uma mudança: a declaração de `mem` subiu para
depois dos parâmetros, porque o original lê `mem` num `$display` antes de
declará-lo, e o Icarus recusa. O cabeçalho da cópia diz a versão do PDK de
onde ela veio. A pasta fica fora da lista de RTL de `make test` e `make lint`;
`make test-sram` roda o `data_mem_tb` sobre o wrapper e essa cópia. A síntese
usa o GDS, o LEF e o `.lib` da macro direto do PDK. A configuração do LibreLane para a macro (`MACROS`,
`PDN_MACRO_CONNECTIONS`) entra com a síntese do Memory.

## `load_pipe`

O caminho do load, em dois estágios. Tabela de portas: wiki `Memory.md`,
"Caminho do load: `load_pipe`".

| Grupo | Portas |
|---|---|
| Controle | `clk`, `reset`, `flush` |
| AGU (load) | `agu_valid`, `agu_resp`, `agu_op`, `agu_lsq_idx`, `agu_color` (entrada); `agu_ready` (saída) |
| Reemissão | `reissue_valid`, `reissue` (`ld_info_t`) (entrada); `reissue_ready` (saída) |
| Busca no store buffer | `fw_req` (`fw_req_t`, saída); `fw_resp` (`fw_resp_t`, entrada) |
| Load buffer | `ex_valid`, `ex` (`ld_ex_t`) (saída) |
| Memória | `rd_valid`, `rd_addr` (saída); `rd_ready`, `rd_resp_valid`, `rd_resp_data` (entrada) |
| Completion | `lsu_resp_valid`, `lsu_resp` (saída); `lsu_resp_ready` (entrada) |

### Garantias

- E1 escolhe o load mais antigo (pelo `age`) entre o reemitido e o da AGU. O
  outro recebe `ready = 0`. Um load da AGU com exceção recebe `agu_ready = 1`
  e é ignorado.
- Sem match na busca, o load pede a leitura; com `fw_resp.full`, usa `fw_resp.data`;
  com cobertura parcial, é aceito na hora e vai para *esperando* no load
  buffer, sem leitura e sem resposta.
- `ex_valid` e o `ready` da fonte só sobem no ciclo do aceite. `rd_valid` não
  depende de `rd_ready`.
- Uma leitura em voo por vez: E2 fica ocupado até responder. Com `LAT = 1` e
  `lsu_resp_ready = 1`, sai um load por ciclo.
- Uma resposta da memória que chega com `lsu_resp_ready = 0` fica guardada em
  E2.
- `lsu_resp` leva o dado já estendido, o `dst_tag`, o `age`, `wr_en = 1` e
  nenhuma exceção. Um load para `x0` tem `dst_tag = 0` (o `PRFRename` dá a
  tag 0 a todo slot que não aloca), que o `completion` nunca escreve.
- No flush, nada é aceito e E2 esvazia. A resposta de uma leitura já aceita é
  descartada pelo bit `drop`, e nenhuma leitura nova sai enquanto ela não
  chega.

## Teste

`tb/unit/load_buffer_tb.sv` (67 verificações), casos L1 a L12: reset,
reserva, execução (memória, forwarding, cobertura parcial), acordar e
reemitir, store que sai no ciclo em que o load decide esperar, bit de volta no
acordar, reemissão pelo mais antigo (fora de ordem de execução, depois da
volta do anel e depois de commit e flush seguidos de novas reservas), violação (idade, bytes, volta do `age`,
load esperando), violação com o load do mesmo ciclo, commit, flush e buffer
cheio. Seis mutações do RTL fazem o teste falhar: sem a checagem do load do
mesmo ciclo, reemissão por índice, sem o caso do store que sai no mesmo ciclo,
acordar sem o bit de volta, idade invertida na violação e reemissão no ciclo
do flush.

`tb/unit/data_mem_tb.sv`, casos D1 a D7, em três modos (`MODE` 0: `LAT = 1`;
1: `LAT = 3`; 2: `LAT = 2` com `rd_ready` caindo em 30% dos ciclos) e, com
`make test-sram`, sobre o `data_mem_sram`: reset, escrita e leitura de cada
palavra, *byte enable* em cada posição, latência 1, leitura e escrita no mesmo
ciclo (linhas diferentes juntas, mesma linha com a escrita esperando), leituras
seguidas em ordem e tráfego aleatório conferido contra um modelo de
referência. Duas mutações (sem a espera da escrita, sem *byte enable*) fazem o
teste falhar.

`tb/unit/load_pipe_tb.sv`, casos P1 a P12, nos mesmos três modos, com um
`data_mem` de verdade: reset, todos os tamanhos e sinais em cada posição,
forwarding, cobertura parcial, reemissão contra load da AGU (os dois lados e a
volta do `age`), load com exceção, resposta segurada com `lsu_resp_ready = 0`
(e loads novos esperando, com e sem forwarding), um load por ciclo com
`LAT = 1`, flush com leitura em voo, flush com load em E2, reemissão sozinha
e dois flushes com uma resposta descartada ainda a caminho. Oito mutações
(reemissão sempre primeiro, sem `drop`, sem guardar a resposta da memória,
forwarding ignorando E2 ocupado, load com exceção não aceito, leitura durante
o `drop`, resposta no ciclo do flush, `LH` sem extensão de sinal) fazem o
teste falhar.

`tb/unit/store_buffer_tb.sv` (213 verificações), casos S1 a S13: reset,
reserva de um bundle, execução fora de ordem com escrita em ordem (commit e
escrita no mesmo ciclo), formato da escrita por tamanho e posição, memória
ocupada, flush com *completed* que ficam, commit e flush no mesmo ciclo,
store com exceção, buffer cheio, volta dos ponteiros, busca de forwarding
(cobertura total e parcial, cor antes do primeiro store, entrada reservada
ignorada, *completed* ainda visível), dois commits no mesmo ciclo e busca de
forwarding com o `head` no meio do buffer, em que o store mais novo não é o de
maior índice. Cinco mutações do RTL (flush que descarta o commit do mesmo
ciclo, busca pelo mais antigo, busca pelo maior índice, cobertura sempre total,
cor sem teste de validade) fazem o teste falhar.

Níveis N2 e N3 (netlist do LibreLane sem atraso e com o SDF; ver o [README da raiz](../../README.md#níveis-de-simulação-n1-n2-e-n3)):
`make test T="store_buffer load_buffer load_pipe data_mem" LEVEL=3`, cada um
sobre o run do seu `config-*.json`. O `load_pipe_tb` roda a netlist do
`load_pipe` com o `data_mem` em RTL. O `data_mem_tb` roda sobre a netlist do
`data_mem_sram`, com o modelo da macro SRAM de `sky130/`, como no
`make test-sram`. Os dois rodam nos três modos (`MODE` muda só o testbench).
O `data_mem` fica só no N2: o SDF traz os atrasos `IOPATH` da macro SRAM, mas
o modelo do OpenRAM não tem bloco `specify` para recebê-los, e o Icarus 13
aborta (`NULL handle passed to vpi_scan`).
