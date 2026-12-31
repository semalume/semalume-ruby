# semalume-ruby

Ruby runtime and tooling for Semalume — model DSL compilers/linter (`semalume` CLI) and a
Magnus native-extension runtime over the shared Rust engine: compiled package loading, semantic
tokenization, themes, presentation backends, CST, and formatting.

## Quick start

```ruby
require "semalume"

# Compiled packages are build outputs (`semalume build`); sources are DSL files.
grammar = File.read("build/artifacts/languages/json/json.parg.json")
semantics = File.read("build/artifacts/languages/json/json.smls.json")
theme = File.read("build/artifacts/themes/example-flavor.smlt.json")
vocabulary = File.read("grammars/vocabulary/semalume-vocabulary.json")

runtime = Semalume::Runtime.new(grammar_json: grammar, classification_json: semantics)
# Optional canonical compiled plan for the shared compiled backend:
# Semalume::Runtime.new(grammar_json: grammar, classification_json: semantics,
#                      compiled_plan_json: File.read("build/artifacts/languages/json/json.compiled.json"))
stream = runtime.tokenize('{"a": [1, true]}')
stream.tokens.each { |token| puts "#{token.role}: #{token.offset},#{token.length}" }

runtime.render_html('{"a": 1}', theme_json: theme)
presentation = runtime.present('{"a": 1}', theme_json: theme, vocabulary_json: vocabulary)
presentation.spans.first.style.foreground
runtime.render_latex('{"a": 1}', theme_json: theme, vocabulary_json: vocabulary)
runtime.render_pdf('{"a": 1}', theme_json: theme, vocabulary_json: vocabulary) # binary String
runtime.render_docx('{"a": 1}', theme_json: theme, vocabulary_json: vocabulary) # .docx bytes
tokens = runtime.semantic_tokens('{"a": 1}', encoding: "utf-16")
tokens.legend.type_name(tokens.data[0].to_i)
tree = runtime.cst('{"a": 1}')
tree.root_node.kind
tree.text('{"a": 1}', tree.root)
format = runtime.format('{"a":1}', model_json: File.read("build/artifacts/formatting/json.smlf.json"))
format.formatted
stream = runtime.semantic_stream('{"a": 1}')
stream.tokens.map(&:role)
stream.provenance.engine_name
```

Classes: `Semalume::Runtime`, `Semalume::Token`, `Semalume::TokenStream`, and
`SemalumeNative::Runtime` (the stateful native class caching loaded artifacts).
Runtime results are typed objects (no hash key access): `Semalume::SemanticStream`
(`source` → `SourceIdentity`, `provenance` → `Provenance`, `tokens`, `diagnostics`
→ `StreamDiagnostic`, `id`), `Semalume::SemanticTokens` / `Semalume::EditorTokens`
(`encoding`, `legend` → `TokenLegend` with `type_name`/`modifier_names`, `result_id`,
`data`), `Semalume::FormatResult` (`edits` → `FormatEdit`, `formatted`, `changed?`),
`Semalume::Cst` (`root`/`root_node` index and node, `nodes` → `CstNode` with `leaf?`/`recovery?`/
`trivia?`/`range`, `node(index)`, `node_by_id(id)`, `children_of`, `text(input, node)`, `complete?`), and
`Semalume::Presentation` (`theme` → `ThemeRef`, `profile`, `media`, `spans` →
`PresentationSpan` with `style` → `PresentationStyle`). The raw `*_json` methods
remain available for callers that need the canonical JSON payload.

## Highlighting facade

`Semalume::Catalog` resolves languages (id, alias, filename glob, MIME type) and
themes from a compiled data directory (`build/artifacts` layout), loads embedded
language closures, loads optional sibling `<id>.compiled.json` compiled plans,
caches runtimes, and renders scoped theme CSS:

```ruby
catalog = Semalume::Catalog.new(data_dir: "build/artifacts")
catalog.resolve_language("rb")         # => "ruby"
stream = catalog.tokenize("ruby", "puts 1")
css = catalog.css(theme: "github", scope: "sourcecode")
```

## Data cache, collections, and lockfiles

Compiled data (languages, themes, formatting packages, and the shared vocabulary) is
distributed through a content-addressed cache shared by all Semalume runtimes.

Cache root resolution order: `$SEMALUME_CACHE` → `$XDG_CACHE_HOME/semalume` →
`~/.cache/semalume`. Layout:

```
<cache>/
  index.json                        # kind: semalume.cache-index, schema_version 1.0.0
  objects/sha256/<hex>/<name>       # immutable blobs; <hex> = sha256 of exact file bytes
  languages/<id>/<id>.package.json
  languages/<id>/<id>.parg.json
  languages/<id>/<id>.smls.json
  languages/<id>/<id>.compiled.json   # optional compiled plan role
  themes/<id>.smlt.json
  formatting/<id>.smlf.json
  vocabulary.json
```

Writes are atomic (temp file + rename) and guarded by a `<cache>/.lock` flock. `verify`
recomputes every blob's byte sha256 and every artifact's canonical checksum; stale or
tampered artifacts are rejected and never used. Language artifacts may carry an optional
`compiled` file role (`<id>.compiled.json`, canonical `semalume.compiled-plan`); when
present its blob digest, plan checksum, schema/format version, language membership and
artifact provenance are verified, and the resolved path is exposed as
`ResolvedArtifact#compiled_path`. Legacy bundles/registries without the role remain valid.

### `semalume data` CLI

```sh
semalume data install json --bundle path/to/bundle          # offline-capable local bundle
semalume data install theme:github --registry https://www.semalume.org/data/index.json
semalume data install json --registry URL --version 1.0.0
semalume data lock --collection semalume.collection.json --bundle path/to/bundle --out semalume.lock.json
semalume data fetch --collection semalume.collection.json --lockfile semalume.lock.json --registry URL
semalume data fetch --collection semalume.collection.json --lockfile semalume.lock.json --offline
semalume data list
semalume data verify
semalume data update --registry URL
semalume data remove theme:github
semalume data gc
```

The default registry is `https://www.semalume.org/data/index.json` (override with
`SEMALUME_REGISTRY` or `--registry`; `file://` URLs and local paths are accepted). Offline
mode performs no network access and reports missing artifacts with their id/version and the
suggested command (e.g. `run semalume data install express`). Only `Semalume::DataManager`
(the `semalume data` CLI) downloads; the core runtime and `Catalog` never touch the network.

### Collections and lockfiles

A `semalume.collection` names languages, themes, and formatting packages with semver
constraints (`*`, exact, `>= <= > < = !=`, comma conjunction, `^`, `~`), optional `aliases`,
and `include_embedded` (default `true`, pulling in the transitive embedded-language closure).
Resolving against a bundle, registry, or cache index picks the highest satisfying version and
pins exact versions + checksums in `semalume.lock` (entries sorted by `(kind, id)`):

```ruby
collection = Semalume::Collection.load("semalume.collection.json")
bundle = Semalume::Bundle.load("path/to/bundle")        # or: Semalume::Bundle.load(bundle_dir)
resolution = collection.resolve(bundle.candidates)
lock = collection.to_lock(resolution,
                          bundle_version: bundle.bundle_version,
                          vocabulary_version: bundle.vocabulary_version)
lock.write("semalume.lock.json")

# Verification reports deterministic mismatch ordering.
lock = Semalume::Lockfile.load("semalume.lock.json")
collection.verify_lock(lock, resolution)

# Resolve and verify against the shared cache (no network).
cache = Semalume::Cache.new                     # or Semalume::Cache.new(cache_root)
resolved = cache.resolve_collection(collection, lockfile: lock)
resolved.artifact("language", "json").grammar_path
```

`Semalume::Registry.from_json(text, base_url: registry_base)` parses a `semalume.registry`
index; `registry.candidates` feeds the same `collection.resolve` call. Manifests reject
`runtime_compat`, vocabulary, and schema-major mismatches with diagnostics naming both
versions.

### Metanorma flavor integration

Flavors preload their collection into the shared cache (for example in a build step):

```sh
semalume data fetch --collection metanorma-default.collection.json --lockfile semalume.lock.json
```

then load a catalog offline in the document renderer — no Metanorma gem dependency is
required:

```ruby
catalog = Semalume::Catalog.from_collection(
  "metanorma-default.collection.json",
  lockfile: "semalume.lock.json"                 # cache_root/cache optional
)
# Equivalent: Semalume::Catalog.new(collection:, lockfile:, cache_root: ...)

catalog.resolve_language("rb")                   # => "ruby"
catalog.tokenize("json", '{"a": 1}')             # resolves and caches the runtime
catalog.theme_json("github")                     # verified theme from the cache
catalog.css(theme: "github", scope: "sourcecode")
catalog.formatting_json("json")
```

Catalog lookup order is: explicit `data_dir`/path (the `data_dir:` keyword or
`SEMALUME_DATA`) → collection + lockfile resolved against the shared cache → bundled gem
data. Missing artifacts raise `Semalume::DataMissingError` naming the id/version and the
suggested command (`semalume data install <id>` / `semalume data fetch --collection ...`).

## Model DSL sources

Sources are authored in Semalume DSLs; JSON packages are build outputs:

| Source | Root keyword | Package | Kind |
| --- | --- | --- | --- |
| `*.parg` | PARG grammar | `*.parg.json` | PARG envelope |
| `*.smls` | `semalume_semantics "1.0" language <id> { … }` | `*.smls.json` | `semalume.semantics` |
| `*.smlt` | `semalume_theme "<id>" { … }` | `*.smlt.json` | `semalume.theme` |
| `*.smlf` | `semalume_formatting "<id>" { … }` | `*.smlf.json` | `semalume.formatting` |

A derived (document-style flavor) theme is a `.slt` source that starts with
`extends "<base-theme-id>"` and overrides named styles, selectors, modifiers, or media settings.
It compiles to a complete resolved `semalume.theme` package with `extends` recorded.

## Compiler CLI

```sh
exe/semalume compile path/to/lang.smls --vocabulary grammars/vocabulary/semalume-vocabulary.json -o lang.smls.json
exe/semalume compile path/to/theme.slt --vocabulary grammars/vocabulary/semalume-vocabulary.json -o theme.smlt.json
exe/semalume lint path/to/lang.smls --vocabulary grammars/vocabulary/semalume-vocabulary.json
exe/semalume validate lang.smls.json --vocabulary grammars/vocabulary/semalume-vocabulary.json
exe/semalume validate languages/json --vocabulary grammars/vocabulary/semalume-vocabulary.json --build-dir build/artifacts/languages
exe/semalume validate --classification build/artifacts/languages/json/json.smls.json \
  --grammar build/artifacts/languages/json/json.parg.json --vocabulary grammars/vocabulary/semalume-vocabulary.json
exe/semalume build --roots .
```

`semalume validate` accepts a compiled package (`.smls.json`, `.smlt.json`, `.smlf.json`), a
language directory (manifest contract/provenance, DSL source hashes, `grammar_source` pin,
compiled packages in the build tree, semantic-lint package, corpus invariants; via positional
`<dir>` or `--language-dir DIR`), a whole languages tree (`--languages-dir DIR`, validated in
one process), an artifact pair (`--classification C --grammar G`), and the
optional `--theme T` / `--lint L` package checks. It matches `semalume-rs validate` (same modes,
diagnostic codes and messages).

`semalume build` compiles all language, theme, and formatting DSL sources under their source
directories into `build/artifacts/` (languages, themes, formatting). Grammar sources (`.parg`)
are compiled in-process by Parsanol; semantics sources reference `.parg` grammar sources, never
compiled JSON.

## Native extension

`ext/semalume_native` is a Magnus cdylib that builds against the `semalume-rs` crate via
`rb_sys` (`extconf.rb`). Release builds publish precompiled platform gems (Linux x86_64/aarch64
GNU and musl, macOS arm64/x86_64, Windows x64/arm64 UCRT) built with
`oxidize-rb/actions/cross-gem`; installing those requires no Rust toolchain. The `ruby`
platform source gem remains available and compiles on install.

Build the extension for local development with:

```sh
bundle exec rake compile
```

`gem build semalume.gemspec` packages the Ruby classes, CLI, bundled data, and the extension
sources (`spec.extensions`) for the source gem. The cross-gem workflows assemble the
per-platform gems under `lib/semalume/<ruby-abi>/semalume_native.<dlext>`.

## Ruby 4.1 and Ractors

Ruby >= 3.3 is supported; CI and release matrices cover 3.3, 3.4, 4.0, and 4.1 (GA
2026-12-25). Native gems for Ruby 4.1 are cross-built with
`oxidize-rb/actions/cross-gem` on the rake-compiler-dock 1.13.0 base, which carries the
Ruby 4.1.0 final cross rubies (`RUBY_CC_VERSION` set explicitly — rb_sys 0.9.130 pins
rake-compiler-dock 1.12.0, whose image has no Ruby 4.1). The build uses a vendored copy of
rb-sys's Docker image recipe (`.github/actions/rb-sys-dock-image/recipe`, pinned to rb-sys
`89f7dd96`) on the official 1.13.0 base images. The Windows mingw-ucrt gems include the
Ruby 4.1 build: magnus 0.9.5 carries `rb_len_t` for the 64-bit Windows ABI introduced in
Ruby 4.1. Cargo pins rb-sys to rev `abec4877`
for the Ruby 4.1 `rb_matchext_struct` header fix and the arm-linux lld fix, and enables
rb-sys's `stable-api-compiled-fallback` feature for the Ruby 4.1 stable-API surface.

The native extension and Ruby model stack (`Runtime`, `PargSource`/`Compiler`, `ModelDSL`,
`Builder`, validators, `Catalog`, data layer) are Ractor-safe: caches are Ractor-local,
shareable constants are deeply frozen, and Parsanol compile registries are made shareable at
load time. Ractor safety follows a Context architecture: global read-only content (compiled
data, registries, vocabulary) is shared, while context (runtimes, caches, parser state) is
not shared unless that is explicitly useful and safe. `Semalume::Catalog#shareable` applies
this split — it publishes a deep-frozen snapshot of the resolved catalog data that can be
passed to worker Ractors, while runtimes are built per Ractor:

```ruby
snapshot = Semalume::Catalog.new(data_dir: "build/artifacts").shareable
workers = 4.times.map do
  Ractor.new(snapshot) do |catalog|
    catalog.css(theme: "github", scope: "sourcecode")
  end
end
```

For one language at a time, `snapshot.artifact_set(name, theme:)` publishes a
`Semalume::ArtifactSet` — the deep-frozen compiled packages (global read-only content)
without the language registry — whose runtimes are likewise built per Ractor:

```ruby
set = snapshot.artifact_set("json", theme: "github")
Ractor.new(set) { |set| set.tokenize('{"a": 1}') }
```

`Semalume::ArtifactSet.publish(...)` builds the same global read-only set directly from
grammar/classification (plus optional theme/vocabulary) packages.

`Semalume::Context` encloses every piece of mutable operating state — the catalog, the
vocabulary cache, the PARG compile cache and the native runtimes — in an explicit per-Ractor
object. `Context.new(...)` is complete on its own and runs inside any Ractor with no setup
step; `Semalume.context` is the per-Ractor default used by the module-level facade
(`Semalume::Vocabulary.load(path, context:)`, `Semalume::PargSource.compile(path, context:)`),
so main-Ractor state never leaks into workers:

```ruby
ctx = Semalume::Context.new(data_dir: "build/artifacts")
ctx.catalog.tokenize("json", '{"a": 1}')
ctx.vocabulary(vocabulary_path)
ctx.compile_parg(grammar_path)

Ractor.new(data_dir) { |dir| Semalume::Context.new(data_dir: dir).catalog.tokenize("json", "{}") }
```

Global read-only content is shared separately, never through a Context. `Semalume::Global`
publishes it under a name from the main Ractor (deep-frozen into a constant — the only state
non-main Ractors may read) and workers read it back by name; `Catalog::Shareable` snapshots,
`ArtifactSet`s and `Vocabulary.publish(path)` are the publishable global objects:

```ruby
Semalume::Global.publish("docs", snapshot.artifact_set("json", theme: "github"))
Semalume::Global.publish("vocabulary", Semalume::Vocabulary.publish(vocabulary_path))

Ractor.new { Semalume::Global.fetch("docs").tokenize('{"a": 1}') }
```

A `Context` may also wrap one of those shareable objects (`Context.new(artifact_set)`) to
expose the read-only services (`tokenize`, `runtime`, `css`, `theme_json`, `vocabulary_json`)
alongside its owned state. When a single mutable catalog must serve many workers, keep it in
the main Ractor as a service and dispatch tokenize/format requests through a Ractor queue;
mutable catalogs, caches and data-layer clients are context and are never shared. The
`semalume` CLI uses Ruby's OptionParser and is intended for the main Ractor.
Run the Ractor specs with:

```sh
ruby -Ilib spec/semalume_ractor_spec.rb
```

Each workload runs in its own Ractor. Parallel Ractor execution is exercised on Ruby >= 4.0
(gating legs); on Ruby 3.4 the workloads run one Ractor at a time to avoid CRuby's
parallel-Ractor VM use-after-free (Ruby bugs #22075, #20934).

## Compatibility rubric

Load-time global monkeypatches are forbidden unless Parsanol exposes no explicit
option/configuration for the behaviour. When a compatibility patch is unavoidable it must be
version/constant-gated (`const_defined?` checks), live in the compile-only
`Semalume::PargSource` adapter so highlighting-only load (`require "semalume"`, `Runtime`,
`Catalog`) never requires Parsanol or applies a patch, cite the upstream issue that introduced
the incompatible check, and keep compiled artifacts byte-identical. The current patches
(duplicate-capture lint suppression, state-schema header leniency, Ractor shareability of
compile registries) are documented on `Semalume::PargSource.apply_parsanol_compat!` and are
loaded lazily when `PargSource` is first referenced on a compile path; a load-isolation spec
in `spec/semalume_compiler_spec.rb` asserts the highlighting-only path stays patch-free.

## Runtime surface tiers

`Semalume::Runtime` binds every engine surface the Ruby platform ships, in both a typed and a
raw-JSON form with identical inputs across runtimes: `tokenize`/`tokenize_json`,
`tokenize_batch`/`tokenize_batch_json`, `precompile`, `semantic_stream`/`semantic_stream_json`,
`semantic_tokens`/`semantic_tokens_json`, `editor_tokens`/`editor_tokens_json`, `format`/`format_json`,
`cst`/`cst_json`, `render_html`, `render_ansi`, `render_latex`, `render_pdf`, `render_docx`,
`render_docx_xml`, `present_json`, and `Runtime.render_css`. The typed wrappers (`TokenStream`,
`SemanticStream`, `FormatResult`, `Cst`, ...) are thin readers over the canonical JSON payloads.

Incremental reparse, the workspace semantic index (symbols, definitions/references, rename,
SCIP/LSIF export), and the LSP/MCP/SMP servers are engine-tier capabilities: they live only in
the `semalume-rs` binary and library and are not bound into the Ruby/TS/Py runtimes. Callers
that need them shell out to `semalume-rs` (`index`, `lsp`, `mcp`, `smp`) or link the Rust crate.

## Compiler API

The compiler side exposes `Semalume::Parser`, `Semalume::Compiler`, `Semalume::PargSource`,
`Semalume::ModelDSL`, `Semalume::Builder`, `Semalume::ArtifactValidator`, `Semalume::Vocabulary`,
`Semalume::CanonicalJSON`, and `Semalume::Diagnostic` (all autoloaded from `lib/semalume.rb`).

The data distribution layer adds `Semalume::Cache`, `Semalume::DataManager`,
`Semalume::Collection`, `Semalume::Lockfile`, `Semalume::Bundle`, `Semalume::Registry`,
`Semalume::Semver`, and `Semalume::ArtifactVerify` (also autoloaded).

## Release verification and provenance

Every GitHub release publishes the precompiled platform gems, the source gem,
`SHA256SUMS`, and an SPDX SBOM when the dependency graph is available, and
attests each of them with GitHub artifact attestations (Sigstore bundle, SLSA
build provenance predicate `https://slsa.dev/provenance/v1`). Gems are pushed
to RubyGems with Trusted Publishing (OIDC). Verify a download before
installing:

```sh
sha256sum -c SHA256SUMS --ignore-missing
gh attestation verify semalume-<version>-x86_64-linux-gnu.gem --repo semalume/semalume-ruby
gh attestation verify SHA256SUMS --repo semalume/semalume-ruby
```

Native gems are cross-compiled in the rb-sys-dock container with Rust pinned
to 1.100.1 and `SOURCE_DATE_EPOCH=0`; RubyGems package metadata timestamps
mean the gems are not yet verified bit-reproducible. The data bundle bundled
into the source gem is built by the attested canonical data build in
`semalume/grammars` and verified by `install-data-artifact.sh`. See
`semalume/.github/PROVENANCE.md` for the organization policy, the release
provenance gate, and the documented limitations.
