# Configs do LibreLane: tamanho do die

Cada bloco tem um ou mais `rtl/<bloco>/config*.json`, e `make librelane-all`
roda todos. Este arquivo registra de onde saiu o tamanho do die de cada um.
Os números foram escolhidos em duas sessões de trabalho (25/11 e 01/12/2026)
e não estavam escritos em lugar nenhum do repositório.

## Dois modos de dimensionar

**`FP_SIZING: relative`** (padrão do LibreLane): o die sai da área das células
sintetizadas.

```
área do core = área das células / (FP_CORE_UTIL / 100)
die          = core + margens
```

Usam esse modo o `core` (`FP_CORE_UTIL` 35) e o `rename` (`FP_CORE_UTIL` 30).

**`FP_SIZING: absolute`**: o die é fixado em `DIE_AREA: [0, 0, largura, altura]`,
em µm. A área das células não entra na conta. Todos os outros blocos usam esse
modo.

## Por que os blocos isolados usam `absolute`

Um bloco rodado sozinho é limitado por pinos, não por lógica. Fora do `core`,
cada porta vira um pino no perímetro do die, e as portas são largas: operandos
de 64 bits, tags e bits de validade, vezes 3 slots. Dentro do `core` essas
mesmas portas viram fios internos.

Com `relative`, o die sai do tamanho da lógica. Na Completion, a lógica ocupa
179 µm²: o die ficaria minúsculo, os ~900 pinos não caberiam na borda e o
posicionamento de IO falharia ou deixaria o roteamento impossível. Com
`absolute`, o die é dimensionado pelo perímetro que os pinos pedem.

O preço é utilização baixa. No Dispatch, 7.083 µm² de células num die de
800 × 800 µm dá cerca de 1,1%. Para medir área, use `design__instance__area`
do `final/metrics.json`, nunca a área do die.

## A conta dos blocos do pipeline

A referência é o Dispatch medido numa versão anterior: 1.900 pinos num die de
600 × 600 µm (2.400 µm de perímetro), que roteou. Isso dá cerca de
0,8 pino por µm de borda.

```
lado ≈ pinos / 0,8 / 4, arredondado para cima com folga
```

Pinos contados com o Yosys sobre o top de cada config, em 25/11/2026:

| Config | Top | Pinos | Lado (µm) | Origem do valor |
|---|---|---|---|---|
| `rtl/buffer/config.json` | `PipeFifo` | 71 | 200 | estimado; mínimo prático |
| `rtl/completion/config.json` | `completion` | 901 | 400 | config usado em `docs/completion/Completion.md` |
| `rtl/decode/config.json` | `decode` | 867 | 500 | estimado; folga extra pelos 3 decoders |
| `rtl/dispatch/config.json` | `dispatch` | 2.383 | 800 | 2.383 / 0,8 / 4 ≈ 745 |
| `rtl/execute/config-agu.json` | `agu` | 444 | 300 | estimado |
| `rtl/execute/config-alu.json` | `alu` | 443 | 300 | estimado |
| `rtl/fetch/config.json` | `fetch` | 713 | 400 | config usado nos docs do Fetch |
| `rtl/issue/config-rs_int.json` | `rs_int` | 1.700 | 900 | config usado em `docs/rs/RS.md` |
| `rtl/issue/config-rs_mem.json` | `rs_mem` | 821 | 500 | config usado em `docs/rs/RS.md` |
| `rtl/retire/config.json` | `retire_team` | 1.458 | 700 | estimado; folga extra pelo ROB |

Os valores marcados como "config usado nos docs" vêm de configs antigas, sem
commit, que geraram os números de síntese em `docs/`. Foram mantidos para que
as rodadas novas possam ser comparadas com as já medidas.

Os marcados como "estimado" nunca foram ajustados por medição. Se um deles
congestionar no roteamento, aumente o `DIE_AREA` daquele config.

## Memory

| Config | Die (µm) | Origem |
|---|---|---|
| `config-load_pipe.json` | 400 × 400 | estimado pelo número de flip-flops; rodou sem ajuste |
| `config-load_buffer.json` | 800 × 800 | estimado pelo número de flip-flops |
| `config-store_buffer.json` | 800 × 800 | estimado pelo número de flip-flops |
| `config-data_mem_sram.json` | 1000 × 1300 | duas macros `sky130_sram_2kbyte_1rw1r_32x512_8` com halo de 20 µm |

A estimativa por flip-flops não ficou registrada em detalhe: os valores foram
um ponto de partida, a ser ajustado depois das rodadas.

Ajustes medidos:

- `data_mem_sram` começou em 1000 × 1150 e subiu para 1000 × 1300, para abrir
  espaço entre as duas macros.
- No `load_buffer`, o posicionamento global divergiu (`GPL-0305`) com
  utilização de 18,5%. O problema era congestionamento, não falta de área. A
  correção foi baixar `PL_TARGET_DENSITY_PCT` de 40 para 25 no `load_buffer` e
  para 30 no `store_buffer`, sem mudar o die.

## `core` e `rename`

Os dois usam `relative`. No `core`, os blocos estão achatados e as portas
largas viram fios internos; restam como pinos só as ligações com Branch Unit,
Memory e memória de instruções. O die sai da área sintetizada com
`FP_CORE_UTIL` 35.

O `rename` usa `FP_CORE_UTIL` 30 e tem 714 pinos. Rodado sozinho, pode bater
no mesmo limite de perímetro dos outros blocos. Se o posicionamento de IO
falhar, passe-o para `absolute` com a conta acima (714 / 0,8 / 4 ≈ 225 µm,
mais a folga que a lógica dele pedir).

## Leitura

As aulas do multiplicador (`docs/multiplicador-aulas/`) cobrem a base:

- Aula 02, seção do Floorplan: die e core, e a armadilha do design pequeno
  demais em `relative` (`DPL-0036`), resolvida com `absolute` e `DIE_AREA`
  folgada. Na parte de posicionamento, nota que um bloco com muitos pinos e
  pouca lógica congestiona a borda mesmo com utilização baixa.
- Aula 03: `FP_CORE_UTIL` e `FP_SIZING` padrão (50 e `relative`), conta de
  utilização, faixa saudável (50% a 80%) e o `resolved.json` para conferir o
  valor que a rodada usou.

Nenhuma aula ensina a conta de pinos por µm de borda usada aqui.
