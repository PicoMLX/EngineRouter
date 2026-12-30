//! Bind a local GGUF package to a Magnitude numerical worker and its tokenizer.
use magnitude_artifacts::gguf;
use magnitude_engine::{
    census::AllocationCensus,
    composition::{
        settle_load_measurements, start_in_process, EngineConfiguration, ReadyEngine,
        ResolvedEngineConfiguration,
    },
    inputs::SpecialTokens,
    options::{
        standard_service_limits, ModelMethod, ModelPolicy, PackageOptions, ProjectorSelection,
    },
    worker::{RequestEvent, RequestOptions},
};
use magnitude_executor::{
    platform::{DeviceRequest, ReleaseRate},
    ExecutionPath,
};
use magnitude_generation::{EndOfGeneration, FinishReason, Options, Sampling, Shaping, TokenId};
use magnitude_scheduler::prefix_cache::PrefixRetention;
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    collections::BTreeSet,
    fs,
    io::Read,
    path::PathBuf,
    process::Command,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc,
    },
    time::Instant,
};

fn message(error: impl ToString) -> String {
    error.to_string()
}

#[derive(Deserialize)]
pub struct Model {
    directory: String,
}

// Foundation URL encodes spaces and non-ASCII bytes in these local file URLs.
// Reject hosts and non-file schemes. A model is never fetched by this worker.
fn directory(url: &str) -> Result<PathBuf, String> {
    let path = url
        .strip_prefix("file://")
        .filter(|p| p.starts_with('/') && !p.starts_with("//"))
        .ok_or("expected an absolute local file URL")?;
    let mut bytes = path.bytes();
    let mut decoded = Vec::with_capacity(path.len());
    while let Some(b) = bytes.next() {
        if b == b'%' {
            let mut digit = || {
                bytes
                    .next()
                    .and_then(|c| char::from(c).to_digit(16))
                    .ok_or("invalid URL escape")
            };
            decoded.push((16 * digit()? + digit()?) as u8);
        } else {
            decoded.push(b);
        }
    }
    Ok(String::from_utf8(decoded).map_err(message)?.into())
}

impl Model {
    fn package(&self) -> Result<(PackageOptions, bool), String> {
        let root = directory(&self.directory)?;
        let mut targets = Vec::new();
        let mut draft = None;
        for entry in fs::read_dir(root).map_err(message)? {
            let entry = entry.map_err(message)?;
            let path = entry.path();
            let name = entry.file_name();
            if !path
                .extension()
                .is_some_and(|s| s.eq_ignore_ascii_case("gguf"))
                || name.as_encoded_bytes().starts_with(b".")
            {
                continue;
            }
            if !entry.file_type().map_err(message)?.is_file() {
                return Err("expected one local GGUF set without symbolic links".into());
            }
            let name = name.to_str().ok_or("invalid GGUF filename")?;
            if name.eq_ignore_ascii_case("DeepSeek-V4.1-Flash-1214-DSpark.gguf") {
                if draft.replace(path).is_some() {
                    return Err("multiple DSpark files".into());
                }
            } else {
                targets.push(path);
            }
        }
        targets.sort();
        let first = targets
            .first()
            .ok_or("the directory needs one local GGUF set")?;
        let name = first
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or("invalid GGUF filename")?;
        if targets.len() > 1 && !name.contains("-00001-of-") {
            return Err("multiple GGUF files without a first shard".into());
        }
        let header = gguf::inspect_header(first).map_err(message)?;
        let expected =
            gguf::resolve_shard_paths(std::slice::from_ref(first), &header).map_err(message)?;
        if targets != expected {
            return Err("incomplete or multiple GGUF sets".into());
        }
        let deepseek = header
            .value("general.architecture")
            .and_then(|v| v.string())
            == Some("deepseek41");
        if deepseek && header.value("magnitude.input_basis.kind").is_some() {
            return Err("This Magnitude build cannot run rotated DeepSeek experts. Use the Unsloth 1214 UD-IQ2_XXS GGUF set.".into());
        }
        if let Some(path) = &draft {
            if !deepseek || !name.starts_with("DeepSeek-V4.1-Flash-1214-") {
                return Err("DSpark requires a matching DeepSeek V4.1 Flash 1214 target".into());
            }
            let header = gguf::inspect_header(path).map_err(message)?;
            if gguf::resolve_shard_paths(std::slice::from_ref(path), &header)
                .map_err(message)?
                .len()
                != 1
            {
                return Err("expected a single DSpark file".into());
            }
        }
        Ok((
            PackageOptions {
                target_shards: targets,
                projector: ProjectorSelection::Disabled,
                draft,
            },
            deepseek,
        ))
    }

    pub fn resolve(&self) -> Result<ResolvedEngineConfiguration, String> {
        let (package, deepseek) = self.package()?;
        let mut model = ModelPolicy::default();
        if package.draft.is_some() {
            model.method = ModelMethod::DSpark;
        }
        // Only the DeepSeek path opts into measured placement and tuning.
        let kernel_cache = if deepseek {
            let base = std::env::var_os("PICO_MAGNITUDE_CACHE")
                .map(PathBuf::from)
                .or_else(|| {
                    std::env::home_dir().map(|p| p.join("Library/Caches/EngineRouter/Magnitude"))
                })
                .filter(|p| p.is_absolute())
                .ok_or("missing Magnitude cache directory")?;
            Some(base.join(env!("MAGNITUDE_REVISION")))
        } else {
            None
        };
        EngineConfiguration {
            package,
            model,
            context_tokens: None,
            service: standard_service_limits(),
            path: ExecutionPath::Native,
            device: DeviceRequest::Automatic,
            kernel_cache,
            release: ReleaseRate::of_machine(None),
        }
        .resolve()
        .map_err(message)
    }

    fn planned(&self) -> Result<(ResolvedEngineConfiguration, u64), String> {
        let mut resolved = self.resolve()?;
        let manifest = &resolved.manifest;
        if let Some(cache) = &manifest.kernel_cache {
            fs::create_dir_all(cache).map_err(message)?;
            settle_load_measurements(manifest).map_err(message)?;
        }
        let devices =
            seismic::Devices::discover(&[manifest.store().to_path_buf()]).map_err(message)?;
        let plan = manifest.preview(&devices).map_err(message)?;
        if manifest.kernel_cache.is_some() {
            eprintln!(
                "Magnitude placement {:?}, startup {} bytes",
                plan.form, plan.required_bytes
            );
            resolved.manifest = resolved.manifest.with_plan_form(plan.form);
        }
        Ok((resolved, plan.required_bytes))
    }

    pub fn load_bytes(&self) -> Result<u64, String> {
        self.planned().map(|(_, bytes)| bytes)
    }

    pub fn open(&self) -> Result<Loaded, String> {
        let (resolved, _) = self.planned()?;
        let worker = prepare_command(std::env::current_exe().map_err(message)?);
        let engine = start_in_process(resolved, worker, |_| {}).map_err(message)?;
        let peak = AtomicU64::new(active(&engine.ready_info().census));
        Ok(Loaded {
            engine: Arc::new(engine),
            peak,
        })
    }
}

pub(crate) fn prepare_command(executable: PathBuf) -> Command {
    let mut worker = Command::new(executable);
    worker
        .arg("--prepare-worker")
        .env_remove(super::FOLDER_COUNT)
        .env_remove(super::PREPARE_COUNT);
    if let Some((count, _)) = magnitude_engine::worker::CHILD_PREFIX.get() {
        worker.env(super::PREPARE_COUNT, count.to_string());
    }
    worker
}

pub struct Loaded {
    pub engine: Arc<ReadyEngine>,
    peak: AtomicU64,
}

fn active(census: &AllocationCensus) -> u64 {
    census
        .stores
        .iter()
        .map(|s| s.model_bytes + s.context_bytes + s.compute_bytes + s.auxiliary_bytes)
        .sum()
}

impl Loaded {
    pub fn encode(&self, text: &str) -> Result<Vec<TokenId>, String> {
        self.engine
            .host()
            .tokenizer()
            .encode(text, SpecialTokens::Recognize)
    }

    pub fn decode(&self, tokens: Vec<TokenId>) -> Result<String, String> {
        let mut decoder = self.engine.host().tokenizer().decoder(false);
        let mut text = String::new();
        for token in tokens {
            text.push_str(&decoder.push(token)?);
        }
        text.push_str(&decoder.finish()?);
        Ok(text)
    }

    pub fn stops(&self) -> &BTreeSet<TokenId> {
        self.engine.host().tokenizer().stop_tokens()
    }

    pub async fn memory(&self) -> Result<Value, String> {
        let bytes = active(
            &self
                .engine
                .client()
                .observe()
                .await
                .map_err(message)?
                .census,
        );
        let peak = self.peak.fetch_max(bytes, Ordering::Relaxed).max(bytes);
        Ok(json!({"active":bytes,"cache":0,"peak":peak}))
    }

    pub async fn close(self) {
        let client = self.engine.client();
        let _ = client.shutdown();
        client.closed().await;
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Generation {
    prompt_tokens: Vec<TokenId>,
    max_tokens: Option<i64>,
    temperature: Option<f32>,
    top_p: Option<f32>,
    top_k: Option<u64>,
    min_p: Option<f32>,
    seed: Option<u64>,
    stop_tokens: Option<BTreeSet<TokenId>>,
}

fn random_seed() -> Result<u64, String> {
    let mut bytes = [0; 8];
    fs::File::open("/dev/urandom")
        .and_then(|mut file| file.read_exact(&mut bytes))
        .map_err(message)?;
    Ok(u64::from_ne_bytes(bytes))
}

impl Generation {
    pub async fn run(self, engine: &ReadyEngine, id: u64) -> Result<Value, String> {
        // Swift sends a signed Int. Only an omitted limit is unbounded.
        // Finish before prefill so the prompt is not charged to the caller.
        let limit = self.max_tokens.unwrap_or(i64::MAX);
        if limit <= 0 {
            return Ok(completion(0, 0, 0, None, 0.0, 0.0));
        }
        let started = Instant::now();
        let host = engine.host();
        let prompt = self.prompt_tokens.len();
        let decoder = &host.definition().decoder;
        let input = host
            .prepare_input(self.prompt_tokens, vec![], &[])
            .map_err(message)?;
        let temperature = self.temperature.unwrap_or(1.0);
        let sampling = if temperature == 0.0 {
            Sampling::Greedy
        } else {
            Sampling::Categorical
        };
        let stops = self
            .stop_tokens
            .as_ref()
            .unwrap_or_else(|| host.tokenizer().stop_tokens());
        let options = Options {
            max_tokens: limit.min(i64::from(i32::MAX)) as usize,
            output_capacity: 16,
            context_limit: decoder.context_limit as usize,
            vocabulary: decoder.vocabulary as usize,
            // Magnitude suppresses its stop IDs from publication. Test them
            // here so Pico receives the actual terminating ID for tool turns.
            stop_tokens: BTreeSet::new(),
            suppressed_tokens: host.tokenizer().suppressed_tokens().clone(),
            sampling,
            shaping: Shaping {
                temperature,
                // MLX treats top-p zero and top-k at or above vocabulary
                // size as no filter. Normalize before narrowing Swift's Int.
                top_p: self.top_p.filter(|p| *p != 0.0).unwrap_or(1.0),
                top_k: self.top_k.filter(|k| *k < decoder.vocabulary).unwrap_or(0) as u32,
                min_p: self.min_p.unwrap_or(0.0),
                ..Shaping::default()
            }
            .validate()?,
            seed: match self.seed {
                Some(seed) => seed,
                None => random_seed()?,
            },
            forced_quantum: 0,
            method: engine.ready_info().model.method.policy().resolve(sampling),
            end_of_generation: EndOfGeneration::Stop,
            reasoning_budget: None,
        };
        // The pipe has no account ID with which to partition cached data.
        let mut stream = engine
            .client()
            .admit(RequestOptions {
                input,
                options,
                constraint: None,
                retention: PrefixRetention::Transient,
                output_capacity: 16,
            })
            .await
            .map_err(message)?;
        let mut first = None;
        let mut count = 0;
        let mut stop = None;
        let mut cached = 0;
        while stop.is_none() {
            match stream.receive().await {
                Some(RequestEvent::Output(batch)) => {
                    let mut tokens = Vec::with_capacity(batch.len());
                    for item in batch {
                        first.get_or_insert_with(Instant::now);
                        if stops.contains(&item.token) {
                            stop = Some(item.token);
                            break;
                        }
                        tokens.push(item.token);
                    }
                    if !tokens.is_empty() {
                        count += tokens.len();
                        super::reply(id, json!({"engineEvent":{"_0":{"tokens":{"_0":tokens}}}}))
                            .map_err(message)?;
                    }
                }
                Some(RequestEvent::Completed { finish, usage, .. }) => {
                    match finish {
                        FinishReason::Cancelled => return Ok(json!({"ended":{}})),
                        FinishReason::Failed => return Err("generation failed".into()),
                        FinishReason::Stop => return Err("unexpected engine stop".into()),
                        FinishReason::Length | FinishReason::Context => {}
                    }
                    cached = usage.cached_tokens;
                    break;
                }
                Some(RequestEvent::Failed(error)) => return Err(message(error)),
                None => return Err("generation ended without a result".into()),
            }
        }
        // Dropping the stream cancels any remaining work after a stop ID.
        let first = first.unwrap_or_else(Instant::now);
        Ok(completion(
            prompt,
            cached,
            count,
            stop,
            first.duration_since(started).as_secs_f64(),
            first.elapsed().as_secs_f64(),
        ))
    }
}

fn completion(
    prompt: usize,
    cached: usize,
    count: usize,
    stop: Option<TokenId>,
    prompt_time: f64,
    generation_time: f64,
) -> Value {
    let reason = if stop.is_some() {
        json!({"stop":{}})
    } else {
        json!({"length":{}})
    };
    let result = json!({
        "reason": reason, "stopToken": stop, "generatedTokenCount": count,
        "promptTokenCount": prompt.saturating_sub(cached), "cachedPromptTokenCount": cached,
        "promptTime": prompt_time, "generationTime": generation_time
    });
    json!({"engineEvent":{"_0":{"finished":{"_0":result}}}})
}
