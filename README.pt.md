# MicroSUS.jl

<div align="center">
  <img src="https://raw.githubusercontent.com/dantebertuzzi/MicroSUS.jl/refs/heads/main/logo_microsus.png" alt="Logo" width="200">
  <br>
  <em>Microdados do DATASUS em Julia — 🇧🇷</em>
  <br>
  <em>See <a href="README.md">README.md</a> for the English version.</em>
  <br>
  <a href="https://doi.org/10.5281/zenodo.22164178"><img src="https://zenodo.org/badge/DOI/10.5281/zenodo.22164178.svg" alt="DOI"></a>
  <a href="https://colab.research.google.com/github/dantebertuzzi/MicroSUS.jl/blob/main/notebooks/sim-pe-2023.ipynb"><img src="https://colab.research.google.com/assets/colab-badge.svg" alt="Open in Colab"></a>
</div>

Microdados do DATASUS em Julia — leitura **streaming** de `.dbc`/`.dbf` com memória constante, schemas tipados por sistema (SIM, SINASC, SIH, SIA, CNES, SINAN), transcodificação CP850 → UTF-8, download com cache local e interface Tables.jl com partições.

## Por que streaming

O `.dbc` do DATASUS é um DBF cujos registros são comprimidos com PKWare DCL ("implode"). Ao descomprimir, o arquivo expande 4–8×; materializado como `Vector{String}` coluna por coluna, várias vezes mais que isso. Este leitor nunca faz nada disso: o descompressor é um porte puro Julia do `blast.c` de Mark Adler em versão streaming — a janela de 4 KiB é emitida em chunks — e todo o pipeline (descompressão → montagem de registros → filtro → parse → lote) é encadeado por `Channel`s. A memória é **O(tamanho_lote)**, nunca O(arquivo): um SINASC nacional multi-ano passa pelo leitor sem precisar caber na RAM.

```
.dbc ──DCL chunks──▶ registros ──filtro──▶ parse tipado ──▶ lotes
       de 4 KiB      (brutos)    (sob        (só as         (NamedTuple,
                                  demanda)    colunas         Tables.jl)
                                              pedidas)
```

## Instalação

```julia
] add MicroSUS
] test MicroSUS          # suíte completa, sem depender de rede
```

```bash
# opcional: também exercita cada fonte registrada (fontes()) contra o
# FTP real do DATASUS
MicroSUS_TEST_NETWORK=true julia --project -e 'using Pkg; Pkg.test()'
```

Documentação completa (Documenter.jl):

```bash
julia --project=docs -e 'using Pkg; Pkg.develop(path="."); Pkg.instantiate()'
julia --project=docs docs/make.jl     # saída em docs/build/index.html
```

Documentação: **[dantebertuzzi.github.io/MicroSUS.jl](https://dantebertuzzi.github.io/MicroSUS.jl/)** — comece pelos [Exemplos práticos (iniciantes)](https://dantebertuzzi.github.io/MicroSUS.jl/dev/exemplos/) se for a sua primeira vez. Histórico de versões em [CHANGELOG.md](CHANGELOG.md).

Julia ≥ 1.9 (extensões condicionais). Dependências: DataFrames, Tables, InlineStrings, PooledArrays, PrecompileTools, Scratch, Downloads, Dates, SHA. Arrow é opcional (weak dep).

## Notebook

Nada a instalar para experimentar: o Google Colab roda Julia nativamente, e o badge acima abre lá
o [`notebooks/sim-pe-2023.ipynb`](notebooks/sim-pe-2023.ipynb). Escolha o runtime Julia em
*Runtime ▸ Change runtime type* e execute as células.

Ele pega um ano de declarações de óbito de Pernambuco (SIM, 2023 — 68.527 registros), audita o que
está ausente nelas com o [MissingPatterns.jl](https://github.com/dantebertuzzi/MissingPatterns.jl)
— o DATASUS codifica ausência como `9` ou campo em branco, então a tabela bruta se lê como
completa quando um décimo dessas células não está lá — e só então faz a estatística: óbitos por
mês, idade ao morrer por causa, um Mann-Whitney e um qui-quadrado, e uma regressão logística, com
a auditoria decidindo o que o modelo tem direito de afirmar. Está commitado com as saídas de uma
execução real, então também se lê no GitHub sem ser executado.

O download exige um runtime capaz de abrir conexão FTP: o DATASUS publica em
`ftp://ftp.datasus.gov.br` e não tem espelho HTTPS.

## Comparado ao microdatasus e ao PySUS

Lendo os mesmos arquivos, os três devolvem valores idênticos (2,55 milhões de registros conferidos célula a célula). Lendo arquivos inteiros do SIM e do SINASC, o MicroSUS é 2,0–2,4× mais rápido que o microdatasus com uma thread e 3,8–5,2× com 16; no arquivo nacional do SINAN, 13–36× mais rápido. Filtrar na leitura leva 0,29 s e 53 MB onde o microdatasus leva 2,0 s e 292 MB, e o `process_sim` é 10× mais rápido. Ler um arquivo inteiro do SIM/SINASC usa 1,7–3,1× mais memória que o microdatasus. O `ler`, o `process_sim` e o `process_sinasc` vêm precompilados: a primeira leitura custa só 0,4–0,7 s a mais que as seguintes, e a primeira padronização, 0,2–0,5 s. A pilha do PySUS, em Python, é cerca de 11× mais lenta que o microdatasus. Método e tabelas: [`benchmark/`](benchmark/README.md).

## Início rápido

```julia
using MicroSUS, DataFrames

# download com cache local (Scratch.jl) — não rebaixa o que já tem
caminho = baixar(:sim, "PE"; ano = 2023)

# tudo tipado: datas → Date, IDADE do SIM → anos, categóricas →
# PooledArray, texto → InlineStrings, CP850 → UTF-8
df = DataFrame(ler(caminho))

# seleção de colunas + filtro de linhas NO LEITOR: campos não pedidos
# nem viram String; o filtro faz parse só do campo consultado
t = ler(caminho;
        colunas = [:DTOBITO, :CAUSABAS, :CODMUNRES, :IDADE, :SEXO],
        filtro  = r -> eh_agressao(r[:CAUSABAS]))   # CVLI: X85–Y09 + Y87.1
cvli = DataFrame(t)

# processamento em lotes, memória constante
using Tables
for lote in Tables.partitions(ler(caminho; tamanho_lote = 50_000))
    # `lote` é um NamedTuple de vetores — uma tabela Tables.jl válida
end

# .dbc → Arrow em streaming (um record batch por lote)
using Arrow
converter(caminho, "do_pe_2023.arrow";
          colunas = [:DTOBITO, :CAUSABAS, :CODMUNRES])

# SINAN: arquivos nacionais por agravo (sem UF — filtre residência no leitor)
sinan_caminho = baixar_sinan(:dengue; ano = 2024)
dengue = DataFrame(ler(sinan_caminho;
    colunas = [:DT_NOTIFIC, :SG_UF, :ID_MN_RESI, :CLASSI_FIN, :NU_IDADE_N],
    filtro = r -> r[:SG_UF] == "26"))   # Pernambuco

# download multi-ano em paralelo, um .arrow só
caminhos = baixar(:sim, "PE"; anos = 2019:2023)
converter(caminhos, "do_pe_2019_2023.arrow";
          colunas = [:DTOBITO, :CAUSABAS, :CODMUNRES, :IDADE, :SEXO])
```

## `ler` — referência

```julia
ler(caminho; colunas = nothing, filtro = nothing, tamanho_lote = 100_000,
    schema = :auto, encoding = :auto, pool = true) -> TabelaDBC
```

| kwarg | padrão | efeito |
|---|---|---|
| `colunas` | `nothing` (todas) | `Vector{Symbol}`; as demais nem são materializadas |
| `filtro` | `nothing` | `RegistroDBF -> Bool`, executa **antes** do parse; `r[:CAMPO]` decodifica só o campo consultado |
| `tamanho_lote` | `100_000` | linhas por partição — o teto de memória do pipeline |
| `schema` | `:auto` | deduzido do prefixo do arquivo; ou `:sim`/`:sinasc`/`:sih`/`:sia`/`:cnes`/`:sinan`, um `Dict{Symbol,Symbol}` próprio, ou `nothing` (só tipagem do DBF) |
| `encoding` | `:auto` | language driver do cabeçalho (DATASUS ⇒ `:cp850`); ou `:cp850`, `:latin1`, `:cp1252`, `:utf8` |
| `pool` | `true` | `PooledArray` nas categóricas do schema (equivalente ao factor do R) |

`TabelaDBC` é preguiçosa: nada é lido até a iteração. Implementa `Tables.partitions` (lotes) e `Tables.columns` (materialização via [`materializar`](#utilitários)), então funciona direto em `DataFrame(t)`, `Arrow.write(io, t)` etc.

```
julia> ler(caminho; colunas = [:DTOBITO, :IDADE, :SEXO])
TabelaDBC — DOPE2023.dbc
  registros (cabeçalho): 68527   encoding: cp850   lote: 100000
  colunas (3):
    DTOBITO     C(8)     → data_ddmmyyyy
    IDADE       C(3)     → idade_sim
    SEXO        C(1)     → pool
```

### Vários arquivos

`ler` também aceita um vetor de caminhos e devolve uma tabela só, em streaming
— os lotes saem de um arquivo depois do outro, memória O(`tamanho_lote`):

```julia
t = ler(baixar(:sim, "PE"; anos = 2014:2023);
        colunas = [:DTOBITO, :CAUSABAS, :CODMUNRES],
        filtro = r -> eh_agressao(r[:CAUSABAS]))
DataFrame(t)          # + coluna :ARQUIVO com o arquivo de cada linha
```

Com `uniao = false` (padrão), arquivos com colunas diferentes são erro, e a
mensagem diz quais faltam onde; `uniao = true` faz a união e preenche com
`missing`. `origem = nothing` dispensa a coluna `:ARQUIVO`. Os tipos são
unificados por coluna entre os arquivos — o DATASUS alarga campos e troca o
tipo DBF de alguns entre anos —, então todo lote tem o mesmo schema e
`converter(caminhos, "saida.arrow")` grava um `.arrow` só.

Com mais de uma thread (`julia -t auto`), `ler(caminhos)` e `fetch_datasus` leem vários arquivos em paralelo, e as colunas de cada lote são convertidas em paralelo — o que acelera também um arquivo só —, sem mudar a ordem das linhas.

## Schemas

`schema = :auto` deduz o sistema pelo prefixo do nome do arquivo:

| prefixo | sistema | exemplo |
|---|---|---|
| `DO` | `:sim` | `DOPE2023.dbc` |
| `DN` | `:sinasc` | `DNBA2022.dbc` |
| `RD`, `SP`, `RJ`, `ER` | `:sih` | `RDPE2301.dbc` |
| `PA` | `:sia` | `PAPE2301.dbc`, `PASP2301a.dbc` |
| `ST`, `PF`, `LT`, `EQ`, `SR`, `HB`, `EP`, `RC`, `IN`, `EE`, `EF`, `GM` | `:cnes` | `STPE2301.dbc` |
| `DENG`, `CHIK`, `ZIKA`, … | `:sinan` | `DENGBR20.dbc` |

Tipos lógicos disponíveis (para schemas próprios via `Dict`): `:texto`, `:pool`, `:inteiro`, `:float`, `:data_ddmmyyyy` (SIM/SINASC), `:data_yyyymmdd` (SIH e campos `D` do DBF), `:idade_sim`, `:idade_sinan`.

A `IDADE` do SIM (1º dígito = unidade, 2º–3º = valor) vira **anos**:

```julia
decodifica_idade_sim("425")   # 25.0
decodifica_idade_sim("501")   # 101.0  (5 ⇒ 100 + valor)
decodifica_idade_sim("310")   # 0.833… (10 meses)
decodifica_idade_sim("999")   # missing
```

Unidades: 0 = minutos, 1 = horas, 2 = dias, 3 = meses, 4 = anos, 5 = 100 + valor, 9 = ignorada.

O `NU_IDADE_N` do SINAN usa 4 dígitos (`decodifica_idade_sinan`): `"4025"` → 25.0, `"3006"` → 0.5, `"5010"` → 110.0.

Estenda schemas em tempo de execução:

```julia
MicroSUS.SCHEMAS[:sim][:LINHAA] = :texto    # campo agora tipado como texto
MicroSUS.SCHEMAS[:sim][:OCUP] = :pool       # muda para categórica
```

## Download e FTP

### `baixar` / `url_arquivo` — SIM, SINASC, SIH, SIA, CNES (por UF)

```julia
baixar(:sim, "PE"; ano = 2023)                     # um arquivo, com cache
baixar(:sim, "PE"; anos = 2013:2023)               # vários, em paralelo
baixar(:sih, "PE"; anos = [2023], meses = 1:12)    # mensal
url_arquivo(:sinasc, "BA"; ano = 2022)             # só a URL
MicroSUS.limpar_cache()                            # limpa o cache local
```

### `baixar_sinan` / `url_sinan` — SINAN (nacional, por agravo)

Arquivos do SINAN são **nacionais** (um `.dbc` por ano cobre o Brasil inteiro) — filtre UF/município de residência no `ler`:

```julia
baixar_sinan(:dengue; ano = 2024)              # DENGBR24.dbc
baixar_sinan(:zika; anos = 2016:2020)          # vários anos, paralelo
url_sinan(:meningite; ano = 2023)              # só a URL

# filtra um município específico no leitor
pe_dengue = DataFrame(ler(baixar_sinan(:dengue; ano = 2024);
    colunas = [:DT_NOTIFIC, :ID_MN_RESI, :CLASSI_FIN, :NU_IDADE_N],
    filtro = r -> r[:ID_MN_RESI] == "261110"))   # Petrolina/PE
```

São 57 agravos — de `:dengue`, `:tuberculose`, `:hanseniase`, `:aids_adulto` e `:hiv_gestante` a `:sifilis_congenita`, `:sifilis_gestante`, `:leptospirose`, `:acidente_trabalho` e `:coqueluche`. `agravos_sinan()` lista todos, com o prefixo do arquivo, o ano inicial publicado e o identificador em `fetch_datasus` (`:sifilis_congenita` → `:SINAN_SIFILIS_CONGENITA`).

> **Malária**: o arquivo do SINAN cobre apenas a notificação **extra-amazônica**. Os casos da região amazônica — a grande maioria — são notificados no SIVEP-Malária, que não faz parte do SINAN e não é servido por este FTP. Um `MALABR{aa}.dbc` de poucas centenas de KB é o esperado, não um download truncado.

O SINAN finaliza com atraso; `baixar_sinan` tenta `FINAIS/` e cai automaticamente para `PRELIM/` se o consolidado não existir.

### `fetch_datasus` — tudo-em-um: download + leitura + concatenação

```julia
# SIM: óbitos em Pernambuco, 2019–2023 — já processados
do_pe = fetch_datasus(:SIM_DO; uf = "PE", anos = 2019:2023)

# SINASC: nascidos vivos em PE e BA, códigos brutos (sem processamento)
dn = fetch_datasus(:SINASC; uf = ["PE", "BA"], anos = 2022, processar = false)

# SIH: internações em PE, primeiro semestre de 2024
rd = fetch_datasus(:SIH_RD; uf = "PE", anos = 2024, meses = 1:6)

# SINAN: dengue no Brasil inteiro (fonte nacional: uf é ignorada)
dengue = fetch_datasus(:SINAN_DENGUE; anos = 2024)

# só o que interessa, direto no leitor: dez anos de CVLI em PE, três colunas
cvli = fetch_datasus(:SIM_DO; uf = "PE", anos = 2014:2023,
                     colunas = [:DTOBITO, :CAUSABAS, :CODMUNRES],
                     filtro = r -> eh_agressao(r[:CAUSABAS]))

# SIA: produção ambulatorial em SP, 2023
pa = fetch_datasus(:SIA_PA; uf = "SP", anos = 2023, meses = 1:12)
```

`fetch_datasus` concatena por nome de coluna, unificando os tipos entre anos, adiciona as colunas de origem `UF_ARQUIVO`, `ANO_ARQUIVO`, `MES_ARQUIVO` (fontes mensais) e `PRELIMINAR`, e pula arquivos inexistentes com `@warn`. Use `fontes()` para listar todas as fontes disponíveis com seus identificadores, descrições, periodicidade e faixa de anos, ou `fonte(:SIM_DO)` para inspecionar uma só.

Caminhos atuais do FTP (conferidos contra o `microdatasus`, jul/2026):

| sistema | pasta | arquivo |
|---|---|---|
| `:sim` | `SIM/CID10/DORES/` | `DO{UF}{aaaa}.dbc` |
| `:sinasc` | `SINASC/1996_/Dados/DNRES/` | `DN{UF}{aaaa}.dbc` |
| `:sih` | `SIHSUS/200801_/Dados/` | `RD{UF}{aamm}.dbc` |
| `:sia` | `SIASUS/200801_/Dados/` | `PA{UF}{aamm}.dbc` |
| `:cnes` | `CNES/200508_/Dados/ST/` | `ST{UF}{aamm}.dbc` |
| SINAN | `SINAN/DADOS/FINAIS/` | `{AGRAVO}BR{aa}.dbc` (nacional — use `baixar_sinan`) |

Além desses, o `fetch_datasus` alcança os recortes nacionais do SIM (óbitos
fetais, infantis, por causas externas e maternos: `:SIM_DOFET`, `:SIM_DOINF`,
`:SIM_DOEXT`, `:SIM_DOMAT`), os demais arquivos da AIH (`:SIH_SP`, `:SIH_RJ`,
`:SIH_ER`) e as demais tabelas do CNES (`:CNES_LT`, `:CNES_EQ`, `:CNES_SR` e mais
sete) — `fontes()` lista todas com a faixa de anos. Vêm brutas, sem rotina de
padronização.

**Dados preliminares**: se o arquivo consolidado não existir (anos recentes do SIM/SINASC), o `baixar` tenta automaticamente a pasta `PRELIM/` correspondente, com um `@warn` — indicador calculado sobre dado preliminar merece asterisco. `url_arquivo(...; prelim = true)` monta a URL preliminar diretamente. O preliminar fica no cache numa subpasta `PRELIM/`, separado do consolidado de mesmo nome: o consolidado é sempre tentado primeiro e substitui o preliminar quando sai.

Downloads interrompidos continuam de onde pararam, e `MICROSUS_ESPELHOS` aponta para espelhos com a árvore de pastas do FTP (uma pasta de rede, um bucket, um servidor do grupo), usados quando o FTP falha — `exportar_espelho(dir)` transforma o seu cache em um.

`travar_dados("dados.toml", df)` é o `Manifest.toml` dos dados: grava URL, SHA-256 e data da extração de cada arquivo de que um resultado veio, e `restaurar_dados("dados.toml")` põe exatamente esses bytes de volta no cache — do DATASUS ou de um espelho, conferidos pelo hash —, para o mesmo script ler os mesmos dados meses depois.

`auditar(df)` faz as checagens de antes de analisar: completude por campo e ano, campos que param de ser preenchidos (em Pernambuco, o CRM do médico atestante some a partir de 2019), causas básicas mal definidas ou inválidas e valores implausíveis.

`verificar_cache()` compara o cache com o FTP do DATASUS sem baixar nada e aponta os arquivos que o DATASUS republicou (o cache não sabe disso sozinho); `proveniencia(df)` lista os arquivos — URL, data do download, SHA-256 — de que um resultado do `fetch_datasus` veio, para a nota de método.

**Limites de cobertura**: SINASC via helper cobre 1996+ (1994–1995 estão em `SINASC/1994_1995/` com outro padrão de nome — monte a URL manualmente); via `baixar`/`url_arquivo`, SIH/SIA cobrem a estrutura pós-2008 — o `fetch_datasus` alcança também as pastas antigas (SIH desde 1992, SIA desde 1994).

## Padronização: `process_sim` / `process_sinasc` / `process_sih` / `process_sinan` / `process_cnes`

`fetch_datasus` chama a rotina de padronização da fonte por padrão
(`processar = true`). Ela troca códigos por rótulos legíveis, converte datas
em texto para `Date` e numéricos guardados como texto para número:

```julia
df = fetch_datasus(:SIM_DO; uf = "PE", anos = 2023)          # já padronizado
bruto = fetch_datasus(:SIM_DO; uf = "PE", anos = 2023, processar = false)
process_sim(bruto)                                            # equivalente
```

No SIM: rotula `SEXO`, `RACACOR`, `ESTCIV`, `ESC`, `LOCOCOR`, `CIRCOBITO` e
afins, e cria `IDADE_ANOS` em anos completos. No SINASC: `PARTO`, `GRAVIDEZ`,
`ESCMAE`, `ESTCIVMAE`, `CONSULTAS`, `LOCNASC`, `RACACOR`. No SIH: `SEXO`,
`RACA_COR`, `IDENT`, `CAR_INT`, e `IDADE_ANOS` a partir do par `IDADE` +
`COD_IDADE`. No SINAN: o núcleo comum às fichas (`TP_NOT`, `CS_SEXO`,
`CS_RACA`, `CS_GESTANT`, `CS_ESCOL_N`, `HOSPITALIZ`) e `IDADE_ANOS` a partir de
`NU_IDADE_N`.

> **Atenção ao SINAN**: `CLASSI_FIN`, `CRITERIO` e `EVOLUCAO` mudam de sentido
> entre agravos — `CLASSI_FIN = "1"` é "Dengue clássico" na ficha antiga da
> dengue e "Confirmado" na da zika. Só são rotulados para dengue, chikungunya e
> zika, com o dicionário de cada um (`process_sinan(df; agravo = :zika)`, ou
> inferido de `ID_AGRAVO`); nos demais agravos ficam crus. E os códigos vêm com
> e sem zero à esquerda no mesmo arquivo (`"01"` e `"1"`): a rotina trata os
> dois como o mesmo código.

> **Atenção ao SIH**: `SEXO` usa 1 = Masculino e **3** = Feminino (no SIM é 1 e
> 2), e `RACA_COR` usa `01`–`05` + `99` (no SIM é `1`–`5`, e "Parda" é `4`, não
> `03`). Reaproveitar dicionário entre os dois sistemas produz rótulo errado sem
> erro nenhum.

`COBRANCA` e `ESPEC` ficam crus de propósito: têm domínio extenso e variável
entre versões da tabela da AIH, e como código não mapeado vira `missing`, um
dicionário incompleto apagaria dados válidos em silêncio.

Colunas ausentes no layout do ano são ignoradas em silêncio — o layout do
DATASUS muda entre anos, e a rotina é escrita para sobreviver a isso.

No CNES (estabelecimentos e profissionais), `process_cnes` rotula 119 campos —
tipo de unidade, esfera, natureza jurídica, nível de hierarquia, gestão,
vínculo com o SUS, turno, os indicadores de serviços. Os dicionários vêm do
[microdatasus](https://github.com/rfsaldanha/microdatasus) (MIT) e só entram
campos cujos códigos observados em arquivos reais estão todos cobertos; como
os rótulos não foram conferidos contra as tabelas oficiais, um código fora do
dicionário vira `missing` **com aviso**, nunca em silêncio. O SIA ainda não tem
rotina: devolve os códigos brutos com um `@info`.

## Dimensões auxiliares

```julia
dv_ibge(261110)               # 1 — dígito verificador (Petrolina)
codigo7_ibge(261110)          # 2611101 (SIM/SINASC usam 6 dígitos; IBGE, 7)
codigo6_ibge(2611101)         # 261110, validando o DV

# Capítulos da CID-10
capitulo_cid10("X954")        # (numeral = "XX", nome = "Causas externas …")
capitulo_cid10("I219")        # (numeral = "IX", nome = "Doenças do aparelho circulatório")
descricao_cid("I219")         # "Infarto agudo do miocárdio não especificado"
cid10("I21.9").grupo          # "Doenças isquêmicas do coração"

eh_agressao("X954")           # true — X85–Y09 + Y87.1 (recorte CVLI)
eh_agressao("Y10")            # false — intenção indeterminada
eh_agressao(missing)          # false

# nomes de município, UF e regiões, embarcados (sem rede) — join por codigo6
municipio("261160").nome      # "Recife"
mun = DataFrame(municipios())
df.codigo6 = parse.(Int, df.CODMUNRES)
leftjoin!(df, mun[:, [:codigo6, :nome, :regiao_saude]]; on = :codigo6)
```

### Indicadores de mortalidade

`mortalidade_infantil` (com os três componentes), `razao_mortalidade_materna`, `proporcao_mal_definidas` e `mortalidade_prematura_dcnt` calculam os indicadores clássicos da RIPSA por residência e ano, em qualquer nível territorial. Para Pernambuco em 2022, todas as contagens batem exatamente com o TabNet do DATASUS (1.558 óbitos infantis, 54 maternos, 117.437 nascidos vivos, 14.533 óbitos prematuros por DCNT). São taxas pelo método direto, sem os fatores de correção de sub-registro que o Ministério da Saúde aplica em parte das UFs.

### Populações e taxas

`populacao(anos; nivel = :municipio)` traz a população residente do IBGE (API
SIDRA, com cache local) por município, UF (`:uf`) ou Brasil (`:brasil`), de
2000 em diante — o denominador para transformar contagens em taxas. O
`codigo6` casa direto com `CODMUNRES`/`MUNIC_RES`:

```julia
pop = DataFrame(populacao(2022))      # codigo7, codigo6, nome, ano, populacao, fonte
populacao(2022; nivel = :regiao_saude)  # soma dos municípios, por região de saúde
```

`municipios()` traz, para cada município, a região de saúde (CIR, 439) e a
macrorregião de saúde (121), do DATASUS, e as regiões imediata e
intermediária do IBGE (510 e 133), cada uma com código e nome; `populacao` e
`populacao_por_idade` aceitam os mesmos quatro níveis.

**A série não é homogênea.** Cada ano vem do que o IBGE publicou para ele —
Censo (2000, 2010, 2022), Contagem (2007) ou estimativa (os demais) —, e a
coluna `fonte` diz qual. As estimativas de 2011–2021 superestimaram a
população: o Censo 2022 achou 203,1 milhões de habitantes contra 213,3
milhões estimados para 2021. No Recife, os óbitos por agressão caíram de 655
para 636 entre 2021 e 2022, mas a taxa *subiu* de 39,4 para 42,7 por 100 mil
— só porque o denominador passou da estimativa (1.661.017) para o Censo
(1.488.920). O IBGE não publicou população para 2023; `interpolar = true`
interpola entre 2022 e 2024 e registra isso em `fonte`.

Por sexo e idade, `populacao_por_idade(ano; nivel)` traz os Censos (2010, 2022, até o município) e a projeção do IBGE nos demais anos (Brasil e UFs); com `faixa_etaria` nos microdados e `taxa_padronizada`, a comparação entre lugares deixa de depender da estrutura etária. Em 2022, a mortalidade bruta do RS (956 por 100 mil) é quase o dobro da do AM (510); padronizadas pela população do Brasil, ficam em 795 e 776.

## Utilitários

```julia
materializar(t)                                  # todas as partições → NamedTuple
MicroSUS.cabecalho("DOPE2023.dbc")               # só o cabeçalho (campos, larguras, n)
descomprime_dbc_para_dbf("a.dbc", "a.dbf")       # dbc → dbf em streaming
dcl_descomprime(io, chunk -> ...)                # descompressor com sink genérico
dcl_descomprime(io)                              # ... ou materializado (testes)

# lista todas as fontes de dados disponíveis
fontes() |> DataFrame
```

## Notas de design

- **Encoding**: o language driver do cabeçalho DBF decide; `0x00` (não especificado) cai em CP850, que é a prática do DATASUS. Há um fast path ASCII — a transcodificação só custa quando há byte ≥ 0x80.
- **Texto**: colunas `C` viram `InlineStrings` dimensionadas pela largura do campo (sem ponteiro, sem pressão no GC); as categóricas do schema viram `PooledArray`. `pool = false` desliga.
- **Registros deletados** (flag `0x2A`) são pulados; o marcador de EOF do dBase (`0x1A`) é ignorado.
- **Arrow**: `converter` é uma extensão condicional (Julia ≥ 1.9); sem `using Arrow`, chamar `converter` lança `MethodError` com dica explicando o motivo.
- **Testes sem rede**: `runtests.jl` inclui um compressor DCL mínimo (literais, matches e código de fim, com os códigos canônicos emitidos na ordem de bits invertida do formato), que permite round-trip real do descompressor e DBC ≡ DBF sintéticos, incluindo travessias de janela de 4 KiB e CP850.

## Limitações conhecidas

- Sem paralelismo intra-arquivo (DCL é sequencial por natureza); paralelize entre arquivos (`baixar(...; anos = ...)` + tasks).
- Schemas cobrem os campos mais usados de cada sistema; campos fora do schema caem na tipagem do DBF (`N` → inteiro/float, `D` → data, `C` → texto). PRs de schema são bem-vindos.
- Municípios (com regiões de saúde e do IBGE) e descrições da CID-10 estão embarcados (`municipios()`, `descricao_cid`); ocupações (CBO), não — faça join com a tabela oficial da CBO.

## Isenção de responsabilidade

O MicroSUS.jl é uma **ferramenta de leitura**, não uma fonte de dados. Ele
baixa e decodifica arquivos publicados pelo DATASUS/Ministério da Saúde; o
conteúdo, a exatidão e a completude desses arquivos são de responsabilidade do
órgão que os publica, não deste projeto.

Três consequências práticas:

- **O DATASUS republica bases retroativamente.** A mesma consulta em datas
  diferentes pode devolver números diferentes. Registre a data de extração
  (ver [Como citar](#como-citar)).
- **Dados preliminares existem e são sinalizados.** Quando o `baixar` cai numa
  pasta `PRELIM/`, ele emite `@warn`; `eh_preliminar(caminho)` diz de onde veio
  cada arquivo, e o `fetch_datasus` marca as linhas na coluna `PRELIMINAR`.
  Indicador calculado sobre dado preliminar merece asterisco.
- **Os microdados têm defeitos próprios.** Códigos implausíveis, campos que
  deixam de ser preenchidos no meio de uma série, layouts que mudam entre anos.
  `auditar(df)` procura os mais comuns num resultado, e a documentação registra
  os que conhecemos — ver
  [Exemplos intermediários](https://dantebertuzzi.github.io/MicroSUS.jl/dev/exemplos-intermediarios/)
  e o [CHANGELOG](CHANGELOG.md) —, mas a lista não é exaustiva.

O software é distribuído **como está**, sob [licença MIT](LICENSE), sem
garantia de qualquer espécie e sem responsabilidade por danos decorrentes do
uso. Validar os resultados, conferir a plausibilidade dos números e responder
pelas conclusões publicadas é de quem faz a análise.

Encontrou um defeito? [Abra uma issue](https://github.com/dantebertuzzi/MicroSUS.jl/issues) —
é assim que a lista de armadilhas conhecidas cresce.

## Como citar

Se o MicroSUS.jl entrou no seu fluxo de análise, cite **duas coisas
separadamente**: o software e os dados. São objetos distintos, com
responsabilidades distintas — o pacote responde pela leitura e tipagem, o
DATASUS responde pelo conteúdo.

### 1. O software

O repositório traz um [`CITATION.cff`](CITATION.cff), que o GitHub lê
nativamente: o botão **"Cite this repository"**, na barra lateral da página do
projeto, gera APA e BibTeX prontos. Há também um [`CITATION.bib`](CITATION.bib)
para quem prefere pegar o BibTeX direto:

```bibtex
@software{bertuzzi_microsus_2026,
  author  = {Bertuzzi, Dante},
  title   = {{MicroSUS.jl}: streaming reader for {DATASUS} public health microdata in {Julia}},
  year    = {2026},
  version = {0.5.2},
  doi     = {10.5281/zenodo.22164178},
  url     = {https://github.com/dantebertuzzi/MicroSUS.jl},
  note    = {Julia package}
}
```

**Cite a versão que você usou**, não "a última". Os resultados dependem dela: a
0.2.1, por exemplo, corrigiu um defeito que devolvia colunas de data vazias no
SIM. Rode `pkg> status MicroSUS` e use o número que aparecer.

### 2. Os dados do DATASUS

O DATASUS é a fonte primária e precisa ser citado como tal, com **a data de
extração** — as bases são republicadas retroativamente, e a mesma consulta feita
em datas diferentes pode devolver números diferentes. No formato ABNT
(NBR 6023), a forma usual é:

> BRASIL. Ministério da Saúde. DATASUS. *Sistema de Informações sobre
> Mortalidade (SIM)*: microdados. Brasília: Ministério da Saúde, 2023.
> Disponível em: https://datasus.saude.gov.br. Acesso em: 29 ago. 2026.

Troque o sistema pelo que você usou (SIM, SINASC, SIH/SUS, SIA/SUS, CNES,
SINAN) e a data de acesso pela sua.

### 3. Reprodutibilidade

Para que outra pessoa chegue ao seu número, registre no artigo ou no material
suplementar:

- a **versão do MicroSUS.jl** e do Julia;
- o `Project.toml` e o `Manifest.toml` do ambiente — o `Manifest.toml` fixa a
  árvore inteira de dependências e é o que torna o ambiente reconstituível com
  `Pkg.instantiate()`;
- a **data de extração** dos arquivos do DATASUS;
- se você usou dados **preliminares** (`PRELIM/`), diga — o `baixar` avisa com
  `@warn` quando cai nessa pasta.

### As normas por trás disso

O que sustenta as recomendações acima:

| Norma | O que estabelece |
|---|---|
| [FORCE11 — Software Citation Principles](https://force11.org/info/software-citation-principles-published-2016/) | Software é produto de pesquisa citável. Os seis princípios: importância, crédito, identificação unívoca, persistência, acessibilidade e **especificidade** (citar a versão exata). |
| [Citation File Format (CFF) 1.2.0](https://citation-file-format.github.io/) | Formato legível por máquina para metadados de citação. É o que o GitHub e o Zenodo consomem. |
| ABNT NBR 6023:2018 | Referências em publicações brasileiras. Cobre documento eletrônico e exige `Disponível em` + `Acesso em`. |
| [Zenodo + GitHub](https://docs.github.com/en/repositories/archiving-a-github-repository/referencing-and-citing-content) | Emite DOI persistente por release, mais um *concept DOI* que sempre aponta para a versão mais recente. |

**Os DOIs deste projeto**: o repositório está conectado ao
[Zenodo](https://zenodo.org), então cada release é arquivada e recebe um
identificador persistente — a citação deixa de depender de a URL do GitHub
sobreviver a uma mudança de nome ou de dono. Existem dois DOIs, e eles não são
intercambiáveis:

| DOI | O que identifica |
|---|---|
| [10.5281/zenodo.22164178](https://doi.org/10.5281/zenodo.22164178) | *Concept DOI* — o projeto como um todo. Resolve sempre para a versão mais recente; é o que o badge no topo deste README aponta. |
| um por release | Cada versão arquivada ganha o seu: a 0.5.1 é [10.5281/zenodo.24222174](https://doi.org/10.5281/zenodo.24222174), a 0.5.0 é [10.5281/zenodo.23144634](https://doi.org/10.5281/zenodo.23144634), a 0.4.1 é [10.5281/zenodo.23127560](https://doi.org/10.5281/zenodo.23127560), a 0.4.0 é [10.5281/zenodo.23126730](https://doi.org/10.5281/zenodo.23126730), a 0.3.1 é [10.5281/zenodo.22164475](https://doi.org/10.5281/zenodo.22164475), a 0.3.0 é [10.5281/zenodo.22164179](https://doi.org/10.5281/zenodo.22164179). O Zenodo só cria o DOI de uma versão depois que a release sai, então o mais novo aparece sempre antes na [página do Zenodo](https://doi.org/10.5281/zenodo.22164178) do que aqui. |

O BibTeX acima traz o concept DOI, que continua válido a cada release.
**No artigo, troque pelo DOI da versão que você usou**: o concept DOI diz qual
projeto você usou, o DOI da versão diz qual código de fato rodou.

## Licença

MIT