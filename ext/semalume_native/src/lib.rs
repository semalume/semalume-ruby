use magnus::{function, method, prelude::*, Error, Ruby, RString};
use semalume::LoadedLanguage;
use semalume::format::{
    apply_edits, format_document, format_on_type, format_range, FormattingModel,
};
use semalume::present::{
    render_docx, render_docx_xml, render_editor_tokens, render_latex, render_pdf,
    render_presentation_json, StyleContext,
};
use semalume::semtokens;
use semalume::compiled::CompiledPlan;
use semalume::{cst, serialize, AppearanceProfile, Lexicon, PositionEncoding, SemalumeError, ThemeArtifact, Vocabulary};
use serde_json::Value;

extern "C" {
    fn rb_ext_ractor_safe(flag: bool);
}

fn runtime_error(ruby: &Ruby, error: impl Into<semalume::SemalumeError>) -> Error {
    Error::new(ruby.exception_runtime_error(), error.into().payload_json())
}

fn ruby_handle() -> Ruby {
    Ruby::get().expect("semalume native called outside a Ruby thread")
}

fn language_or_default(classification_json: &str, language: Option<String>) -> String {
    language.unwrap_or_else(|| {
        serde_json::from_str::<Value>(classification_json)
            .ok()
            .and_then(|value| {
                value
                    .get("language")
                    .and_then(|item| item.as_str())
                    .map(str::to_string)
            })
            .unwrap_or_else(|| "language".to_string())
    })
}

fn load(
    grammar_json: &str,
    classification_json: &str,
    language: Option<String>,
) -> Result<(Lexicon, String), semalume::SemalumeError> {
    let language = language_or_default(classification_json, language);
    let mut lexicon = Lexicon::new();
    lexicon.load_language_from_json(&language, grammar_json, classification_json)?;
    Ok((lexicon, language))
}

fn load_style(
    theme_json: &str,
    vocabulary_json: &str,
    profile_json: Option<String>,
) -> Result<(ThemeArtifact, Vocabulary, Option<AppearanceProfile>), semalume::SemalumeError> {
    let theme = ThemeArtifact::from_json(theme_json)?;
    let vocabulary = Vocabulary::from_json(vocabulary_json)?;
    let profile = profile_json
        .map(|json| AppearanceProfile::from_json(&json))
        .transpose()?;
    Ok((theme, vocabulary, profile))
}

fn load_compiled_plan_json(
    lexicon: &mut Lexicon,
    json: &str,
) -> Result<(), SemalumeError> {
    let plan = CompiledPlan::from_json(json).map_err(|detail| SemalumeError::InvalidManifest {
        kind: "semalume.compiled-plan".to_string(),
        detail,
    })?;
    lexicon.register_compiled_plan(plan);
    Ok(())
}

fn load_embedded(
    lexicon: &mut Lexicon,
    embedded_json: Option<&str>,
) -> Result<(), semalume::SemalumeError> {
    let Some(json) = embedded_json else { return Ok(()); };
    if json.trim().is_empty() {
        return Ok(());
    }
    let entries: Vec<Value> = serde_json::from_str(json)?;
    for entry in entries {
        let language = entry
            .get("language")
            .and_then(Value::as_str)
            .unwrap_or_default();
        let grammar_json = entry
            .get("grammar_json")
            .and_then(Value::as_str)
            .unwrap_or_default();
        let classification_json = entry
            .get("classification_json")
            .and_then(Value::as_str)
            .unwrap_or_default();
        if !language.is_empty() {
            lexicon.load_language_from_json(language, grammar_json, classification_json)?;
        }
        if let Some(compiled) = entry.get("compiled_plan_json").and_then(Value::as_str) {
            if !compiled.trim().is_empty() {
                load_compiled_plan_json(lexicon, compiled)?;
            }
        }
    }
    Ok(())
}

#[magnus::wrap(class = "SemalumeNative::Runtime", free_immediately)]
struct NativeRuntime {
    lexicon: Lexicon,
    language: String,
}

impl NativeRuntime {
    fn new(
        grammar_json: String,
        classification_json: String,
        language: Option<String>,
        embedded_json: Option<String>,
        compiled_plan_json: Option<String>,
    ) -> Result<Self, Error> {
        let ruby = ruby_handle();
        let (mut lexicon, language) =
            load(&grammar_json, &classification_json, language).map_err(|error| runtime_error(&ruby, error))?;
        if let Some(compiled) = compiled_plan_json.as_deref() {
            if !compiled.trim().is_empty() {
                load_compiled_plan_json(&mut lexicon, compiled)
                    .map_err(|error| runtime_error(&ruby, error))?;
            }
        }
        load_embedded(&mut lexicon, embedded_json.as_deref()).map_err(|error| runtime_error(&ruby, error))?;
        Ok(Self { lexicon, language })
    }

    fn tokenize_json(&self, input: String, entry: Option<String>) -> Result<String, Error> {
        let ruby = ruby_handle();
        let stream = self
            .lexicon
            .tokenize(&self.language, entry.as_deref(), &input)
            .map_err(|error| runtime_error(&ruby, error))?;
        Ok(stream.canonical_json())
    }

    fn precompile(&self) -> usize {
        self.lexicon.precompile()
    }

    fn tokenize_batch_json(
        &self,
        inputs: Vec<String>,
        entry: Option<String>,
    ) -> Result<Vec<String>, Error> {
        let ruby = ruby_handle();
        let requests: Vec<(&str, Option<&str>, &str)> = inputs
            .iter()
            .map(|input| (self.language.as_str(), entry.as_deref(), input.as_str()))
            .collect();
        let streams = self
            .lexicon
            .tokenize_batch(&requests)
            .into_iter()
            .map(|stream| stream.map(|stream| stream.canonical_json()))
            .collect::<Result<Vec<_>, _>>()
            .map_err(|error| runtime_error(&ruby, error))?;
        Ok(streams)
    }

    fn semantic_stream_json(&self, input: String, entry: Option<String>) -> Result<String, Error> {
        let ruby = ruby_handle();
        let stream = self
            .lexicon
            .tokenize(&self.language, entry.as_deref(), &input)
            .map_err(|error| runtime_error(&ruby, error))?;
        let loaded = self
            .lexicon
            .language(&self.language)
            .ok_or_else(|| {
                runtime_error(
                    &ruby,
                    semalume::SemalumeError::UnknownLanguage {
                        language: self.language.clone(),
                    },
                )
            })?;
        Ok(semalume::semstream::semantic_stream_canonical_json(
            &stream,
            &input,
            &loaded.classification,
            &loaded.grammar,
        ))
    }

    fn render_html(
        &self,
        input: String,
        theme_json: String,
        entry: Option<String>,
    ) -> Result<String, Error> {
        let ruby = ruby_handle();
        let theme = ThemeArtifact::from_json(&theme_json).map_err(|error| runtime_error(&ruby, error))?;
        let stream = self
            .lexicon
            .tokenize(&self.language, entry.as_deref(), &input)
            .map_err(|error| runtime_error(&ruby, error))?;
        Ok(serialize::render_html(&stream, &input, &theme))
    }

    fn render_ansi(
        &self,
        input: String,
        theme_json: String,
        vocabulary_json: String,
        mode: String,
        entry: Option<String>,
        profile_json: Option<String>,
    ) -> Result<String, Error> {
        let ruby = ruby_handle();
        let (theme, vocabulary, profile) =
            load_style(&theme_json, &vocabulary_json, profile_json).map_err(|error| runtime_error(&ruby, error))?;
        let stream = self
            .lexicon
            .tokenize(&self.language, entry.as_deref(), &input)
            .map_err(|error| runtime_error(&ruby, error))?;
        Ok(serialize::render_ansi(
            &stream,
            &input,
            &theme,
            &mode,
            &vocabulary,
            profile.as_ref(),
        ))
    }

    fn present_json(
        &self,
        input: String,
        theme_json: String,
        vocabulary_json: String,
        profile_json: Option<String>,
        entry: Option<String>,
    ) -> Result<String, Error> {
        let ruby = ruby_handle();
        let (theme, vocabulary, profile) =
            load_style(&theme_json, &vocabulary_json, profile_json).map_err(|error| runtime_error(&ruby, error))?;
        let stream = self
            .lexicon
            .tokenize(&self.language, entry.as_deref(), &input)
            .map_err(|error| runtime_error(&ruby, error))?;
        let context = StyleContext {
            theme: &theme,
            vocabulary: &vocabulary,
            profile: profile.as_ref(),
        };
        Ok(render_presentation_json(&stream, &input, &context))
    }

    fn render_latex(
        &self,
        input: String,
        theme_json: String,
        vocabulary_json: String,
        profile_json: Option<String>,
        entry: Option<String>,
    ) -> Result<String, Error> {
        let ruby = ruby_handle();
        let (theme, vocabulary, profile) =
            load_style(&theme_json, &vocabulary_json, profile_json).map_err(|error| runtime_error(&ruby, error))?;
        let stream = self
            .lexicon
            .tokenize(&self.language, entry.as_deref(), &input)
            .map_err(|error| runtime_error(&ruby, error))?;
        let context = StyleContext {
            theme: &theme,
            vocabulary: &vocabulary,
            profile: profile.as_ref(),
        };
        Ok(render_latex(&stream, &input, &context))
    }

    fn render_pdf(
        &self,
        input: String,
        theme_json: String,
        vocabulary_json: String,
        profile_json: Option<String>,
        entry: Option<String>,
    ) -> Result<RString, Error> {
        let ruby = ruby_handle();
        let (theme, vocabulary, profile) =
            load_style(&theme_json, &vocabulary_json, profile_json).map_err(|error| runtime_error(&ruby, error))?;
        let stream = self
            .lexicon
            .tokenize(&self.language, entry.as_deref(), &input)
            .map_err(|error| runtime_error(&ruby, error))?;
        let context = StyleContext {
            theme: &theme,
            vocabulary: &vocabulary,
            profile: profile.as_ref(),
        };
        Ok(ruby.str_from_slice(&render_pdf(&stream, &input, &context)))
    }

    fn render_docx(
        &self,
        input: String,
        theme_json: String,
        vocabulary_json: String,
        profile_json: Option<String>,
        entry: Option<String>,
    ) -> Result<RString, Error> {
        let ruby = ruby_handle();
        let (theme, vocabulary, profile) =
            load_style(&theme_json, &vocabulary_json, profile_json).map_err(|error| runtime_error(&ruby, error))?;
        let stream = self
            .lexicon
            .tokenize(&self.language, entry.as_deref(), &input)
            .map_err(|error| runtime_error(&ruby, error))?;
        let context = StyleContext {
            theme: &theme,
            vocabulary: &vocabulary,
            profile: profile.as_ref(),
        };
        Ok(ruby.str_from_slice(&render_docx(&stream, &input, &context)))
    }

    fn render_docx_xml(
        &self,
        input: String,
        theme_json: String,
        vocabulary_json: String,
        profile_json: Option<String>,
        entry: Option<String>,
    ) -> Result<String, Error> {
        let ruby = ruby_handle();
        let (theme, vocabulary, profile) =
            load_style(&theme_json, &vocabulary_json, profile_json).map_err(|error| runtime_error(&ruby, error))?;
        let stream = self
            .lexicon
            .tokenize(&self.language, entry.as_deref(), &input)
            .map_err(|error| runtime_error(&ruby, error))?;
        let context = StyleContext {
            theme: &theme,
            vocabulary: &vocabulary,
            profile: profile.as_ref(),
        };
        Ok(render_docx_xml(&stream, &input, &context))
    }

    fn semantic_tokens_json(
        &self,
        input: String,
        encoding: String,
        entry: Option<String>,
    ) -> Result<String, Error> {
        let ruby = ruby_handle();
        let encoding = PositionEncoding::parse(&encoding)
            .ok_or_else(|| {
                runtime_error(
                    &ruby,
                    semalume::SemalumeError::UnsupportedEncoding {
                        encoding: encoding.clone(),
                    },
                )
            })?;
        let stream = self
            .lexicon
            .tokenize(&self.language, entry.as_deref(), &input)
            .map_err(|error| runtime_error(&ruby, error))?;
        let data = semtokens::encode_full(&stream.tokens, &input, encoding);
        let value = serde_json::json!({
            "kind": "semalume.semantic-tokens",
            "encoding": encoding.name(),
            "resultId": semtokens::result_id(&cst::text_hash(&input), encoding),
            "legend": {
                "tokenTypes": semtokens::TOKEN_TYPES,
                "tokenModifiers": semtokens::TOKEN_MODIFIERS,
            },
            "data": data,
        });
        Ok(value.to_string())
    }

    fn editor_tokens_json(
        &self,
        input: String,
        encoding: String,
        entry: Option<String>,
    ) -> Result<String, Error> {
        let ruby = ruby_handle();
        let encoding = PositionEncoding::parse(&encoding)
            .ok_or_else(|| {
                runtime_error(
                    &ruby,
                    semalume::SemalumeError::UnsupportedEncoding {
                        encoding: encoding.clone(),
                    },
                )
            })?;
        let stream = self
            .lexicon
            .tokenize(&self.language, entry.as_deref(), &input)
            .map_err(|error| runtime_error(&ruby, error))?;
        let value = render_editor_tokens(&stream, &input, encoding);
        Ok(value.to_string())
    }

    #[allow(clippy::too_many_arguments)]
    fn format_json(
        &self,
        input: String,
        model_json: Option<String>,
        mode: String,
        start: Option<usize>,
        end: Option<usize>,
        offset: Option<usize>,
        typed: Option<String>,
        entry: Option<String>,
    ) -> Result<String, Error> {
        let ruby = ruby_handle();
        let model = match model_json {
            Some(json) => FormattingModel::from_json(&json).map_err(|detail| {
                runtime_error(
                    &ruby,
                    semalume::SemalumeError::InvalidManifest {
                        kind: "formatting".to_string(),
                        detail,
                    },
                )
            })?,
            None => FormattingModel::generic(&self.language),
        };
        let stream = self
            .lexicon
            .tokenize(&self.language, entry.as_deref(), &input)
            .map_err(|error| runtime_error(&ruby, error))?;
        let edits = match mode.as_str() {
            "range" => format_range(
                &stream,
                &input,
                &model,
                start.unwrap_or(0),
                end.unwrap_or(input.len()),
            ),
            "on-type" => format_on_type(
                &stream,
                &input,
                &model,
                offset.unwrap_or(0),
                typed.as_deref().unwrap_or(""),
            ),
            _ => format_document(&stream, &input, &model),
        }
        .map_err(|detail| runtime_error(&ruby, semalume::SemalumeError::InvalidEdit { detail }))?;
        let formatted = apply_edits(&input, &edits);
        let value = serde_json::json!({
            "kind": "semalume.format-edits",
            "schema_version": "1.0.0",
            "language": self.language,
            "mode": mode,
            "edits": edits,
            "formatted": formatted,
        });
        Ok(value.to_string())
    }

    fn cst_json(&self, input: String, entry: Option<String>) -> Result<String, Error> {
        let ruby = ruby_handle();
        let stream = self
            .lexicon
            .tokenize(&self.language, entry.as_deref(), &input)
            .map_err(|error| runtime_error(&ruby, error))?;
        let language: &LoadedLanguage = self
            .lexicon
            .language(&self.language)
            .ok_or_else(|| {
                runtime_error(
                    &ruby,
                    semalume::SemalumeError::UnknownLanguage {
                        language: self.language.clone(),
                    },
                )
            })?;
        let entry_name = stream.entry.clone();
        let (shape, complete) = match language.grammar.artifact.parse_shape(&entry_name, &input) {
            Ok(shape) => (Some(shape), true),
            Err(_) => match language.grammar.artifact.parse_shape_recovering(&entry_name, &input) {
                Ok(envelope) => {
                    if envelope.get("ok").and_then(Value::as_bool) == Some(true) {
                        (envelope.get("shape").cloned(), true)
                    } else {
                        (
                            envelope
                                .get("shape")
                                .cloned()
                                .or_else(|| envelope.get("partial").cloned()),
                            false,
                        )
                    }
                }
                Err(_) => (None, false),
            },
        };
        let tree = cst::build(
            &stream,
            &input,
            shape.as_ref(),
            complete,
            Some(&language.classification),
        );
        Ok(tree.to_value().to_string())
    }
}

fn tokenize_json(
    ruby: &Ruby,
    grammar_json: String,
    classification_json: String,
    language: Option<String>,
    entry: Option<String>,
    input: String,
) -> Result<String, Error> {
    let (lexicon, language) =
        load(&grammar_json, &classification_json, language).map_err(|error| runtime_error(ruby, error))?;
    let stream = lexicon
        .tokenize(&language, entry.as_deref(), &input)
        .map_err(|error| runtime_error(ruby, error))?;
    Ok(stream.canonical_json())
}

fn render_html(
    ruby: &Ruby,
    grammar_json: String,
    classification_json: String,
    language: Option<String>,
    entry: Option<String>,
    input: String,
    theme_json: String,
) -> Result<String, Error> {
    let (lexicon, language) =
        load(&grammar_json, &classification_json, language).map_err(|error| runtime_error(ruby, error))?;
    let theme = ThemeArtifact::from_json(&theme_json).map_err(|error| runtime_error(ruby, error))?;
    let stream = lexicon
        .tokenize(&language, entry.as_deref(), &input)
        .map_err(|error| runtime_error(ruby, error))?;
    Ok(serialize::render_html(&stream, &input, &theme))
}

fn render_css(
    ruby: &Ruby,
    theme_json: String,
    vocabulary_json: String,
    profile_json: Option<String>,
) -> Result<String, Error> {
    let theme = ThemeArtifact::from_json(&theme_json).map_err(|error| runtime_error(ruby, error))?;
    let vocabulary = Vocabulary::from_json(&vocabulary_json).map_err(|error| runtime_error(ruby, error))?;
    let profile = profile_json
        .map(|json| AppearanceProfile::from_json(&json))
        .transpose()
        .map_err(|error| runtime_error(ruby, error))?;
    Ok(serialize::render_css(&theme, &vocabulary, profile.as_ref()))
}

#[allow(clippy::too_many_arguments)]
fn render_ansi(
    ruby: &Ruby,
    grammar_json: String,
    classification_json: String,
    language: Option<String>,
    entry: Option<String>,
    input: String,
    theme_json: String,
    vocabulary_json: String,
    mode: String,
    profile_json: Option<String>,
) -> Result<String, Error> {
    let (lexicon, language) =
        load(&grammar_json, &classification_json, language).map_err(|error| runtime_error(ruby, error))?;
    let theme = ThemeArtifact::from_json(&theme_json).map_err(|error| runtime_error(ruby, error))?;
    let vocabulary = Vocabulary::from_json(&vocabulary_json).map_err(|error| runtime_error(ruby, error))?;
    let profile = profile_json
        .map(|json| AppearanceProfile::from_json(&json))
        .transpose()
        .map_err(|error| runtime_error(ruby, error))?;
    let stream = lexicon
        .tokenize(&language, entry.as_deref(), &input)
        .map_err(|error| runtime_error(ruby, error))?;
    Ok(serialize::render_ansi(
        &stream,
        &input,
        &theme,
        &mode,
        &vocabulary,
        profile.as_ref(),
    ))
}

#[magnus::init]
fn init(ruby: &Ruby) -> Result<(), Error> {
    // Ruby rejects calls into an extension from a non-main Ractor unless the
    // extension declares itself Ractor-safe. The engine keeps no process-global
    // mutable state (ParseCache is a per-instance Mutex; Lexicon and
    // NativeRuntime are per-instance), so the declaration is sound.
    unsafe { rb_ext_ractor_safe(true) };
    let module = ruby.define_module("SemalumeNative")?;
    let class = module.define_class("Runtime", ruby.class_object())?;
    class.define_singleton_method("new", function!(NativeRuntime::new, 5))?;
    class.define_method("tokenize_json", method!(NativeRuntime::tokenize_json, 2))?;
    class.define_method("precompile", method!(NativeRuntime::precompile, 0))?;
    class.define_method("tokenize_batch_json", method!(NativeRuntime::tokenize_batch_json, 2))?;
    class.define_method("semantic_stream_json", method!(NativeRuntime::semantic_stream_json, 2))?;
    class.define_method("render_html", method!(NativeRuntime::render_html, 3))?;
    class.define_method("render_ansi", method!(NativeRuntime::render_ansi, 6))?;
    class.define_method("present_json", method!(NativeRuntime::present_json, 5))?;
    class.define_method("render_latex", method!(NativeRuntime::render_latex, 5))?;
    class.define_method("render_pdf", method!(NativeRuntime::render_pdf, 5))?;
    class.define_method("render_docx", method!(NativeRuntime::render_docx, 5))?;
    class.define_method("render_docx_xml", method!(NativeRuntime::render_docx_xml, 5))?;
    class.define_method("semantic_tokens_json", method!(NativeRuntime::semantic_tokens_json, 3))?;
    class.define_method("editor_tokens_json", method!(NativeRuntime::editor_tokens_json, 3))?;
    class.define_method("format_json", method!(NativeRuntime::format_json, 8))?;
    class.define_method("cst_json", method!(NativeRuntime::cst_json, 2))?;
    module.define_singleton_method("tokenize_json", function!(tokenize_json, 5))?;
    module.define_singleton_method("render_html", function!(render_html, 6))?;
    module.define_singleton_method("render_css", function!(render_css, 3))?;
    module.define_singleton_method("render_ansi", function!(render_ansi, 9))?;
    Ok(())
}
