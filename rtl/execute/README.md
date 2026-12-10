# rtl/execute

Unidades funcionais do estágio [Execute](https://github.com/SoaresDavidson/superscalar-riscv/wiki/Execute). Este README é o contrato de interface dos módulos implementados; o comportamento do estágio está no wiki.

> **Mudanças de contrato vindas do Decode (branch `matheus#decode`), pendentes de aval do dono do Execute.** Resumo do que mudou no `execute_pkg.sv` e por quê:
>
> 1. **`uop_t` mora aqui agora.** Pacote único (`AGENTS.md`): o `rtl/core_pkg.sv` foi apagado. Os dois pacotes declaravam `ALU_ADD`, `ALU_SUB`, `ALU_SLL`… e o Dispatch, que precisa dos dois ao mesmo tempo, colidia.
> 2. **`rd` → `dst_tag` em `fu_req_t` e `fu_resp_t`, com `TAG_W` bits.** `REG_W = 5` está certo para o registrador *arquitetural*, mas esses dois campos carregam a **tag física** — o `dst_tag` que o rename devolve e o `wb_tag` que o CDB transmite. Com 5 bits a tag (6 bits hoje) era truncada e o write-back escrevia no registrador físico errado. A questão em aberto 1 da página Execute pedia "7 → 5"; o certo é separar os dois conceitos, não estreitar um no outro.
> 3. **`ALU_PC4` novo no `exec_op_t`.** `JAL` não passa pelo Execute (decisão 7), mas ainda precisa gravar `pc + 4` em `rd`, e a ALU é onde isso cabe.
>
> **Ações necessárias no RTL do Execute:**
>
> | Arquivo | O quê | Natureza |
> |---|---|---|
> | `alu.sv`, `agu.sv` | `resp_q.rd <= req.rd` → `resp_q.dst_tag <= req.dst_tag` | renomeação; nenhum resultado esperado de testbench muda |
> | `alu.sv` | acrescentar `ALU_PC4: result = pc + 4;` ao `case` de 64 bits | comportamento novo, precisa de caso no `alu_tb` |
> | `execute_pkg_tb.sv` | `fu_of(ALU_PC4) == FU_ALU`, e os `W`/`AGU_LD` novos | cobertura |
>
> O `ALU_PC4` é o único item que não é renomeação: sem ele, um `JAL` sai do
> Execute com `result = 0` e grava lixo em `rd`.

| Arquivo | Conteúdo | Estado |
|---|---|---|
| `execute_pkg.sv` | Tipos compartilhados: larguras, `uop_t`, operações, requisição/resposta das FUs | pronto |
| `alu.sv` | ALU inteira | pronto (pendente o rename `rd` → `dst_tag`) |
| `agu.sv` | Address Generation Unit | pronto (pendente o rename `rd` → `dst_tag`) |
| Branch Unit, `execute.sv` | — | a fazer |

## `execute_pkg`

| Item | Valor / descrição |
|---|---|
| `XLEN` | 64 — largura dos dados |
| `REG_W` | 5 — especificador de registrador **arquitetural**, `x0`–`x31` |
| `PRF_ENTRIES` | 64 — tamanho do banco físico. **Pendente:** é só o default do `PRFRename`, o grupo ainda não fixou |
| `TAG_W` | `$clog2(PRF_ENTRIES)` — a **tag física**, que é o que as FUs transportam |
| `AGE_W` | 8 — identificação de ordem da instrução (**proposta**) |
| `SB_ENTRIES`, `LB_ENTRIES` | 12 e 16 — store buffer e load buffer (decisão 17, valores do P6) |
| `SB_PTR_W`, `LB_PTR_W` | `$clog2(*_ENTRIES) + 1` — índice da entrada mais o bit de volta |
| `lsq_idx_t` | entrada no store buffer ou no load buffer (`LSQ_IDX_W`, o maior dos dois) |
| `sb_ptr_t`, `lb_ptr_t` | entrada no store buffer (também a cor de um load) e no load buffer |
| `sb_ptr_add(p, n)`, `lb_ptr_add(p, n)`, `sb_ptr_prev(p)` | avançam ou recuam um ponteiro, contando o índice módulo `*_ENTRIES` e trocando o bit de volta (12 não é potência de 2) |

Os quatro últimos só andam em portas laterais (`rs_mem` → `agu` → Memory); `uop_t`, `fu_req_t` e `fu_resp_t` não os carregam. São acréscimos ao pacote, sem mudar nenhum tipo existente.
| `uop_t` | Micro-operação Decode → Rename/Dispatch, em registradores arquiteturais (sem tag) |
| `exec_op_t` | Todas as operações do Execute; o Decode traduz o opcode direto para este enum |
| `fu_of(op)` | Qual FU executa a operação (`FU_ALU`, `FU_BRANCH`, `FU_AGU`, `FU_NONE`) |
| `is_load(op)` | Load (ocupa a AGU mas escreve registrador depois, com o valor do Memory) |
| `age_is_younger(a, b)` | `a` é mais nova que `b`, com wraparound; válido enquanto houver menos de `2^(AGE_W-1)` instruções em voo |
| `fu_req_t` | Requisição Issue → FU |
| `fu_resp_t` | Resposta FU → write-back |
| `redirect_t` | Branch Unit → Pipeline-Control |

**`REG_W` x `TAG_W` x `age`** são três coisas distintas com nomes parecidos, e
confundi-las foi a causa do bug do item 2 acima:

| Nome | O quê | Quem usa |
|---|---|---|
| `REG_W` = 5 | registrador arquitetural `x0`–`x31` | `uop_t.rs1/rs2/rd` |
| `TAG_W` = 6 | registrador físico (tag de rename) | `fu_req_t.dst_tag`, `fu_resp_t.dst_tag`, `wb_tag` |
| `AGE_W` = 8 | posição na ordem de programa | flush seletivo |

**Consequência de `AGE_W = 8` que ninguém tinha escrito:** se `age` for o
índice do ROB, o ROB pode ter no máximo `2^(AGE_W-1)` = **128** entradas. Com
mais que isso, `age_is_younger` compara errado no wraparound e o flush
seletivo mata a instrução errada.

### `uop_t` e a fronteira Decode / Rename

O `uop_t` fala só em registradores **arquiteturais**: a tag ainda não existe
quando o Decode roda. O Dispatch monta o `fu_req_t` copiando os campos do
`uop_t` e substituindo `rd`/`has_dest` pelo `dst_tag`/`wr_en` que o rename
devolveu. Um campo `op` do tipo `exec_op_t` substitui os seis campos de
classificação que o `core_pkg` tinha (`uop_class`, `alu_op`, `mul_op`,
`br_op`, `mem_size`, `mem_unsigned`, `word_op`): a FU sai de `fu_of(op)`, o
tamanho e o sinal do acesso estão no `AGU_*`, e a semântica de 32 bits está no
`ALU_*W`. Detalhe campo a campo em `rtl/decode/README.md` e na §5 do
`docsDecode/Decode.md`.

## `alu`

Um módulo, **duas instâncias**: os dois pipelines inteiros da decisão 18. O
parâmetro `IMM_ONLY` diz de onde vem o segundo operando (`B`), e é a única
diferença entre elas.

| Instância no `core` | `IMM_ONLY` | `B` | Portas de leitura do banco |
|---|---|---|---|
| `u_alu_r` (tipo R) | `1'b0` | `src2`, ou `imm` quando `use_imm = 1` | 2 (`src1`, `src2`) |
| `u_alu_i` (tipo I) | `1'b1` | **sempre** `imm`; `src2` e `use_imm` são ignorados | 1 (`src1`) |

Quem escolhe o pipeline de cada instrução é `alu_pipe_of(op, use_imm)`, do
`execute_pkg`, e quem roteia é a `rs_int` (contrato em `rtl/issue/README.md`).
A operação sozinha não serve: `add` e `addi` são as duas `ALU_ADD`. `ALU_LUI`,
`ALU_AUIPC` e `ALU_PC4` vão para o pipeline I por não lerem registrador
nenhum, e o `ALU_PC4` está nomeado na função porque o Decode o entrega com
`use_imm = 0`.

### Parâmetros

| Parâmetro | Padrão | Descrição |
|---|---|---|
| `IMM_ONLY` | `1'b0` | `1`: o segundo operando é sempre `imm` (pipeline tipo I) |

### Portas

| Porta | Direção | Descrição |
|---|---|---|
| `clk` | in | relógio |
| `reset` | in | síncrono, ativo em alto |
| `flush` | in | um desvio de idade `flush_age` foi mal predito |
| `flush_age` | in | idade do desvio que causou o flush |
| `req_valid` / `req_ready` | in / out | handshake da requisição |
| `req` | in | `fu_req_t` |
| `resp_valid` / `resp_ready` | out / in | handshake da resposta |
| `resp` | out | `fu_resp_t` |

Uma transferência acontece na borda de subida em que `valid` e `ready` estão ambos em 1.

### Comportamento

- **Latência 1 ciclo, vazão 1 por ciclo**: operação combinacional seguida de um registrador de saída.
- **Back-pressure**: com `resp_ready = 0`, o resultado fica parado na saída e `req_ready` cai. Nada é perdido nem duplicado.
- **Flush seletivo**: com `flush = 1`, morrem as instruções **mais novas** que `flush_age` — a guardada na saída (o `resp_valid` é mascarado já no mesmo ciclo) e a que está chegando. Uma instrução **mais antiga** guardada na saída sobrevive.
- **`x0`**: a ALU não trata `x0`; repassa `wr_en` como recebeu. Cabe ao Decode entregar `wr_en = 0` quando `rd = x0`.
- **Exceções**: nunca gera (`exception = 0`, `cause = CAUSE_NONE`).
- Campos ignorados: `pred_taken`, `pred_target`. Com `IMM_ONLY = 0`, `src2` é ignorado quando `use_imm = 1`; com `IMM_ONLY = 1`, `src2` e `use_imm` são ignorados **sempre** (a `rs_int` entrega `src2 = 0`).
- **Igual nos dois pipelines**: a tabela de operações, o registrador de saída, o handshake e o flush seletivo. Só o operando `B` muda.

### Operações

O segundo operando (`B`) é `imm` quando `IMM_ONLY = 1`; caso contrário é `imm`
se `use_imm = 1` e `src2` se não. A tabela vale para os dois pipelines; a
coluna "pipeline" diz qual deles recebe cada forma na prática.

| `op` | Resultado | Pipeline |
|---|---|---|
| `ALU_ADD` / `ALU_SUB` | `src1 + B` / `src1 - B` (sem detecção de overflow) | R (`add`) ou I (`addi`); `sub` só R |
| `ALU_AND` / `ALU_OR` / `ALU_XOR` | operação bit a bit | R ou I |
| `ALU_SLT` / `ALU_SLTU` | 1 se `src1 < B`, com sinal / sem sinal | R ou I |
| `ALU_SLL` / `ALU_SRL` / `ALU_SRA` | deslocamento de `src1` pelos **6 bits baixos** de `B` | R ou I |
| `ALU_LUI` | `imm` | I |
| `ALU_AUIPC` | `pc + imm` | I |
| `ALU_ADDW`/`ALU_SUBW`/`ALU_SLLW`/`ALU_SRLW`/`ALU_SRAW` | variantes RV64 `W`: operam nos 32 bits baixos e estendem o sinal do resultado para 64; deslocamento de 5 bits | R ou I (`subw` só R) |
| `ALU_PC4` | `pc + 4` — valor de link do `JAL`, que não passa pela Branch Unit (decisão 7) | I |

### Teste

`make test T=alu` — `tb/unit/alu_tb.sv`, que roda **duas vezes**, uma por
pipeline (`PARAMS_alu := IMM_ONLY=0 IMM_ONLY=1`). Casos dirigidos (limites
aritméticos, deslocamentos acima de 32 bits, `slt` vs. `sltu`, imediato,
`lui`/`auipc`/`pc+4`, todas as formas `W`, mesmo registrador como fonte e
destino, `x0`), back-pressure, flush com instrução mais antiga e mais nova em
voo, flush no wraparound de `age` e 500 operações aleatórias contra um modelo
de referência, com back-pressure aleatório.

Cada caso é escrito em termos de um segundo operando **semântico**, e o
testbench o coloca onde o pipeline sob teste o lê. Com `IMM_ONLY = 1` ele
ainda **envenena** `src2` e `use_imm` (`~b` e `~use_imm`), então uma ALU que
continuasse olhando para esses campos escolheria o valor errado e falharia.

Níveis N2 e N3 (netlist do LibreLane sem atraso e com o SDF; ver o [README da raiz](../../README.md#níveis-de-simulação-n1-n2-e-n3)):
`make test T=alu LEVEL=3`, sobre o run de `config-alu.json`, sintetizado com
`IMM_ONLY = 0`; o pipeline I roda só no N1.

## `agu`

Calcula `endereço = src1 + imm` e sinaliza exceção de desalinhamento. O acesso à memória em si pertence ao [[Memory]]. Mesma estrutura de registrador de saída, handshake e flush seletivo da ALU.

### Comportamento

- `result` carrega o endereço efetivo.
- **Alinhamento** conforme o tamanho do acesso (vindo do `op`): byte sempre alinhado; half exige `addr[0]=0`; word exige `addr[1:0]=0`; double exige `addr[2:0]=0`.
- **Exceção**: `exception=1` com `cause = CAUSE_LOAD_MISALIGNED` (loads) ou `CAUSE_STORE_MISALIGNED` (stores) quando desalinhado.
- **`wr_en`**: repassado. Loads escrevem `rd` (valor vem depois, do Memory); stores chegam com `wr_en=0`.
- **`resp_is_load`** (saída a mais que a ALU): 1 quando a resposta é de um load (`is_load(op)`), registrado junto com `resp` e válido com `resp_valid`. O `wr_en` não serve para isso, porque um load para `x0` também tem `wr_en=0`. O `completion` usa o sinal para responder ao ROB pela porta da AGU só em stores e exceções (Completion.md, ponto 1, opção A).
- **Portas laterais para o Memory** (decisão 17; wiki [[Memory]], "Alocação no dispatch: interface"). Entram ao lado de `req` e saem registradas junto com `resp`, como o `resp_is_load`: com `resp_ready=0` ficam paradas, e no flush morrem com a instrução.

  | Porta | Dir. | Conteúdo |
  |---|---|---|
  | `req_lsq_idx` | entrada | entrada reservada no store buffer ou no load buffer, vinda da `rs_mem` |
  | `req_color` | entrada | cor do load, vinda da `rs_mem` |
  | `resp_store_data` | saída | `src2` da requisição: o dado do store (etapa 1 da decisão 17) |
  | `resp_op` | saída | `op` da requisição: tamanho, sinal e direção do acesso |
  | `resp_lsq_idx` | saída | `req_lsq_idx` registrado |
  | `resp_color` | saída | `req_color` registrado |

### Operações

`AGU_LB/LBU/LH/LHU/LW/LWU/LD` (loads) e `AGU_SB/SH/SW/SD` (stores).

### Teste

`make test T=agu`. O monitor confere também o `resp_is_load`, o `resp_op`, o `resp_lsq_idx` e o `resp_color` de cada resposta, e o `resp_store_data` de cada store; os campos laterais mudam a cada requisição, para pegar uma resposta com campos de outra, e o caso de back-pressure confere que ficam estáveis enquanto a resposta está parada. Casos: aritmética do endereço (offset positivo e negativo), alinhamento por tamanho, causa load vs store, desalinhamento vindo de `base+imm`, back-pressure, flush com mais antigo (sobrevive) e mais novo (morre), e 200 operações aleatórias contra modelo com back-pressure.

Níveis N2 e N3: `make test T=agu LEVEL=3`, sobre o run de `config-agu.json`.

## `branch_unit`

Resolve os desvios condicionais e o `jalr`: decide se o desvio é tomado,
calcula o próximo PC correto e o compara com o previsto pelo Fetch. O `jal` não
passa por aqui (decisão 7). Mesma estrutura de registrador de saída, handshake e
flush seletivo da ALU.

### Portas

As da `alu`, mais:

| Porta | Direção | Descrição |
|---|---|---|
| `redirect` | out | `redirect_t` para a entrada `redirect` do `retire_team`; `valid = 1` só em erro de previsão |

### Comportamento

- **Latência 1 ciclo, vazão 1 por ciclo, back-pressure e flush seletivo**: como
  na ALU. O `redirect` é registrado junto com `resp`: com `resp_ready = 0` fica
  parado com ela, e no flush morre com ela.
- **`redirect.valid` sobe só no ciclo em que a resposta é aceita**
  (`resp_valid && resp_ready`), para o ROB registrar o redirect uma vez só.
- **PC correto**: o alvo, se o desvio é tomado; `pc + 4`, se não.
- **PC previsto**: `pred_target`, se `pred_taken = 1`; `pc + 4`, se
  `pred_taken = 0`. Enquanto o Fetch não prevê desvios, o Dispatch envia
  `pred_taken = 0`, que corresponde ao que o Fetch faz hoje (busca em
  sequência). Quando a predição existir, os campos chegam pelo `uop_t` e a
  Branch Unit não muda.
- **Erro de previsão**: PC correto diferente do previsto. `redirect.valid = 1`,
  `redirect.pc` = PC correto, `redirect.age` = idade do desvio. Um desvio
  previsto como tomado para `pc + 4` e não tomado não é erro: o próximo PC é o
  mesmo.
- **Resposta**: todo desvio responde, tomado ou não, para o ROB marcar a
  instrução como terminada. Em erro de previsão, `resp` e `redirect` saem no
  mesmo ciclo, com a mesma idade: o ROB faz o flush quando o desvio chega à
  cabeça, e o desvio faz commit (inclusive o link do `jalr`). Contrato testado
  no `retire_team_tb`, casos S4 e S6.
- **`result`**: `pc + 4` (o link, que só o `jalr` escreve); o alvo, em exceção.
- **`wr_en`**: repassado. Só o `jalr` com `rd != x0` chega com `wr_en = 1`.
- **Exceção**: um alvo **tomado** que não é múltiplo de 4 gera
  `exception = 1` com `cause = CAUSE_INST_MISALIGNED`, o alvo em `result` (vira
  o `mtval`), e sem `redirect`. Um desvio não tomado nunca gera exceção.
  `CAUSE_INST_MISALIGNED` é um nome a mais para o valor 0 no `execute_pkg`: o
  código RISC-V dessa exceção é 0, o mesmo de `CAUSE_NONE`, e o bit `exception`
  distingue os dois.
- Campo ignorado: `use_imm`.

### Operações

| `op` | Tomado quando | Alvo |
|---|---|---|
| `BR_BEQ` / `BR_BNE` | `src1 == src2` / `src1 != src2` | `pc + imm` |
| `BR_BLT` / `BR_BGE` | `src1 < src2` / `>=`, com sinal | `pc + imm` |
| `BR_BLTU` / `BR_BGEU` | `src1 < src2` / `>=`, sem sinal | `pc + imm` |
| `BR_JALR` | sempre | `(src1 + imm)` com o bit 0 zerado |

Comparações e somas em `XLEN` bits.

### Pendências

1. **Redirect antecipado ao Fetch (versão 2)**: o PC correto vai ao Fetch já na
   execução, o caminho novo espera no Decode até o desvio fazer commit, e os
   desvios saem em ordem da RS INT. Depende do Fetch, do Decode e do
   `retire_team`.
2. **Atualização do preditor**, quando houver um: uma porta a mais com o
   resultado de todo desvio (PC, tomado, alvo), não só dos errados.

### Teste

`make test T=branch_unit` — `tb/unit/branch_unit_tb.sv`: cada desvio tomado e
não tomado (inclusive operandos iguais em `BLT`/`BGE`), com sinal x sem sinal
no mesmo par de valores, operandos que só diferem acima do bit 31, desvio para
trás, `jalr` (bit 0 zerado, link, `rd = x0`, mesmo registrador como fonte e
destino), previsão certa sem redirect, erro de previsão nos dois sentidos e com
alvo errado, alvo desalinhado (tomado e não tomado), back-pressure sem
redirect antecipado, flush com instrução mais antiga (sobrevive com o redirect)
e mais nova (morre sem redirect), flush no wraparound de `age` e 500 desvios
aleatórios contra um modelo de referência, com back-pressure aleatório.