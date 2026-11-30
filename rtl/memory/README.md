# `memory` — contrato de interface

Blocos do Memory (decisão 17; especificação na wiki, `Memory.md`). Hoje
existem o `store_buffer` e o `load_buffer`; a memória de dados e o caminho do
load (que lê a memória e devolve o `lsu_resp`) vêm depois. O
`core` ainda não instancia nenhum deles: o Memory continua sendo uma porta do
`core`, que os testbenches imitam.

## `memory_pkg`

Funções usadas pelos dois buffers, escritas uma vez: `byte_mask` (bytes da
palavra que um acesso toca), `lane` (dado deslocado para esses bytes), `dw_of`
(número da palavra de 64 bits) e, por tipo de ponteiro, `sb_ptr_idx`/
`sb_ptr_dist` e `lb_ptr_idx`/`lb_ptr_dist` (índice sem o bit de volta e
distância entre dois ponteiros). Tipos e tamanhos continuam no `execute_pkg`.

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
| AGU de store | `st_valid`, `st_resp`, `st_data`, `st_op`, `st_idx` (entrada) |
| ROB | `st_commit[W]` (entrada); `lsu_ready` (saída, sempre 1) |
| Memória de dados | `wr_valid`, `wr_addr`, `wr_data`, `wr_strb` (saída); `wr_ready` (entrada) |
| Load buffer | `ret_valid`, `ret_idx` (saída): o store que saiu no ciclo |
| Busca do load | `fw_addr`, `fw_op`, `fw_color` (entrada); `fw_match`, `fw_full`, `fw_data`, `fw_idx` (saída, combinacional) |
| `fence` | `sb_empty` (saída) |

### Garantias

- A AGU de store nunca espera: a reserva no Dispatch garante o lugar.
- Uma resposta com exceção não preenche a entrada; ela fica *reservada*, não
  aparece na busca e é liberada pelo flush do trap.
- O commit só move o ponteiro `commit_ptr`; a escrita na memória sai do `head`, uma
  por ciclo, quando `wr_ready = 1`. O `retire_team` faz commit de no máximo
  um store por ciclo, mas o buffer conta todos os bits de `st_commit`.
- `wr_addr` é alinhado em 8 bytes, `wr_data` já traz os bytes na posição e
  `wr_strb` marca os bytes gravados.
- No flush, as entradas *reservada* e *finished* voltam a *livre* e o `tail`
  recua para o `commit_ptr`. As *completed* ficam e continuam visíveis para os
  loads. Um `st_commit` do mesmo ciclo é aplicado antes do flush.
- A busca considera as entradas *finished* e *completed* do `head` até a cor
  do load e devolve o store mais novo que se sobrepõe a ele (`fw_idx`).
  `fw_full` diz se esse store cobre todos os bytes do load; só então
  `fw_data` serve como dado. Uma cor que já saiu do buffer não seleciona
  nada.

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
| Execução do load | `ex_valid`, `ex_idx`, `ex_addr`, `ex_op`, `ex_color`, `ex_dst_tag`, `ex_age`, `ex_fw_match`, `ex_fw_full`, `ex_fw_idx` (entrada); `ex_done` (saída) |
| Store que saiu | `ret_valid`, `ret_idx` (entrada, do `store_buffer`) |
| Reemissão | `rq_valid`, `rq_idx`, `rq_addr`, `rq_op`, `rq_color`, `rq_dst_tag`, `rq_age` (saída); `rq_ready` (entrada) |
| Execução do store | `sx_valid`, `sx_addr`, `sx_op`, `sx_age` (entrada) |
| Violação | `viol_valid`, `viol_age` (saída, combinacional) |
| ROB | `ld_commit[W]` (entrada) |

### Garantias

- `ex_done = 0` só com cobertura parcial (`ex_fw_match && !ex_fw_full`): o load
  passa a *esperando* pelo store `ex_fw_idx`. Se esse store sai no mesmo ciclo,
  o load já fica pronto para reemissão.
- Um load *esperando* só acorda com o store certo: `ret_idx` precisa casar com
  índice e bit de volta.
- A reemissão oferece o load pronto mais antigo (pelo `age`). Aceito, ele volta
  a *reservada* até executar de novo pela porta de execução. Nada é oferecido
  no ciclo do flush.
- A violação compara o store que executa com os loads *finished* mais novos
  que ele e com o load que termina no mesmo ciclo. Loads *reservada* ou
  *esperando* não entram: ainda não leram nada.
- `viol_valid` ainda não tem quem o receba: o flush de violação do
  `retire_team` segue em aberto (decisão 17).
- No flush, todas as entradas sem commit voltam a *livre*, e o `tail` vai para
  o `head` (depois do `ld_commit` do mesmo ciclo).

## Teste

`tb/unit/load_buffer_tb.sv` (54 verificações), casos L1 a L12: reset,
reserva, execução (memória, forwarding, cobertura parcial), acordar e
reemitir, store que sai no ciclo em que o load decide esperar, bit de volta no
acordar, reemissão pelo mais antigo, violação (idade, bytes, volta do `age`,
load esperando), violação com o load do mesmo ciclo, commit, flush e buffer
cheio. Seis mutações do RTL fazem o teste falhar: sem a checagem do load do
mesmo ciclo, reemissão por índice, sem o caso do store que sai no mesmo ciclo,
acordar sem o bit de volta, idade invertida na violação e reemissão no ciclo
do flush.

`tb/unit/store_buffer_tb.sv` (202 verificações), casos S1 a S12: reset,
reserva de um bundle, execução fora de ordem com escrita em ordem (commit e
escrita no mesmo ciclo), formato da escrita por tamanho e posição, memória
ocupada, flush com *completed* que ficam, commit e flush no mesmo ciclo,
store com exceção, buffer cheio, volta dos ponteiros, busca de forwarding
(cobertura total e parcial, cor antes do primeiro store, entrada reservada
ignorada, *completed* ainda visível) e dois commits no mesmo ciclo. Quatro
mutações do RTL (flush que descarta o commit do mesmo ciclo, busca pelo mais
antigo, cobertura sempre total, cor sem teste de validade) fazem o teste
falhar.
