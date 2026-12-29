# MicroSUS.jl

<div align="center">
  <img src="https://raw.githubusercontent.com/dantebertuzzi/MicroSUS.jl/refs/heads/main/logo_microsus.png" alt="Logo" width="200">
  <br>
  <em>Microdados do DATASUS em Julia — 🇧🇷</em>
  <br>
  <em>Ver <a href="README.pt.md">README.pt.md</a> para a versão em português.</em>
  <br>
  <a href="https://doi.org/10.5281/zenodo.22164178"><img src="https://zenodo.org/badge/DOI/10.5281/zenodo.22164178.svg" alt="DOI"></a>
  <a href="https://colab.research.google.com/github/dantebertuzzi/MicroSUS.jl/blob/main/notebooks/sim-pe-2023.ipynb"><img src="https://colab.research.google.com/assets/colab-badge.svg" alt="Open in Colab"></a>
</div>

DATASUS microdata in Julia — **streaming** reads of `.dbc`/`.dbf` with constant memory, per-system typed schemas (SIM, SINASC, SIH, SIA, CNES, SINAN), CP850 → UTF-8 transcoding, cached downloads, and a Tables.jl interface with partitions.

## Why streaming

DATASUS's `.dbc` is a DBF whose records are compressed with PKWare DCL ("implode"). Once decompressed, the file expands 4–8×; materialized as a `Vector{String}` column by column, several times more than that. This reader never does any of that: the decompressor is a pure-Julia port of Mark Adler's `blast.c` in a streaming version — the 4 KiB window is emitted in chunks — and the entire pipeline (decompression → record assembly → filter → parse → batch) is chained through `Channel`s. Memory is **O(batch_size)**, never O(file): a national multi-year SINASC passes through the reader without having to fit in RAM.

```
.dbc ──DCL 4KiB/chunk──▶ records ──filter──▶ typed parse ──▶ batches
                         (raw)     (on        (only          (NamedTuple,
                                   demand)     requested       Tables.jl)
                                               columns)
```

## Installation

```julia
] add MicroSUS
] test MicroSUS          # full suite, no network required
```

```bash
# optional: also exercises every registered source (fontes()) against
# the real DATASUS FTP
MicroSUS_TEST_NETWORK=true julia --project -e 'using Pkg; Pkg.test()'
```

Full documentation (Documenter.jl):

```bash
julia --project=docs -e 'using Pkg; Pkg.develop(path="."); Pkg.instantiate()'
julia --project=docs docs/make.jl     # output at docs/build/index.html
```

Documentation: **[dantebertuzzi.github.io/MicroSUS.jl](https://dantebertuzzi.github.io/MicroSUS.jl/)** (in Portuguese). Version history in [CHANGELOG.md](CHANGELOG.md).

Julia ≥ 1.9 (conditional extensions). Dependencies: DataFrames, Tables, InlineStrings, PooledArrays, PrecompileTools, Scratch, Downloads, Dates, SHA. Arrow is optional (weak dep).

## Notebook

Nothing to install to try it: Google Colab runs Julia natively, and the badge above opens
[`notebooks/sim-pe-2023.ipynb`](notebooks/sim-pe-2023.ipynb) there. Pick the Julia runtime under
*Runtime ▸ Change runtime type* and run the cells.

It takes one year of death certificates from Pernambuco (SIM, 2023 — 68,527 records), audits what
is absent from them with [MissingPatterns.jl](https://github.com/dantebertuzzi/MissingPatterns.jl)
— DATASUS codes absence as `9` or as a blank field, so the raw table reads as complete when a
tenth of those cells are not — and only then does the statistics: deaths by month, age at death by
cause, a Mann-Whitney and a chi-square, and a logistic regression, with the audit deciding what
the model is allowed to claim. It is committed with the outputs of a real run, so it also reads on
GitHub without being executed.

The download needs a runtime that can open an FTP connection: DATASUS publishes over
`ftp://ftp.datasus.gov.br` and has no HTTPS mirror.

## Compared with microdatasus and PySUS

Reading the same files, the three return identical values (2.55 million records checked cell by cell). Reading whole SIM/SINASC files, MicroSUS is 2.0–2.4× faster than microdatasus on a single thread and 3.8–5.2× on 16 threads; on the national SINAN file it is 13–36× faster. Filtering in the reader takes 0.29 s and 53 MB where microdatasus takes 2.0 s and 292 MB, and `process_sim` is 10× faster. Reading a whole SIM/SINASC file uses 1.7–3.1× more memory than microdatasus. `ler`, `process_sim` and `process_sinasc` are precompiled: the first read costs only 0.4–0.7 s more than later ones, and the first standardization 0.2–0.5 s. Python's PySUS stack is about 11× slower than microdatasus. Method and tables: [`benchmark/`](benchmark/README.md).

## Quick start

```julia
using MicroSUS, DataFrames

# download with a local cache (Scratch.jl) — won't re-fetch what you already have
path = baixar(:sim, "PE"; ano = 2023)

# fully typed: dates → Date, SIM's IDADE → years, categoricals →
# PooledArray, text → InlineStrings, CP850 → UTF-8
df = DataFrame(ler(path))

# column selection + row filtering IN THE READER: unrequested fields
# never even become Strings; the filter parses only the queried field
t = ler(path;
        colunas = [:DTOBITO, :CAUSABAS, :CODMUNRES, :IDADE, :SEXO],
        filtro  = r -> eh_agressao(r[:CAUSABAS]))   # CVLI: X85–Y09 + Y87.1
cvli = DataFrame(t)

# batch processing, constant memory
using Tables
for batch in Tables.partitions(ler(path; tamanho_lote = 50_000))
    # `batch` is a NamedTuple of vectors — a valid Tables.jl table
end

# .dbc → Arrow in streaming (one record batch per batch)
using Arrow
converter(path, "do_pe_2023.arrow";
          colunas = [:DTOBITO, :CAUSABAS, :CODMUNRES])

# SINAN: national files by disease (no UF — filter by residence in the reader)
sinan_path = baixar_sinan(:dengue; ano = 2024)
dengue = DataFrame(ler(sinan_path;
    colunas = [:DT_NOTIFIC, :SG_UF, :ID_MN_RESI, :CLASSI_FIN, :NU_IDADE_N],
    filtro = r -> r[:SG_UF] == "26"))   # Pernambuco

# multi-year download in parallel, a single .arrow
caminhos = baixar(:sim, "PE"; anos = 2019:2023)
converter(caminhos, "do_pe_2019_2023.arrow";
          colunas = [:DTOBITO, :CAUSABAS, :CODMUNRES, :IDADE, :SEXO])
```

## `ler` — reference

```julia
ler(caminho; colunas = nothing, filtro = nothing, tamanho_lote = 100_000,
    schema = :auto, encoding = :auto, pool = true) -> TabelaDBC
```

| kwarg | default | effect |
|---|---|---|
| `colunas` | `nothing` (all) | `Vector{Symbol}`; the rest aren't even materialized |
| `filtro` | `nothing` | `RegistroDBF -> Bool`, runs **before** parsing; `r[:FIELD]` decodes only the queried field |
| `tamanho_lote` | `100_000` | rows per partition — the pipeline's memory ceiling |
| `schema` | `:auto` | inferred from the file prefix; or `:sim`/`:sinasc`/`:sih`/`:sia`/`:cnes`/`:sinan`, your own `Dict{Symbol,Symbol}`, or `nothing` (DBF typing only) |
| `encoding` | `:auto` | header's language driver (DATASUS ⇒ `:cp850`); or `:cp850`, `:latin1`, `:cp1252`, `:utf8` |
| `pool` | `true` | `PooledArray` for the schema's categoricals (analogous to R's factor) |

`TabelaDBC` is lazy: nothing is read until iteration. It implements `Tables.partitions` (batches) and `Tables.columns` (materialization via [`materializar`](#utilities)), so it works directly in `DataFrame(t)`, `Arrow.write(out, t)`, etc.

```
julia> ler(caminho; colunas = [:DTOBITO, :IDADE, :SEXO])
TabelaDBC — DOPE2023.dbc
  registros (cabeçalho): 68527   encoding: cp850   lote: 100000
  colunas (3):
    DTOBITO     C(8)     → data_ddmmyyyy
    IDADE       C(3)     → idade_sim
    SEXO        C(1)     → pool
```

### Several files

`ler` also takes a vector of paths and returns a single table, still streaming
— batches come out of one file after the other, memory O(`tamanho_lote`):

```julia
t = ler(baixar(:sim, "PE"; anos = 2014:2023);
        colunas = [:DTOBITO, :CAUSABAS, :CODMUNRES],
        filtro = r -> eh_agressao(r[:CAUSABAS]))
DataFrame(t)          # + an :ARQUIVO column with each row's file
```

With `uniao = false` (the default), files with different columns are an error,
and the message says which are missing where; `uniao = true` takes the union and
fills with `missing`. `origem = nothing` drops the `:ARQUIVO` column. Types are
unified per column across files — DATASUS widens fields and changes some
fields' DBF type between years — so every batch has the same schema and
`converter(caminhos, "out.arrow")` writes a single `.arrow`.

With more than one thread (`julia -t auto`), `ler(caminhos)` and `fetch_datasus` read several files in parallel, and each batch's columns are converted in parallel — which speeds up a single file too — without changing row order.

## Schemas

`schema = :auto` infers the system from the filename prefix:

| prefix | system | example |
|---|---|---|
| `DO` | `:sim` | `DOPE2023.dbc` |
| `DN` | `:sinasc` | `DNBA2022.dbc` |
| `RD`, `SP`, `RJ`, `ER` | `:sih` | `RDPE2301.dbc` |
| `PA` | `:sia` | `PAPE2301.dbc`, `PASP2301a.dbc` |
| `ST`, `PF`, `LT`, `EQ`, `SR`, `HB`, `EP`, `RC`, `IN`, `EE`, `EF`, `GM` | `:cnes` | `STPE2301.dbc` |
| `DENG`, `CHIK`, `ZIKA`, … | `:sinan` | `DENGBR20.dbc` |

Available logical types (for custom schemas via `Dict`): `:texto`, `:pool`, `:inteiro`, `:float`, `:data_ddmmyyyy` (SIM/SINASC), `:data_yyyymmdd` (SIH and DBF type `D`), `:idade_sim`, `:idade_sinan`.

SIM's `IDADE` (1st digit = unit, 2nd–3rd = value) becomes **years**:

```julia
decodifica_idade_sim("425")   # 25.0
decodifica_idade_sim("501")   # 101.0  (5 ⇒ 100 + value)
decodifica_idade_sim("310")   # 0.833… (10 months)
decodifica_idade_sim("999")   # missing
```

Units: 0 = minutes, 1 = hours, 2 = days, 3 = months, 4 = years, 5 = 100 + value, 9 = ignored.

SINAN's `NU_IDADE_N` uses 4 digits (`decodifica_idade_sinan`): `"4025"` → 25.0, `"3006"` → 0.5, `"5010"` → 110.0.

Extend schemas at runtime:

```julia
MicroSUS.SCHEMAS[:sim][:LINHAA] = :texto    # field now typed as text
MicroSUS.SCHEMAS[:sim][:OCUP] = :pool       # change to categorical
```

## Download and FTP

### `baixar` / `url_arquivo` — SIM, SINASC, SIH, SIA, CNES (by UF)

```julia
baixar(:sim, "PE"; ano = 2023)                     # one file, cached
baixar(:sim, "PE"; anos = 2013:2023)               # several, in parallel
baixar(:sih, "PE"; anos = [2023], meses = 1:12)    # monthly
url_arquivo(:sinasc, "BA"; ano = 2022)             # URL only
MicroSUS.limpar_cache()                            # wipes the local cache
```

### `baixar_sinan` / `url_sinan` — SINAN (national, by disease)

SINAN files are **national** (one `.dbc` per year covers all of Brazil) — filter by residence state/municipality in `ler`:

```julia
baixar_sinan(:dengue; ano = 2024)              # DENGBR24.dbc
baixar_sinan(:zika; anos = 2016:2020)          # multiple years, parallel
url_sinan(:meningite; ano = 2023)              # URL only

# filter to a single municipality in the reader
pe_dengue = DataFrame(ler(baixar_sinan(:dengue; ano = 2024);
    colunas = [:DT_NOTIFIC, :ID_MN_RESI, :CLASSI_FIN, :NU_IDADE_N],
    filtro = r -> r[:ID_MN_RESI] == "261110"))   # Petrolina/PE
```

There are 57 diseases — from `:dengue`, `:tuberculose`, `:hanseniase`, `:aids_adulto` and `:hiv_gestante` to `:sifilis_congenita`, `:sifilis_gestante`, `:leptospirose`, `:acidente_trabalho` and `:coqueluche`. `agravos_sinan()` lists them all, with the file prefix, the first year published and the `fetch_datasus` identifier (`:sifilis_congenita` → `:SINAN_SIFILIS_CONGENITA`).

> **Malaria**: the SINAN file only covers **extra-Amazonian** notification. Cases in the Amazon region — the large majority — are reported through SIVEP-Malária, which is not part of SINAN and is not served by this FTP. A `MALABR{yy}.dbc` of a few hundred KB is expected, not a truncated download.

SINAN files finalize with delay; `baixar_sinan` automatically falls back from `FINAIS/` to `PRELIM/` if the consolidated file doesn't exist.

### `fetch_datasus` — all-in-one: download + read + concatenate

```julia
# SIM: deaths in Pernambuco, 2019–2023 — already processed
do_pe = fetch_datasus(:SIM_DO; uf = "PE", anos = 2019:2023)

# SINASC: births in PE and BA, raw codes (no processing)
dn = fetch_datasus(:SINASC; uf = ["PE", "BA"], anos = 2022, processar = false)

# SIH: hospital admissions in PE, first half of 2024
rd = fetch_datasus(:SIH_RD; uf = "PE", anos = 2024, meses = 1:6)

# SINAN: dengue in all of Brazil (national source: uf is ignored)
dengue = fetch_datasus(:SINAN_DENGUE; anos = 2024)

# only what you need, straight in the reader: ten years of CVLI in PE, three columns
cvli = fetch_datasus(:SIM_DO; uf = "PE", anos = 2014:2023,
                     colunas = [:DTOBITO, :CAUSABAS, :CODMUNRES],
                     filtro = r -> eh_agressao(r[:CAUSABAS]))

# SIA: outpatient production in SP, 2023
pa = fetch_datasus(:SIA_PA; uf = "SP", anos = 2023, meses = 1:12)
```

`fetch_datasus` concatenates by column name, unifying types across years, adds the origin columns `UF_ARQUIVO`, `ANO_ARQUIVO`, `MES_ARQUIVO` (monthly sources) and `PRELIMINAR`, and skips missing files with a `@warn`. Use `fontes()` to list all available sources with their IDs, descriptions, periodicity, and year ranges, or `fonte(:SIM_DO)` to inspect a single one.

Current FTP paths (checked against `microdatasus`, Jul 2026):

| system | folder | file |
|---|---|---|
| `:sim` | `SIM/CID10/DORES/` | `DO{UF}{yyyy}.dbc` |
| `:sinasc` | `SINASC/1996_/Dados/DNRES/` | `DN{UF}{yyyy}.dbc` |
| `:sih` | `SIHSUS/200801_/Dados/` | `RD{UF}{yymm}.dbc` |
| `:sia` | `SIASUS/200801_/Dados/` | `PA{UF}{yymm}.dbc` |
| `:cnes` | `CNES/200508_/Dados/ST/` | `ST{UF}{yymm}.dbc` |
| SINAN | `SINAN/DADOS/FINAIS/` | `{DISEASE}BR{yy}.dbc` (national — use `baixar_sinan`) |

Beyond these, `fetch_datasus` reaches the national SIM extracts (fetal, infant,
external-cause and maternal deaths: `:SIM_DOFET`, `:SIM_DOINF`, `:SIM_DOEXT`,
`:SIM_DOMAT`), the other AIH files (`:SIH_SP`, `:SIH_RJ`, `:SIH_ER`) and the other
CNES tables (`:CNES_LT`, `:CNES_EQ`, `:CNES_SR` and seven more) — `fontes()` lists
them with their year ranges. They come raw, with no standardization routine.

**Preliminary data**: if the consolidated file doesn't exist (recent SIM/SINASC years), `baixar` automatically tries the corresponding `PRELIM/` folder, with a `@warn` — an indicator computed over preliminary data deserves an asterisk. `url_arquivo(...; prelim = true)` builds the preliminary URL directly. The preliminary file is cached in a `PRELIM/` subfolder, apart from the consolidated file of the same name: the consolidated one is always tried first and replaces the preliminary one once it is out.

Interrupted downloads resume where they stopped, and `MICROSUS_ESPELHOS` points to mirrors with the FTP's folder tree (a network share, a bucket, a group server) used when the FTP fails — `exportar_espelho(dir)` turns your cache into one.

`travar_dados("dados.toml", df)` is the `Manifest.toml` of the data: it records the URL, SHA-256 and extraction date of every file a result came from, and `restaurar_dados("dados.toml")` puts exactly those bytes back in the cache — from DATASUS or from a mirror, checked by hash — so the same script reads the same data months later.

`auditar(df)` runs the checks to make before analysing: completeness by field and year, fields that stop being filled (in Pernambuco, the certifying doctor's CRM disappears from 2019 on), ill-defined and invalid underlying causes, and implausible values.

`verificar_cache()` compares the cache with the DATASUS FTP without downloading anything and points out the files DATASUS has republished (the cache can't tell on its own); `proveniencia(df)` lists the files — URL, download date, SHA-256 — a `fetch_datasus` result came from, for the methods note.

**Coverage limits**: SINASC via the helper covers 1996+ (1994–1995 live in `SINASC/1994_1995/` with a different naming pattern — build the URL manually); via `baixar`/`url_arquivo`, SIH/SIA cover the post-2008 structure — `fetch_datasus` also reaches the older folders (SIH from 1992, SIA from 1994).

## Standardization: `process_sim` / `process_sinasc` / `process_sih` / `process_sinan` / `process_cnes`

`fetch_datasus` calls the source's standardization routine by default
(`processar = true`). It replaces codes with readable labels, converts text
dates to `Date` and text-stored numerics to numbers:

```julia
df = fetch_datasus(:SIM_DO; uf = "PE", anos = 2023)          # already standardized
raw = fetch_datasus(:SIM_DO; uf = "PE", anos = 2023, processar = false)
process_sim(raw)                                              # equivalent
```

For SIM it labels `SEXO`, `RACACOR`, `ESTCIV`, `ESC`, `LOCOCOR`, `CIRCOBITO`
and friends, and derives `IDADE_ANOS` in whole years. For SINASC: `PARTO`,
`GRAVIDEZ`, `ESCMAE`, `ESTCIVMAE`, `CONSULTAS`, `LOCNASC`, `RACACOR`. For SIH:
`SEXO`, `RACA_COR`, `IDENT`, `CAR_INT`, plus `IDADE_ANOS` from the `IDADE` +
`COD_IDADE` pair. For SINAN: the core shared by every notification form
(`TP_NOT`, `CS_SEXO`, `CS_RACA`, `CS_GESTANT`, `CS_ESCOL_N`, `HOSPITALIZ`), plus
`IDADE_ANOS` from `NU_IDADE_N`.

> **Careful with SINAN**: `CLASSI_FIN`, `CRITERIO` and `EVOLUCAO` change meaning
> between diseases — `CLASSI_FIN = "1"` is "classic dengue" on the old dengue
> form and "confirmed" on the Zika one. They are labelled only for dengue,
> chikungunya and Zika, each with its own dictionary
> (`process_sinan(df; agravo = :zika)`, or inferred from `ID_AGRAVO`); for other
> diseases they stay raw. Codes also come with and without a leading zero in the
> same file (`"01"` and `"1"`): the routine treats both as the same code.

> **Careful with SIH**: `SEXO` is 1 = Male and **3** = Female (SIM uses 1 and
> 2), and `RACA_COR` is `01`–`05` + `99` (SIM uses `1`–`5`, and "Parda" is `4`,
> not `03`). Reusing a dictionary across the two systems yields wrong labels
> with no error.

`COBRANCA` and `ESPEC` are deliberately left raw: their domains are large and
version-dependent, and since an unmapped code becomes `missing`, a partial
dictionary would silently erase valid data.

Columns absent from a given year's layout are silently skipped — DATASUS
layouts change between years, and the routine is written to survive that.

For CNES (establishments and professionals), `process_cnes` labels 119 fields —
unit type, administrative sphere, legal nature, hierarchy level, management,
SUS link, opening hours, the service indicators. The dictionaries come from
[microdatasus](https://github.com/rfsaldanha/microdatasus) (MIT) and only fields
whose codes observed in real files are all covered are included; since the
labels were not checked against the official tables, a code outside the
dictionary becomes `missing` **with a warning**, never silently. SIA has no
routine yet: it returns raw codes with an `@info`.

## Auxiliary dimensions

```julia
dv_ibge(261110)               # 1 — check digit (Petrolina)
codigo7_ibge(261110)          # 2611101 (SIM/SINASC use 6 digits; IBGE, 7)
codigo6_ibge(2611101)         # 261110, validating the check digit

# CID-10 chapters
capitulo_cid10("X954")        # (numeral = "XX", nome = "Causas externas …")
capitulo_cid10("I219")        # (numeral = "IX", nome = "Doenças do aparelho circulatório")
descricao_cid("I219")         # "Infarto agudo do miocárdio não especificado"
cid10("I21.9").grupo          # "Doenças isquêmicas do coração"

eh_agressao("X954")           # true — X85–Y09 + Y87.1 (CVLI subset)
eh_agressao("Y10")            # false — indeterminate intent
eh_agressao(missing)          # false

# municipality names, UF and regions, embedded (no network) — join by codigo6
municipio("261160").nome      # "Recife"
mun = DataFrame(municipios())
df.codigo6 = parse.(Int, df.CODMUNRES)
leftjoin!(df, mun[:, [:codigo6, :nome, :regiao_saude]]; on = :codigo6)
```

### Mortality indicators

`mortalidade_infantil` (with its three components), `razao_mortalidade_materna`, `proporcao_mal_definidas` and `mortalidade_prematura_dcnt` compute the classic RIPSA indicators by residence and year, at any territorial level. For Pernambuco in 2022 every count matches DATASUS's TabNet exactly (1,558 infant deaths, 54 maternal deaths, 117,437 live births, 14,533 premature NCD deaths). They are direct-method rates, without the under-registration correction factors the Ministry of Health applies in some states.

### Populations and rates

`populacao(anos; nivel = :municipio)` fetches IBGE's resident population (SIDRA
API, cached locally) by municipality, state (`:uf`) or Brazil (`:brasil`), from
2000 on — the denominator that turns counts into rates. `codigo6` joins
directly with `CODMUNRES`/`MUNIC_RES`:

```julia
pop = DataFrame(populacao(2022))      # codigo7, codigo6, nome, ano, populacao, fonte
populacao(2022; nivel = :regiao_saude)  # summed from municipalities, by SUS health region
```

`municipios()` carries, for each municipality, its SUS health region (CIR,
439) and health macroregion (121), from DATASUS, and IBGE's immediate and
intermediate regions (510 and 133), each with code and name; `populacao` and
`populacao_por_idade` accept the same four levels.

**The series is not homogeneous.** Each year comes from whatever IBGE
published for it — census (2000, 2010, 2022), count (2007) or estimate (the
rest) — and the `fonte` column says which. The 2011–2021 estimates
overestimated the population: the 2022 census found 203.1 million people
against 213.3 million estimated for 2021. In Recife, assault deaths fell from
655 to 636 between 2021 and 2022, but the rate *rose* from 39.4 to 42.7 per
100,000 — only because the denominator switched from the estimate (1,661,017)
to the census (1,488,920). IBGE published no population for 2023;
`interpolar = true` interpolates between 2022 and 2024 and records it in
`fonte`.

By sex and age, `populacao_por_idade(ano; nivel)` returns the censuses (2010, 2022, down to municipalities) and IBGE's projection in other years (Brazil and states); with `faixa_etaria` on the microdata and `taxa_padronizada`, comparisons between places stop depending on the age structure. In 2022, the crude mortality of RS (956 per 100,000) is almost twice that of AM (510); standardized to Brazil's population, they are 795 and 776.

## Utilities

```julia
materializar(t)                                  # all partitions → NamedTuple
MicroSUS.cabecalho("DOPE2023.dbc")               # header only (fields, widths, n)
descomprime_dbc_para_dbf("a.dbc", "a.dbf")       # dbc → dbf in streaming
dcl_descomprime(io, chunk -> ...)                # decompressor with a generic sink
dcl_descomprime(io)                              # ... or materialized (tests)

# list all available data sources
fontes() |> DataFrame
```

## Design notes

- **Encoding**: the DBF header's language driver decides; `0x00` (unspecified) falls back to CP850, which is DATASUS practice. There's an ASCII fast path — transcoding only costs when a byte ≥ 0x80 is present.
- **Text**: `C` columns become `InlineStrings` sized by the field width (no pointer, no GC pressure); the schema's categoricals become `PooledArray`. `pool = false` turns it off.
- **Deleted records** (flag `0x2A`) are skipped; the dBase EOF marker (`0x1A`) is ignored.
- **Arrow**: `converter` is a conditional extension (Julia ≥ 1.9); without `using Arrow`, calling it raises a `MethodError` with a hint explaining why.
- **Network-free tests**: `runtests.jl` includes a minimal DCL *compressor* (literals, matches, and an end code, with the canonical codes emitted in the format's reversed bit order), which enables a real round-trip of the decompressor and synthetic DBC ≡ DBF, including CP850 and 4 KiB window crossings.

## Known limitations

- No intra-file parallelism (DCL is sequential by nature); parallelize across files (`baixar(...; anos = ...)` + tasks).
- Schemas cover the most-used fields of each system; fields outside the schema fall back to DBF typing (`N` → integer/float, `D` → date, `C` → text). Schema PRs are welcome.
- Municipalities (with health and IBGE regions) and CID-10 descriptions are embedded (`municipios()`, `descricao_cid`); occupations (CBO) are not — join with the official CBO table.

## Disclaimer

MicroSUS.jl is a **reading tool**, not a data source. It downloads and decodes
files published by DATASUS / the Brazilian Ministry of Health; the content,
accuracy and completeness of those files are the publishing agency's
responsibility, not this project's.

Three practical consequences:

- **DATASUS republishes databases retroactively.** The same query on different
  dates can return different numbers. Record your extraction date (see
  [How to cite](#how-to-cite)).
- **Preliminary data exists and is flagged.** When `baixar` falls back to a
  `PRELIM/` folder it emits a `@warn`; `eh_preliminar(path)` tells where each
  file came from, and `fetch_datasus` marks the rows in a `PRELIMINAR` column.
  An indicator computed over preliminary data deserves an asterisk.
- **The microdata has defects of its own.** Implausible codes, fields that stop
  being filled mid-series, layouts that change between years. `auditar(df)`
  checks a result for the common ones, and the documentation records the ones
  we know — see
  [Exemplos intermediários](https://dantebertuzzi.github.io/MicroSUS.jl/dev/exemplos-intermediarios/)
  and the [CHANGELOG](CHANGELOG.md) — but the list is not exhaustive.

The software is distributed **as is**, under the [MIT license](LICENSE), with
no warranty of any kind and no liability for damages arising from its use.
Validating results, checking the plausibility of the numbers and standing
behind published conclusions is the analyst's job.

Found a defect? [Open an issue](https://github.com/dantebertuzzi/MicroSUS.jl/issues) —
that is how the list of known traps grows.

## How to cite

If MicroSUS.jl was part of your analysis pipeline, cite **two things
separately**: the software and the data. They are distinct objects with
distinct responsibilities — the package answers for reading and typing, DATASUS
answers for the content.

### 1. The software

The repository ships a [`CITATION.cff`](CITATION.cff), which GitHub reads
natively: the **"Cite this repository"** button in the sidebar generates ready
APA and BibTeX. A [`CITATION.bib`](CITATION.bib) is also provided:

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

**Cite the version you used**, not "the latest". Results depend on it: 0.2.1,
for instance, fixed a defect that returned empty date columns for SIM. Run
`pkg> status MicroSUS` and use the number it prints.

### 2. The DATASUS data

DATASUS is the primary source and must be cited as such, **with the extraction
date** — the databases are republished retroactively, and the same query run on
different dates can return different numbers:

> BRASIL. Ministério da Saúde. DATASUS. *Sistema de Informações sobre
> Mortalidade (SIM)*: microdata. Brasília: Ministério da Saúde, 2023.
> Available at: https://datasus.saude.gov.br. Accessed: 29 Aug. 2026.

Swap the system for the one you used (SIM, SINASC, SIH/SUS, SIA/SUS, CNES,
SINAN) and the access date for yours.

### 3. Reproducibility

So that someone else reaches your number, record in the paper or supplementary
material: the **MicroSUS.jl and Julia versions**; the `Project.toml` and
`Manifest.toml` of the environment (the `Manifest.toml` pins the whole
dependency tree and is what makes the environment reconstructible with
`Pkg.instantiate()`); the **extraction date** of the DATASUS files; and whether
you used **preliminary** data (`PRELIM/`) — `baixar` warns with `@warn` when it
falls back to that folder.

### The standards behind this

| Standard | What it establishes |
|---|---|
| [FORCE11 — Software Citation Principles](https://force11.org/info/software-citation-principles-published-2016/) | Software is a citable research product. Six principles: importance, credit, unique identification, persistence, accessibility and **specificity** (cite the exact version). |
| [Citation File Format (CFF) 1.2.0](https://citation-file-format.github.io/) | Machine-readable citation metadata. What GitHub and Zenodo consume. |
| ABNT NBR 6023:2018 | References in Brazilian publications; requires `Disponível em` + `Acesso em` for electronic documents. |
| [Zenodo + GitHub](https://docs.github.com/en/repositories/archiving-a-github-repository/referencing-and-citing-content) | Mints a persistent DOI per release, plus a *concept DOI* always pointing at the newest version. |

**The DOIs of this project**: the repository is connected to
[Zenodo](https://zenodo.org), so every release is archived and gets a persistent
identifier — the citation no longer depends on the GitHub URL surviving a rename
or a transfer. Two DOIs coexist, and they are not interchangeable:

| DOI | What it identifies |
|---|---|
| [10.5281/zenodo.22164178](https://doi.org/10.5281/zenodo.22164178) | *Concept DOI* — the project as a whole. Always resolves to the newest version; it is what the badge at the top of this README points at. |
| one per release | Each archived version gets its own: 0.5.1 is [10.5281/zenodo.24222174](https://doi.org/10.5281/zenodo.24222174), 0.5.0 is [10.5281/zenodo.23144634](https://doi.org/10.5281/zenodo.23144634), 0.4.1 is [10.5281/zenodo.23127560](https://doi.org/10.5281/zenodo.23127560), 0.4.0 is [10.5281/zenodo.23126730](https://doi.org/10.5281/zenodo.23126730), 0.3.1 is [10.5281/zenodo.22164475](https://doi.org/10.5281/zenodo.22164475), 0.3.0 is [10.5281/zenodo.22164179](https://doi.org/10.5281/zenodo.22164179). Zenodo mints a version's DOI only after the release is published, so the newest one is always on the [Zenodo page](https://doi.org/10.5281/zenodo.22164178) before it is here. |

The BibTeX above carries the concept DOI, so it keeps working across releases.
**In a paper, swap it for the DOI of the version you used**: the concept DOI
says which project you used, the version DOI says which code actually ran.

## License

MIT