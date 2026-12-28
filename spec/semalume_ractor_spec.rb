# frozen_string_literal: true

# Ractor safety specs for the semalume_native extension and the Ruby model
# compiler/builder stack.
# Runs with `ruby -Ilib spec/semalume_ractor_spec.rb` after building the
# native extension (e.g. `bundle exec rake compile`).
#
# Builds self-contained grammar/classification/theme fixtures so the spec
# does not depend on a compiled data directory.

require "digest"
require "fileutils"
require "json"
require "stringio"
require "tmpdir"

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "semalume"

FAILURES = []

def spec(name)
  yield
  puts "ok - #{name}"
rescue StandardError => e
  puts "FAIL - #{name}: #{e.class}: #{e.message}"
  puts e.backtrace.first(4).join("\n")
  FAILURES << name
end

def check(condition, message)
  raise message unless condition
end

module SemalumeRactorSpec
  module_function

  def demo_fixture
    {
      id: "demo",
      grammar_source: <<~PARG,
        grammar SpecDemo version "1.0.0" {
          ident = ( 1*( %x61-7A ) ) as ident
          number = ( 1*( %x30-39 ) ) as number
          eq = ( "=" ) as eq
          stmt = ident eq number
          entry main: stmt
          test main { accept "abc=123" }
        }
      PARG
      semantics_source: <<~SEMALUME,
        semalume_semantics "1.0" language demo {
          grammar "demo.parg" entry "main"
          rule ident -> scope entity.name.variable
          rule number -> scope number.integer
          rule eq -> scope operator
        }
      SEMALUME
      input: "abc=123"
    }
  end

  def other_fixture
    {
      id: "other",
      grammar_source: <<~PARG,
        grammar SpecOther version "1.0.0" {
          word = ( 1*( %x61-7A ) ) as word
          colon = ( ":" ) as colon
          number = ( 1*( %x30-39 ) ) as number
          stmt = word colon number
          entry main: stmt
          test main { accept "hello:42" }
        }
      PARG
      semantics_source: <<~SEMALUME,
        semalume_semantics "1.0" language other {
          grammar "other.parg" entry "main"
          rule word -> scope keyword
          rule colon -> scope punctuation
          rule number -> scope number.integer
        }
      SEMALUME
      input: "hello:42"
    }
  end

  def theme_source(name)
    <<~SMLT
      semalume_theme "#{name}" {
        name "#{name}"
        version "1.0.0"
        vocabulary_version "1.0.0"
        palette {
          entry "fg" "#ffffff"
          entry "bg" "#000000"
        }
        base {
          foreground "#ffffff"
          background "#000000"
        }
        selector "entity.name.variable" {
          foreground "#ff0000"
        }
        selector "keyword" {
          foreground "#0000ff"
        }
        selector "punctuation" {
          foreground "#00ff00"
        }
        media {
          html {
            class_prefix "sl-"
          }
          print {
            inherit "html"
          }
          ansi {
            default_mode "truecolor"
            modes "16" "256" "truecolor"
          }
        }
        provenance {
          attribution "ractor spec fixture"
          extracted_at "2026-12-21"
          extraction "spec/semalume_ractor_spec.rb"
          license "MIT"
          pygments_notice false
          upstream "spec"
          upstream_version "1.0.0"
        }
      }
    SMLT
  end

  def derived_theme_source(name, base)
    <<~SMLT
      semalume_theme "#{name}" {
        extends "#{base}"
        name "#{name}"
        version "1.0.0"
      }
    SMLT
  end

  def formatting_source
    <<~'SMLF'
      semalume_formatting "demo" {
        option indent_width 2
        option line_width 80
        option line_ending "lf"
        option final_newline true
        option max_blank_lines 1
        pair "(" ")"
        separator ","
        space_after ","
        no_space_before ","
        no_space_after "("
        on_type_trigger "\n"
      }
    SMLF
  end

  def sha256_file(path)
    "sha256:#{Digest::SHA256.hexdigest(File.binread(path))}"
  end

  def build_fixture(config)
    id = config.fetch(:id)
    vocabulary_path = File.expand_path("../../grammars/vocabulary/semalume-vocabulary.json", __dir__)
    raise "vocabulary not found: #{vocabulary_path}" unless File.file?(vocabulary_path)

    Dir.mktmpdir do |dir|
      grammar_path = File.join(dir, "#{id}.parg")
      File.write(grammar_path, config.fetch(:grammar_source))
      grammar = Semalume::PargSource.compile(grammar_path)
      grammar_json = Semalume::CanonicalJSON.pretty(grammar.envelope)

      semantics_path = File.join(dir, "#{id}.smls")
      File.write(semantics_path, config.fetch(:semantics_source))
      result = Semalume::Compiler.compile(semantics_path, vocabulary_path: vocabulary_path)
      raise "classification compile failed: #{result.diagnostics.map(&:to_s)}" unless result.ok

      classification_json = Semalume::CanonicalJSON.pretty(result.artifact)

      theme_path = File.join(dir, "#{id}.slt")
      File.write(theme_path, theme_source(id))
      theme = Semalume::ModelDSL.compile_theme(
        File.read(theme_path),
        vocabulary: Semalume::Vocabulary.load(vocabulary_path),
        source_path: theme_path
      )
      theme_json = Semalume::CanonicalJSON.pretty(theme)
      vocabulary_json = File.read(vocabulary_path)

      args = [grammar_json, classification_json, theme_json, vocabulary_json].map do |text|
        Ractor.make_shareable(text.dup)
      end
      [args, Ractor.make_shareable(config.fetch(:input).dup)]
    end
  end

  # ------------------------------------------------------------------
  # Job payloads (all deterministic, path-free summaries)
  # ------------------------------------------------------------------

  def runtime_summary(grammar_json, classification_json, theme_json, vocabulary_json, input)
    runtime = Semalume::Runtime.new(grammar_json: grammar_json,
                                    classification_json: classification_json)
    stream = runtime.tokenize(input)
    format = runtime.format(input)
    format_range = runtime.format(input, mode: "range", start: 0, range_end: input.bytesize)
    format_on_type = runtime.format(input, mode: "on-type", offset: input.bytesize, typed: " ")
    present = runtime.present(input, theme_json: theme_json, vocabulary_json: vocabulary_json)
    semantic_stream = runtime.semantic_stream(input)
    semantic_tokens = runtime.semantic_tokens(input)
    editor_tokens = runtime.editor_tokens(input)
    cst = runtime.cst(input)
    {
      roles: stream.tokens.map(&:role),
      reconstructs: stream.reconstructs?(input),
      tokenize_json_language: JSON.parse(runtime.tokenize_json(input))["language"],
      semantic_stream_json_kind: JSON.parse(runtime.semantic_stream_json(input))["kind"],
      semantic_stream_kind: semantic_stream.kind,
      semantic_stream_reconstructs: semantic_stream.reconstructs?(input),
      semantic_tokens_kind: semantic_tokens.kind,
      semantic_tokens_json_kind: JSON.parse(runtime.semantic_tokens_json(input))["kind"],
      semantic_tokens_encoding: semantic_tokens.encoding,
      semantic_tokens_data_length: semantic_tokens.data.length,
      editor_tokens_kind: editor_tokens.kind,
      editor_tokens_json_kind: JSON.parse(runtime.editor_tokens_json(input))["kind"],
      editor_tokens_data_length: editor_tokens.data.length,
      present_kind: present.kind,
      present_json_kind: JSON.parse(runtime.present_json(input, theme_json: theme_json,
                                                        vocabulary_json: vocabulary_json))["kind"],
      present_span_texts: present.spans.map(&:text),
      present_span_roles: present.spans.map(&:role),
      html: runtime.render_html(input, theme_json: theme_json),
      css: Semalume::Runtime.render_css(theme_json: theme_json, vocabulary_json: vocabulary_json),
      ansi: runtime.render_ansi(input, theme_json: theme_json, vocabulary_json: vocabulary_json),
      latex: runtime.render_latex(input, theme_json: theme_json, vocabulary_json: vocabulary_json),
      pdf_magic: runtime.render_pdf(input, theme_json: theme_json, vocabulary_json: vocabulary_json)[0, 5],
      pdf_digest: Digest::SHA256.hexdigest(runtime.render_pdf(input, theme_json: theme_json,
                                                             vocabulary_json: vocabulary_json)),
      docx_magic: runtime.render_docx(input, theme_json: theme_json, vocabulary_json: vocabulary_json)[0, 2],
      docx_digest: Digest::SHA256.hexdigest(runtime.render_docx(input, theme_json: theme_json,
                                                               vocabulary_json: vocabulary_json)),
      docx_xml: runtime.render_docx_xml(input, theme_json: theme_json, vocabulary_json: vocabulary_json),
      cst_complete: cst.complete?,
      cst_node_count: cst.nodes.length,
      cst_json_kind: JSON.parse(runtime.cst_json(input))["kind"],
      format_kind: format.kind,
      format_json_kind: JSON.parse(runtime.format_json(input))["kind"],
      format_formatted: format.formatted,
      format_range_kind: format_range.kind,
      format_range_formatted: format_range.formatted,
      format_on_type_kind: format_on_type.kind,
      format_on_type_formatted: format_on_type.formatted
    }
  end

  def native_module_summary(grammar_json, classification_json, theme_json, vocabulary_json, input)
    token = SemalumeNative.tokenize_json(grammar_json, classification_json, nil, nil, input)
    html = SemalumeNative.render_html(grammar_json, classification_json, nil, nil, input, theme_json)
    css = SemalumeNative.render_css(theme_json, vocabulary_json, nil)
    ansi = SemalumeNative.render_ansi(grammar_json, classification_json, nil, nil, input,
                                      theme_json, vocabulary_json, "truecolor", nil)
    direct = SemalumeNative::Runtime.new(grammar_json, classification_json, nil, nil, nil)
    direct_outputs = [
      direct.tokenize_json(input, nil),
      direct.semantic_stream_json(input, nil),
      direct.render_html(input, theme_json, nil),
      direct.render_ansi(input, theme_json, vocabulary_json, "truecolor", nil, nil),
      direct.present_json(input, theme_json, vocabulary_json, nil, nil),
      direct.render_latex(input, theme_json, vocabulary_json, nil, nil),
      direct.render_pdf(input, theme_json, vocabulary_json, nil, nil),
      direct.render_docx(input, theme_json, vocabulary_json, nil, nil),
      direct.render_docx_xml(input, theme_json, vocabulary_json, nil, nil),
      direct.semantic_tokens_json(input, "utf-16", nil),
      direct.editor_tokens_json(input, "utf-16", nil),
      direct.format_json(input, nil, "full", nil, nil, nil, nil, nil),
      direct.cst_json(input, nil)
    ]
    {
      token: token,
      html: html,
      css: css,
      ansi: ansi,
      direct_digests: direct_outputs.map { |value| Digest::SHA256.hexdigest(value) }
    }
  end

  def compiler_summary(id, grammar_source, semantics_source, vocabulary_path)
    Dir.mktmpdir do |dir|
      grammar_path = File.join(dir, "#{id}.parg")
      File.write(grammar_path, grammar_source)
      semantics_path = File.join(dir, "#{id}.smls")
      File.write(semantics_path, semantics_source)

      cached = Semalume::PargSource.compile(grammar_path)
      again = Semalume::PargSource.compile(grammar_path)
      direct = Semalume::PargSource.new(grammar_path)
      result = Semalume::Compiler.compile(semantics_path, vocabulary_path: vocabulary_path)
      {
        parg_checksum: cached.checksum,
        parg_source_hash: cached.source_hash,
        parg_cache_identity: cached.equal?(again),
        parg_entries: cached.entries,
        parg_captures: cached.capture_names("main"),
        parg_metadata_matches_direct: cached.metadata_json == direct.metadata_json,
        parg_lint_meta_matches_direct: cached.lint_meta == direct.lint_meta,
        compiler_ok: result.ok,
        compiler_artifact: result.artifact,
        compiler_diagnostics: result.diagnostics.map(&:to_s)
      }
    end
  end

  def vocabulary_summary(vocabulary_path)
    first = Semalume::Vocabulary.load(vocabulary_path)
    second = Semalume::Vocabulary.load(vocabulary_path)
    {
      cache_identity: first.equal?(second),
      version: first.version,
      role_count: first.role_names.length,
      keyword_chain: first.role_chain("keyword"),
      keyword_lsp_type: first.lsp_type("keyword"),
      keyword_role: first.role?("keyword"),
      keyword_modifier: first.modifier?("not-a-modifier")
    }
  end

  def model_dsl_summary(vocabulary_path)
    Dir.mktmpdir do |dir|
      base_path = File.join(dir, "base.slt")
      File.write(base_path, theme_source("base"))
      derived_path = File.join(dir, "derived.slt")
      File.write(derived_path, derived_theme_source("derived", "base"))
      cycle_a = File.join(dir, "a.slt")
      File.write(cycle_a, derived_theme_source("a", "b"))
      cycle_b = File.join(dir, "b.slt")
      File.write(cycle_b, derived_theme_source("b", "a"))

      vocabulary = Semalume::Vocabulary.load(vocabulary_path)
      base_artifact = Semalume::ModelDSL.compile_theme(File.read(base_path),
                                                       vocabulary: vocabulary, source_path: base_path)
      derived_artifact = Semalume::ModelDSL.compile_theme(File.read(derived_path),
                                                          vocabulary: vocabulary, source_path: derived_path)
      cycle_message = begin
        Semalume::ModelDSL.compile_theme(File.read(cycle_a), vocabulary: vocabulary,
                                                                 source_path: cycle_a)
        ""
      rescue Semalume::ModelDSL::Error => e
        e.message
      end
      formatting = Semalume::ModelDSL.compile_formatting(formatting_source)
      emitted = Semalume::ModelDSL.formatting_to_dsl(formatting)
      recompiled = Semalume::ModelDSL.compile_formatting(emitted)
      {
        base_checksum: base_artifact["checksum"],
        base_id: base_artifact["id"],
        derived_checksum: derived_artifact["checksum"],
        derived_id: derived_artifact["id"],
        derived_base: derived_artifact["base"],
        cycle_detected: cycle_message.include?("theme extends cycle"),
        formatting_checksum: formatting["checksum"],
        formatting_language: formatting["language"],
        formatting_roundtrip: formatting == recompiled
      }
    end
  end

  def write_language_sources(root, vocabulary_path)
    _ = vocabulary_path
    lang_dir = File.join(root, "languages", "demo")
    FileUtils.mkdir_p(File.join(lang_dir, "corpus"))
    parg_path = File.join(lang_dir, "demo.parg")
    File.write(parg_path, <<~PARG)
      grammar SpecDemo version "1.0.0" edition 2 {
        ident = ( 1*( %x61-7A ) ) as ident
        number = ( 1*( %x30-39 ) ) as number
        eq = ( "=" ) as eq
        stmt = ident eq number
        entry main: stmt
        test main { accept "abc=123" }
      }
    PARG
    smls_path = File.join(lang_dir, "demo.smls")
    File.write(smls_path, <<~SEMALUME)
      semalume_semantics "1.0" language demo {
        grammar "demo.parg" entry "main"
        rule ident -> scope entity.name.variable
        rule number -> scope number.integer
      }
    SEMALUME
    manifest = {
      "kind" => "semalume.language",
      "schema_version" => "1.0.0",
      "id" => "demo",
      "title" => "Demo",
      "version" => "1.0.0",
      "entries" => [{ "name" => "main", "grammar_entry" => "main" }],
      "artifacts" => {
        "grammar" => { "path" => "demo.parg", "source_hash" => sha256_file(parg_path) },
        "semantics" => { "path" => "demo.smls", "source_hash" => sha256_file(smls_path) }
      },
      "service_model" => { "capabilities" => { "highlighting" => { "status" => "available" } } },
      "provenance" => {
        "upstream" => "rouge",
        "upstream_version" => "5.1.0",
        "upstream_class" => "Rouge::Lexers::Demo",
        "license" => ["MIT"],
        "pygments_notice" => true
      },
      "license" => ["MIT"],
      "corpus" => "corpus/corpus.json",
      "grammar_source" => {
        "repository" => "parsanol/grammars",
        "branch" => "main",
        "commit" => "0" * 40,
        "path" => "lite/grammars/demo.parg",
        "sha256" => sha256_file(parg_path)
      }
    }
    File.write(File.join(lang_dir, "manifest.json"), JSON.pretty_generate(manifest) + "\n")
    lang_dir
  end

  def write_language_corpus(lang_dir, checksums)
    corpus = {
      "kind" => "semalume.corpus",
      "schema_version" => "1.0.0",
      "language" => "demo",
      "artifacts" => {
        "grammar_checksum" => checksums["grammar_checksum"],
        "semantics_checksum" => checksums["semantics_checksum"]
      },
      "cases" => [{
        "name" => "stmt",
        "input" => "abc=123",
        "tokens" => [
          { "offset" => 0, "length" => 3, "role" => "entity.name.variable", "modifiers" => [] },
          { "offset" => 3, "length" => 1, "role" => "punctuation", "modifiers" => [] },
          { "offset" => 4, "length" => 3, "role" => "number.integer", "modifiers" => [] }
        ]
      }]
    }
    File.write(File.join(lang_dir, "corpus", "corpus.json"), JSON.pretty_generate(corpus) + "\n")
  end

  def build_language_fixture(root, vocabulary_path, out_dir: nil)
    lang_dir = write_language_sources(root, vocabulary_path)
    build_dir = out_dir || File.join(root, "build", "artifacts", "languages")
    results = Semalume::Builder.build_languages(
      languages_dir: File.join(root, "languages"),
      out_dir: build_dir,
      vocabulary_path: vocabulary_path
    )
    write_language_corpus(lang_dir, results.fetch("demo"))
    [lang_dir, build_dir]
  end

  def write_theme_sources(root)
    themes = File.join(root, "themes")
    FileUtils.mkdir_p(themes)
    File.write(File.join(themes, "base.slt"), theme_source("base"))
    File.write(File.join(themes, "derived.slt"), derived_theme_source("derived", "base"))
    themes
  end

  def write_formatting_sources(root)
    dir = File.join(root, "formatting")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "demo.smlf"), formatting_source)
    dir
  end

  def builder_summary(vocabulary_path)
    Dir.mktmpdir do |root|
      write_language_sources(root, vocabulary_path)
      languages_out = File.join(root, "out", "languages")
      languages = Semalume::Builder.build_languages(
        languages_dir: File.join(root, "languages"),
        out_dir: languages_out,
        vocabulary_path: vocabulary_path
      )
      write_theme_sources(root)
      themes = Semalume::Builder.build_themes(
        themes_dir: root,
        out_dir: File.join(root, "out", "themes"),
        vocabulary_path: vocabulary_path
      )
      formatting_dir = write_formatting_sources(root)
      formatting = Semalume::Builder.build_formatting(
        formatting_dir: formatting_dir,
        out_dir: File.join(root, "out", "formatting")
      )
      { languages: languages, themes: themes, formatting: formatting }
    end
  end

  def validators_summary(vocabulary_path)
    Dir.mktmpdir do |root|
      lang_dir, build_dir = build_language_fixture(root, vocabulary_path)
      language_result = Semalume::LanguageValidator.new(
        lang_dir, vocabulary_path: vocabulary_path, build_dir: build_dir
      ).validate
      artifact_result = Semalume::ArtifactValidator.new(
        File.join(build_dir, "demo", "demo.smls.json"),
        vocabulary_path: vocabulary_path, source_dir: lang_dir
      ).validate

      rules = [{
        "code" => "demo-001",
        "severity" => "error",
        "kind" => "duplicate-declaration",
        "normalize" => "unquoted",
        "declarations" => [{ "capture" => "ident" }]
      }]
      lint = {
        "kind" => "semalume.semantic-lint",
        "schema_version" => "1.0.0",
        "language" => "demo",
        "rules" => rules
      }
      lint["checksum"] = Semalume::CanonicalJSON.checksum(lint)
      lint_path = File.join(root, "demo.smll.json")
      File.write(lint_path, JSON.pretty_generate(lint) + "\n")
      lint_result = Semalume::SemanticLintValidator.new(lint_path, language: "demo").validate

      {
        language_ok: language_result.ok,
        language_errors: language_result.errors.map(&:to_s),
        language_warnings: language_result.warnings.map(&:to_s),
        artifact_ok: artifact_result.ok,
        artifact_errors: artifact_result.errors.map(&:to_s),
        lint_ok: lint_result.ok,
        lint_errors: lint_result.errors.map(&:to_s)
      }
    end
  end

  def with_catalog_fixture(vocabulary_path, root: nil)
    return Dir.mktmpdir { |tmp| with_catalog_fixture(vocabulary_path, root: tmp) { |catalog| yield catalog } } if root.nil?

    _lang_dir, _build_dir = build_language_fixture(root, vocabulary_path,
                                                  out_dir: File.join(root, "languages"))
    write_theme_sources(root)
    Semalume::Builder.build_themes(themes_dir: root, out_dir: root, vocabulary_path: vocabulary_path)
    formatting_dir = write_formatting_sources(root)
    Semalume::Builder.build_formatting(formatting_dir: formatting_dir, out_dir: formatting_dir)
    FileUtils.cp(vocabulary_path, File.join(root, "vocabulary.json"))
    yield Semalume::Catalog.new(data_dir: root)
  end

  def catalog_summary(vocabulary_path)
    with_catalog_fixture(vocabulary_path) do |catalog|
      stream = catalog.tokenize("demo", "abc=123")
      runtime = catalog.runtime("demo")
      format_result = runtime.format("abc=123")
      {
        language_ids: catalog.language_ids,
        roles: stream.tokens.map(&:role),
        reconstructs: stream.reconstructs?("abc=123"),
        cached_runtime: catalog.runtime("demo").equal?(runtime),
        css_has_prefix: catalog.css(theme: "base").include?(".sl-"),
        theme_kind: JSON.parse(catalog.theme_json("base"))["kind"],
        formatting_kind: JSON.parse(catalog.formatting_json("demo"))["kind"],
        format_kind: format_result.kind,
        format_formatted: format_result.formatted,
        cst_complete: runtime.cst("abc=123").complete?
      }
    end
  end

  def catalog_snapshot(vocabulary_path)
    # The snapshot keeps paths into its data directory, so the fixture root
    # must outlive the builder block; register one-shot cleanup for it.
    root = Dir.mktmpdir
    at_exit { FileUtils.remove_entry(root) if File.directory?(root) }
    with_catalog_fixture(vocabulary_path, root: root, &:shareable)
  end

  def context_fixture_directory(vocabulary_path)
    root = Dir.mktmpdir
    at_exit { FileUtils.remove_entry(root) if File.directory?(root) }
    with_catalog_fixture(vocabulary_path, root: root) { |catalog| catalog }
    root
  end

  # Public API inside a worker with no setup/publish step: the per-Ractor
  # default Context owns the catalog, vocabulary cache, PARG cache and
  # runtimes; main-Ractor context state must not leak in.
  def context_enclosure_summary(data_dir, vocabulary_path, parg_path, foreign_context_id)
    context = Semalume::Context.new(data_dir: data_dir)
    catalog = context.catalog
    stream = catalog.tokenize("demo", "abc=123")
    vocabulary = Semalume::Vocabulary.load(vocabulary_path, context: context)
    compiled = Semalume::PargSource.compile(parg_path, context: context)
    default = Semalume.context
    shared = Semalume::Global.fetch("spec_artifact_set")
    {
      default_context_created: !default.equal?(context),
      foreign_context_leak: default.object_id == foreign_context_id,
      context_reused: context.catalog.equal?(catalog),
      vocabulary_cached: context.vocabulary(vocabulary_path).equal?(vocabulary),
      parg_cached: context.compile_parg(parg_path).equal?(compiled),
      language_ids: catalog.language_ids,
      roles: stream.tokens.map(&:role),
      reconstructs: stream.reconstructs?("abc=123"),
      cached_runtime: catalog.runtime("demo").equal?(catalog.runtime("demo")),
      vocabulary_role: vocabulary.role?("entity.name.variable"),
      envelope_grammar: compiled.envelope["grammar"],
      shared_artifact_roles: shared.tokenize("abc=123").tokens.map(&:role),
      facade_vocabulary_cached: Semalume::Vocabulary.load(vocabulary_path)
                                   .equal?(Semalume::Vocabulary.load(vocabulary_path))
    }
  end

  def artifact_set_summary(set)
    stream = set.tokenize("abc=123")
    runtime = set.runtime
    format_result = runtime.format("abc=123")
    {
      shareable: set.shareable?,
      language: set.language,
      roles: stream.tokens.map(&:role),
      reconstructs: stream.reconstructs?("abc=123"),
      cached_runtime: set.runtime.equal?(runtime),
      css_has_prefix: set.css(scope: "sourcecode").include?("sourcecode "),
      theme_present: !set.theme_json.nil?,
      vocabulary_present: !set.vocabulary_json.nil?,
      format_kind: format_result.kind,
      format_formatted: format_result.formatted,
      cst_complete: runtime.cst("abc=123").complete?
    }
  end

  def catalog_shareable_summary(snapshot)
    stream = snapshot.tokenize("demo", "abc=123")
    runtime = snapshot.runtime("demo")
    format_result = runtime.format("abc=123")
    {
      shareable: snapshot.shareable?,
      language_ids: snapshot.language_ids,
      resolved: snapshot.resolve_language("demo"),
      roles: stream.tokens.map(&:role),
      reconstructs: stream.reconstructs?("abc=123"),
      cached_runtime: snapshot.runtime("demo").equal?(runtime),
      css_has_prefix: snapshot.css(theme: "base").include?(".sl-"),
      theme_kind: JSON.parse(snapshot.theme_json("base"))["kind"],
      theme_file_resolved: JSON.parse(snapshot.theme_json("base.smlt.json"))["kind"],
      formatting_kind: JSON.parse(snapshot.formatting_json("demo"))["kind"],
      vocabulary_kind: JSON.parse(snapshot.vocabulary_json)["kind"],
      format_kind: format_result.kind,
      format_formatted: format_result.formatted,
      cst_complete: runtime.cst("abc=123").complete?
    }
  end

  def data_layer_summary
    Dir.mktmpdir do |root|
      collection = Semalume::Collection.from_json(JSON.generate({
        "kind" => "semalume.collection",
        "schema_version" => "1.0.0",
        "id" => "demo-collection",
        "version" => "1.0.0",
        "languages" => [{ "id" => "demo", "version" => ">=1.0.0" }]
      }))
      cache = Semalume::Cache.new(File.join(root, "cache"))
      {
        collection_id: collection.id,
        collection_languages: collection.languages.map(&:id),
        cache_empty: cache.artifacts.empty?,
        cache_index_kind: cache.index["kind"],
        semver: Semalume::Semver::Version.parse("1.2.3").to_s,
        artifact_spec: Semalume::DataSupport.parse_artifact_spec("theme:github"),
        install_command: Semalume::DataSupport.install_command("theme", "github")
      }
    end
  end

  # ------------------------------------------------------------------
  # Job dispatch
  # ------------------------------------------------------------------

  def run_job(job, args)
    case job
    when :runtime then runtime_summary(*args)
    when :native_module then native_module_summary(*args)
    when :compiler then compiler_summary(*args)
    when :vocabulary then vocabulary_summary(*args)
    when :model_dsl then model_dsl_summary(*args)
    when :builder then builder_summary(*args)
    when :validators then validators_summary(*args)
    when :catalog then catalog_summary(*args)
    when :catalog_shareable then catalog_shareable_summary(args.last)
    when :artifact_set then artifact_set_summary(args.last)
    when :context then context_enclosure_summary(*args)
    when :data_layer then data_layer_summary(*args)
    else raise ArgumentError, "unknown Ractor job: #{job.inspect}"
    end
  end

  def guarded_job(job, args)
    run_job(job, args)
  rescue Exception => error
    { error: "#{error.class}: #{error.message}",
      backtrace: Array(error.backtrace).first(5) }
  end

  def evaluate_jobs(jobs)
    jobs = jobs.map { |job, args| [job, Ractor.make_shareable(args)] }
    # CRuby 3.4 has a parallel-Ractor heap-use-after-free in VM call-info
    # lookup under GC pressure (Ruby bugs #22075, #20934); run the workloads
    # one Ractor at a time there while still exercising every Ractor job.
    concurrent = Gem::Version.new(RUBY_VERSION) >= Gem::Version.new("4.1")
    if defined?(Ractor::Port)
      if concurrent
        ports = Array.new(jobs.length) { Ractor::Port.new }
        jobs.zip(ports).each do |(job, args), port|
          Ractor.new(job, args, port) do |job_name, job_args, output|
            output.send(Ractor.make_shareable(SemalumeRactorSpec.guarded_job(job_name, job_args)))
          end
        end
        ports.map(&:receive)
      else
        jobs.map do |job, args|
          port = Ractor::Port.new
          Ractor.new(job, args, port) do |job_name, job_args, output|
            output.send(Ractor.make_shareable(SemalumeRactorSpec.guarded_job(job_name, job_args)))
          end
          port.receive
        end
      end
    elsif concurrent
      workers = jobs.map do |job, args|
        Ractor.new(job, args) do |job_name, job_args|
          Ractor.make_shareable(SemalumeRactorSpec.guarded_job(job_name, job_args))
        end
      end
      workers.map(&:take)
    else
      jobs.map do |job, args|
        worker = Ractor.new(job, args) do |job_name, job_args|
          Ractor.make_shareable(SemalumeRactorSpec.guarded_job(job_name, job_args))
        end
        worker.take
      end
    end
  end
  # Spawns every job as a live Ractor before awaiting any result, so the
  # workloads overlap on separate Ractor threads (unlike the serialized
  # fallback path in evaluate_jobs for CRuby 3.4).
  def concurrent_jobs(jobs)
    jobs = jobs.map { |job, args| [job, Ractor.make_shareable(args)] }
    ports = Array.new(jobs.length) { Ractor::Port.new }
    jobs.zip(ports).each do |(job, args), port|
      Ractor.new(job, args, port) do |job_name, job_args, output|
        output.send(Ractor.make_shareable(SemalumeRactorSpec.guarded_job(job_name, job_args)))
      end
    end
    ports.map(&:receive)
  end
end

demo_args, demo_input = SemalumeRactorSpec.build_fixture(SemalumeRactorSpec.demo_fixture)
other_args, other_input = SemalumeRactorSpec.build_fixture(SemalumeRactorSpec.other_fixture)
vocabulary_path = Ractor.make_shareable(
  File.expand_path("../../grammars/vocabulary/semalume-vocabulary.json", __dir__)
)
demo = SemalumeRactorSpec.demo_fixture
other = SemalumeRactorSpec.other_fixture

baselines = {
  runtime_demo: SemalumeRactorSpec.run_job(:runtime, [*demo_args, demo_input]),
  runtime_other: SemalumeRactorSpec.run_job(:runtime, [*other_args, other_input]),
  native_module: SemalumeRactorSpec.run_job(:native_module, [*demo_args, demo_input]),
  compiler_demo: SemalumeRactorSpec.run_job(:compiler, [demo[:id], demo[:grammar_source],
                                                         demo[:semantics_source], vocabulary_path]),
  compiler_other: SemalumeRactorSpec.run_job(:compiler, [other[:id], other[:grammar_source],
                                                          other[:semantics_source], vocabulary_path]),
  vocabulary: SemalumeRactorSpec.run_job(:vocabulary, [vocabulary_path]),
  model_dsl: SemalumeRactorSpec.run_job(:model_dsl, [vocabulary_path]),
  builder: SemalumeRactorSpec.run_job(:builder, [vocabulary_path]),
  validators: SemalumeRactorSpec.run_job(:validators, [vocabulary_path]),
  catalog: SemalumeRactorSpec.run_job(:catalog, [vocabulary_path]),
  data_layer: SemalumeRactorSpec.run_job(:data_layer, [])
}
snapshot = SemalumeRactorSpec.catalog_snapshot(vocabulary_path)
snapshot_baseline = SemalumeRactorSpec.catalog_shareable_summary(snapshot)
artifact_set = snapshot.artifact_set("demo", theme: "base")
artifact_set_baseline = SemalumeRactorSpec.artifact_set_summary(artifact_set)
Semalume::Global.publish("spec_artifact_set", artifact_set)
Semalume::Global.publish("spec_vocabulary", Semalume::Vocabulary.publish(vocabulary_path))
context_dir = SemalumeRactorSpec.context_fixture_directory(vocabulary_path)
context_parg = File.join(context_dir, "languages", "demo", "demo.parg")
main_context_id = Semalume.context.object_id
context_baseline = SemalumeRactorSpec.context_enclosure_summary(
  context_dir, vocabulary_path, context_parg, 0
)

spec("runs the full native Runtime surface inside a Ractor") do
  result = SemalumeRactorSpec.evaluate_jobs([
    [:runtime, [*demo_args, demo_input]]
  ]).first
  check(!result[:error], "Ractor error: #{result[:error]} #{result[:backtrace]}")
  check(result == baselines[:runtime_demo], "Ractor result matches main-thread baseline")
  check(result[:roles].include?("entity.name.variable"), "token roles inside Ractor")
  check(result[:roles].include?("operator"), "operator role inside Ractor")
  check(result[:reconstructs] == true, "token stream reconstructs input")
  check(result[:tokenize_json_language] == "demo", "tokenize_json inside Ractor")
  check(result[:semantic_stream_json_kind] == "semalume.semantic-stream",
        "semantic_stream_json inside Ractor")
  check(result[:semantic_stream_reconstructs] == true, "semantic_stream inside Ractor")
  check(result[:semantic_tokens_kind] == "semalume.semantic-tokens",
        "semantic_tokens inside Ractor")
  check(result[:semantic_tokens_json_kind] == "semalume.semantic-tokens",
        "semantic_tokens_json inside Ractor")
  check(result[:semantic_tokens_data_length].positive?, "semantic_tokens data inside Ractor")
  check(result[:editor_tokens_kind] == "semalume.editor-tokens", "editor_tokens inside Ractor")
  check(result[:editor_tokens_json_kind] == "semalume.editor-tokens",
        "editor_tokens_json inside Ractor")
  check(result[:editor_tokens_data_length].positive?, "editor_tokens data inside Ractor")
  check(result[:present_kind] == "semalume.presentation", "present inside Ractor")
  check(result[:present_json_kind] == "semalume.presentation", "present_json inside Ractor")
  check(!result[:present_span_texts].empty?, "presentation spans inside Ractor")
  check(result[:html].include?("<span"), "render_html inside Ractor")
  check(result[:css].include?(".sl-"), "render_css inside Ractor")
  check(result[:ansi].include?("\e["), "render_ansi inside Ractor")
  check(result[:latex].include?("\\"), "render_latex inside Ractor")
  check(result[:pdf_magic] == "%PDF-", "render_pdf inside Ractor")
  check(result[:docx_magic] == "PK", "render_docx inside Ractor")
  check(result[:docx_xml].include?("<"), "render_docx_xml inside Ractor")
  check(result[:cst_complete] == true, "cst inside Ractor")
  check(result[:cst_node_count].positive?, "cst nodes inside Ractor")
  check(result[:cst_json_kind] == "semalume.cst", "cst_json inside Ractor")
  check(result[:format_kind] == "semalume.format-edits", "format inside Ractor")
  check(result[:format_json_kind] == "semalume.format-edits", "format_json inside Ractor")
  check(result[:format_formatted].is_a?(String), "format result inside Ractor")
  check(result[:format_range_kind] == "semalume.format-edits", "format range inside Ractor")
  check(result[:format_on_type_kind] == "semalume.format-edits", "format on-type inside Ractor")
end

spec("calls the SemalumeNative extension directly inside a Ractor") do
  result = SemalumeRactorSpec.evaluate_jobs([
    [:native_module, [*demo_args, demo_input]]
  ]).first
  check(!result[:error], "Ractor error: #{result[:error]} #{result[:backtrace]}")
  check(result == baselines[:native_module], "native module result matches main-thread baseline")
  check(JSON.parse(result[:token])["language"] == "demo", "native tokenize_json inside Ractor")
  check(JSON.parse(result[:token])["tokens"].is_a?(Array), "native tokenize_json tokens inside Ractor")
  check(result[:html].include?("<span"), "native render_html inside Ractor")
  check(result[:css].include?(".sl-"), "native render_css inside Ractor")
  check(result[:ansi].include?("\e["), "native render_ansi inside Ractor")
  check(result[:direct_digests].length == 13, "every native Runtime method ran inside Ractor")
end

spec("exposes typed engine errors with stable codes and payloads") do
  runtime = Semalume::Runtime.new(grammar_json: demo_args[0], classification_json: demo_args[1])
  unknown = begin
    runtime.tokenize_json(demo_input, entry: "no_such_entry")
    nil
  rescue StandardError => e
    e
  end
  check(unknown.is_a?(Semalume::NotFoundError), "expected NotFoundError, got #{unknown.class}")
  check(unknown.code == "unknown_entry", "unknown-entry code: #{unknown.code}")
  check(unknown.payload["schema_version"] == "1.0.0", "unknown-entry payload schema")
  check(unknown.details["entry"] == "no_such_entry", "unknown-entry details")
  encoding = begin
    runtime.semantic_tokens_json(demo_input, encoding: "utf-7")
    nil
  rescue StandardError => e
    e
  end
  check(encoding.is_a?(Semalume::InputError), "expected InputError, got #{encoding.class}")
  check(encoding.code == "unsupported_encoding", "encoding code: #{encoding.code}")
  check(encoding.details["encoding"] == "utf-7", "encoding details")
end

spec("runs native runtimes concurrently in multiple Ractors") do
  results = SemalumeRactorSpec.evaluate_jobs([
    [:runtime, [*demo_args, demo_input]],
    [:runtime, [*other_args, other_input]]
  ])
  results.each { |result| check(!result[:error], "Ractor error: #{result[:error]} #{result[:backtrace]}") }
  check(results[0] == baselines[:runtime_demo], "demo Ractor result matches main-thread baseline")
  check(results[1] == baselines[:runtime_other], "other Ractor result matches main-thread baseline")
  check(results[0] != results[1], "different languages produce different results")
  check(results[1][:roles].include?("keyword"), "keyword role inside Ractor")
  check(results[1][:roles].include?("punctuation"), "punctuation role inside Ractor")
end

if defined?(Ractor::Port) && Gem::Version.new(RUBY_VERSION) >= Gem::Version.new("4.0")
  spec("runs multiple Ractors concurrently on the gated Ruby versions (4.0+)") do
    jobs = 4.times.map do |index|
      index.even? ? [:runtime, [*demo_args, demo_input]] : [:runtime, [*other_args, other_input]]
    end
    results = SemalumeRactorSpec.concurrent_jobs(jobs)
    result_ids = []
    results.each_with_index do |result, index|
      check(!result[:error], "Ractor error: #{result[:error]} #{result[:backtrace]}")
      expected = index.even? ? baselines[:runtime_demo] : baselines[:runtime_other]
      check(result == expected, "concurrent Ractor result matches main-thread baseline")
      result_ids << result.object_id
    end
    check(result_ids.uniq.length == results.length, "each Ractor returned its own result")
    check(results[0] != results[1], "different languages produce different results")
  end
else
  puts "skip - runs multiple Ractors concurrently (requires Ruby >= 4.0 with Ractor::Port)"
end

spec("compiles PARG grammars and semantics inside a Ractor with identical artifacts") do
  results = SemalumeRactorSpec.evaluate_jobs([
    [:compiler, [demo[:id], demo[:grammar_source], demo[:semantics_source], vocabulary_path]],
    [:compiler, [other[:id], other[:grammar_source], other[:semantics_source], vocabulary_path]]
  ])
  results.each { |result| check(!result[:error], "Ractor error: #{result[:error]} #{result[:backtrace]}") }
  check(results[0] == baselines[:compiler_demo], "demo compile matches main-thread baseline")
  check(results[1] == baselines[:compiler_other], "other compile matches main-thread baseline")
  check(results[0][:parg_cache_identity] == true, "PargSource compile cache is Ractor-local")
  check(results[0][:compiler_ok] == true, "semantics compiler succeeded inside Ractor")
  check(results[0][:parg_metadata_matches_direct] == true,
        "PargSource metadata matches direct compile inside Ractor")
  check(results[0][:compiler_artifact]["checksum"].start_with?("sha256:"),
        "compiled artifact checksum inside Ractor")
end

spec("loads the vocabulary with a Ractor-local cache inside a Ractor") do
  result = SemalumeRactorSpec.evaluate_jobs([[:vocabulary, [vocabulary_path]]]).first
  check(!result[:error], "Ractor error: #{result[:error]} #{result[:backtrace]}")
  check(result == baselines[:vocabulary], "vocabulary result matches main-thread baseline")
  check(result[:cache_identity] == true, "Vocabulary load cache is Ractor-local")
  check(result[:keyword_role] == true, "vocabulary role lookup inside Ractor")
end

spec("compiles themes with extends, formatting models, and cycle detection inside Ractors") do
  results = SemalumeRactorSpec.evaluate_jobs([
    [:model_dsl, [vocabulary_path]],
    [:model_dsl, [vocabulary_path]]
  ])
  results.each { |result| check(!result[:error], "Ractor error: #{result[:error]} #{result[:backtrace]}") }
  results.each do |result|
    check(result == baselines[:model_dsl], "model DSL result matches main-thread baseline")
    check(result[:derived_base].is_a?(Hash), "derived theme resolved its base inside Ractor")
    check(result[:cycle_detected] == true, "theme extends cycle detected inside Ractor")
    check(result[:formatting_roundtrip] == true, "formatting round-trip inside Ractor")
  end
end

spec("builds languages, themes, and formatting packages inside a Ractor") do
  result = SemalumeRactorSpec.evaluate_jobs([[:builder, [vocabulary_path]]]).first
  check(!result[:error], "Ractor error: #{result[:error]} #{result[:backtrace]}")
  check(result == baselines[:builder], "builder result matches main-thread baseline")
  check(result[:languages]["demo"]["grammar_checksum"].start_with?("sha256:"), "built language checksum")
  check(result[:themes].key?("derived"), "built derived theme")
  check(result[:formatting].key?("demo"), "built formatting model")
end

spec("runs language, artifact, and semantic-lint validators inside a Ractor") do
  result = SemalumeRactorSpec.evaluate_jobs([[:validators, [vocabulary_path]]]).first
  check(!result[:error], "Ractor error: #{result[:error]} #{result[:backtrace]}")
  check(result == baselines[:validators], "validator result matches main-thread baseline")
  check(result[:language_ok] == true, "LanguageValidator ok inside Ractor: #{result[:language_errors]}")
  check(result[:language_errors].empty?, "LanguageValidator errors inside Ractor")
  check(result[:language_warnings].empty?, "LanguageValidator warnings inside Ractor")
  check(result[:artifact_ok] == true, "ArtifactValidator ok inside Ractor: #{result[:artifact_errors]}")
  check(result[:artifact_errors].empty?, "ArtifactValidator errors inside Ractor")
  check(result[:lint_ok] == true, "SemanticLintValidator ok inside Ractor: #{result[:lint_errors]}")
  check(result[:lint_errors].empty?, "SemanticLintValidator errors inside Ractor")
end

spec("loads a compiled Catalog data directory and highlights inside a Ractor") do
  result = SemalumeRactorSpec.evaluate_jobs([[:catalog, [vocabulary_path]]]).first
  check(!result[:error], "Ractor error: #{result[:error]} #{result[:backtrace]}")
  check(result == baselines[:catalog], "catalog result matches main-thread baseline")
  check(result[:language_ids] == ["demo"], "catalog language ids inside Ractor")
  check(result[:reconstructs] == true, "catalog tokenizer reconstructs input inside Ractor")
  check(result[:cached_runtime] == true, "catalog runtime cache inside Ractor")
  check(result[:css_has_prefix] == true, "catalog CSS inside Ractor")
  check(result[:theme_kind] == "semalume.theme", "catalog theme inside Ractor")
  check(result[:formatting_kind] == "semalume.formatting", "catalog formatting inside Ractor")
  check(result[:format_kind] == "semalume.format-edits", "catalog formatting runtime inside Ractor")
  check(result[:cst_complete] == true, "catalog CST inside Ractor")
end

spec("publishes a shareable catalog snapshot usable from worker Ractors") do
  check(snapshot_baseline[:shareable] == true, "snapshot is Ractor-shareable")
  check(snapshot_baseline[:resolved] == "demo", "snapshot resolves language ids")
  check(snapshot_baseline[:theme_file_resolved] == "semalume.theme",
        "snapshot resolves .smlt.json suffixes in the main Ractor")
  result = SemalumeRactorSpec.evaluate_jobs([[:catalog_shareable, [vocabulary_path, snapshot]]]).first
  check(!result[:error], "Ractor error: #{result[:error]} #{result[:backtrace]}")
  check(result == snapshot_baseline, "shared snapshot result matches main-thread baseline")
  check(result[:shareable] == true, "snapshot shareable inside Ractor")
  check(result[:theme_kind] == "semalume.theme", "snapshot theme_json inside Ractor")
  check(result[:theme_file_resolved] == "semalume.theme", "snapshot resolves .smlt.json suffixes")
  check(result[:vocabulary_kind] == "semalume.vocabulary", "snapshot vocabulary_json inside Ractor")
  check(result[:css_has_prefix] == true, "snapshot scoped CSS inside Ractor")
  check(result[:cached_runtime] == true, "snapshot runtime memoised per Ractor")
  check(result[:format_kind] == "semalume.format-edits", "snapshot format runtime inside Ractor")
end

spec("publishes a shareable ArtifactSet with Ractor-local runtime context") do
  check(artifact_set_baseline[:shareable] == true, "artifact set is Ractor-shareable")
  check(artifact_set_baseline[:language] == "demo", "artifact set language")
  check(artifact_set_baseline[:theme_present] == true, "artifact set carries the theme package")
  check(artifact_set_baseline[:vocabulary_present] == true, "artifact set carries the vocabulary")
  result = SemalumeRactorSpec.evaluate_jobs([[:artifact_set, [vocabulary_path, artifact_set]]]).first
  check(!result[:error], "Ractor error: #{result[:error]} #{result[:backtrace]}")
  check(result == artifact_set_baseline, "artifact set result matches main-thread baseline")
  check(result[:shareable] == true, "artifact set shareable inside Ractor")
  check(result[:roles].include?("entity.name.variable"), "artifact set tokenizes inside Ractor")
  check(result[:css_has_prefix] == true, "artifact set scoped CSS inside Ractor")
  check(result[:cached_runtime] == true, "artifact set runtime memoised per Ractor")
  check(result[:format_kind] == "semalume.format-edits", "artifact set format runtime inside Ractor")
  check(result[:cst_complete] == true, "artifact set CST inside Ractor")
end

spec("runs the public Context API inside a worker Ractor with no setup") do
  check(context_baseline[:default_context_created] == true, "explicit context distinct from default")
  check(context_baseline[:foreign_context_leak] == false, "no foreign context leak in main baseline")
  check(context_baseline[:context_reused] == true, "context memoises its catalog")
  check(context_baseline[:vocabulary_cached] == true, "context caches vocabulary instances")
  check(context_baseline[:parg_cached] == true, "context caches PARG compiles")
  check(context_baseline[:envelope_grammar] == "SpecDemo", "PARG envelope compiled")
  result = SemalumeRactorSpec.evaluate_jobs(
    [[:context, [context_dir, vocabulary_path, context_parg, main_context_id]]]
  ).first
  check(!result[:error], "Ractor error: #{result[:error]} #{result[:backtrace]}")
  check(result == context_baseline, "context enclosure result matches main-thread baseline")
  check(result[:foreign_context_leak] == false, "worker default context does not inherit main-Ractor state")
  check(result[:default_context_created] == true, "worker default context is Ractor-local")
  check(result[:cached_runtime] == true, "context runtime memoised inside Ractor")
  check(result[:shared_artifact_roles] == context_baseline[:roles],
        "published global artifact set tokenizes identically inside Ractor")
  check(result[:facade_vocabulary_cached] == true, "module facade delegates to the per-Ractor default Context")
end

spec("runs the data-layer helpers and cache inside a Ractor") do
  result = SemalumeRactorSpec.evaluate_jobs([[:data_layer, []]]).first
  check(!result[:error], "Ractor error: #{result[:error]} #{result[:backtrace]}")
  check(result == baselines[:data_layer], "data layer result matches main-thread baseline")
  check(result[:collection_languages] == ["demo"], "collection requirements inside Ractor")
  check(result[:cache_empty] == true, "cache index inside Ractor")
  check(result[:artifact_spec] == ["theme", "github"], "data support inside Ractor")
end

puts "ractor specs: #{FAILURES.empty? ? 'all passed' : "#{FAILURES.length} failed"}"
exit(FAILURES.empty? ? 0 : 1)
