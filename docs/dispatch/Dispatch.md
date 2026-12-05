# Dispatch

> Rascunho de especificação, a ser revisado pela equipe e movido para a wiki.
> Baseado no `execute_pkg` e no Decode do branch `matheus#decode` (07/11).

Recebe do Decode um bundle de até `W` instruções e, para cada uma, reserva
uma entrada no ROB, uma tag no Rename (se escreve registrador) e uma entrada
na estação de reserva (RS). Há duas RS: a INT (ALU e desvio) e a MEM
(loads e stores). Se faltar algum recurso, o bundle inteiro espera
(decisão 15).

## Vizinhos

| Vizinho | Entrega ao dispatch | Recebe do dispatch |
|---|---|---|
| Decode | `uop_t[W]`, máscaras `out_dep_rs1`, `out_dep_rs2`, `out_dep_rd` | `out_ready` |
| Rename (`PRFRename`) | `dispatch_ready`, `dst_tag`, `old_tag`, tags e prontos das fontes | `rs1`, `rs2`, `rd`, `writes_rd`, as três máscaras, `rob_ready`, `rs_ready` |
| ROB (`retire_team`) | entradas livres, `age` de cada slot (`rob_age`) | uma entrada por instrução, e o `uop_t` do bundle (`rob_uop`) |
| RS INT e RS MEM | entradas livres | instrução a emitir |
| Memory (store buffer e load buffer) | `sb_free`, `sb_tail`, `lb_free`, `lb_tail` | `sb_alloc[W]`, `lb_alloc[W]` |

As máscaras de dependência do Decode já estão no formato do `PRFRename`
(one-hot por slot) e são repassadas sem conversão.

## Regras

- Todo slot válido pede uma entrada no ROB.
- Todo slot com `has_dest = 1` pede uma tag.
- A RS depende de `fu_of(op)`:

| `fu_of(op)` | Inclui | RS |
|---|---|---|
| `FU_ALU` | ALU, instruções `W`, `lui`, `auipc`, link do `jal` (`ALU_PC4`) | INT, para a ALU |
| `FU_BRANCH` | desvios condicionais, `jalr` | INT, para a unidade de desvio |
| `FU_AGU` | loads e stores | MEM |
| `FU_NONE` | ilegais (`illegal = 1`) e instruções de sistema (`serializing = 1`) | nenhuma: entra no ROB, e o Retirement trata |

- Fonte com produtor no mesmo bundle recebe o `dst_tag` do escritor anterior
  mais próximo, com pronto = 0 (feito pelo Rename a partir das máscaras).

## Condição de aceite

Por slot `k`, o dispatch monta seis máscaras de `W` bits: `valid[k]` (pede
ROB), `has_dest[k]` (pede tag), `to_int[k]` e `to_mem[k]` (pedem RS),
`is_st[k]` e `is_ld[k]` (pedem entrada no store buffer e no load buffer;
`op` `AGU_S*` e `AGU_L*`, subconjuntos de `to_mem`). As contagens `n_rob`,
`n_int`, `n_mem`, `n_st` e `n_ld` são o número de bits em 1 de cada máscara.

```
rob_ok       = rob_free >= n_rob
rs_ok        = int_free >= n_int && mem_free >= n_mem
lsq_ok       = sb_free >= n_st && lb_free >= n_ld
decode_ready = rob_ok && rs_ok && lsq_ok && rename.dispatch_ready
accept       = decode.out_valid && decode_ready && !flush
```

- `decode_ready` vai para o `out_ready` do Decode; o bundle entra quando
  `accept = 1`.
- A condição das tags é calculada pelo Rename (`dispatch_ready`).
- `rob_ok` vai para o `rob_ready` do Rename e `rs_ok && lsq_ok` para o
  `rs_ready`: ele só aloca tags quando os dois estão em 1, ou seja, quando o
  bundle entra. Sem o `lsq_ok` ali, um buffer cheio recusaria o bundle depois
  de o Rename já ter alocado as tags, e elas vazariam.
- `sb_alloc = {W{accept}} & is_st` e `lb_alloc = {W{accept}} & is_ld`, como
  o `rob_alloc`.

### Índice no store buffer e no load buffer

Os slots alocam em ordem de programa. Para o slot `k`, com `st_antes[k]` e
`ld_antes[k]` = número de stores e de loads nos slots `< k`:

```
sb_idx[k] = sb_tail + st_antes[k]        (módulo SB_ENTRIES, com bit de volta)
lb_idx[k] = lb_tail + ld_antes[k]        (módulo LB_ENTRIES, com bit de volta)
color[k]  = sb_tail + st_antes[k] - 1    (só loads: último store alocado antes)
```

O índice vai para a entrada da RS MEM (`lsq_idx`: `sb_idx` num store,
`lb_idx` num load) junto com a cor (`color`). Detalhes e larguras na wiki,
[[Memory]], seção "Alocação no dispatch: interface".

## Entrada na RS

Uma fonte que a instrução não usa (`rs*_valid = 0`) entra com `ready = 1` e
valor 0. A instrução está pronta para emissão quando
`busy && src1_ready && src2_ready`.

**RS INT** (alimenta a ALU e a unidade de desvio; a unidade de cada entrada é
`fu_of(op)`, então não há escolha de porta)

| Grupo | Campos |
|---|---|
| Controle | `busy` |
| Fonte 1 e fonte 2 | `src*_ready`, `src*_tag` |
| Execução | `op`, `imm`, `use_imm`, `pc`, `dst_tag`, `wr_en`, `age`, `pred_taken`, `pred_target` |

Na emissão, os campos de execução e os valores lidos do banco pelas tags formam o
`fu_req_t`.

**RS MEM** (alimenta a AGU)

| Grupo | Campos |
|---|---|
| Controle | `busy` |
| Fonte 1 (base do endereço) | `src1_ready`, `src1_tag` |
| Fonte 2 (dado do store; load entra pronto) | `src2_ready`, `src2_tag` |
| Execução | `op` (`AGU_*`: tamanho, sinal e direção), `imm`, `dst_tag`, `wr_en`, `age` |
| Memory | `lsq_idx` (entrada no store buffer ou no load buffer), `color` (só load) |

Em relação à RS INT, saem `use_imm` (o endereço
é sempre `rs1 + imm`), `pc` (guardado no ROB), `pred_taken` e `pred_target`.

As RS guardam só tags (decisão 16 da wiki): os valores são lidos do banco
físico na emissão (`docs/rs/RS.md`).

## Casos difíceis

1. **`x0`.** Fonte com `rs*_valid = 0` vai ao Rename como registrador 0, que
   devolve pronto com valor 0; o campo `rs*` não é lido. Destino `x0` chega com
   `has_dest = 0` e não pede tag.
2. **Dependências no bundle.** O escritor anterior mais próximo nunca é um
   slot que escreve em `x0` nem um slot inválido (garantido pelo Decode). Um
   slot que lê e escreve o mesmo registrador lê o valor antigo.
3. **Wakeup no mesmo ciclo.** Ao escrever uma entrada, a RS compara as tags
   das fontes com os barramentos de wakeup daquele ciclo; se houver
   coincidência, a fonte entra pronta. Sem isso, a instrução perde o anúncio e
   espera para sempre.
4. **Flush no mesmo ciclo.** Com `flush = 1`, `accept = 0`: nada é alocado no
   ROB, nas RS ou no Rename (o `PRFRename` já dá prioridade ao flush).

## Síntese (sky130, 25 ns)

Medida em 05/12 com o LibreLane 3.0.17 (`make librelane
LIBRELANE_CONFIG=rtl/dispatch/config.json`), no fluxo completo (síntese,
posicionamento e roteamento, até o GDS), com `USE_SLANG`,
`SYNTH_ABC_BUFFERING`, relógio de 25 ns e o SDC genérico (5 ns de atraso
externo na entrada e na saída). Bloco de 800 x 800 µm (`DIE_AREA`): com a
reserva no store buffer e no load buffer, o dispatch passou a ter 2.383
pinos, e o tamanho do bloco é ditado pelo perímetro que eles ocupam, não pela
lógica (`docs/librelane/README.md`).

| Células | Área das células | Setup (pior canto) | Hold | DRC, LVS, antena |
|---|---|---|---|---|
| 2.018 | 10.734 µm² | +3,53 ns (`max_ss_100C_1v60`) | +10,07 ns | passam |

**Antena.** Com o bloco maior e pouca lógica no meio, os fios que vão dos
pinos de entrada (`dec_uop`, `ren_src*_tag`, `rob_age`) até as portas ficaram
longos, e a primeira rodada reprovou na antena (3 fios; o pior com 8,5 vezes a
razão permitida). O `config.json` passou a pedir mais reparo e diodos nos
pinos:

```json
"GRT_ANTENNA_REPAIR_ITERS": 10,
"GRT_ANTENNA_REPAIR_MARGIN": 15,
"RUN_HEURISTIC_DIODE_INSERTION": true
```

| Rodada | Antena | Setup (pior canto) | Slew (pior canto) | Capacitância |
|---|---|---|---|---|
| sem os ajustes | falha (3 fios) | +4,33 ns | 725 | 2 |
| com os ajustes | passa | +3,53 ns | 1.097 | 3 |

Os cerca de 990 diodos acrescentados custam 0,8 ns de folga: cada um é uma
carga a mais no fio.

**Comparação com a versão de 20/11** (antes da reserva no store buffer e no
load buffer; bloco de 600 x 600 µm):

| | 20/11 | 05/12 |
|---|---|---|
| Células | 1.413 | 2.018 (+43%) |
| Área das células | 7.083 µm² | 10.734 µm² (+52%) |
| Setup (pior canto) | +7,27 ns | +3,53 ns |

O dispatch é combinacional: só há caminhos de entrada para saída (não há
árvore de relógio nem caminhos entre registradores). Dos 15 ns que sobram
entre os atrasos externos, ele usa cerca de 11,5 ns no pior canto, contando
os fios até os pinos (eram 7,7 ns). A diferença vem da reserva nos buffers de
memória: o aceite passou a depender também do `lsq_ok`, e cada slot soma os
loads e stores dos slots anteriores para achar a sua posição no buffer. Na
versão de 20/11, antes do posicionamento, o caminho mais lento atravessava 8
portas:

```
op do slot 1 → fu_of(op) → to_mem → n_mem → mem_free >= n_mem → rs_ok → accept → mem_wr[1]
```

É o custo do tudo ou nada: o `accept` depende da contagem de todos os slots
e alimenta todas as máscaras. No `core`, o caminho que vai pesar é a soma
Rename + Dispatch, porque o `ren_dispatch_ready` também entra no
`dec_ready`. Sobram avisos de slew e de capacitância nos cantos lentos (até
1.097 e 3), dos fios longos até os pinos na borda; dentro do `core`, esses
sinais viram fios internos.

## Pontos em aberto

**Interface com os vizinhos**

1. ~~**Espaço nas RS no aceite do Rename.**~~ **Resolvido (13/11):** o
   `PRFRename` ganhou a entrada `rs_ready` (branch `davi#rename`), e o
   dispatch liga ali o `rs_ok`.
2. ~~**Interface do ROB.**~~ **Resolvido (20/11):** o ROB é o `retire_team`
   (PR #18). O dispatch liga `rob_free`, `rob_alloc`, `rob_entry` e
   `rob_uop`; o ROB aloca uma linha de `W` vias por bundle (`rob_free` vale
   `W` ou 0), e o slot `k` vai para a via `k`.
3. ~~**Identificação da instrução (`age`).**~~ **Resolvido (20/11):** o
   `age` vem do ROB, pela saída `rob_age[W]`, e o dispatch o copia nas
   entradas das RS. Fica a confirmar pelo grupo, junto com os outros pedidos
   do PR #18.

**Conteúdo da entrada na RS**

4. ~~**A RS guarda valores ou só tags?**~~ **Resolvido: só tags** (decisão
   16 da wiki). Os valores são lidos na emissão, pelas portas `read_tag ->
   read_data` do `PRFRename`.
5. **Informação de predição.** A Branch Unit precisa de `pred_taken` e
   `pred_target`, mas o `uop_t` não tem esses campos.

**Flush**

6. **Modelo de flush.** O Execute faz flush seletivo na execução; o
   `PRFRename` só se recupera no commit. Define o que o dispatch e as RS
   descartam, e quando.

**ROB**

8. **Tipo da instrução de sistema (`rob_sys_kind`).** O `retire_team` pede,
   por slot, 3 bits dizendo se é `ecall`, `ebreak`, `mret`, `fence`,
   `fence.i` ou CSR. O `uop_t` não tem essa informação; o pedido do Carlos é
   um campo `sys_kind` no `uop_t`, o que muda o contrato Decode–Execute
   (Matheus). Até lá, a entrada fica em 0 no `core`.
9. **`rob_uop` inteiro ou só o necessário.** O `retire_team` só usa do
   `uop_t` o `op`, para separar load de store (`is_load`). Repassar o
   `uop_t` inteiro são 3 x 158 fios; a alternativa é um bit `is_load` (e o
   `sys_kind`) no `rob_entry_t`, o que muda o adaptador do Carlos. Hoje: o
   `uop_t` inteiro, que não exige mudança do lado do ROB.

**Memória**

7. ~~**Emissão do store.**~~ **Resolvido (decisão 17, etapa 1):** o store
   sai da RS MEM só com os dois operandos prontos, e a AGU repassa o dado
   (`agu_store_data`). Na etapa 2, se as violações pesarem, o dispatch separa
   o store em STA e STD.
10. ~~**Alocação no store buffer e no load buffer**~~ **Feito** (decisão 17):
    portas `sb_*` e `lb_*` no `dispatch.sv` e campos `lsq_idx` e `color` no
    `rs_mem_entry_t`. No `core`, os buffers ainda não existem: `sb_free` e
    `lb_free` ficam no máximo e as caudas em 0 até o Memory ser ligado.

**Resolvidos na reunião de alinhamento** (AGENTS.md, 06/11): sem
multiplicador (a extensão M é ilegal); instruções de sistema vão para o
Retirement, não para uma RS; o Decode entrega as dependências no formato do
Rename, com `out_dep_rd`; um pacote só (`execute_pkg`), com `tag_t` de
`TAG_W` bits.