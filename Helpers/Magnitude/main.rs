//! EngineRouter's token protocol, running inside the companion's isolated worker.
//! The default Magnitude kernels require no tuning cache, service, or network.
#[path = "inference.rs"]
pub(crate) mod inference;

use inference::{Generation, Loaded, Model};
use magnitude_generation::TokenId;
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    io::{self, Read, Write},
};
use tokio::{
    sync::{mpsc, oneshot},
    task::JoinSet,
};

const CONTRACT: u64 = 1;
const MAX_FRAME: usize = 64 << 20;
const NAME: &str = "magnitude";
const VERSION: &str = env!("MAGNITUDE_VERSION");

fn description() -> Value {
    json!({
        "name": NAME,
        "buildInfo": {"revision": env!("MAGNITUDE_REVISION"), "tag": VERSION, "dirty": true},
        "modelSupport": {
            "architectures": ["lfm2", "lfm2_moe", "lfm3", "qwen3_5", "qwen3_5_text", "qwen3_5_moe",
                              "llama", "gemma4", "inkling2", "inkling2_loop", "nemotron_h",
                              "deepseek_v41", "deepseek41"],
            "weightFormats": ["gguf"]
        },
        "samplingSettings": ["topK", "minP", "seed"],
        "isExclusive": true,
        "acceptsMemoryLimit": false
    })
}

// Match EngineRouterRemote/Messages.swift. Decode the ID even for unknown calls
// so a peer running a different version gets a refusal instead of hanging.
#[derive(Deserialize)]
struct Request {
    id: u64,
    call: Value,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", rename_all_fields = "camelCase")]
enum Call {
    Hello {
        contract_version: u64,
    },
    WaitForClosingModels {},
    CanServe {
        engine: String,
        model: Model,
    },
    LoadBytes {
        engine: String,
        model: Model,
    },
    MinimumMemoryLimit {
        engine: String,
        model: Model,
    },
    Open {
        engine: String,
        model: Model,
        memory_limit: Option<u64>,
    },
    ResetCrashCount {
        engine: String,
    },
    Tokenize {
        model: u64,
        text: String,
    },
    Detokenize {
        model: u64,
        tokens: Vec<TokenId>,
    },
    Generate {
        model: u64,
        request: Generation,
    },
    Cancel {
        request: u64,
    },
    StopTokens {
        model: u64,
    },
    Memory {
        model: u64,
    },
    Trim {
        model: u64,
    },
    Close {
        model: u64,
    },
}

fn read_request(input: &mut impl Read) -> io::Result<Request> {
    let mut prefix = [0; 4];
    input.read_exact(&mut prefix)?;
    let size = u32::from_be_bytes(prefix) as usize;
    if size > MAX_FRAME {
        return Err(io::Error::other("oversized request"));
    }
    let mut frame = vec![0; size];
    input.read_exact(&mut frame)?;
    Ok(serde_json::from_slice(&frame)?)
}

fn failure(error: impl ToString) -> Value {
    json!({"failure": {"_0": {"message": {"_0": format!("Magnitude: {}", error.to_string())}}}})
}

// A single-threaded runtime writes *all* answers, including stream events.
fn reply(id: u64, result: Value) -> io::Result<()> {
    let mut data = serde_json::to_vec(&json!({"id": id, "result": result}))?;
    if data.len() > MAX_FRAME {
        data = serde_json::to_vec(&json!({"id": id, "result": failure("oversized answer")}))?;
    }
    let mut output = io::stdout().lock();
    output.write_all(&(data.len() as u32).to_be_bytes())?;
    output.write_all(&data)?;
    output.flush()
}

#[derive(Default)]
struct Server {
    connected: bool,
    handle: u64,
    loaded: Option<Loaded>,
    // Dropping a sender cancels a pending admission or a running generation.
    stops: HashMap<u64, oneshot::Sender<()>>,
    streams: JoinSet<io::Result<u64>>,
}

fn check_name(engine: &str) -> Result<(), String> {
    if engine == NAME {
        Ok(())
    } else {
        Err(format!("unknown engine {engine}"))
    }
}

impl Server {
    fn model(&self, handle: u64) -> Result<&Loaded, String> {
        self.loaded
            .as_ref()
            .filter(|_| handle == self.handle)
            .ok_or_else(|| "the model is closed".into())
    }

    async fn close(&mut self) {
        self.stops.clear();
        while let Some(result) = self.streams.join_next().await {
            // A broken output pipe must not prevent a shutdown.
            let _ = result;
        }
        if let Some(loaded) = self.loaded.take() {
            loaded.close().await;
        }
    }

    async fn call(&mut self, id: u64, call: Value) -> Result<Option<Value>, String> {
        use Call::*;
        let Ok(call) = serde_json::from_value::<Call>(call) else {
            return Ok(Some(json!({"unreadable":{"contractVersion":CONTRACT}})));
        };
        if !self.connected && !matches!(call, Hello { .. }) {
            return Err("expected a version handshake first".into());
        }
        let result = match call {
            Hello { contract_version } => {
                if contract_version != CONTRACT {
                    return Ok(Some(json!({"unreadable":{"contractVersion":CONTRACT}})));
                }
                if self.connected {
                    return Err("already connected".into());
                }
                self.connected = true;
                json!({"hello":{"contractVersion":CONTRACT,"version":VERSION,
                    "engines":[description()],"closingModels":[]}})
            }
            WaitForClosingModels {} => json!({"done":{}}),
            ResetCrashCount { engine } => {
                check_name(&engine)?;
                json!({"done":{}})
            }
            CanServe { engine, model } => {
                json!({"bool":{"_0":engine == NAME && model.resolve().is_ok()}})
            }
            LoadBytes { engine, model } | MinimumMemoryLimit { engine, model } => {
                check_name(&engine)?;
                json!({"number":{"_0": model.load_bytes()?}})
            }
            Open {
                engine,
                model,
                memory_limit,
            } => {
                check_name(&engine)?;
                if self.loaded.is_some() {
                    return Err("close the current model first".into());
                }
                if memory_limit.is_some() {
                    return Err("a fixed memory limit is unsupported".into());
                }
                self.loaded = Some(model.open()?);
                self.handle += 1;
                json!({"opened":{"model":self.handle,"acceptsStopTokens":true,"isChat":false}})
            }
            Close { model } => {
                self.model(model)?;
                self.close().await;
                json!({"done":{}})
            }
            Tokenize { model, text } => json!({"tokens":{"_0":self.model(model)?.encode(&text)?}}),
            Detokenize { model, tokens } => {
                json!({"text":{"_0":self.model(model)?.decode(tokens)?}})
            }
            StopTokens { model } => json!({"stopTokens":{"_0":self.model(model)?.stops()}}),
            Memory { model } => json!({"memory":{"_0":self.model(model)?.memory().await?}}),
            Trim { model } => {
                self.model(model)?;
                // The runtime manages its own elastic buffers.
                json!({"number":{"_0":0}})
            }
            Cancel { request } => {
                self.stops.remove(&request);
                return Ok(None);
            }
            Generate { model, request } => {
                let engine = self.model(model)?.engine.clone();
                let (stop, cancelled) = oneshot::channel();
                self.stops.insert(id, stop);
                self.streams.spawn(async move {
                    let result = tokio::select! {
                        biased;
                        _ = cancelled => json!({"ended":{}}),
                        result = request.run(&engine, id) => result.unwrap_or_else(failure),
                    };
                    reply(id, result)?;
                    Ok(id)
                });
                return Ok(None);
            }
        };
        Ok(Some(result))
    }

    async fn serve(mut self, mut input: mpsc::Receiver<Request>) -> io::Result<()> {
        loop {
            tokio::select! {
                Some(done) = self.streams.join_next(), if !self.streams.is_empty() => {
                    self.stops.remove(&done??);
                }
                request = input.recv() => {
                    let Some(Request {id, call}) = request else { break };
                    match self.call(id, call).await {
                        Ok(Some(value)) => reply(id, value)?,
                        Err(error) => reply(id, failure(error))?,
                        Ok(None) => {}
                    }
                }
            }
        }
        self.close().await;
        Ok(())
    }
}

// Same private launch prefix as WorkerAccess.swift. The CFURL references
// own their implicit extensions for the lifetime of this short-lived process.
pub(crate) const FOLDER_COUNT: &str = "ENGINE_ROUTER_FOLDER_COUNT";

// The agent's marker is never meaningful on the native preparation pipe.
pub(crate) const PREPARE_COUNT: &str = "ENGINE_ROUTER_PREPARE_FOLDER_COUNT";

pub(crate) fn receive_folders(forward: bool) -> io::Result<()> {
    use std::ffi::c_void;
    type Ref = *const c_void;
    #[link(name = "CoreFoundation", kind = "framework")]
    unsafe extern "C" {
        fn CFDataCreate(allocator: Ref, bytes: *const u8, length: isize) -> Ref;
        fn CFURLCreateByResolvingBookmarkData(
            allocator: Ref, data: Ref, options: usize, relative: Ref, keys: Ref,
            stale: *mut u8, error: *mut Ref,
        ) -> Ref;
        fn CFURLCreateBookmarkData(
            allocator: Ref, url: Ref, options: usize, keys: Ref, relative: Ref, error: *mut Ref,
        ) -> Ref;
        fn CFDataGetLength(data: Ref) -> isize;
        fn CFDataGetBytePtr(data: Ref) -> *const u8;
        fn CFRelease(value: Ref);
    }
    let marker = if forward { FOLDER_COUNT } else { PREPARE_COUNT };
    let Ok(value) = std::env::var(marker) else { return Ok(()) };
    let count = match value.as_str() {
        "1" => 1, "2" => 2, _ => return Err(io::Error::other("invalid folder count")),
    };
    let mut input = io::stdin().lock();
    let mut grants = Vec::new();
    for _ in 0..count {
        let mut prefix = [0; 4];
        input.read_exact(&mut prefix)?;
        let size = u32::from_be_bytes(prefix) as usize;
        if !(1..=1 << 20).contains(&size) { return Err(io::Error::other("invalid bookmark size")); }
        let mut bytes = vec![0; size];
        input.read_exact(&mut bytes)?;
        let null = std::ptr::null();
        unsafe {
            let data = CFDataCreate(null, bytes.as_ptr(), size as isize);
            if data.is_null() { return Err(io::Error::other("missing bookmark")); }
            let url = CFURLCreateByResolvingBookmarkData(
                null, data, 1 << 8, null, null, &mut 0, std::ptr::null_mut(),
            );
            CFRelease(data);
            if url.is_null() { return Err(io::Error::other("cannot access model library")); }
            if forward {
                // Issue a new implicit grant from the resolved URL for the next exec.
                let grant = CFURLCreateBookmarkData(null, url, 0, null, null, std::ptr::null_mut());
                if grant.is_null() {
                    return Err(io::Error::other("cannot share model library"));
                }
                let length = CFDataGetLength(grant);
                if !(1..=1 << 20).contains(&length) {
                    CFRelease(grant);
                    return Err(io::Error::other("invalid child bookmark size"));
                }
                grants.extend_from_slice(&(length as u32).to_be_bytes());
                grants.extend_from_slice(std::slice::from_raw_parts(
                    CFDataGetBytePtr(grant), length as usize,
                ));
                CFRelease(grant);
            }
        }
    }
    if forward {
        magnitude_engine::worker::CHILD_PREFIX
            .set((count, grants))
            .map_err(|_| io::Error::other("duplicate folder grants"))?;
    }
    Ok(())
}

fn main() -> io::Result<()> {
    match std::env::args().nth(1).as_deref() {
        Some("--serve-engine") => receive_folders(true)?,
        Some("--prepare-worker") => receive_folders(false)?,
        _ => {}
    }
    magnitude_executor::main("enginerouter-magnitude", || {
        match std::env::args().nth(1).as_deref() {
            Some("--prepare-worker") => {
                use magnitude_engine::worker::{
                    serve_worker, transport::worker_process_transport, WorkerExit,
                };
                let served = serve_worker(worker_process_transport()?);
                let ok = matches!(&served.exit, WorkerExit::Prepared | WorkerExit::Shutdown);
                served.end_process(i32::from(!ok));
            }
            Some("--describe-engine") => {
                serde_json::to_writer(io::stdout(), &description())?;
                Ok(())
            }
            Some("--serve-engine") => {
                let (tx, rx) = mpsc::channel(8);
                seismic::threads::spawn("engine-reader", move || {
                    let mut input = io::stdin().lock();
                    while let Ok(request) = read_request(&mut input) {
                        if tx.blocking_send(request).is_err() {
                            break;
                        }
                    }
                })?;
                tokio::runtime::Builder::new_current_thread()
                    .build()?
                    .block_on(Server::default().serve(rx))
            }
            _ => Err(io::Error::other(
                "expected --describe-engine or --serve-engine",
            )),
        }
    })
}
