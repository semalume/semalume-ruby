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
stream = runtime.tokenize('{"a": [1, true]}')
stream.tokens.each { |token| puts "#{token.role}: #{token.offset},#{token.length}" }

runtime.render_html('{"a": 1}', theme_json: theme)
runtime.present_json('{"a": 1}', theme_json: theme, vocabulary_json: vocabulary)
runtime.render_latex('{"a": 1}', theme_json: theme, vocabulary_json: vocabulary)
runtime.render_pdf('{"a": 1}', theme_json: theme, vocabulary_json: vocabulary) # binary String
runtime.render_docx('{"a": 1}', theme_json: theme, vocabulary_json: vocabulary) # .docx bytes
runtime.semantic_tokens('{"a": 1}', encoding: "utf-16")
runtime.cst('{"a": 1}')
runtime.format('{"a":1}', model_json: File.read("build/artifacts/formatting/json.smlf.json"))
```

Classes: `Semalume::Runtime`, `Semalume::Token`, `Semalume::TokenStream`, and
`SemalumeNative::Runtime` (the stateful native class caching loaded artifacts).

## Highlighting facade

`Semalume::Catalog` resolves languages (id, alias, filename glob, MIME type) and
themes from a compiled data directory (`build/artifacts` layout), loads embedded
language closures, caches runtimes, and renders scoped theme CSS:

```ruby
catalog = Semalume::Catalog.new(data_dir: "build/artifacts")
catalog.resolve_language("rb")         # => "ruby"
stream = catalog.tokenize("ruby", "puts 1")
css = catalog.css(theme: "github", scope: "sourcecode")
```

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
exe/semalume build --roots .
```

`semalume build` compiles all language, theme, and formatting DSL sources under their source
directories into `build/artifacts/` (languages, themes, formatting). Grammar sources (`.parg`)
are compiled in-process by Parsanol; semantics sources reference `.parg` grammar sources, never
compiled JSON.

## Native extension

`ext/semalume_native` is a Magnus cdylib that builds against the sibling `semalume-rs` crate via
`rb_sys` (`extconf.rb`). Build the extension for local development with:

```sh
cd ext/semalume_native && cargo build --offline
cp target/debug/libsemalume_native.dylib ../../lib/semalume_native.bundle
```

`gem build semalume.gemspec` packages the Ruby classes, CLI, and the extension sources
(`spec.extensions`) for release builds.

## Compiler API

The compiler side exposes `Semalume::Parser`, `Semalume::Compiler`, `Semalume::PargSource`,
`Semalume::ModelDSL`, `Semalume::Builder`, `Semalume::ArtifactValidator`, `Semalume::Vocabulary`,
`Semalume::CanonicalJSON`, and `Semalume::Diagnostic` (all autoloaded from `lib/semalume.rb`).
