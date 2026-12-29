using MicroSUS

# os testes baixam (de file://) para um cache próprio, nunca o de quem os roda
ENV["MICROSUS_CACHE"] = mktempdir()
using Test
using DataFrames
using Dates
using Random
using Tables
using PooledArrays
using Arrow

# ═════════════════════════════════════════════════════════════════════
# Infra de teste 1: compressor DCL mínimo (literais crus + matches +
# código de fim), usando as próprias tabelas canônicas do pacote para
# emitir códigos — permite round-trip real do descompressor.
# ═════════════════════════════════════════════════════════════════════

mutable struct EscritorBits
    bytes::Vector{UInt8}
    atual::Int
    nbits::Int
end
EscritorBits() = EscritorBits(UInt8[], 0, 0)

function bit!(w::EscritorBits, b::Integer)
    w.atual |= (Int(b) & 1) << w.nbits
    w.nbits += 1
    if w.nbits == 8
        push!(w.bytes, UInt8(w.atual))
        w.atual = 0
        w.nbits = 0
    end
end

# LSB-first, como o leitor consome
bits!(w::EscritorBits, val::Integer, n::Int) =
    foreach(i -> bit!(w, (val >> i) & 1), 0:(n - 1))

function fecha!(w::EscritorBits)
    w.nbits > 0 && (push!(w.bytes, UInt8(w.atual)); w.atual = 0; w.nbits = 0)
    return w.bytes
end

# emite o código canônico de `sym` (MSB primeiro, bits invertidos —
# exatamente o inverso do decodificador do blast)
function codigo!(w::EscritorBits, h::MicroSUS._Huffman, sym::Int)
    first = 0
    index = 0
    for len in 1:MicroSUS._MAXBITS
        cnt = h.count[len + 1]
        for k in 1:cnt
            if h.symbol[index + k] == sym
                code = first + (k - 1)
                for i in (len - 1):-1:0
                    bit!(w, ((code >> i) & 1) ⊻ 1)
                end
                return
            end
        end
        index += cnt
        first = (first + cnt) << 1
    end
    error("símbolo $sym sem código")
end

# símbolo de comprimento para um dado len (usa base/extra do pacote)
function simbolo_len(len::Int)
    for s in 15:-1:0
        b = MicroSUS._LEN_BASE[s + 1]
        e = MicroSUS._LEN_EXTRA[s + 1]
        if b ≤ len ≤ b + (1 << e) - 1
            return s, len - b, e
        end
    end
    error("len fora de faixa")
end

function comprime_dcl(dados::Vector{UInt8};
                      dict::Int = 4,
                      matches::Vector{Tuple{Int,Int,Int}} = Tuple{Int,Int,Int}[])
    # matches: lista (posição_inicial_1based, len, dist) — o restante
    # vai como literal cru. Posições devem ser consistentes c/ os dados.
    w = EscritorBits()
    bits!(w, 0, 8)      # literais crus
    bits!(w, dict, 8)
    i = 1
    ms = sort(matches; by = first)
    mi = 1
    while i ≤ length(dados)
        if mi ≤ length(ms) && ms[mi][1] == i
            (_, len, dist) = ms[mi]
            bit!(w, 1)
            s, extra_val, extra_n = simbolo_len(len)
            codigo!(w, MicroSUS._LENCODE, s)
            bits!(w, extra_val, extra_n)
            nb = len == 2 ? 2 : dict
            d = dist - 1
            codigo!(w, MicroSUS._DISTCODE, d >> nb)
            bits!(w, d & ((1 << nb) - 1), nb)
            i += len
            mi += 1
        else
            bit!(w, 0)
            bits!(w, dados[i], 8)
            i += 1
        end
    end
    # código de fim: len 519 = símbolo 15 + 255 nos 8 bits extras
    bit!(w, 1)
    codigo!(w, MicroSUS._LENCODE, 15)
    bits!(w, 255, 8)
    return fecha!(w)
end

# ═════════════════════════════════════════════════════════════════════
# Infra de teste 2: montagem de DBF/DBC sintéticos
# ═════════════════════════════════════════════════════════════════════

function monta_cabecalho_dbf(campos::Vector{<:Tuple}, n_reg::Int;
                             ldid::UInt8 = 0x02)
    # campos: (nome::String, tipo::Char, largura::Int, decimais::Int)
    rsize = 1 + sum(c[3] for c in campos)
    hsize = 32 + 32 * length(campos) + 1
    h = zeros(UInt8, hsize)
    h[1] = 0x03
    h[2:4] .= (24, 1, 1)                       # data qualquer
    h[5:8] .= reinterpret(UInt8, [UInt32(n_reg)])
    h[9:10] .= reinterpret(UInt8, [UInt16(hsize)])
    h[11:12] .= reinterpret(UInt8, [UInt16(rsize)])
    h[30] = ldid
    pos = 33
    for (nome, tipo, larg, dec) in campos
        nb = codeunits(nome)
        h[pos:(pos + length(nb) - 1)] .= nb
        h[pos + 11] = UInt8(tipo)
        h[pos + 16] = UInt8(larg)
        h[pos + 17] = UInt8(dec)
        pos += 32
    end
    h[pos] = 0x0d
    return h, rsize
end

# valor → bytes de campo com padding correto (C: à direita; N: à esquerda)
function campo_bytes(valor, tipo::Char, larg::Int)
    b = valor isa Vector{UInt8} ? valor : Vector{UInt8}(codeunits(string(valor)))
    length(b) ≤ larg || error("valor maior que o campo")
    pad = fill(0x20, larg - length(b))
    return tipo == 'C' ? vcat(b, pad) : vcat(pad, b)
end

function monta_registros(campos, linhas)
    corpo = UInt8[]
    for linha in linhas
        push!(corpo, 0x20)   # flag: ativo
        for ((_, tipo, larg, _), valor) in zip(campos, linha)
            append!(corpo, campo_bytes(valor, tipo, larg))
        end
    end
    return corpo
end

function escreve_dbf(caminho, campos, linhas; ldid = 0x02)
    h, _ = monta_cabecalho_dbf(campos, length(linhas); ldid = ldid)
    open(caminho, "w") do io
        write(io, h)
        write(io, monta_registros(campos, linhas))
        write(io, 0x1a)
    end
    return caminho
end

function escreve_dbc(caminho, campos, linhas; ldid = 0x02, kwargs...)
    h, _ = monta_cabecalho_dbf(campos, length(linhas); ldid = ldid)
    corpo = monta_registros(campos, linhas)
    open(caminho, "w") do io
        write(io, h)
        write(io, UInt8[0, 0, 0, 0])            # CRC (ignorado na leitura)
        write(io, comprime_dcl(corpo; kwargs...))
    end
    return caminho
end

# ═════════════════════════════════════════════════════════════════════
# Testes
# ═════════════════════════════════════════════════════════════════════

@testset "MicroSUS.jl" begin

    rng = MersenneTwister(2026)

    @testset "DCL — round-trip de literais" begin
        for n in (1, 100, 4096, 4097, 20_000)   # cruza fronteiras da janela
            dados = rand(rng, UInt8, n)
            fluxo = comprime_dcl(dados)
            saida = MicroSUS.dcl_descomprime(IOBuffer(fluxo))
            @test saida == dados
        end
    end

    @testset "DCL — matches (cópia com sobreposição e volta na janela)" begin
        # "ABC" literal + match(len=9, dist=3) ⇒ ABC repetido 4×
        dados = Vector{UInt8}("ABCABCABCABC")
        fluxo = comprime_dcl(dados; matches = [(4, 9, 3)])
        @test MicroSUS.dcl_descomprime(IOBuffer(fluxo)) == dados

        # padrão que atravessa várias janelas de 4096
        bloco = Vector{UInt8}("PETROLINA-PE ")
        dados2 = repeat(bloco, 2000)             # 26 000 bytes
        L = length(bloco)
        # len máximo por match é 519 (código de fim); quebra em vários
        ms = Tuple{Int,Int,Int}[]
        pos = L + 1
        resta = length(dados2) - L
        while resta > 0
            l = min(resta, 500)
            push!(ms, (pos, l, L))
            pos += l
            resta -= l
        end
        fluxo2 = comprime_dcl(dados2; matches = ms)
        # também testa o sink por chunks
        pedacos = Vector{UInt8}[]
        total = MicroSUS.dcl_descomprime(IOBuffer(fluxo2),
                                         c -> push!(pedacos, Vector(c)))
        @test total == length(dados2)
        @test all(length(p) ≤ 4096 for p in pedacos)
        @test vcat(pedacos...) == dados2
    end

    campos = [("NOME", 'C', 12, 0), ("QTD", 'N', 5, 0),
              ("VALOR", 'N', 8, 2), ("DTREG", 'D', 8, 0)]
    # "SÃO JOSÉ" em CP850: Ã = 0xC7, É = 0x90
    sao_jose = UInt8['S', 0xC7, 'O', ' ', 'J', 'O', 'S', 0x90]
    linhas = [
        ["RECIFE", "123", "45.10", "20230115"],
        [sao_jose, "7", "0.50", "20231201"],
        ["PETROLINA", "", "", ""],               # vazios → missing
    ]

    @testset "DBF — leitura direta" begin
        dir = mktempdir()
        f = escreve_dbf(joinpath(dir, "sintetico.dbf"), campos, linhas)
        cab = MicroSUS.cabecalho(f)
        @test cab.n_registros == 3
        @test [c.nome for c in cab.campos] == [:NOME, :QTD, :VALOR, :DTREG]

        t = ler(f)
        cols = Tables.columntable(t)
        @test cols.NOME == ["RECIFE", "SÃO JOSÉ", "PETROLINA"]
        @test isequal(cols.QTD, [Int32(123), Int32(7), missing])
        @test isequal(cols.VALOR, [45.10, 0.50, missing])
        @test isequal(cols.DTREG,
                      [Date(2023, 1, 15), Date(2023, 12, 1), missing])
    end

    @testset "cabeçalho sem o terminador 0x0D (CNES 2023)" begin
        dir = mktempdir()
        h, _ = monta_cabecalho_dbf(campos, length(linhas))
        hsize = Int(h[9]) | (Int(h[10]) << 8)
        @test h[hsize] == 0x0d
        sem = copy(h); sem[hsize] = 0x00               # como no STPE2312.dbc
        @test [c.nome for c in MicroSUS.le_cabecalho_dbf(sem).campos] ==
              [c.nome for c in MicroSUS.le_cabecalho_dbf(h).campos]
        for ext in ("dbf", "dbc")
            f = joinpath(dir, "sem_terminador.$ext")
            ext == "dbf" ? escreve_dbf(f, campos, linhas) : escreve_dbc(f, campos, linhas)
            bytes = read(f); bytes[hsize] = 0x00; write(f, bytes)
            @test Tables.columntable(ler(f)).NOME == ["RECIFE", "SÃO JOSÉ", "PETROLINA"]
        end
        # cabeçalho de fato truncado continua sendo erro
        @test_throws ErrorException MicroSUS.le_cabecalho_dbf(h[1:hsize-40])
    end

    @testset "nomes de campo em maiúsculas (contador × CONTADOR)" begin
        dir = mktempdir()
        # como o SINASC: `contador` em 2014, 2015 e 2017, `CONTADOR` em 2016
        a = escreve_dbc(joinpath(dir, "DNXX2014.dbc"), [("contador", 'N', 9, 0), ("SEXO", 'C', 1, 0)],
                        [["1", "1"], ["2", "2"]])
        b = escreve_dbc(joinpath(dir, "DNXX2016.dbc"), [("CONTADOR", 'N', 9, 0), ("SEXO", 'C', 1, 0)],
                        [["3", "1"]])
        @test [c.nome for c in cabecalho(a).campos] == [:CONTADOR, :SEXO]
        d = DataFrame(ler([a, b]; schema = nothing))
        @test propertynames(d) == [:CONTADOR, :SEXO, :ARQUIVO]   # uma coluna, não duas
        @test d.CONTADOR == Int32[1, 2, 3]
        # o pedido vale em qualquer caixa, em `colunas` e no `filtro`
        @test propertynames(DataFrame(ler(a; colunas = [:contador]))) == [:CONTADOR]
        @test nrow(DataFrame(ler(a; filtro = r -> strip(r[:contador]) == "2"))) == 1
        @test nrow(DataFrame(ler(a; filtro = r -> strip(r[:Contador]) == "2"))) == 1
        @test propertynames(DataFrame(ler([b, a]; colunas = [:sexo, :contador]))) ==
              [:SEXO, :CONTADOR, :ARQUIVO]
    end

    @testset "DBC ≡ DBF (mesmos dados pelos dois caminhos)" begin
        dir = mktempdir()
        fdbf = escreve_dbf(joinpath(dir, "a.dbf"), campos, linhas)
        fdbc = escreve_dbc(joinpath(dir, "a.dbc"), campos, linhas)
        @test isequal(Tables.columntable(ler(fdbf)), Tables.columntable(ler(fdbc)))

        # dbc → dbf materializado
        fdbf2 = MicroSUS.descomprime_dbc_para_dbf(
            fdbc, joinpath(dir, "b.dbf"))
        @test isequal(Tables.columntable(ler(fdbf2)), Tables.columntable(ler(fdbf)))
    end

    @testset "schema SIM: datas, idade, pooling, colunas, filtro" begin
        campos_sim = [("DTOBITO", 'C', 8, 0), ("IDADE", 'C', 3, 0),
                      ("CAUSABAS", 'C', 4, 0), ("CODMUNRES", 'C', 6, 0),
                      ("SEXO", 'C', 1, 0)]
        linhas_sim = [
            ["15012023", "425", "X954", "261110", "1"],
            ["02062023", "501", "I219", "261160", "2"],
            ["30112023", "310", "Y090", "261110", "1"],
            ["        ", "999", "W870", "260790", "2"],
        ]
        dir = mktempdir()
        f = escreve_dbc(joinpath(dir, "DOPE2023.dbc"), campos_sim, linhas_sim)

        t = ler(f)   # schema :auto pelo prefixo DO
        cols = Tables.columntable(t)
        @test isequal(cols.DTOBITO[1], Date(2023, 1, 15))
        @test ismissing(cols.DTOBITO[4])
        @test cols.IDADE[1] == 25.0
        @test cols.IDADE[2] == 101.0
        @test cols.IDADE[3] ≈ 10 / 12
        @test ismissing(cols.IDADE[4])
        @test cols.CAUSABAS isa PooledArray

        # seleção de colunas + filtro por agressão (CVLI)
        t2 = ler(f; colunas = [:CAUSABAS, :CODMUNRES],
                 filtro = r -> eh_agressao(r[:CAUSABAS]))
        c2 = Tables.columntable(t2)
        @test length(c2.CAUSABAS) == 2
        @test all(eh_agressao, c2.CAUSABAS)
        @test propertynames(c2) == (:CAUSABAS, :CODMUNRES)

        @test_throws ArgumentError ler(f; colunas = [:NAO_EXISTE])
        @test occursin("CAUSABAS", sprint(show, MIME"text/plain"(), t))
    end

    @testset "partições e materializar" begin
        campos_p = [("ID", 'N', 6, 0), ("COD", 'C', 3, 0)]
        n = 5_000
        linhas_p = [[string(i), string(i % 7)] for i in 1:n]
        dir = mktempdir()
        f = escreve_dbc(joinpath(dir, "p.dbc"), campos_p, linhas_p)

        t = ler(f; tamanho_lote = 1_000)
        lotes = collect(Tables.partitions(t))
        @test length(lotes) == 5
        @test all(length(l.ID) == 1_000 for l in lotes)
        @test vcat((l.ID for l in lotes)...) == Int32.(1:n)

        mat = materializar(t)
        @test length(mat.ID) == n
        @test mat.ID == Int32.(1:n)
    end

    @testset "ler(caminhos) — vários arquivos como uma tabela" begin
        dir = mktempdir()
        # mesmo layout, larguras diferentes: COD C(3) num, C(10) noutro
        a = escreve_dbc(joinpath(dir, "a.dbc"), [("ID", 'N', 6, 0), ("COD", 'C', 3, 0)],
                        [[string(i), "x$(i % 3)"] for i in 1:2_500])
        b = escreve_dbc(joinpath(dir, "b.dbc"), [("ID", 'N', 6, 0), ("COD", 'C', 10, 0)],
                        [[string(i), "y$(i % 2)"] for i in 2_501:4_000])

        t = ler([a, b]; tamanho_lote = 1_000)
        @test t isa TabelaConcatenada
        lotes = collect(Tables.partitions(t))
        @test length(lotes) == 5                       # 3 de a + 2 de b
        @test length(unique(map(l -> map(typeof, values(l)), lotes))) == 1
        @test eltype(lotes[1].COD) == eltype(lotes[end].COD)   # largura unificada
        d = DataFrame(t)
        @test d.ID == Int32.(1:4_000)
        @test d.COD[1] == "x1" && d.COD[end] == "y0"
        @test d.ARQUIVO == [fill("a.dbc", 2_500); fill("b.dbc", 1_500)]
        @test propertynames(DataFrame(ler([a, b]; origem = nothing))) == [:ID, :COD]
        @test propertynames(DataFrame(ler([a, b]; origem = :FONTE))) == [:ID, :COD, :FONTE]
        @test_throws ArgumentError ler([a, b]; origem = :ID)
        @test_throws ArgumentError ler(String[])

        # origem como função: colunas constantes por arquivo
        meta = Dict(a => (FONTE = "A", N = 1, FLAG = true), b => (FONTE = "B", N = 2, FLAG = false))
        dm = DataFrame(ler([a, b]; origem = c -> meta[c], tamanho_lote = 1_000))
        @test propertynames(dm) == [:ID, :COD, :FONTE, :N, :FLAG]
        @test dm.FONTE == [fill("A", 2_500); fill("B", 1_500)]
        @test dm.N == [fill(1, 2_500); fill(2, 1_500)] && eltype(dm.N) == Int
        @test count(dm.FLAG) == 2_500
        @test_throws ArgumentError ler([a, b]; origem = c -> c == a ? (X = 1,) : (Y = 1,))
        @test_throws ArgumentError ler([a, b]; origem = c -> (ID = 1,))   # colide

        # arquivos abertos à frente (leitura paralela): mesma saída, mesma
        # ordem, de 0 a mais arquivos à frente do que existem
        varios = [a, b, a, b, a]
        lotes_de(k) = collect(MicroSUS._canal_lotes(ler(varios; tamanho_lote = 700); adiante = k))
        seq = lotes_de(0)
        @test length(seq) == 3 * 4 + 2 * 3            # a: 2.500 → 4 lotes; b: 1.500 → 3
        for k in (1, 2, 8)
            @test isequal(lotes_de(k), seq)
        end

        # colunas convertidas em paralelo: a suíte roda com uma thread, então
        # o caminho paralelo só é exercitado num processo com várias
        grande = escreve_dbc(joinpath(dir, "grande.dbc"),
            [("ID", 'N', 6, 0), ("COD", 'C', 3, 0), ("DT", 'C', 8, 0)],
            [[string(i), "x$(i % 7)", "0$(1 + i % 9)012023"] for i in 1:6_000])
        assinatura(f) = hash(map(collect, values(materializar(ler(f; schema = Dict(:COD => :pool,
            :DT => :data_ddmmyyyy), tamanho_lote = 2_500)))))
        codigo = """
            using MicroSUS
            m = materializar(ler($(repr(grande)); schema = Dict(:COD => :pool, :DT => :data_ddmmyyyy),
                                 tamanho_lote = 2_500))
            print(Threads.nthreads(), " ", hash(map(collect, values(m))))
            """
        saida = read(`$(Base.julia_cmd()) -t 4 --project=$(Base.active_project()) -e $codigo`, String)
        @test saida == "4 $(assinatura(grande))"

        # materialização: vários lotes == um lote, e o DataFrame não recopia
        @test isequal(DataFrame(ler([a, b]; tamanho_lote = 300)), DataFrame(ler([a, b])))
        @test Tables.columns(ler(a)) isa Tables.CopiedColumns
        @test Tables.columns(ler([a, b])) isa Tables.CopiedColumns
        com_filtro = materializar(ler(a; filtro = r -> r[:COD] == "x0", tamanho_lote = 100))
        @test length(com_filtro.ID) == 833

        # filtro e colunas valem para cada arquivo
        f = DataFrame(ler([a, b]; colunas = [:COD], filtro = r -> r[:COD] in ("x0", "y0")))
        @test nrow(f) == 833 + 750
        @test propertynames(f) == [:COD, :ARQUIVO]

        # layouts diferentes: erro por padrão, união com missing se pedido
        c = escreve_dbc(joinpath(dir, "c.dbc"), [("ID", 'N', 6, 0), ("NOVO", 'C', 2, 0)],
                        [["9001", "n1"], ["9002", "n2"]])
        e = try ler([a, c]); nothing catch err; err end
        @test e isa ArgumentError && occursin("faltam em", e.msg) && occursin("uniao = true", e.msg)
        u = DataFrame(ler([a, c]; uniao = true))
        @test propertynames(u) == [:ID, :COD, :NOVO, :ARQUIVO]
        @test all(ismissing, u.COD[2_501:end]) && all(ismissing, u.NOVO[1:2_500])
        @test u.NOVO[end] == "n2"
        # com `colunas`, a ordem é a pedida mesmo que o 1º arquivo não tenha a coluna
        o = DataFrame(ler([c, a]; colunas = [:COD, :NOVO, :ID], ignorar_ausentes = true,
                          uniao = true))
        @test propertynames(o) == [:COD, :NOVO, :ID, :ARQUIVO]

        # campo que muda de tipo: inteiro + decimal → Float64; N + C → texto, com aviso
        g = escreve_dbc(joinpath(dir, "g.dbc"), [("ID", 'N', 8, 2), ("COD", 'C', 3, 0)],
                        [["1.50", "z"]])
        @test eltype(DataFrame(ler([a, g])).ID) == Union{Missing,Float64}
        h = escreve_dbc(joinpath(dir, "h.dbc"), [("ID", 'C', 6, 0), ("COD", 'C', 3, 0)],
                        [["abc", "z"]])
        th = @test_logs (:warn, r"ID muda de tipo") ler([a, h])
        dh = DataFrame(th)
        @test eltype(dh.ID) == String && dh.ID[1] == "1" && dh.ID[end] == "abc"

        # colunas categóricas: pool de String em todo arquivo e lote
        pa = DataFrame(ler([a, b]; schema = Dict(:COD => :pool), tamanho_lote = 1_000))
        @test pa.COD isa PooledArray && eltype(pa.COD) == String
    end

    @testset "Arrow: vários lotes com coluna categórica, e vários arquivos" begin
        dir = mktempdir()
        a = escreve_dbc(joinpath(dir, "a.dbc"), [("ID", 'N', 6, 0), ("COD", 'C', 3, 0)],
                        [[string(i), "x$(i % 3)"] for i in 1:2_500])
        b = escreve_dbc(joinpath(dir, "b.dbc"), [("ID", 'N', 6, 0), ("COD", 'C', 10, 0)],
                        [[string(i), "y$(i % 2)"] for i in 2_501:4_000])
        pool = Dict(:COD => :pool)
        # regressão: o dicionário de InlineString quebrava o Arrow no 2º lote
        s1 = converter(a, joinpath(dir, "a.arrow"); schema = pool, tamanho_lote = 1_000)
        @test DataFrame(Arrow.Table(s1)) == DataFrame(ler(a; schema = pool))
        s2 = converter([a, b], joinpath(dir, "ab.arrow"); schema = pool, tamanho_lote = 1_000)
        r = DataFrame(Arrow.Table(s2))
        @test nrow(r) == 4_000
        @test r == DataFrame(ler([a, b]; schema = pool))
        # valores novos de categoria em lotes posteriores: com dicionário, o
        # leitor do Arrow.jl falhava de vez em quando; sem ele, nunca
        c = escreve_dbc(joinpath(dir, "c.dbc"), [("COD", 'C', 3, 0)],
                        [["z$(i ÷ 500)"] for i in 1:2_500])
        s3 = converter(c, joinpath(dir, "c.arrow"); schema = pool, tamanho_lote = 500)
        @test all(_ -> length(Arrow.Table(s3).COD) == 2_500, 1:20)
        @test !(Arrow.Table(s3).COD isa Arrow.DictEncoded)
    end

    @testset "idade SIM — tabela de unidades" begin
        @test decodifica_idade_sim("425") == 25.0
        @test decodifica_idade_sim("400") == 0.0
        @test decodifica_idade_sim("501") == 101.0
        @test decodifica_idade_sim("312") == 1.0          # 12 meses
        @test decodifica_idade_sim("230") ≈ 30 / 365.25   # dias
        @test decodifica_idade_sim("112") ≈ 12 / 8766     # horas
        @test decodifica_idade_sim("030") ≈ 30 / 525960   # minutos
        @test ismissing(decodifica_idade_sim("999"))
        @test ismissing(decodifica_idade_sim("   "))
        @test ismissing(decodifica_idade_sim(missing))
    end

    @testset "dimensões: IBGE e CID-10" begin
        @test dv_ibge(355030) == 8                 # São Paulo
        @test codigo7_ibge(261110) == 2611101      # Petrolina
        @test codigo6_ibge(2611101) == 261110
        @test_throws ArgumentError codigo6_ibge(2611100)
        @test codigo6_ibge(2611100; validar = false) == 261110

        @test capitulo_cid10("X954").numeral == "XX"
        @test capitulo_cid10("I219").numeral == "IX"
        @test capitulo_cid10("C50").numeral == "II"
        @test capitulo_cid10("") === nothing
        @test capitulo_cid10("1234") === nothing

        @test eh_agressao("X850")
        @test eh_agressao("X99")
        @test eh_agressao("Y00")
        @test eh_agressao("Y090")
        @test eh_agressao("Y871")                  # sequela de agressão
        @test !eh_agressao("Y10")
        @test !eh_agressao("W870")
        @test !eh_agressao(missing)
        @test eh_agressao("X99.0")                 # normaliza o ponto
        @test !eh_agressao("X8")                   # curto demais para a faixa
    end

    @testset "cid10 e descricao_cid (tabela do DATASUS embarcada)" begin
        r = cid10("I21.9")
        @test r.codigo == "I219" && r.descricao == "Infarto agudo do miocárdio não especificado"
        @test r.nivel === :subcategoria && r.categoria == "I21" && r.capitulo == "IX"
        @test r.grupo == "Doenças isquêmicas do coração"
        @test cid10("i21").nivel === :categoria
        @test cid10("I10X").codigo == "I10"                        # X de preenchimento
        @test cid10("O800").sexo == 'F'
        @test count(!, (c -> c.causa_obito)(v) for v in values(MicroSUS._tabela_cid10()[1])) == 1291
        # posterior à tabela de 2008: categoria ou suplemento
        f = cid10("I489")
        @test f.nivel === :categoria_da_subcategoria && f.descricao == f.descricao_categoria
        @test cid10("A972").descricao == "Dengue grave" && occursin("OMS 2016", cid10("A972").origem)
        @test cid10("K649") === nothing                            # sem categoria na tabela
        @test cid10("") === nothing && cid10(missing) === nothing && cid10("ZZZ") === nothing
        @test isequal(descricao_cid.(["X954", "", missing]),
                      ["Agressão por meio de disparo de outra arma de fogo ou de arma não " *
                       "especificada - rua e estrada", missing, missing])
        sub, cat, grupos = MicroSUS._tabela_cid10()
        @test length(sub) == 12451 + 4 && length(cat) == 2045 + 1 && length(grupos) == 275
    end

    @testset "busca de CID: prefixos, faixas, causas múltiplas" begin
        @test normaliza_cid(" a81.0 ") == "A810"
        @test normaliza_cid(missing) == ""

        dcj = ["A810", "F021"]
        @test cid_casa("A810", dcj)
        @test cid_casa("a81.0", dcj)
        @test !cid_casa("A811", dcj)
        @test cid_casa("A811", "A81")              # alvo único, prefixo de categoria
        @test cid_casa("J189", "J12" => "J18")
        @test !cid_casa("J190", "J12" => "J18")
        @test cid_casa("I219", ["C00" => "D48", "I21"])
        @test !cid_casa("", dcj)
        @test !cid_casa(missing, dcj)
        @test_throws ArgumentError cid_casa("A810", "A8" => "A810")

        # caminho rápido (código já limpo) e geral dão o mesmo resultado
        @test normaliza_cid("X954") == "X954"
        @test normaliza_cid("x954") == normaliza_cid("X95.4") == normaliza_cid("*X954") == "X954"
        @test normaliza_cid(MicroSUS.InlineStrings.String7("X954")) == "X954"
        @test eh_agressao("X954") && eh_agressao("x95.4") && eh_agressao("Y871")
        @test !eh_agressao("X84Z") && !eh_agressao("Y10") && !eh_agressao("Y87")
        @test eh_agressao("Y09") && !eh_agressao("Y0")               # curto demais p/ a faixa
        @test cid_casa("ÇX85", "Ç" => "Ç") && !cid_casa("ÇX85", "X85" => "Y09")   # não ASCII
        # sem alocação nas versões lançadas; o nightly muda de compilador e
        # pode alocar onde a versão estável não aloca
        aloca(f, x) = (f(x); @allocated f(x))
        if isempty(VERSION.prerelease)
            @test aloca(eh_agressao, "X954") == 0
            @test aloca(eh_agressao, "Y871") == 0
            @test aloca(x -> cid_casa(x, ("I21", "J12" => "J18")), "J189") == 0
        end
        @test cid_casa("J189", ("I21", "J12" => "J18")) && !cid_casa("J19", ("I21", "J12" => "J18"))
        @test cid_casa("I219", ("I21", "J12" => "J18")) && !cid_casa("I22", ())

        @test cids_em("*I219*E149") == ["I219", "E149"]
        @test cids_em("*j18x  r092") == ["J18X", "R092"]
        @test cids_em(missing) == String[]
        @test menciona_cid("*G934*A810", dcj)
        @test !menciona_cid("*G934*I10X", dcj)
        @test !menciona_cid("*A8*10", "A810")      # não junta códigos vizinhos
        @test !menciona_cid(missing, dcj)
    end

    @testset "UF, região e municípios (tabela embarcada)" begin
        @test uf_de("261160") == "PE"
        @test uf_de(2611606) == "PE"
        @test uf_de(" 530010") == "DF"
        @test uf_de(53) == "DF"
        @test uf_de("") === missing
        @test uf_de("990000") === missing
        @test uf_de(missing) === missing

        @test regiao("PE") == "Nordeste"
        @test regiao("sp") == "Sudeste"
        @test regiao(4314902) == "Sul"
        @test regiao("530010") == "Centro-Oeste"
        @test regiao("XX") === missing

        ms = municipios()
        @test length(ms) == 5571
        @test length(unique(m.codigo7 for m in ms)) == length(ms)
        @test sort(unique(m.uf for m in ms)) == sort([u[1] for u in values(MicroSUS._UFS)])
        @test all(m -> uf_de(m.codigo7) == m.uf && regiao(m.uf) == m.regiao, ms)
        @test all(m -> codigo7_ibge(m.codigo6) == m.codigo7, ms)

        r = municipio("261160")
        @test r.nome == "Recife" && r.uf == "PE" && r.codigo7 == 2611606
        @test municipio(2611606) == r
        @test municipio(261160) == r
        @test municipio(2611600) === nothing       # DV errado
        @test municipio("260000") === nothing      # "ignorado" do DATASUS
        @test municipio("") === nothing
        @test municipio(missing) === nothing

        # DV oficial que foge do algoritmo de dv_ibge
        @test dv_ibge(261153) == 1
        @test codigo7_ibge(261153) == 2611533      # Quixaba-PE
        @test codigo6_ibge(2611533) == 261153
        @test_throws ArgumentError codigo6_ibge(2611531)
        @test municipio(2611533).nome == "Quixaba"

        # regiões abaixo da UF: saúde (DATASUS) e geográficas (IBGE 2017)
        @test r.codigo_regiao_saude == 26010 && r.regiao_saude == "I Região de Saúde"
        @test r.codigo_macrorregiao_saude == 2607 && r.macrorregiao_saude == "METROPOLITANA"
        @test r.codigo_regiao_imediata == 260001 && r.regiao_imediata == "Recife"
        @test r.codigo_regiao_intermediaria == 2601 && r.regiao_intermediaria == "Recife"
        # a primeira linha de cada .cnv do TabNet se perde no servidor: estes
        # dois foram recuperados à mão e não podem voltar a faltar
        @test municipio(1100023).regiao_saude == "Vale do Jamari"          # Ariquemes
        @test municipio(1100015).codigo_macrorregiao_saude == 1101         # Alta Floresta D'Oeste
        @test length(unique(m.codigo_regiao_saude for m in ms)) == 439
        @test length(unique(m.codigo_macrorregiao_saude for m in ms)) == 121
        @test length(unique(m.codigo_regiao_imediata for m in ms)) == 510
        @test length(unique(m.codigo_regiao_intermediaria for m in ms)) == 133
        # toda região dentro de uma UF, e o código começa pelo da UF
        for c in (:codigo_regiao_saude, :codigo_macrorregiao_saude,
                  :codigo_regiao_imediata, :codigo_regiao_intermediaria)
            @test all(m -> string(getfield(m, c))[1:2] == string(m.codigo7)[1:2], ms)
        end
        # macrorregião agrupa regiões de saúde inteiras — com uma exceção na
        # própria tabela do DATASUS: a região Central de RO, repartida
        macro_de = Dict{Int,Set{Int}}()
        for m in ms
            push!(get!(Set{Int}, macro_de, m.codigo_regiao_saude), m.codigo_macrorregiao_saude)
        end
        @test sort([k for (k, v) in macro_de if length(v) > 1]) == [11003]
    end

    @testset "populacao: parse da SIDRA, fontes por ano, interpolação" begin
        # trecho no formato real da API (cabeçalho + linhas; "..." = município
        # ainda não criado)
        json = """
        [
          {"NC": "Nível Territorial (Código)", "V": "Valor",
           "D1C": "Município (Código)", "D1N": "Município"},
          {"NC": "6", "V": "1537704", "D1C": "2611606", "D1N": "Recife - PE"},
          {"NC": "6", "V": "...", "D1C": "5300108", "D1N": "Brasília - DF"},
          {"NC": "6", "V": "21494", "D1C": "1100015", "D1N": "Alta Floresta D'Oeste - RO"}
        ]"""
        l = MicroSUS._parse_sidra(json)
        @test length(l) == 2
        @test l[1] == (codigo = 2611606, nome = "Recife - PE", populacao = 1537704)
        @test l[2].nome == "Alta Floresta D'Oeste - RO"
        @test isempty(MicroSUS._parse_sidra("[]"))

        # cada ano, a fonte que o IBGE publicou; 2023 e antes de 2000, nenhuma
        @test occursin("Censo 2000", last(MicroSUS._fonte_pop(2000)))
        @test occursin("Contagem", last(MicroSUS._fonte_pop(2007)))
        @test occursin("Censo 2010", last(MicroSUS._fonte_pop(2010)))
        @test occursin("Censo 2022", last(MicroSUS._fonte_pop(2022)))
        @test all(a -> occursin("estimativa", last(MicroSUS._fonte_pop(a))),
                  [2001:2006; 2008:2009; 2011:2021; 2024:2026])
        @test MicroSUS._fonte_pop(2023) === nothing
        @test MicroSUS._fonte_pop(1999) === nothing

        # geométrica: no meio do intervalo, a média geométrica; sem par, fora
        l0 = [(codigo = 1, nome = "a", populacao = 100), (codigo = 2, nome = "b", populacao = 50)]
        l1 = [(codigo = 1, nome = "a", populacao = 400)]
        r = MicroSUS._interpola_geom(l0, l1, 0.5)
        @test r == [(codigo = 1, nome = "a", populacao = 200)]

        # validações não tocam a rede
        e = try populacao(2023); nothing catch err; err end
        @test e isa ArgumentError && occursin("interpolar = true", e.msg)
        @test_throws ArgumentError populacao(1999)
        @test_throws ArgumentError populacao(2021; nivel = :bairro)

        # níveis regionais: soma dos municípios pela tabela embarcada
        @test MicroSUS._confere_nivel(:regiao_saude) === :municipio
        @test MicroSUS._confere_nivel(:uf) === :uf
        @test_throws ArgumentError MicroSUS._confere_nivel(:bairro)
        lm = [(codigo = 2611606, nome = "Recife", populacao = 100),
              (codigo = 2609600, nome = "Olinda", populacao = 10),     # I Região, com Recife
              (codigo = 2604106, nome = "Caruaru", populacao = 5)]     # IV Região
        a = sort(MicroSUS._agrega_regiao(lm, :regiao_saude); by = x -> x.codigo)
        @test a == [(codigo = 26003, nome = "IV Região de Saúde", uf = "PE", populacao = 5),
                    (codigo = 26010, nome = "I Região de Saúde", uf = "PE", populacao = 110)]
        # demais chaves (sexo, idade) continuam separando
        li = [(codigo = 2611606, nome = "Recife", sexo = "F", idade = 3, populacao = 7),
              (codigo = 2609600, nome = "Olinda", sexo = "F", idade = 3, populacao = 2),
              (codigo = 2609600, nome = "Olinda", sexo = "M", idade = 3, populacao = 1)]
        ai = MicroSUS._agrega_regiao(li, :regiao_imediata)
        @test sort([(x.sexo, x.populacao) for x in ai]) == [("F", 9), ("M", 1)]
        # município fora da tabela: avisa, não some em silêncio
        @test_logs (:warn, r"fora da tabela") MicroSUS._agrega_regiao(
            [(codigo = 9999999, nome = "?", populacao = 3)], :regiao_saude)
    end

    @testset "conversão por coluna: texto CP850, categórica, ASCII sem String" begin
        dir = mktempdir()
        cp850 = String(UInt8['S', 0xC7, 'O', ' ', 'J', 'O', 'S', 0x90])   # "SÃO JOSÉ" em CP850
        campos = [("NOME", 'C', 12, 0), ("MUN", 'C', 12, 0), ("COD", 'C', 4, 0)]
        linhas = [[cp850, cp850, "A1"], ["RECIFE", "RECIFE", ""], [cp850, "OLINDA", "A1  "]]
        f = escreve_dbc(joinpath(dir, "enc.dbc"), campos, linhas)
        for lote in (1, 2, 100)
            m = materializar(ler(f; schema = Dict(:MUN => :pool), tamanho_lote = lote))
            @test m.NOME == ["SÃO JOSÉ", "RECIFE", "SÃO JOSÉ"]
            @test m.MUN == ["SÃO JOSÉ", "RECIFE", "OLINDA"]
            @test m.MUN isa PooledArray && eltype(m.MUN) == String
            @test m.COD == ["A1", "", "A1"]                  # espaços à direita somem
            @test eltype(m.NOME) <: MicroSUS.InlineStrings.InlineString && eltype(m.COD) <: MicroSUS.InlineStrings.InlineString
        end
        # mesmo valor que o filtro vê (RegistroDBF → decodifica_texto)
        @test length(materializar(ler(f; filtro = r -> r[:NOME] == "SÃO JOSÉ")).NOME) == 2
    end

    @testset "conversão por blocos: lote maior que um bloco dá o mesmo resultado" begin
        dir = mktempdir()
        # registros de ~3 KiB: um lote de 4 000 atravessa vários blocos de 4 MiB
        largos = [("L$k", 'C', 250, 0) for k in 1:12]
        campos = vcat([("ID", 'N', 6, 0), ("CAT", 'C', 3, 0), ("DT", 'D', 8, 0)], largos)
        n = 4_000
        linhas = [vcat([i, "c$(i % 17)", "2023$(lpad(1 + i % 12, 2, '0'))15"],
                       ["$(k)-$(i)" for k in 1:12]) for i in 1:n]
        f = escreve_dbf(joinpath(dir, "largo.dbf"), campos, linhas)
        rsize = cabecalho(f).tamanho_registro
        @test n * rsize > 2 * MicroSUS._BYTES_BLOCO                     # vários blocos
        sch = Dict(:CAT => :pool)
        m = materializar(ler(f; schema = sch, tamanho_lote = n))
        @test m.ID == 1:n
        @test m.CAT == ["c$(i % 17)" for i in 1:n]
        @test m.CAT.pool == ["c$(i % 17)" for i in 1:17]               # ordem da 1ª aparição
        @test m.DT == [Date(2023, 1 + i % 12, 15) for i in 1:n]
        @test m.L12 == ["12-$(i)" for i in 1:n]
        # mesmo resultado com lotes de um bloco só
        p = materializar(ler(f; schema = sch, tamanho_lote = 100))
        @test all(isequal(getproperty(m, c), getproperty(p, c)) for c in keys(m))
    end

    @testset "lotes contíguos: deletados, fronteiras de lote, filtro uma vez por registro" begin
        dir = mktempdir()
        campos = [("ID", 'N', 6, 0), ("TXT", 'C', 3, 0)]
        n = 20_000                                   # > 8 192: vários lotes do canal
        h, rsize = monta_cabecalho_dbf(campos, n)
        corpo = monta_registros(campos, [[i, "x$(i % 10)"] for i in 1:n])
        deletado(i) = i % 7 == 0
        for i in 1:n
            deletado(i) && (corpo[(i - 1) * rsize + 1] = 0x2a)
        end
        dbf = joinpath(dir, "lotes.dbf")
        open(io -> (write(io, h); write(io, corpo); write(io, 0x1a)), dbf, "w")
        dbc = joinpath(dir, "lotes.dbc")
        open(io -> (write(io, h); write(io, zeros(UInt8, 4)); write(io, comprime_dcl(corpo))), dbc, "w")
        vivos = [i for i in 1:n if !deletado(i)]
        for f in (dbf, dbc), lote in (1, 5, 8_192, 100_000)
            @test materializar(ler(f; tamanho_lote = lote)).ID == vivos
            chamadas = Ref(0)
            m = materializar(ler(f; tamanho_lote = lote,
                                 filtro = r -> (chamadas[] += 1; parse(Int, r[:ID]) % 3 != 0)))
            @test m.ID == filter(i -> i % 3 != 0, vivos)
            @test m.TXT == ["x$(i % 10)" for i in m.ID]
            @test chamadas[] == length(vivos)
            @test all(length(p.ID) ≤ lote for p in Tables.partitions(ler(f; tamanho_lote = lote)))
        end
    end

    @testset "encoding pelo LDID e pelo sistema (CNES é CP1252)" begin
        @test MicroSUS.encoding_do_ldid(0x02) === :cp850
        @test MicroSUS.encoding_do_ldid(0x00) === :cp850
        @test all(l -> MicroSUS.encoding_do_ldid(l) === :cp1252, (0x03, 0x57, 0x58, 0x59))
        @test MicroSUS.encoding_do_ldid(0x00, :cnes) === :cp1252
        @test MicroSUS.encoding_do_ldid(0x02, :cnes) === :cp850     # declarado vale

        dir = mktempdir()
        num = String(UInt8['N', 0xBA, ' ', '6', '4'])                # "Nº 64" em CP1252
        campos = [("ALVARA", 'C', 8, 0)]
        cnes = escreve_dbc(joinpath(dir, "STXX2312.dbc"), campos, [[num]]; ldid = 0x00)
        sim = escreve_dbc(joinpath(dir, "DOXX2023.dbc"), campos, [[num]]; ldid = 0x00)
        decl = escreve_dbc(joinpath(dir, "qualquer.dbc"), campos, [[num]]; ldid = 0x58)
        @test only(materializar(ler(cnes)).ALVARA) == "Nº 64"
        @test only(materializar(ler(sim)).ALVARA) == "N║ 64"       # CP850, como sempre
        @test only(materializar(ler(decl)).ALVARA) == "Nº 64"
        @test only(materializar(ler(sim; schema = :cnes)).ALVARA) == "Nº 64"
        @test only(materializar(ler(cnes; encoding = :cp850)).ALVARA) == "N║ 64"   # explícito vale
        @test only(materializar(ler(cnes; filtro = r -> r[:ALVARA] == "Nº 64")).ALVARA) == "Nº 64"
    end

    @testset "populacao_por_idade: parse da SIDRA, faixas, padronização" begin
        # duas dimensões chamadas "Ano" (período e ano projetado), como na 7358
        json = """[{"NC": "Nível Territorial (Código)", "V": "Valor", "D1C": "Brasil (Código)",
                    "D1N": "Brasil", "D3C": "Ano (Código)", "D3N": "Ano", "D4C": "Sexo (Código)",
                    "D4N": "Sexo", "D6C": "Ano (Código)", "D6N": "Ano"},
                   {"NC": "1", "V": "123", "D1C": "1", "D1N": "Brasil", "D3C": "2018", "D3N": "2018",
                    "D4C": "4", "D4N": "Homens", "D6C": "49076", "D6N": "2060"}]"""
        l = only(MicroSUS._linhas_sidra(json))
        @test l["Ano"] == "2018" && l["Ano [2]"] == "49076" && l["Ano [2] (nome)"] == "2060"
        @test l["Sexo (nome)"] == "Homens" && l["V"] == "123"

        @test faixa_etaria(0) == "0 a 4 anos"
        @test faixa_etaria(37) == "35 a 39 anos"
        @test faixa_etaria(79.9) == "75 a 79 anos"
        @test faixa_etaria(80) == "80 anos ou mais"
        @test faixa_etaria(91; aberta = 90) == "90 anos ou mais"
        @test faixa_etaria(14; largura = 10, aberta = 60) == "10 a 19 anos"
        @test ismissing(faixa_etaria(missing)) && ismissing(faixa_etaria(-1))
        @test_throws ArgumentError faixa_etaria(10; largura = 5, aberta = 82)

        # método direto: Σ wᵢ casosᵢ/popᵢ, com wᵢ = padrãoᵢ / Σ padrão
        r = taxa_padronizada([10, 30], [1_000, 1_000], [3, 1]; por = 1_000)
        @test r.taxa ≈ 1_000 * (0.75 * 0.01 + 0.25 * 0.03)        # 15
        @test r.bruta ≈ 20
        @test r.pesos ≈ [0.75, 0.25]
        @test r.erro_padrao ≈ 1_000 * sqrt(0.75^2 * 10 / 1e6 + 0.25^2 * 30 / 1e6)
        # colunas Union{Missing,…} vindas de um leftjoin, sem missing de fato
        @test taxa_padronizada(Union{Missing,Int}[10, 30], [1_000, 1_000], [3, 1]; por = 1_000).taxa ≈ 15
        @test_throws ArgumentError taxa_padronizada([10, missing], [1, 1], [1, 1])
        @test_throws ArgumentError taxa_padronizada([1, 1], [1, 0], [1, 1])
        @test_throws DimensionMismatch taxa_padronizada([1], [1, 1], [1, 1])

        # o que o IBGE publica por idade
        @test MicroSUS._fonte_idade(2022, :municipio) === :censo2022
        @test MicroSUS._fonte_idade(2015, :uf) === :projecao
        @test_throws ArgumentError MicroSUS._fonte_idade(2015, :municipio)
        @test_throws ArgumentError MicroSUS._fonte_idade(2070, :brasil)
    end

    @testset "encoding CP850" begin
        b = UInt8['S', 0xC7, 'O', ' ', 'J', 'O', 'S', 0x90, ' ', ' ']
        @test MicroSUS.decodifica_texto(b, 1, 10, :cp850) == "SÃO JOSÉ"
        @test MicroSUS.decodifica_texto(b, 1, 10, :latin1) != "SÃO JOSÉ"
        ascii = Vector{UInt8}("RECIFE  ")
        @test MicroSUS.decodifica_texto(ascii, 1, 8, :cp850) == "RECIFE"
    end

    @testset "SINAN: idade, schema, detecção, URLs" begin
        @test decodifica_idade_sinan("4025") == 25.0
        @test decodifica_idade_sinan("3006") == 0.5        # 6 meses
        @test decodifica_idade_sinan("2015") ≈ 15 / 365.25 # 15 dias
        @test decodifica_idade_sinan("5010") == 110.0
        @test ismissing(decodifica_idade_sinan("999"))
        @test ismissing(decodifica_idade_sinan(missing))

        @test MicroSUS.detecta_sistema("DENGBR20.dbc") == :sinan
        @test MicroSUS.detecta_sistema("CHIKBR20.dbc") == :sinan
        @test MicroSUS.detecta_sistema("ZIKABR20.dbc") == :sinan

        @test url_sinan(:dengue; ano = 2020) ==
              "ftp://ftp.datasus.gov.br/dissemin/publicos/SINAN/DADOS/FINAIS/DENGBR20.dbc"
        @test occursin("CHIKBR19", url_sinan(:chikungunya; ano = 2019))
        @test occursin("PRELIM", url_sinan(:zika; ano = 2024, prelim = true))
        @test_throws ArgumentError url_sinan(:inexistente; ano = 2020)

        # leitura tipada de um DENGBR sintético (schema :auto → :sinan)
        campos_dg = [("DT_NOTIFIC", 'C', 8, 0), ("NU_IDADE_N", 'C', 4, 0),
                     ("CS_SEXO", 'C', 1, 0), ("SG_UF", 'C', 2, 0),
                     ("CLASSI_FIN", 'C', 2, 0)]
        linhas_dg = [
            ["20200315", "4025", "F", "26", "10"],
            ["20200620", "3006", "M", "26", "5"],
            ["20200810", "4040", "F", "25", "11"],
        ]
        dir = mktempdir()
        f = escreve_dbc(joinpath(dir, "DENGBR20.dbc"), campos_dg, linhas_dg)
        t = ler(f; filtro = r -> strip(r[:SG_UF]) == "26")
        c = Tables.columntable(t)
        @test length(c.NU_IDADE_N) == 2                 # só residentes 26
        @test isequal(c.DT_NOTIFIC[1], Date(2020, 3, 15))
        @test c.NU_IDADE_N[1] == 25.0                   # idade_sinan
        @test c.NU_IDADE_N[2] == 0.5
    end

    @testset "catálogo único dos agravos do SINAN" begin
        ag = agravos_sinan()
        @test length(ag) == length(MicroSUS.AGRAVOS_SINAN) ≥ 57
        @test allunique(a.agravo for a in ag)
        @test allunique(a.prefixo for a in ag)
        @test all(a -> 2000 ≤ a.ano_inicial ≤ 2025, ag)
        for a in ag
            # as três visões derivam da mesma tabela e concordam
            f = fonte(a.fonte)
            @test f.abrangencia == :br && first(f.anos) == a.ano_inicial
            u = url_sinan(a.agravo; ano = 2023)
            @test basename(u) == "$(a.prefixo)BR23.dbc"
            @test first(f.urls(nothing, 2023, nothing)) == u
            @test MicroSUS.detecta_sistema(basename(u)) === :sinan
        end
        # prefixo de 3 letras: o nome do arquivo inteiro é que decide
        @test MicroSUS.detecta_sistema("SRCBR21.dbc") === :sinan
        @test MicroSUS.detecta_sistema("srcbr21.DBF") === :sinan
        @test MicroSUS.detecta_sistema("MALABR22.dbc") === :sinan
        @test MicroSUS.detecta_sistema("DOPE2023.dbc") === :sim
        @test MicroSUS.detecta_sistema("XYZWBR21.dbc") === nothing
        # todo símbolo que baixar_sinan aceitava antes continua aceito
        for s in (:dengue, :chikungunya, :chik, :zika, :malaria,
                  :leishmaniose_visceral, :leishmaniose_tegumentar,
                  :esquistossomose, :febre_tifoide, :meningite, :tuberculose,
                  :hanseniase, :hepatites, :violencia, :intoxicacao_exogena,
                  :acidente_animais)
            @test url_sinan(s; ano = 2020) isa String
        end
        @test url_sinan(:chik; ano = 2020) == url_sinan(:chikungunya; ano = 2020)
        # e toda fonte :SINAN_* que existia continua existindo
        for id in (:SINAN_DENGUE, :SINAN_CHIKUNGUNYA, :SINAN_ZIKA,
                   :SINAN_MALARIA, :SINAN_TUBERCULOSE, :SINAN_VIOLENCIA)
            @test fonte(id) isa MicroSUS.FonteDATASUS
        end
        @test occursin("SIFCBR24", url_sinan(:sifilis_congenita; ano = 2024))
        # prefixos parecidos, agravos diferentes
        for (a, p) in (:aids_adulto => "AIDA", :aids_crianca => "AIDC",
                       :hiv_adulto => "HIVA", :hiv_crianca => "HIVC",
                       :hiv_crianca_exposta => "HIVE", :hiv_gestante => "HIVG",
                       :creutzfeldt_jakob => "DCRJ", :rotavirus => "ROTA",
                       :esporotricose_animal => "ESPO")
            @test basename(url_sinan(a; ano = 2020)) == "$(p)BR20.dbc"
        end
    end

    @testset "process_sinan: aids com casos de fora do Sinan, e epizootia" begin
        # caso do SIM/Siscel: sem ID_AGRAVO nem EVOLUCAO, mas é linha válida
        aids = DataFrame(ID_AGRAVO = ["B24", ""], CS_SEXO = ["M", "F"],
                         NU_IDADE_N = ["4030", "4041"], EVOLUCAO = ["2", ""],
                         ORIGEM = ["1", "3"])
        p = MicroSUS.processar_fonte(:SINAN_AIDS_ADULTO, aids)
        @test nrow(p) == 2
        @test p.CS_SEXO == ["Masculino", "Feminino"] && p.IDADE_ANOS == [30, 41]
        @test p.EVOLUCAO == ["2", ""] && p.ORIGEM == ["1", "3"]   # códigos crus
        # sem nenhum campo do núcleo de pessoas
        epi = DataFrame(ESPECIE = ["1"], G_D = [2])
        @test MicroSUS.processar_fonte(:SINAN_ESPOROTRICOSE_ANIMAL, epi) == epi
    end

    @testset "URLs do FTP" begin
        @test url_arquivo(:sim, "PE"; ano = 2023) ==
              "ftp://ftp.datasus.gov.br/dissemin/publicos/SIM/CID10/DORES/DOPE2023.dbc"
        @test url_arquivo(:sinasc, "pe"; ano = 2022) ==
              "ftp://ftp.datasus.gov.br/dissemin/publicos/SINASC/1996_/Dados/DNRES/DNPE2022.dbc"
        @test occursin("PRELIM", url_arquivo(:sinasc, "PE"; ano = 2024,
                                             prelim = true))
        @test occursin("SIM/PRELIM", url_arquivo(:sim, "PE"; ano = 2025,
                                                 prelim = true))
        @test_throws ArgumentError url_arquivo(:sinasc, "PE"; ano = 1995)
        @test url_arquivo(:sih, "PE"; ano = 2023, mes = 1) |> basename ==
              "RDPE2301.dbc"
        @test_throws ArgumentError url_arquivo(:sim, "XX"; ano = 2023)
        @test_throws ArgumentError url_arquivo(:sih, "PE"; ano = 2023)
    end

    # ═════════════════════════════════════════════════════════════════
    # fetch_datasus / fontes / fonte — interface de alto nível (sources.jl,
    # download.jl, fetch.jl, process/*.jl). Usa URLs file:// apontando para
    # fixtures .dbc sintéticas (mesmo helper escreve_dbc usado acima), então
    # roda 100% offline: Downloads.download trata file:// como um protocolo
    # normal (RequestError para arquivo inexistente, igual FTP/HTTP 404).
    # ═════════════════════════════════════════════════════════════════

    @testset "fontes() e fonte() — catálogo" begin
        fs = fontes()
        @test !isempty(fs)
        ids = Set(f.id for f in fs)
        @test :SIM_DO in ids
        @test :SINASC in ids
        @test :SINAN_DENGUE in ids

        f = fonte(:SIM_DO)
        @test f.periodicidade == :anual
        @test f.abrangencia == :uf

        fnac = fonte(:SINAN_DENGUE)
        @test fnac.abrangencia == :br

        # catálogo ampliado: todo prefixo mensal reconhecido é uma fonte, e
        # cada fonte mensal tem prefixo reconhecido (o cache sabe a origem)
        @test all(id -> haskey(MicroSUS.FONTES, id), values(MicroSUS._FONTE_MENSAL_DO_PREFIXO))
        @test all(f -> f.id in values(MicroSUS._FONTE_MENSAL_DO_PREFIXO),
                  filter(f -> f.periodicidade === :mensal, fs))
        for id in (:SIM_DOFET, :SIM_DOINF, :SIM_DOEXT, :SIM_DOMAT)
            @test fonte(id).abrangencia == :br
            u = fonte(id).urls(nothing, 2025, nothing)
            @test occursin("/PRELIM/", u[1]) && occursin("/CID10/", u[2])
        end
        ee = only(f for f in fs if f.id === :CNES_EE)
        @test ee.ano_final == 2018
        @test only(f for f in fs if f.id === :CNES_LT).ano_final === missing

        @test_throws ArgumentError fonte(:NAO_EXISTE)
    end

    @testset "fetch_datasus — fonte sintética particionada por UF" begin
        dir = mktempdir()
        campos_fic = [("DTOBITO", 'C', 8, 0), ("IDADE", 'C', 3, 0),
                      ("SEXO", 'C', 1, 0)]
        escreve_dbc(joinpath(dir, "FICPE2023.dbc"), campos_fic,
                    [["15012023", "425", "1"], ["02062023", "430", "2"]])
        escreve_dbc(joinpath(dir, "FICBA2023.dbc"), campos_fic,
                    [["10032023", "501", "1"]])

        MicroSUS.registrar!(MicroSUS.FonteDATASUS(
            id = :TESTE_FIC_UF,
            nome = "Fonte fictícia (teste, por UF)",
            periodicidade = :anual,
            abrangencia = :uf,
            urls = (uf, ano, _) -> ["file://" * joinpath(dir, "FIC$(uf)$(ano).dbc")],
            anos = 2023:2023,
        ))

        try
            df = fetch_datasus(:TESTE_FIC_UF; uf = ["PE", "BA"], anos = 2023,
                               processar = false, cache = false, verbose = false)
            @test nrow(df) == 3
            @test Set(df.UF_ARQUIVO) == Set(["PE", "BA"])
            @test all(==(2023), df.ANO_ARQUIVO)
            @test "DTOBITO" in names(df)

            # UF sem arquivo correspondente: pulada (com @warn), resultado só
            # com as encontradas — não lança erro.
            df2 = @test_logs (:warn,) fetch_datasus(:TESTE_FIC_UF; uf = ["PE", "SP"],
                                                    anos = 2023, processar = false,
                                                    cache = false, verbose = false)
            @test Set(df2.UF_ARQUIVO) == Set(["PE"])

            # colunas e filtro vão para o leitor; o filtro vê o código cru
            df3 = fetch_datasus(:TESTE_FIC_UF; uf = ["PE", "BA"], anos = 2023,
                                colunas = [:SEXO, :IDADE], filtro = r -> r[:SEXO] == "1",
                                processar = false, cache = false, verbose = false)
            @test nrow(df3) == 2
            @test propertynames(df3) == [:SEXO, :IDADE, :UF_ARQUIVO, :ANO_ARQUIVO, :PRELIMINAR]
            @test Set(df3.UF_ARQUIVO) == Set(["PE", "BA"])
            # coluna que não existe em nenhum layout: erro, não missing silencioso
            @test_throws ArgumentError fetch_datasus(:TESTE_FIC_UF; uf = "PE", anos = 2023,
                colunas = [:NAO_EXISTE], processar = false, cache = false, verbose = false)
        finally
            # não deixa a fonte fictícia vazar para outros testes (ex.: o
            # teste de rede, que itera fontes() por completo).
            delete!(MicroSUS.FONTES, :TESTE_FIC_UF)
        end
    end

    @testset "SIA: mês particionado não tem o arquivo base" begin
        dir = mktempdir()
        campos = [("PA_SEXO", 'C', 1, 0)]
        grava(nome, v) = escreve_dbc(joinpath(dir, nome), campos, [[x] for x in v])
        url(nome) = "file://" * joinpath(dir, nome)
        grava("TPSP2301a.dbc", ["1", "2"])        # só partições, como PASP2301
        grava("TPSP2301b.dbc", ["3"])
        grava("TPSP2301d.dbc", ["9"])             # depois de uma lacuna: ignorada
        grava("TPPE2301.dbc", ["4"])              # mês inteiro
        grava("TPRJ2301.dbc", ["5"])              # base e partição: vale a base
        grava("TPRJ2301a.dbc", ["5"])

        MicroSUS.registrar!(MicroSUS.FonteDATASUS(
            id = :TESTE_PARTICOES, nome = "Fonte fictícia particionada",
            periodicidade = :mensal,
            urls = (uf, ano, mes) -> [url("TP$(uf)2301.dbc")],
            sufixos = fonte(:SIA_PA).sufixos, anos = 2023:2023))
        try
            le(uf) = fetch_datasus(:TESTE_PARTICOES; uf, anos = 2023, meses = 1,
                                   processar = false, verbose = false)
            df = @test_logs le(["SP", "PE", "RJ"])       # nenhum aviso de faltante
            @test df.PA_SEXO == ["1", "2", "3", "4", "5"]
            @test df.UF_ARQUIVO == ["SP", "SP", "SP", "PE", "RJ"]
            @test [p.arquivo for p in proveniencia(df)] ==
                  ["TPSP2301a.dbc", "TPSP2301b.dbc", "TPPE2301.dbc", "TPRJ2301.dbc"]
            @test le("SP").PA_SEXO == ["1", "2", "3"]    # de novo, do cache
            @test_logs (:warn,) @test_throws ErrorException le("AC")
        finally
            delete!(MicroSUS.FONTES, :TESTE_PARTICOES)
        end

        # as peças do `baixar(:sia, …)`
        @test basename.(MicroSUS._baixar_particoes(url("TPSP2301.dbc"); quieto = true)) ==
              ["TPSP2301a.dbc", "TPSP2301b.dbc"]
        @test isempty(MicroSUS._baixar_particoes(url("TPAC2301.dbc"); quieto = true))
        @test_throws ArgumentError MicroSUS._confere_particionado(url("TPSP2301.dbc"))
        @test MicroSUS._confere_particionado(url("TPAC2301.dbc")) === nothing
    end

    @testset "detecta_sistema reconhece toda fonte mensal do catálogo" begin
        for (pref, id) in MicroSUS._FONTE_MENSAL_DO_PREFIXO
            sis = Symbol(lowercase(split(string(id), '_')[1]))
            @test haskey(MicroSUS.SCHEMAS, sis)
            @test MicroSUS.detecta_sistema("$(pref)PE2301.dbc") === sis
        end
        @test MicroSUS.detecta_sistema("PASP2301a.dbc") === :sia
        @test MicroSUS.detecta_sistema("erpe2301.DBF") === :sih
        # prefixo curto só vale com o nome inteiro
        @test MicroSUS.detecta_sistema("INTERNACOES.dbf") === nothing
        @test MicroSUS.detecta_sistema("INXX2301.dbc") === nothing
        @test MicroSUS.detecta_sistema("DOPE2023.dbc") === :sim
        @test MicroSUS.detecta_sistema("çã.dbf") === nothing
    end

    @testset "dados preliminares: cache separado, metadado e consolidação" begin
        dir = mktempdir()
        mkpath(joinpath(dir, "FINAIS")); mkpath(joinpath(dir, "PRELIM"))
        campos = [("DTOBITO", 'C', 8, 0), ("SEXO", 'C', 1, 0)]
        # mesmo nome nas duas pastas, como no FTP; nome que não colide com
        # nada do cache real do usuário
        nome = "TESTEPRELIMPE2023.dbc"
        escreve_dbc(joinpath(dir, "PRELIM", nome), campos, [["15012023", "1"]])

        MicroSUS.registrar!(MicroSUS.FonteDATASUS(
            id = :TESTE_PRELIM, nome = "Fonte fictícia (preliminar)",
            periodicidade = :anual, abrangencia = :uf,
            urls = (uf, ano, _) -> ["file://" * joinpath(dir, p, "TESTEPRELIM$(uf)$(ano).dbc")
                                    for p in ("FINAIS", "PRELIM")],
            anos = 2023:2023,
        ))
        cache_final = joinpath(MicroSUS._dir_cache(), nome)
        cache_prelim = joinpath(MicroSUS._dir_cache(), "PRELIM", nome)
        try
            df = @test_logs (:warn, r"PRELIMINARES") fetch_datasus(:TESTE_PRELIM;
                uf = "PE", anos = 2023, processar = false, verbose = false)
            @test df.PRELIMINAR == [true]
            @test isfile(cache_prelim) && !isfile(cache_final)
            @test eh_preliminar(cache_prelim) && !eh_preliminar(cache_final)
            @test occursin("PRELIMINARES", sprint(show, MIME"text/plain"(), ler(cache_prelim)))

            # o DATASUS consolida: com o preliminar ainda no cache, o
            # consolidado é tentado primeiro e passa a ser o usado
            escreve_dbc(joinpath(dir, "FINAIS", nome), campos,
                        [["15012023", "1"], ["16012023", "2"]])
            df2 = @test_logs fetch_datasus(:TESTE_PRELIM; uf = "PE", anos = 2023,
                                           processar = false, verbose = false)
            @test df2.PRELIMINAR == [false, false]
            @test nrow(df2) == 2
            @test !occursin("PRELIMINARES", sprint(show, MIME"text/plain"(), ler(cache_final)))
        finally
            delete!(MicroSUS.FONTES, :TESTE_PRELIM)
            rm(cache_final; force = true); rm(cache_prelim; force = true)
        end
    end

    @testset "cache corrompido é baixado de novo; haskey no filtro" begin
        dir = mktempdir()
        nome = "TESTECACHEPE2023.dbc"
        escreve_dbc(joinpath(dir, nome), [("SEXO", 'C', 1, 0), ("LINHAA", 'C', 5, 0)],
                    [["1", "*A810"], ["2", ""]])
        MicroSUS.registrar!(MicroSUS.FonteDATASUS(
            id = :TESTE_CACHE, nome = "t", periodicidade = :anual,
            urls = (uf, ano, _) -> ["file://" * joinpath(dir, "TESTECACHE$(uf)$(ano).dbc")],
            anos = 2023:2023))
        no_cache = joinpath(MicroSUS._dir_cache(), nome)
        try
            write(no_cache, UInt8[0x03, 0x7b, 0x01, 0x01, 0x05])   # truncado, como o DENGBR00.dbc
            df = @test_logs (:warn, r"ilegível") match_mode = :any fetch_datasus(
                :TESTE_CACHE; uf = "PE", anos = 2023, processar = false, verbose = false)
            @test nrow(df) == 2
            @test cabecalho(no_cache).n_registros == 2              # o cache foi refeito

            # haskey no filtro: campo que existe ou não, em qualquer caixa
            f = joinpath(dir, nome)
            @test nrow(DataFrame(ler(f; filtro = r -> haskey(r, :linhaa) && !haskey(r, :LINHAB) &&
                                                     menciona_cid(r[:LINHAA], "A810")))) == 1
        finally
            delete!(MicroSUS.FONTES, :TESTE_CACHE)
            rm(no_cache; force = true)
        end
    end

    @testset "registro de origem, proveniencia e verificar_cache" begin
        dir = mktempdir()
        nome = "TESTEORIGEMPE2023.dbc"
        fonte_arq = joinpath(dir, nome)
        escreve_dbc(fonte_arq, [("SEXO", 'C', 1, 0)], [["1"], ["2"]])
        MicroSUS.registrar!(MicroSUS.FonteDATASUS(
            id = :TESTE_ORIGEM, nome = "t", periodicidade = :anual,
            urls = (uf, ano, _) -> ["file://" * joinpath(dir, "TESTEORIGEM$(uf)$(ano).dbc")],
            anos = 2023:2023))
        no_cache = joinpath(MicroSUS._dir_cache(), nome)
        try
            df = fetch_datasus(:TESTE_ORIGEM; uf = "PE", anos = 2023, cache = false,
                               processar = false, verbose = false)
            # o download grava o registro ao lado do arquivo
            reg = MicroSUS._le_origem(no_cache)
            @test reg.url == "file://" * fonte_arq
            @test reg.bytes == filesize(fonte_arq)
            @test reg.sha256 == bytes2hex(open(MicroSUS.SHA.sha256, fonte_arq))

            # e o resultado sabe de onde veio, mesmo depois de recortes
            p = proveniencia(df)
            @test length(p) == 1 && only(p).arquivo == nome && only(p).sha256 == reg.sha256
            @test !only(p).preliminar
            @test isequal(proveniencia(df[1:1, :]), p)
            @test isequal(proveniencia(select(df, :SEXO)), p)
            @test_throws ArgumentError proveniencia(DataFrame(a = [1]))

            # verificar_cache: igual, republicado, sumiu do servidor
            v(n) = only(verificar_cache(; arquivos = [n], verbose = false))
            @test v(nome).situacao === :atualizado
            escreve_dbc(fonte_arq, [("SEXO", 'C', 1, 0)], [["1"], ["2"], ["1"]])
            r = v(nome)
            @test r.situacao === :mudou && r.bytes_ftp == filesize(fonte_arq)
            rm(fonte_arq)
            @test v(nome).situacao === :ausente_no_ftp

            # arquivo sem registro e sem fonte reconhecível
            sem = joinpath(MicroSUS._dir_cache(), "TESTESEMNOME.dbc")
            cp(no_cache, sem; force = true)
            @test v("TESTESEMNOME.dbc").situacao === :sem_url
            rm(sem; force = true)
        finally
            delete!(MicroSUS.FONTES, :TESTE_ORIGEM)
            rm(no_cache; force = true); rm(no_cache * ".origem"; force = true)
        end

        # a URL de um arquivo antigo do cache é deduzida do nome
        c(n) = MicroSUS._urls_candidatas(n)
        @test first(c("DOPE2023.dbc")[1]) == url_arquivo(:sim, "PE"; ano = 2023)
        # SINASC: a pasta canônica (1996_) vem antes da cópia parada em 2022 (NOV)
        @test first(c("DNPE2016.dbc")[1]) == url_arquivo(:sinasc, "PE"; ano = 2016)
        @test occursin("SIM/PRELIM/", only(c("DOPE2023.dbc")[2]))
        @test endswith(first(c("PAPE2312a.dbc")[1]), "SIASUS/200801_/Dados/PAPE2312a.dbc")
        @test occursin("199201_200712", first(c("RDPE9901.dbc")[1]))
        @test first(c("DENGBR23.dbc")[1]) == url_sinan(:dengue; ano = 2023)
        @test first(c("SRCBR21.dbc")[1]) == url_sinan(:rubeola_congenita; ano = 2021)
        @test c("QUALQUER.dbc") == (String[], String[])
        # fontes novas: SIM nacional (PRELIM primeiro), outros SIH e CNES
        @test endswith(only(c("DOFET25.dbc")[1]), "SIM/CID10/DOFET/DOFET25.dbc")
        @test endswith(only(c("DOFET25.dbc")[2]), "SIM/PRELIM/DOFET/DOFET25.dbc")
        @test endswith(only(c("DOMAT96.dbc")[1]), "SIM/CID10/DOFET/DOMAT96.dbc")
        @test endswith(only(c("LTPE2501.dbc")[1]), "CNES/200508_/Dados/LT/LTPE2501.dbc")
        @test endswith(only(c("SPPE0601.dbc")[1]), "SIHSUS/199201_200712/Dados/SPPE0601.dbc")
        @test endswith(only(c("ERSP2501.dbc")[1]), "SIHSUS/200801_/Dados/ERSP2501.dbc")
        @test c("XXPE2501.dbc") == (String[], String[])
    end

    @testset "preliminar copiado na pasta dos consolidados (SIM_DOFET e afins)" begin
        # o DATASUS põe DOFET25 em PRELIM/DOFET e, idêntico, em CID10/DOFET
        dir = mktempdir()
        mkpath(joinpath(dir, "FINAIS")); mkpath(joinpath(dir, "PRELIM"))
        campos = [("SEXO", 'C', 1, 0)]
        nome = "TESTECOPIA25.dbc"
        for p in ("FINAIS", "PRELIM")
            escreve_dbc(joinpath(dir, p, nome), campos, [["1"]])
        end
        MicroSUS.registrar!(MicroSUS.FonteDATASUS(
            id = :TESTE_COPIA, nome = "t", periodicidade = :anual, abrangencia = :br,
            urls = (_, ano, _) -> ["file://" * joinpath(dir, p, "TESTECOPIA$(ano % 100).dbc")
                                   for p in ("PRELIM", "FINAIS")],
            anos = 2025:2025))
        cache_prelim = joinpath(MicroSUS._dir_cache(), "PRELIM", nome)
        cache_final = joinpath(MicroSUS._dir_cache(), nome)
        f(; kw...) = fetch_datasus(:TESTE_COPIA; anos = 2025, processar = false,
                                   verbose = false, kw...)
        try
            df = @test_logs (:warn, r"PRELIMINARES") f()
            @test df.PRELIMINAR == [true]
            # ainda no FTP: o preliminar do cache é usado
            @test (@test_logs (:warn, r"PRELIMINARES") f()).PRELIMINAR == [true]

            # consolidado: sai do PRELIM, e o da outra pasta muda
            rm(joinpath(dir, "PRELIM", nome))
            escreve_dbc(joinpath(dir, "FINAIS", nome), campos, [["1"], ["2"]])
            df2 = @test_logs f()
            @test df2.PRELIMINAR == [false, false]
        finally
            delete!(MicroSUS.FONTES, :TESTE_COPIA)
            rm(cache_final; force = true); rm(cache_prelim; force = true)
            rm(cache_final * ".origem"; force = true); rm(cache_prelim * ".origem"; force = true)
        end
        # verificar_cache: a cópia (mesmo tamanho, preliminar ainda no FTP)
        # não é consolidação; preliminar fora do FTP ou arquivo diferente, é
        @test !MicroSUS._consolidou(("c", 10), ("p", 10))
        @test MicroSUS._consolidou(("c", 10), nothing)
        @test MicroSUS._consolidou(("c", 12), ("p", 10))
    end

    @testset "download retomado do ponto em que parou" begin
        dir = mktempdir()
        fonte_arq = joinpath(dir, "FONTE.bin")
        dados = rand(UInt8, 300_000)
        write(fonte_arq, dados)
        url = "file://" * fonte_arq
        destino = joinpath(dir, "DESTINO.bin")
        parcial = destino * ".parcial"; info = parcial * ".info"

        # parcial de uma transferência que caiu em 40%, com um byte marcado:
        # se ele sobrevive, o download continuou em vez de recomeçar
        prefixo = dados[1:120_000]; prefixo[500] = ~prefixo[500]
        write(parcial, prefixo); write(info, url, '\t', string(length(dados)))
        @test MicroSUS._baixa_retomando!(url, destino) == destino
        r = read(destino)
        @test length(r) == length(dados)
        @test r[500] == prefixo[500] != dados[500]          # retomou
        @test r[501:end] == dados[501:end]
        @test !isfile(parcial) && !isfile(info)

        # parcial de outro arquivo (tamanho anunciado diferente): descartado
        write(parcial, dados[1:1000]); write(info, url, '\t', "999999")
        MicroSUS._baixa_retomando!(url, destino)
        @test read(destino) == dados
        # de outra URL: descartado
        write(parcial, zeros(UInt8, 1000)); write(info, "file:///outro", '\t', string(length(dados)))
        MicroSUS._baixa_retomando!(url, destino)
        @test read(destino) == dados
        # parcial sem registro: descartado
        write(parcial, zeros(UInt8, 1000)); rm(info; force = true)
        MicroSUS._baixa_retomando!(url, destino)
        @test read(destino) == dados

        # arquivo ausente: erro de ausência, sem deixar parcial
        e = try MicroSUS._baixa_retomando!("file://" * joinpath(dir, "NAO.bin"),
                                           joinpath(dir, "NAO.bin.dest")); nothing
            catch err; err end
        @test MicroSUS._eh_ausente(e)
        @test !isfile(joinpath(dir, "NAO.bin.dest.parcial"))
    end

    @testset "espelhos: o DATASUS decide a ausência, o espelho cobre a rede" begin
        dir = mktempdir()
        base = MicroSUS._FTP_BASE
        # a URL num espelho: a mesma árvore de pastas
        @test MicroSUS._url_no_espelho("$base/SIM/CID10/DORES/DOPE2023.dbc", "file:///m") ==
              "file:///m/SIM/CID10/DORES/DOPE2023.dbc"
        @test MicroSUS._url_no_espelho("https://outro/x.dbc", "file:///m") === nothing
        withenv("MICROSUS_ESPELHOS" => " file:///a/ ; https://b.org/d ",
                "MICROSUS_ESPELHO_PRIMEIRO" => nothing) do
            @test MicroSUS._espelhos() == ["file:///a", "https://b.org/d"]
            @test MicroSUS._origens("$base/X/Y.dbc") ==
                  ["$base/X/Y.dbc", "file:///a/X/Y.dbc", "https://b.org/d/X/Y.dbc"]
            withenv("MICROSUS_ESPELHO_PRIMEIRO" => "true") do
                @test last(MicroSUS._origens("$base/X/Y.dbc")) == "$base/X/Y.dbc"
            end
        end
        withenv("MICROSUS_ESPELHOS" => nothing) do
            @test MicroSUS._origens("$base/X/Y.dbc") == ["$base/X/Y.dbc"]
        end

        espelho = joinpath(dir, "espelho.bin")
        write(espelho, "conteudo do espelho")
        sem_rede = "http://127.0.0.1:1/Y.dbc"            # conexão recusada
        destino = joinpath(dir, "Y.dbc")
        # sem rede no DATASUS: vem do espelho, e o registro diz de onde
        @test MicroSUS._baixa_de!([sem_rede, "file://" * espelho], sem_rede, destino) == destino
        @test read(destino, String) == "conteudo do espelho"
        reg = MicroSUS._le_origem(destino)
        @test reg.url == sem_rede && reg.obtido_de == "file://" * espelho
        # sem rede e sem espelho que tenha o arquivo: o erro é o de rede
        e = try MicroSUS._baixa_de!([sem_rede, "file://" * joinpath(dir, "nada")], sem_rede,
                                    joinpath(dir, "Z.dbc")); nothing
            catch err; err end
        @test e isa MicroSUS.Downloads.RequestError && !MicroSUS._eh_ausente(e)
        # o DATASUS diz que não existe: não existe, mesmo havendo no espelho
        ausente = "file://" * joinpath(dir, "AUSENTE.dbc")
        e = try MicroSUS._baixa_de!([ausente, "file://" * espelho], ausente,
                                    joinpath(dir, "W.dbc")); nothing
            catch err; err end
        @test MicroSUS._eh_ausente(e) && !isfile(joinpath(dir, "W.dbc"))
        # direto do DATASUS: sem obtido_de
        MicroSUS._baixa_de!(["file://" * espelho], "file://" * espelho, joinpath(dir, "V.dbc"))
        @test MicroSUS._le_origem(joinpath(dir, "V.dbc")).obtido_de === missing

        # exportar_espelho: o cache na árvore de pastas do FTP, e de volta
        nome = "TESTEESPELHOPE2023.dbc"
        no_cache = joinpath(MicroSUS._dir_cache(), nome)
        escreve_dbc(no_cache, [("SEXO", 'C', 1, 0)], [["1"], ["2"]])
        url = "$base/SIM/CID10/DORES/$nome"
        MicroSUS._registra_origem(no_cache, url)
        try
            m = mktempdir()
            criados = exportar_espelho(m; arquivos = [nome])
            @test criados == [joinpath(m, "SIM", "CID10", "DORES", nome)]
            @test read(only(criados)) == read(no_cache)
            # quem não alcança o FTP usa a pasta como espelho
            outro = joinpath(dir, "outro_cache.dbc")
            @test MicroSUS._baixa_de!([sem_rede, MicroSUS._url_no_espelho(url, "file://" * m)],
                                      sem_rede, outro) == outro
            @test read(outro) == read(no_cache)
        finally
            rm(no_cache; force = true); rm(no_cache * ".origem"; force = true)
        end
    end

    @testset "manifest dos dados: travar_dados e restaurar_dados" begin
        dir = mktempdir()
        nome = "TESTETRAVAPE2023.dbc"
        fonte_arq = joinpath(dir, nome)
        campos = [("SEXO", 'C', 1, 0)]
        escreve_dbc(fonte_arq, campos, [["1"], ["2"]])
        antigo = read(fonte_arq)
        MicroSUS.registrar!(MicroSUS.FonteDATASUS(
            id = :TESTE_TRAVA, nome = "t", periodicidade = :anual,
            urls = (uf, ano, _) -> ["file://" * joinpath(dir, "TESTETRAVA$(uf)$(ano).dbc")],
            anos = 2023:2023))
        no_cache = joinpath(MicroSUS._dir_cache(), nome)
        toml = joinpath(dir, "dados.toml")
        f(; kw...) = fetch_datasus(:TESTE_TRAVA; uf = "PE", anos = 2023, processar = false,
                                   verbose = false, kw...)
        try
            df = f()
            ent = travar_dados(toml, df)
            @test length(ent) == 1 && only(ent).sha256 == bytes2hex(MicroSUS.SHA.sha256(antigo))
            t = MicroSUS._le_trava(toml)
            @test only(t).nome == nome && only(t).bytes == length(antigo) && !only(t).preliminar
            @test only(t).baixado_em == only(proveniencia(df)).baixado_em
            @test_throws ArgumentError travar_dados(toml)

            # o arquivo já está no cache com o hash: nada a baixar
            r = restaurar_dados(toml; verbose = false)
            @test only(r).situacao === :no_cache

            # o DATASUS republica; com a trava ativa, vale a versão travada,
            # mesmo pedindo para ignorar o cache
            escreve_dbc(fonte_arq, campos, [["1"], ["2"], ["1"]])
            @test nrow(f(cache = false)) == 2
            soltar_dados()
            @test nrow(f(cache = false)) == 3          # sem a trava, a nova

            # restaurar com a versão nova no cache e no "DATASUS": a travada
            # não volta de lugar nenhum — erro, e o cache não é tocado
            e = try restaurar_dados(toml; verbose = false); nothing catch err; err end
            @test e isa ErrorException && occursin("não voltaram", e.msg)
            @test nrow(DataFrame(ler(no_cache))) == 3
            # estrito = false: segue com a atual, e diz que mudou
            r = restaurar_dados(toml; estrito = false, verbose = false)
            @test only(r).situacao === :diferente && only(r).sha256_obtido != only(t).sha256

            # um espelho guardou a versão travada: ela volta de lá, com a data
            # da extração original
            espelho = joinpath(dir, "espelho_" * nome); write(espelho, antigo)
            rm(no_cache; force = true)
            r1 = MicroSUS._restaura_um(only(t), ["file://" * fonte_arq, "file://" * espelho];
                                       estrito = true, verbose = false)
            @test r1.situacao === :restaurado && r1.origem == "file://" * espelho
            @test read(no_cache) == antigo
            reg = MicroSUS._le_origem(no_cache)
            @test reg.obtido_de == "file://" * espelho && reg.baixado_em == only(t).baixado_em
            # nenhuma origem tem o arquivo
            rm(no_cache; force = true)
            r2 = MicroSUS._restaura_um(only(t), ["file://" * joinpath(dir, "nada.dbc")];
                                       estrito = true, verbose = false)
            @test r2.situacao === :indisponivel

            # dois arquivos de mesmo nome e bytes diferentes não cabem numa trava
            outro = [(arquivo = nome, url = "x", sha256 = "abc", bytes = 1,
                      baixado_em = now(), preliminar = true, obtido_de = missing)]
            @test_throws ArgumentError travar_dados(joinpath(dir, "x.toml"), df, outro)
            # arquivo que não é um manifest
            write(joinpath(dir, "y.toml"), "a = 1\n")
            @test_throws ArgumentError restaurar_dados(joinpath(dir, "y.toml"))
        finally
            soltar_dados()
            delete!(MicroSUS.FONTES, :TESTE_TRAVA)
            rm(no_cache; force = true); rm(no_cache * ".origem"; force = true)
        end
    end

    @testset "auditar: completude, descontinuidades, causas, implausíveis" begin
        df = DataFrame(
            ANO_ARQUIVO = [2020, 2020, 2021, 2021],
            CAUSABAS = ["R99", "A311", "O800", "I219"],      # mal definida, não vale como básica
            SEXO = ["Masculino", "Feminino", "Masculino", missing],
            IDADE = [30.0, 130.0, 40.0, missing],
            DTOBITO = [Date(2020, 1, 1), Date(2020, 2, 1), Date(2021, 1, 1), Date(2099, 1, 1)],
            DTNASC = [Date(1990), Date(2021, 1, 1), Date(1980), missing],
            ESC = ["1", "2", missing, " "])
        a = auditar(df)
        @test a.n == 4 && a.coluna_ano === :ANO_ARQUIVO
        c = a.completude
        @test only(c[(c.coluna .== :ESC) .& (c.ano .== 2020), :pct_preenchido]) == 100.0
        @test only(c[(c.coluna .== :ESC) .& (c.ano .== 2021), :pct_preenchido]) == 0.0   # vazio conta
        @test !(:ANO_ARQUIVO in c.coluna)
        d = a.descontinuidades
        @test only(d[d.coluna .== :ESC, :salto]) == -100.0
        @test !(:CAUSABAS in d.coluna)
        @test a.causas.mal_definidas == [1, 0] && a.causas.nao_causa_basica == [1, 0]
        @test a.causas.pct_mal_definidas == [50.0, 0.0]
        imp = Dict(r.regra => r.n for r in eachrow(a.implausiveis))
        @test imp["idade acima de 120 anos ou negativa"] == 1
        @test imp["nascimento depois do óbito"] == 1
        @test imp["causa básica incompatível com o sexo"] == 1     # O80 em homem
        @test only(r.exemplos for r in eachrow(a.implausiveis)
                   if r.regra == "causa básica incompatível com o sexo") == [3]
        @test sum(r.n for r in eachrow(a.implausiveis) if r.regra == "data no futuro ou antes de 1900") == 1
        @test only(r.n for r in eachrow(a.implausiveis) if r.regra == "data no futuro") == 0
        s = sprint(show, MIME"text/plain"(), a)
        @test occursin("4 registros", s) && occursin("Descontinuidades", s) && occursin("25.0% mal definidas", s)

        # sem coluna de ano: tudo junto; sem CAUSABAS: sem a parte de causas
        b = auditar(DataFrame(PESO = ["3200", "50", ""], IDADEMAE = [25, 70, 99],
                              SEMAGESTAC = ["39", "99", "3"]))
        @test b.coluna_ano === nothing && b.causas === nothing
        @test Dict(r.regra => r.n for r in eachrow(b.implausiveis)) ==
              Dict("peso fora de 100–7.000 g" => 1, "idade da mãe fora de 10–60 anos" => 1,
                   "semanas de gestação fora de 20–45" => 1)          # 99 é "ignorado"
        # um ano com poucos registros não gera descontinuidade
        poucos = DataFrame(ANO_ARQUIVO = [fill(2020, 50); 2021], X = [fill("a", 50); ""])
        @test isempty(auditar(poucos).descontinuidades)
        # o ano pode vir de uma data tipada
        @test auditar(select(df, Not(:ANO_ARQUIVO))).coluna_ano === :DTOBITO
        @test auditar(df; ano = false).coluna_ano === nothing
    end

    @testset "indicadores: mortalidade infantil, materna, mal definidas, DCNT" begin
        d(n) = n / 365.25                       # idade em anos, como o schema decodifica
        obitos = DataFrame(
            CODMUNRES = ["261160", "261160", "261160", "261160", "260410", "260000", "261160"],
            DTOBITO = fill(Date(2022, 6, 1), 7),
            IDADE = [d(3), d(10), 2 / 12, 30.0, 0.5, d(1), 50.0],
            CAUSABAS = ["P070", "P220", "A09", "O800", "R99", "P070", "I219"])
        nascidos = DataFrame(CODMUNRES = [fill("261160", 1000); fill("260410", 500)],
                             DTNASC = fill(Date(2022, 3, 1), 1500))

        mi = @test_logs (:warn, r"1 óbitos") mortalidade_infantil(obitos, nascidos; nivel = :municipio)
        @test names(mi)[1:3] == ["codigo6", "nome", "ano"]
        rec = only(eachrow(filter(r -> r.codigo6 == 261160, mi)))
        @test rec.nome == "Recife" && rec.nascidos_vivos == 1000
        @test (rec.obitos_infantis, rec.neonatal_precoce, rec.neonatal_tardia, rec.pos_neonatal) == (3, 1, 1, 1)
        @test rec.taxa == 3.0 && rec.taxa_neonatal_precoce == 1.0
        car = only(eachrow(filter(r -> r.codigo6 == 260410, mi)))
        @test car.pos_neonatal == 1 && car.taxa == 2.0
        # na UF, o óbito de município ignorado (260000) conta
        uf = mortalidade_infantil(obitos, nascidos; nivel = :uf)
        @test only(uf.uf) == "PE" && only(uf.obitos_infantis) == 5 && only(uf.taxa) == round(5000 / 1500; digits = 2)
        @test names(mortalidade_infantil(obitos, nascidos; nivel = :brasil))[1] == "ano"
        rs = mortalidade_infantil(obitos, nascidos; nivel = :regiao_saude)
        @test "codigo_regiao_saude" in names(rs)
        @test_throws ArgumentError mortalidade_infantil(obitos, nascidos; nivel = :bairro)
        # idade no código cru do SIM (schema = nothing)
        cru = transform(obitos, :IDADE => (_ -> ["203", "210", "302", "430", "306", "201", "450"]) => :IDADE)
        @test mortalidade_infantil(cru, nascidos; nivel = :uf).obitos_infantis == uf.obitos_infantis
        @test MicroSUS._idade_dias("207") == 7.0 && MicroSUS._idade_dias(d(7)) == 7.0

        rmm = razao_mortalidade_materna(obitos, nascidos; nivel = :uf)
        @test only(rmm.obitos_maternos) == 1 && only(rmm.razao) == round(1e5 / 1500; digits = 2)
        @test cid_casa("O96", CID_MATERNA) == false && cid_casa("A34", CID_MATERNA)

        md = proporcao_mal_definidas(obitos; nivel = :uf)
        @test only(md.obitos) == 7 && only(md.mal_definidas) == 1 && only(md.proporcao) == round(100 / 7; digits = 2)

        pop = DataFrame(codigo_uf = [26], ano = [2022], populacao = [200_000])
        dc = mortalidade_prematura_dcnt(obitos; nivel = :uf, populacao = pop)
        @test only(dc.obitos_dcnt_30_69) == 1 && only(dc.taxa) == 0.5     # I21 aos 50
        # sem o ano do evento como data nem ANO_ARQUIVO: erro que diz o que falta
        @test_throws ArgumentError proporcao_mal_definidas(select(obitos, Not(:DTOBITO)))
    end

    @testset "erro de rede não é arquivo ausente" begin
        recusada = "http://127.0.0.1:1"            # conexão recusada, sem rede de fato
        # ausente continua sendo nothing (partições e PRELIM dependem disso)
        @test MicroSUS.baixar_url("file:///nao/existe/TESTEREDEX.dbc"; verbose = false) === nothing
        @test_throws MicroSUS.ErroDeRede MicroSUS.baixar_url("$recusada/TESTEREDEX.dbc"; verbose = false)
        e = try MicroSUS.baixar_url("$recusada/TESTEREDEX.dbc"; verbose = false) catch err; err end
        @test occursin("Não é ausência do arquivo", sprint(showerror, e))

        dir = mktempdir()
        mkpath(joinpath(dir, "PRELIM"))
        nome = "TESTEREDEPE2023.dbc"
        escreve_dbc(joinpath(dir, "PRELIM", nome), [("SEXO", 'C', 1, 0)], [["1"], ["2"]])
        finais = Ref("file://" * joinpath(dir, "FINAIS", nome))   # não existe
        MicroSUS.registrar!(MicroSUS.FonteDATASUS(
            id = :TESTE_REDE, nome = "teste de rede", periodicidade = :anual,
            urls = (uf, ano, _) -> [finais[], "file://" * joinpath(dir, "PRELIM", nome)],
            anos = 2023:2023))
        cache_prelim = joinpath(MicroSUS._dir_cache(), "PRELIM", nome)
        try
            # sem rede e sem nada no cache: erro, não resultado vazio com aviso
            finais[] = "$recusada/FINAIS/$nome"
            rm(cache_prelim; force = true)
            MicroSUS.registrar!(MicroSUS.FonteDATASUS(
                id = :TESTE_REDE_SO, nome = "t", periodicidade = :anual,
                urls = (uf, ano, _) -> ["$recusada/$nome"], anos = 2023:2023))
            @test_throws MicroSUS.ErroDeRede fetch_datasus(:TESTE_REDE_SO; uf = ["PE", "BA"],
                anos = 2023, processar = false, verbose = false)

            # o preliminar entra no cache (consolidado ausente, com rede)
            finais[] = "file://" * joinpath(dir, "FINAIS", nome)
            df = fetch_datasus(:TESTE_REDE; uf = "PE", anos = 2023, processar = false, verbose = false)
            @test df.PRELIMINAR == [true, true] && isfile(cache_prelim)

            # sem rede, com o preliminar no cache: usa, e o aviso diz o porquê
            finais[] = "$recusada/FINAIS/$nome"
            df2 = @test_logs (:warn, r"sem acesso à rede") match_mode = :any fetch_datasus(
                :TESTE_REDE; uf = "PE", anos = 2023, processar = false, verbose = false)
            @test nrow(df2) == 2 && all(df2.PRELIMINAR)
        finally
            delete!(MicroSUS.FONTES, :TESTE_REDE); delete!(MicroSUS.FONTES, :TESTE_REDE_SO)
            rm(cache_prelim; force = true)
        end
    end

    @testset "fetch_datasus — fonte sintética nacional (abrangência :br)" begin
        dir = mktempdir()
        campos_fic = [("DT_NOTIFIC", 'C', 8, 0), ("SG_UF", 'C', 2, 0)]
        escreve_dbc(joinpath(dir, "FICBR23.dbc"), campos_fic,
                    [["20230115", "26"], ["20230620", "35"]])

        MicroSUS.registrar!(MicroSUS.FonteDATASUS(
            id = :TESTE_FIC_BR,
            nome = "Fonte fictícia (teste, nacional)",
            periodicidade = :anual,
            abrangencia = :br,
            urls = (_, ano, _) -> ["file://" * joinpath(dir, "FICBR$(string(ano % 100; pad = 2)).dbc")],
            anos = 2023:2023,
        ))

        try
            # uf é ignorada em fontes nacionais
            df = fetch_datasus(:TESTE_FIC_BR; uf = "PE", anos = 2023,
                               processar = false, cache = false, verbose = false)
            @test nrow(df) == 2
            @test only(unique(df.UF_ARQUIVO)) == "BR"
        finally
            delete!(MicroSUS.FONTES, :TESTE_FIC_BR)
        end
    end

    @testset "fetch_datasus — processar=true aplica process_sim (override de :SIM_DO)" begin
        dir = mktempdir()
        campos_sim = [("DTOBITO", 'C', 8, 0), ("IDADE", 'C', 3, 0),
                      ("SEXO", 'C', 1, 0), ("RACACOR", 'C', 1, 0)]
        # Nome de arquivo deliberadamente diferente do padrão real (DOxxAAAA)
        # para nunca colidir com um arquivo já presente no cache real do
        # usuário (mesmo _dir_cache() usado por baixar/fetch_datasus de verdade).
        escreve_dbc(joinpath(dir, "TESTEFICSIMPE2023.dbc"), campos_sim,
                    [["15012023", "425", "1", "4"], ["02062023", "430", "2", "1"]])

        original = MicroSUS.FONTES[:SIM_DO]
        MicroSUS.registrar!(MicroSUS.FonteDATASUS(
            id = :SIM_DO, nome = original.nome, periodicidade = :anual,
            abrangencia = :uf,
            urls = (uf, ano, _) -> ["file://" * joinpath(dir, "TESTEFICSIM$(uf)$(ano).dbc")],
            anos = 2023:2023,
        ))
        try
            df = fetch_datasus(:SIM_DO; uf = "PE", anos = 2023, cache = false, verbose = false)
            @test eltype(df.DTOBITO) <: Union{Missing,Date}
            @test df.DTOBITO[1] == Date(2023, 1, 15)
            @test df.SEXO == ["Masculino", "Feminino"]
            @test df.RACACOR == ["Parda", "Branca"]
            @test "IDADE_ANOS" in names(df)
            @test df.IDADE_ANOS == [25, 30]
        finally
            MicroSUS.registrar!(original)   # restaura a fonte real
        end
    end

    @testset "fetch_datasus — validações" begin
        @test_throws ArgumentError fetch_datasus(:SIM_DO; uf = "XX", anos = 2023, verbose = false)
        @test_throws ArgumentError fetch_datasus(:SIM_DO; uf = "PE", anos = Int[], verbose = false)
        @test_throws ArgumentError fetch_datasus(:SIH_RD; uf = "PE", anos = 2023, verbose = false)  # mensal sem `meses`

        dir = mktempdir()
        MicroSUS.registrar!(MicroSUS.FonteDATASUS(
            id = :TESTE_FIC_VAZIA,
            nome = "Fonte fictícia (teste, sempre ausente)",
            periodicidade = :anual,
            abrangencia = :uf,
            urls = (uf, ano, _) -> ["file://" * joinpath(dir, "NAOEXISTE$(uf)$(ano).dbc")],
            anos = 2023:2023,
        ))
        try
            @test_throws ErrorException fetch_datasus(:TESTE_FIC_VAZIA; uf = "PE",
                                                       anos = 2023, verbose = false)
        finally
            delete!(MicroSUS.FONTES, :TESTE_FIC_VAZIA)
        end
    end

    @testset "process_sim / process_sinasc / rotular! / para_data! / para_int!" begin
        df = DataFrame(SEXO = ["1", "2", "9"], DTOBITO = ["15012023", "00000000", ""],
                       IDADE = ["425", "999", "   "], QTDFILVIVO = ["2", "", "abc"])
        out = MicroSUS.process_sim(df)
        @test isequal(out.SEXO, ["Masculino", "Feminino", missing])
        @test out.DTOBITO[1] == Date(2023, 1, 15)
        @test ismissing(out.DTOBITO[2]) && ismissing(out.DTOBITO[3])
        @test out.IDADE_ANOS[1] == 25
        @test ismissing(out.IDADE_ANOS[2])
        @test isequal(out.QTDFILVIVO, [2, missing, missing])

        dfn = DataFrame(SEXO = ["M", "F"], PARTO = ["1", "2"], PESO = ["3200", ""])
        outn = MicroSUS.process_sinasc(dfn)
        @test outn.SEXO == ["Masculino", "Feminino"]
        @test outn.PARTO == ["Vaginal", "Cesáreo"]
        @test isequal(outn.PESO, [3200, missing])

        # coluna ausente é ignorada, não lança erro
        dfsem = DataFrame(OUTRACOISA = [1, 2])
        @test MicroSUS.process_sim(dfsem) == dfsem

        # copiar = false padroniza no lugar; o padrão não toca no original
        orig = DataFrame(SEXO = ["1", "2"])
        MicroSUS.process_sim(orig)
        @test orig.SEXO == ["1", "2"]
        MicroSUS.process_sim(orig; copiar = false)
        @test orig.SEXO == ["Masculino", "Feminino"]
    end

    @testset "process_sinan: núcleo, zeros à esquerda, agravo, idade" begin
        df = DataFrame(
            ID_AGRAVO  = ["A90", "A90", "A90"],
            TP_NOT     = ["2", "2", "3"],
            CS_SEXO    = ["M", "F", "I"],
            CS_RACA    = ["4", "9", ""],
            CS_GESTANT = ["1", "6", "9"],
            CS_ESCOL_N = ["01", "1", "00"],       # mesmo arquivo, duas formas
            HOSPITALIZ = ["1", "2", "9"],
            CLASSI_FIN = ["10", "5", "0"],
            CRITERIO   = ["1", "2", ""],
            EVOLUCAO   = ["1", "2", "9"],
            NU_IDADE_N = [25.4, 0.5, missing],    # já em anos (schema)
            DT_ENCERRA = ["20230115", "", "00000000"],
        )
        out = process_sinan(df)
        @test isequal(out.CS_SEXO, ["Masculino", "Feminino", missing])
        @test out.TP_NOT == ["Individual", "Individual", "Surto"]
        @test isequal(out.CS_RACA, ["Parda", missing, missing])
        @test isequal(out.CS_GESTANT, ["1º trimestre", "Não se aplica", missing])
        @test out.CS_ESCOL_N == ["1ª a 4ª série incompleta do EF",
                                 "1ª a 4ª série incompleta do EF", "Analfabeto"]
        @test isequal(out.HOSPITALIZ, ["Sim", "Não", missing])
        @test isequal(out.CLASSI_FIN, ["Dengue", "Descartado", missing])
        @test isequal(out.CRITERIO, ["Laboratorial", "Clínico-epidemiológico", missing])
        @test isequal(out.EVOLUCAO, ["Cura", "Óbito pelo agravo", missing])
        @test isequal(out.IDADE_ANOS, [25, 0, missing])
        @test isequal(out.DT_ENCERRA, [Date(2023, 1, 15), missing, missing])
        @test df.CS_SEXO == ["M", "F", "I"]       # original intacto

        # o mesmo "1" muda de sentido com o agravo
        z = DataFrame(ID_AGRAVO = ["A928", "A92."], CLASSI_FIN = ["1", "2"])
        @test process_sinan(z).CLASSI_FIN == ["Confirmado", "Descartado"]
        d = DataFrame(CLASSI_FIN = ["1", "2"])
        @test process_sinan(d; agravo = :dengue).CLASSI_FIN ==
              ["Dengue clássico", "Dengue com complicações"]
        @test process_sinan(d; agravo = :chikungunya).CLASSI_FIN ==
              ["Confirmado", "Descartado"]

        # agravo desconhecido ou misto: CLASSI_FIN/EVOLUCAO ficam crus
        v = DataFrame(ID_AGRAVO = ["Y09", "Y09"], CLASSI_FIN = ["1", "3"], CS_SEXO = ["F", "M"])
        outv = process_sinan(v)
        @test outv.CLASSI_FIN == ["1", "3"]
        @test outv.CS_SEXO == ["Feminino", "Masculino"]
        misto = DataFrame(ID_AGRAVO = ["A90", "A928"], CLASSI_FIN = ["1", "1"])
        @test process_sinan(misto).CLASSI_FIN == ["1", "1"]
        @test process_sinan(misto; agravo = nothing).CLASSI_FIN == ["1", "1"]
        @test_throws ArgumentError process_sinan(misto; agravo = :malaria)

        # NU_IDADE_N cru: texto e inteiro (campo N lido sem schema) são o código
        @test isequal(process_sinan(DataFrame(NU_IDADE_N = ["4025", "3006", "999"])).IDADE_ANOS,
                      [25, 0, missing])
        @test process_sinan(DataFrame(NU_IDADE_N = [4025, 5010, 2015])).IDADE_ANOS ==
              [25, 110, 0]

        # despacho pelo id da fonte
        zf = DataFrame(CLASSI_FIN = ["1"], CS_SEXO = ["F"])
        @test MicroSUS.processar_fonte(:SINAN_ZIKA, zf).CLASSI_FIN == ["Confirmado"]
        tf = MicroSUS.processar_fonte(:SINAN_TUBERCULOSE, zf)
        @test tf.CLASSI_FIN == ["1"] && tf.CS_SEXO == ["Feminino"]

        @test process_sinan(DataFrame(OUTRACOISA = [1])) == DataFrame(OUTRACOISA = [1])
    end

    @testset "process_cnes e rotular!(...; avisar)" begin
        df = DataFrame(TP_UNID = ["02", "2", "36", "999"], TPGESTAO = ["M", "E", "D", "M"],
                       VINC_SUS = ["1", "0", "1", ""], ESFERA_A = ["-99", "3", "03", "4"],
                       OUTRA = ["x", "y", "z", "w"])
        out = @test_logs (:warn, r"TP_UNID: 1 valor") match_mode = :any process_cnes(df)
        @test isequal(out.TP_UNID, ["Centro de saúde / Unidade básica",
                                    "Centro de saúde / Unidade básica",
                                    out.TP_UNID[3], missing])          # 999 não existe: aviso
        @test out.TP_UNID[3] isa String && startswith(out.TP_UNID[3], "Clínica")
        @test out.TPGESTAO == ["Municipal", "Estadual", "Dupla", "Municipal"]
        @test isequal(out.VINC_SUS, ["Sim", "Não", "Sim", missing])
        @test isequal(out.ESFERA_A, [missing, "Municipal", "Municipal", "Privada"])   # -99: ignorado, sem aviso
        @test out.OUTRA == df.OUTRA && df.TP_UNID[1] == "02"                          # original intacto
        @test MicroSUS.processar_fonte(:CNES_ST, df; verbose = false).TPGESTAO[2] == "Estadual"
        @test MicroSUS.processar_fonte(:CNES_PF, DataFrame(PF_PJ = ["3"])).PF_PJ == ["Pessoa jurídica"]

        # rotular!: sem `avisar`, o comportamento de sempre (sem log)
        r = DataFrame(X = PooledArray(["1", "9", "1", "9", "8"]))
        @test_logs MicroSUS.rotular!(copy(r), :X, Dict("1" => "um"))
        # com `avisar`, a contagem é por linha, mesmo numa coluna categórica
        @test_logs (:warn, r"3 valor") MicroSUS.rotular!(copy(r), :X, Dict("1" => "um"); avisar = true)
        @test_logs (:warn, r"1 valor") MicroSUS.rotular!(copy(r), :X, Dict("1" => "um");
                                                          avisar = true, ignorados = ("9",))
    end

    @testset "rotular! — ignora_zeros" begin
        df = DataFrame(X = ["01", "1", "00", "10", "A1"])
        dic = Dict("0" => "zero", "1" => "um", "10" => "dez", "A1" => "a-um")
        @test isequal(MicroSUS.rotular!(copy(df), :X, dic).X, [missing, "um", missing, "dez", "a-um"])
        @test MicroSUS.rotular!(copy(df), :X, dic; ignora_zeros = true).X ==
              ["um", "um", "zero", "dez", "a-um"]
    end

    @testset "detecta_sistema reconhece toda fonte SINAN registrada" begin
        for (id, f) in MicroSUS.FONTES
            startswith(string(id), "SINAN_") || continue
            arq = basename(first(f.urls("BR", 2022, nothing)))
            @test MicroSUS.detecta_sistema(arq) === :sinan
        end
    end

    @testset "ignorar_ausentes e cabecalho pública" begin
        caminho = joinpath(@__DIR__, "data", "sids.dbc")

        # cabecalho é API pública: acessível sem o prefixo do módulo
        cab = cabecalho(caminho)
        @test cab.n_registros > 0
        @test !isempty(cab.campos)
        presente = cab.campos[1].nome
        @test presente in keys(cab.indice)
        @test !(:NAO_EXISTE_MESMO in keys(cab.indice))

        # comportamento padrão: coluna ausente é erro, listando as disponíveis
        err = try ler(caminho; colunas = [presente, :NAO_EXISTE_MESMO]); nothing
              catch e; e end
        @test err isa ArgumentError
        @test occursin("NAO_EXISTE_MESMO", sprint(showerror, err))

        # ignorar_ausentes descarta o que não existe e mantém o resto
        t = ler(caminho; colunas = [presente, :NAO_EXISTE_MESMO],
                ignorar_ausentes = true)
        @test [c.nome for c in t.campos] == [presente]
        @test nrow(DataFrame(t)) == nrow(DataFrame(ler(caminho; colunas = [presente])))

        # mas se NENHUMA existir continua sendo erro: aí o problema é outro
        @test_throws ArgumentError ler(caminho; colunas = [:NADA_A, :NADA_B],
                                       ignorar_ausentes = true)

        # a ordem pedida é preservada entre as que sobraram
        if length(cab.campos) ≥ 2
            a, b = cab.campos[1].nome, cab.campos[2].nome
            t2 = ler(caminho; colunas = [b, :NAO_EXISTE_MESMO, a],
                     ignorar_ausentes = true)
            @test [c.nome for c in t2.campos] == [b, a]
        end
    end

    @testset "process_sih / idade_sih" begin
        # SEXO no SIH é 1/3 (não 1/2 como no SIM) e RACA_COR é 01..05 + 99
        df = DataFrame(SEXO = ["1", "3", "9"],
                       RACA_COR = ["01", "03", "99"],
                       IDENT = ["1", "5", "9"],
                       CAR_INT = ["01", "02", "07"],
                       IDADE = [45, 6, 5], COD_IDADE = [4, 3, 5],
                       MORTE = [0, 1, 0],
                       DT_INTER = ["20220115", "00000000", ""])
        out = MicroSUS.process_sih(df)
        @test isequal(out.SEXO, ["Masculino", "Feminino", missing])
        @test isequal(out.RACA_COR, ["Branca", "Parda", missing])   # 99 → missing
        @test isequal(out.IDENT, ["Normal", "Longa permanência", missing])
        @test isequal(out.CAR_INT, ["Eletivo", "Urgência", missing])
        @test out.IDADE_ANOS == [45, 0, 105]      # anos, 6 meses → 0, 5+100
        @test out.DT_INTER[1] == Date(2022, 1, 15)
        @test ismissing(out.DT_INTER[2]) && ismissing(out.DT_INTER[3])
        @test sum(out.MORTE) == 1

        # idade_sih aceita tanto o tipado quanto o texto cru
        @test MicroSUS.idade_sih(45, 4) == 45
        @test MicroSUS.idade_sih("45", "4") == 45
        @test MicroSUS.idade_sih(30, 2) == 0            # dias
        @test MicroSUS.idade_sih(12, 3) == 0            # meses
        @test MicroSUS.idade_sih(5, 5) == 105
        @test ismissing(MicroSUS.idade_sih(45, 9))
        @test ismissing(MicroSUS.idade_sih(missing, 4))
        @test ismissing(MicroSUS.idade_sih(45, missing))
        @test ismissing(MicroSUS.idade_sih("abc", "4"))

        # COBRANCA e ESPEC ficam crus de propósito (domínio extenso e variável)
        dfc = DataFrame(COBRANCA = ["12", "61"], ESPEC = ["01", "03"])
        @test MicroSUS.process_sih(dfc).COBRANCA == ["12", "61"]
        @test MicroSUS.process_sih(dfc).ESPEC == ["01", "03"]

        # coluna ausente é ignorada
        @test MicroSUS.process_sih(DataFrame(X = [1])) == DataFrame(X = [1])
    end

    # -----------------------------------------------------------------------
    # Testes de rede (opcionais):
    # MicroSUS_TEST_NETWORK=true julia --project -e 'using Pkg; Pkg.test()'
    # -----------------------------------------------------------------------
    if get(ENV, "MicroSUS_TEST_NETWORK", "false") == "true"
        @testset "Rede (IBGE/SIDRA) — populacao_por_idade soma os totais dos Censos" begin
            for (ano, total) in ((2010, 190_755_799), (2022, 203_080_756))
                p = populacao_por_idade(ano; nivel = :brasil, cache = false)
                @test sum(r.populacao for r in p) == total
                @test length(p) == 2 * 17                       # 2 sexos × 17 faixas
            end
            @test sum(r.populacao for r in populacao_por_idade(2022; nivel = :uf)) == 203_080_756
            pj = populacao_por_idade(2021; nivel = :brasil)
            @test occursin("projeção", first(pj).fonte)
            pr = populacao_por_idade(2022; nivel = :macrorregiao_saude)
            @test sum(r.populacao for r in pr) == 203_080_756
            @test length(unique(r.codigo_macrorregiao_saude for r in pr)) == 121
            @test_throws ArgumentError populacao_por_idade(2021; nivel = :regiao_saude)
        end

        @testset "Rede (IBGE/SIDRA) — populacao bate com os totais oficiais" begin
            br(a) = only(populacao(a; nivel = :brasil, cache = false)).populacao
            @test br(2010) == 190_755_799                  # Censo 2010
            @test br(2022) == 203_080_756                  # Censo 2022
            m = populacao(2022; cache = false)
            @test length(m) == 5570
            @test sum(r.populacao for r in m) == 203_080_756
            @test only(r for r in m if r.codigo6 == 261160).populacao == 1_488_920
            rs = populacao(2022; nivel = :regiao_saude)
            @test length(rs) == 439
            @test sum(r.populacao for r in rs) == 203_080_756
            @test only(r for r in rs if r.codigo_regiao_saude == 26010).uf == "PE"
            @test length(populacao(2019:2021; nivel = :uf, cache = false)) == 81
            i = populacao(2023; nivel = :brasil, interpolar = true)
            @test br(2022) < only(i).populacao < br(2024)
            @test occursin("interpolação", only(i).fonte)
        end

        @testset "Rede (DATASUS) — mês particionado do SIA" begin
            # o menor mês particionado do FTP (68 MB): o teste das fontes, com
            # PE no ano mais antigo, só passa por meses de arquivo único
            df = fetch_datasus(:SIA_PA; uf = "SP", anos = 2011, meses = 12,
                               colunas = [:PA_UFMUN], verbose = false)
            arqs = [p.arquivo for p in proveniencia(df)]
            @test arqs == ["PASP1112a.dbc", "PASP1112b.dbc"]
            @test nrow(df) == sum(
                cabecalho(joinpath(MicroSUS._dir_cache(), a)).n_registros for a in arqs)
        end

        @testset "Rede (DATASUS) — links de todas as fontes registradas" begin
            # Para cada fonte de fontes(), baixa de verdade o ano MAIS ANTIGO
            # coberto (tende a ser o menor arquivo) — PE quando particionado
            # por UF. Pega tanto link quebrado quanto mudança de estrutura do
            # FTP; roda para TODAS as fontes, não só uma amostra, porque agora
            # existe fontes() para enumerá-las.
            falhas = Tuple{Symbol,String}[]
            for f in fontes()
                ano = f.ano_inicial
                # dez/ano_inicial em vez de jan: alguns sistemas começam no
                # meio do ano de cobertura (CNES em 08/2005, SIA_PA em
                # 07/1994) — dezembro já existe em qualquer um dos casos.
                mes = f.periodicidade == :mensal ? 12 : nothing
                try
                    df = fetch_datasus(f.id; uf = "PE", anos = ano, meses = mes,
                                       processar = false, cache = false,
                                       verbose = false)
                    nrow(df) > 0 || push!(falhas, (f.id, "0 linhas retornadas"))
                catch e
                    push!(falhas, (f.id, sprint(showerror, e)))
                end
            end
            isempty(falhas) ||
                @warn "Fontes com problema no FTP do DATASUS" falhas
            @test isempty(falhas)
        end
    else
        @info "Testes de rede desativados. Ative com MicroSUS_TEST_NETWORK=true."
    end
end
