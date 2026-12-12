//! Bind one local GGUF to a Magnitude numerical worker and its tokenizer.
use magnitude_artifacts::gguf;
use magnitude_engine::{
    census::AllocationCensus,
    composition::{
        start_in_process, EngineConfiguration, ReadyEngine, ResolvedEngineConfiguration,
    },
    inputs::SpecialTokens,
    options::{standard_service_limits, ModelPolicy, PackageOptions, ProjectorSelection},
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
    fn weights(&self) -> Result<PathBuf, String> {
        let root = directory(&self.directory)?;
        let mut weights = None;
        for entry in fs::read_dir(root).map_err(message)? {
            let entry = entry.map_err(message)?;
            let path = entry.path();
            if !path
                .extension()
                .is_some_and(|s| s.eq_ignore_ascii_case("gguf"))
                || entry.file_name().as_encoded_bytes().starts_with(b".")
                || !entry.file_type().map_err(message)?.is_file()
            {
                continue;
            }
            if weights.replace(path).is_some() {
                return Err("expected one GGUF, found multiple files".into());
            }
        }
        weights.ok_or_else(|| "the directory needs one local GGUF file".into())
    }

    pub fn resolve(&self) -> Result<ResolvedEngineConfiguration, String> {
        let path = self.weights()?;
        // Refuse an incomplete split before the loader follows sibling paths.
        let header = gguf::inspect_header(&path).map_err(message)?;
        if gguf::resolve_shard_paths(std::slice::from_ref(&path), &header)
            .map_err(message)?
            .len()
            != 1
        {
            return Err("split GGUF files are unsupported".into());
        }
        drop(header);
        EngineConfiguration {
            package: PackageOptions::single(path, ProjectorSelection::Disabled, None),
            model: ModelPolicy::default(),
            context_tokens: None,
            service: standard_service_limits(),
            path: ExecutionPath::Native,
            device: DeviceRequest::Automatic,
            kernel_cache: None,
            release: ReleaseRate::of_machine(None),
        }
        .resolve()
        .map_err(message)
    }

    pub fn load_bytes(&self) -> Result<u64, String> {
        let resolved = self.resolve()?;
        let devices = seismic::Devices::discover(&[]).map_err(message)?;
        let plan = resolved.manifest.preview(&devices).map_err(message)?;
        Ok(plan.required_bytes)
    }

    pub fn open(&self) -> Result<Loaded, String> {
        let resolved = self.resolve()?;
        // With no tuning cache Magnitude always uses its canonical kernels.
        let worker = Command::new(std::env::current_exe().map_err(message)?);
        let engine = start_in_process(resolved, worker, |_| {}).map_err(message)?;
        let peak = AtomicU64::new(active(&engine.ready_info().census));
        Ok(Loaded {
            engine: Arc::new(engine),
            peak,
        })
    }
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
