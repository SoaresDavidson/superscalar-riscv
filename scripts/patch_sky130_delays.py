#!/usr/bin/env python3
"""
patch_sky130_delays.py - torna os modelos de temporizacao do Sky130 simulaveis
                         no Icarus Verilog.

Uso:
    python3 patch_sky130_delays.py entrada.v saida.v [--sem-religar]

    --sem-religar  aplica APENAS a correcao dos blocos specify quebrados,
                   sem acrescentar os 'assign *_delayed'. Use com Icarus 13
                   ou mais novo, que ja religa esses sinais sozinho.

    PDK=~/.ciel/ciel/sky130/versions/<VER>/sky130A/libs.ref/sky130_fd_sc_hd/verilog
    python3 patch_sky130_delays.py $PDK/sky130_fd_sc_hd.v sky130_fd_sc_hd__patched.v


O PROBLEMA
----------
Nos modelos COM temporizacao (sem -DFUNCTIONAL), os elementos sequenciais do
Sky130 nao sao alimentados pelos pinos, e sim por copias internamente atrasadas
deles:

    wire D_delayed;                          <- declarado...
    wire CLK_delayed;
    udp_dff$PR_pp$PG$N dff0 (buf_Q, D_delayed, CLK_delayed, RESET, notifier, ...);
    specify
        $setuphold(posedge CLK, posedge D, ..., notifier, cond0, cond0,
                   CLK_delayed, D_delayed);   <- ...e dirigido AQUI
    endspecify

Na forma estendida do $setuphold, os dois ultimos argumentos sao SAIDAS: o
simulador deve produzir neles copias atrasadas de CLK e D. Isso faz parte do
mecanismo de timing checks - que o Icarus Verilog NAO implementa.

Resultado: esses fios ficam sem driver, em x, e o flip-flop propaga x para
sempre. A simulacao inteira sai em x desde t=0, sem nenhuma mensagem de erro
que aponte para a causa.


A SOLUCAO, E O QUE ELA CUSTA
----------------------------
Religar cada <sinal>_delayed ao seu <sinal> original:

    wire D_delayed;
    assign D_delayed = D;                    <- acrescentado por este script

Os blocos specify continuam intactos, entao os atrasos de propagacao anotados
pelo SDF sao aplicados normalmente - que e exatamente o que queremos observar.

O que se PERDE e a verificacao de setup/hold DENTRO da simulacao: sem os sinais
atrasados de verdade, os timing checks nao teriam como acusar violacao (e o
Icarus nao os implementa de qualquer forma). E uma troca aceitavel porque setup
e hold ja foram verificados pela STA, de forma mais rigorosa: a analise estatica
cobre TODOS os caminhos, enquanto a simulacao so cobre os que os vetores
exercitam. Trocamos uma verificacao que ja temos por uma observacao que ainda
nao temos.

A documentacao do LibreLane reconhece a limitacao e recomenda o simulador CVC
para quem precisa ver violacoes acontecendo durante a simulacao.


UM SEGUNDO PROBLEMA, INDEPENDENTE DO PRIMEIRO
---------------------------------------------
Alguns modelos do PDK tem blocos specify que referenciam sinais que NAO sao
portas daquela variante do modulo. Por exemplo, em lpflow_bleeder_1:

    module sky130_fd_sc_hd__lpflow_bleeder_1 (SHORT);
        input SHORT;
    specify
        (SHORT => VPWR) = (...);             <- VPWR nao existe aqui
    endspecify

Isso e um defeito do modelo, nao do seu projeto. Ele so se manifesta quando se
compila com -gspecify (sem essa opcao o Icarus ignora os blocos specify e nunca
chega a ver o problema), e para a compilacao inteira com:

    error: No wire 'VPWR' in this module.

Este script desativa - comentando - os blocos specify que referenciam sinais
inexistentes. O efeito colateral e que essas celulas perdem a anotacao de
atraso; por isso o script reporta quais foram, para voce conferir que nenhuma
delas e usada no seu projeto.
"""

import re
import sys
from collections import Counter

# wire <nome>_delayed ;
RE_DELAYED = re.compile(r"^(\s*)wire\s+(\w+)_delayed\s*;", re.M)

# qualquer declaracao que introduza um identificador no modulo
RE_DECL = re.compile(
    r"^\s*(?:input|output|inout|wire|reg|supply0|supply1)\b[^;]*?;", re.M | re.S
)


def nomes_declarados(corpo):
    """Todos os identificadores declarados no corpo de um modulo."""
    nomes = set()
    for m in RE_DECL.finditer(corpo):
        trecho = m.group(0)
        # remove a palavra-chave e larguras como [31:0], depois separa por virgula
        trecho = re.sub(r"^\s*(?:input|output|inout|wire|reg|supply[01])\b", "", trecho)
        trecho = re.sub(r"\[[^\]]*\]", " ", trecho)
        trecho = trecho.rstrip(";")
        for parte in trecho.split(","):
            parte = parte.strip()
            if re.fullmatch(r"\w+", parte):
                nomes.add(parte)
    return nomes


RE_SPECIFY = re.compile(r"^[ \t]*specify\b.*?^[ \t]*endspecify\b", re.M | re.S)

# palavras-chave que aparecem dentro de um specify e nao sao sinais
PALAVRAS_SPECIFY = {
    "specify", "endspecify", "specparam", "posedge", "negedge", "edge",
    "if", "ifnone", "and", "or", "not", "xor", "nand", "nor", "xnor",
}

# tudo que NAO e um sinal do modulo e precisa sair antes da varredura:
# comentarios, tarefas de sistema ($setuphold, $width...) e strings literais.
RE_RUIDO = re.compile(r"//[^\n]*|/\*.*?\*/|\$\w+|\"[^\"]*\"", re.S)


def desativar_specify_quebrado(corpo, declarados):
    """Comenta blocos specify que referenciam sinais inexistentes no modulo.

    Devolve (novo_corpo, lista_de_sinais_faltando) - vazia se estava tudo bem.
    """
    faltando = []

    def troca(m):
        bloco = m.group(0)
        # Limpar primeiro. Sem isso o script gera falso positivo em massa:
        # palavras de comentario ("delays are tris, tfall"), o nome das
        # tarefas de sistema ($setuphold -> "setuphold") e o conteudo de
        # strings viram "sinais inexistentes", e a biblioteca inteira e
        # desativada. Ja aconteceu duas vezes ao escrever este script.
        limpo = RE_RUIDO.sub(" ", bloco)
        # specparams sao declarados dentro do proprio specify
        locais = set(re.findall(r"specparam\s+(\w+)", limpo))
        ausentes = set()
        for ident in re.findall(r"\b[A-Za-z_]\w*\b", limpo):
            if ident in PALAVRAS_SPECIFY or ident in declarados or ident in locais:
                continue
            ausentes.add(ident)
        if not ausentes:
            return bloco
        faltando.extend(sorted(ausentes))
        comentado = "\n".join("// [patch] " + l for l in bloco.splitlines())
        return ("// [patch] bloco specify desativado: referencia sinal(is) "
                "inexistente(s) neste modulo\n" + comentado)

    return RE_SPECIFY.sub(troca, corpo), faltando


def processar_modulo(corpo, religar=True):
    """Acrescenta os assigns num modulo. Devolve (novo_corpo, religados, omitidos)."""
    declarados = nomes_declarados(corpo)
    religados, omitidos = [], []

    def troca(m):
        indent, base = m.group(1), m.group(2)
        linha = m.group(0)
        if base in declarados:
            religados.append(base)
            return f"{linha}\n{indent}assign {base}_delayed = {base};"
        omitidos.append(base)
        return linha

    corpo, faltando = desativar_specify_quebrado(corpo, declarados)
    if not religar:
        return corpo, [], [], faltando
    return RE_DELAYED.sub(troca, corpo), religados, omitidos, faltando


def main():
    religar = "--sem-religar" not in sys.argv
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if len(args) != 2:
        print(__doc__)
        sys.exit(1)
    sys.argv = [sys.argv[0]] + args

    entrada, saida = sys.argv[1], sys.argv[2]
    texto = open(entrada, encoding="utf-8", errors="replace").read()

    # Fatia o arquivo em modulos. Tudo que estiver fora de um modulo passa
    # intacto (cabecalhos, `ifdef, `celldefine, comentarios de licenca...).
    partes = re.split(r"(^module\b.*?^endmodule\b)", texto, flags=re.M | re.S)

    saida_txt = []
    total_religados, total_omitidos = [], []
    modulos_tocados = set()
    specify_desativados = []

    for parte in partes:
        if parte.startswith("module"):
            novo, religados, omitidos, faltando = processar_modulo(parte, religar)
            nome_m = re.match(r"module\s+(\w+)", parte)
            nome = nome_m.group(1) if nome_m else "?"
            if religados or omitidos:
                modulos_tocados.add(nome)
            if faltando:
                specify_desativados.append((nome, sorted(set(faltando))))
            total_religados += religados
            total_omitidos += omitidos
            saida_txt.append(novo)
        else:
            saida_txt.append(parte)

    open(saida, "w", encoding="utf-8").write("".join(saida_txt))

    print(f"  {len(total_religados)} sinais '*_delayed' religados aos seus originais")
    if total_omitidos:
        print(f"  {len(total_omitidos)} omitidos (o sinal de origem nao existe no modulo):")
        for nome, n in Counter(total_omitidos).most_common():
            print(f"      {nome}_delayed  ({n}x)")
    if specify_desativados:
        print(f"  {len(specify_desativados)} bloco(s) specify desativado(s):")
        for nome, sinais in specify_desativados:
            print(f"      {nome}  (referencia {', '.join(sinais)})")
        print("      ^ confira que essas celulas NAO sao usadas no seu projeto")
    print(f"  {len(modulos_tocados)} modulos afetados")
    print(f"  -> {saida}")


if __name__ == "__main__":
    main()
