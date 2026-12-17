# frozen_string_literal: true

module Semalume
  autoload :CanonicalJSON, "semalume/canonical_json"
  autoload :CLI, "semalume/cli"
  autoload :Compiler, "semalume/compiler"
  autoload :Builder, "semalume/builder"
  autoload :Catalog, "semalume/catalog"
  autoload :ModelDSL, "semalume/model_dsl"
  autoload :PargSource, "semalume/parg_source"
  autoload :Diagnostic, "semalume/diagnostic"
  autoload :Parser, "semalume/parser"
  autoload :VERSION, "semalume/version"
  autoload :Vocabulary, "semalume/vocabulary"
  autoload :GrammarArtifact, "semalume/grammar_artifact"
  autoload :ArtifactValidator, "semalume/artifact_validator"
  autoload :Runtime, "semalume/runtime"
  autoload :TokenStream, "semalume/runtime"
  autoload :Token, "semalume/runtime"
end
