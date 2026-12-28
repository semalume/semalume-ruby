# frozen_string_literal: true

module Semalume
  autoload :CanonicalJSON, "semalume/canonical_json"
  autoload :CLI, "semalume/cli"
  autoload :Compiler, "semalume/compiler"
  autoload :Builder, "semalume/builder"
  autoload :ArtifactSet, "semalume/artifact_set"
  autoload :Context, "semalume/context"
  autoload :Global, "semalume/global"
  autoload :Catalog, "semalume/catalog"
  autoload :ModelDSL, "semalume/model_dsl"
  autoload :PargSource, "semalume/parg_source"
  autoload :Diagnostic, "semalume/diagnostic"
  autoload :Parser, "semalume/parser"
  autoload :VERSION, "semalume/version"
  autoload :Vocabulary, "semalume/vocabulary"
  autoload :GrammarArtifact, "semalume/grammar_artifact"
  autoload :ArtifactValidator, "semalume/artifact_validator"
  autoload :LanguageValidator, "semalume/language_validator"
  autoload :SemanticLintValidator, "semalume/semantic_lint_validator"
  autoload :Runtime, "semalume/runtime"
  autoload :EngineError, "semalume/errors"
  autoload :SchemaError, "semalume/errors"
  autoload :ChecksumError, "semalume/errors"
  autoload :CompatibilityError, "semalume/errors"
  autoload :GrammarError, "semalume/errors"
  autoload :InputError, "semalume/errors"
  autoload :NotFoundError, "semalume/errors"
  autoload :MissingArtifactError, "semalume/errors"
  autoload :InvalidArtifactError, "semalume/errors"
  autoload :IoError, "semalume/errors"
  autoload :EngineErrors, "semalume/errors"
  autoload :TokenStream, "semalume/token_stream"
  autoload :Token, "semalume/token"
  autoload :SourceIdentity, "semalume/results"
  autoload :Provenance, "semalume/results"
  autoload :StreamDiagnostic, "semalume/results"
  autoload :SemanticStream, "semalume/results"
  autoload :TokenLegend, "semalume/results"
  autoload :EncodedTokens, "semalume/results"
  autoload :SemanticTokens, "semalume/results"
  autoload :EditorTokens, "semalume/results"
  autoload :FormatEdit, "semalume/results"
  autoload :FormatResult, "semalume/results"
  autoload :CstNode, "semalume/results"
  autoload :Cst, "semalume/results"
  autoload :PresentationStyle, "semalume/results"
  autoload :ThemeRef, "semalume/results"
  autoload :ProfileRef, "semalume/results"
  autoload :PresentationSpan, "semalume/results"
  autoload :Presentation, "semalume/results"

  # Shared data distribution / resolver support.
  autoload :DataError, "semalume/data_error"
  autoload :DataMissingError, "semalume/data_error"
  autoload :DataChecksumError, "semalume/data_error"
  autoload :DataCompatibilityError, "semalume/data_error"
  autoload :DataOfflineError, "semalume/data_error"
  autoload :DataLockError, "semalume/data_error"
  autoload :Semver, "semalume/semver"
  autoload :DataSupport, "semalume/data_support"
  autoload :ArtifactVerify, "semalume/artifact_verify"
  autoload :CompiledPlan, "semalume/compiled_plan"
  autoload :DataRef, "semalume/collection"
  autoload :CollectionResolution, "semalume/collection"
  autoload :Collection, "semalume/collection"
  autoload :Lockfile, "semalume/collection"
  autoload :Bundle, "semalume/bundle"
  autoload :Registry, "semalume/registry"
  autoload :Cache, "semalume/cache"
  autoload :DataManager, "semalume/data_manager"

  # Per-Ractor default execution Context: owns mutable state (catalog,
  # vocabulary cache, PARG compile cache, runtimes). Public module methods
  # delegate here and accept an explicit `context:`.
  def self.context
    Context.current
  end

  def self.with_context(context)
    Context.with(context) { yield context }
  end

  def self.reset_context!
    Context.reset_current!
  end
end
