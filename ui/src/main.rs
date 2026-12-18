#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]
#[cfg(target_os = "macos")]
mod apple;
mod files;
mod providers;

use providers::{configure, discover, Providers};
use serde_json::{json, Value};
use std::process::Stdio;
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines},
    process::{Child, ChildStdin, ChildStdout, Command},
    sync::Mutex,
};

type Response = Result<Value, String>;
const STOPPED: &str =
    "Cannot open memory. Close any other writer using this QuixiMind database, then retry.";

struct Pipe {
    _runtime: Child,
    input: ChildStdin,
    output: Lines<BufReader<ChildStdout>>,
}
impl Pipe {
    fn start() -> Result<Self, String> {
        let dir = std::env::current_exe().map_err(|e| e.to_string())?;
        let exe = dir.with_file_name(format!("qm-runtime{}", std::env::consts::EXE_SUFFIX));
        let mut cmd = Command::new(exe);
        cmd.arg("desktop")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped());
        #[cfg(windows)]
        cmd.creation_flags(0x08000000);
        let mut child = cmd
            .spawn()
            .map_err(|_| "Missing qm-runtime. Install the full QuixiMind package.")?;
        Ok(Self {
            input: child.stdin.take().unwrap(),
            output: BufReader::new(child.stdout.take().unwrap()).lines(),
            _runtime: child,
        })
    }
    async fn send(&mut self, action: &str, input: Value) -> Result<Value, ()> {
        let mut line = json!({"action":action,"input":input}).to_string();
        line.push('\n');
        self.input
            .write_all(line.as_bytes())
            .await
            .map_err(|_| ())?;
        let reply = self.output.next_line().await.map_err(|_| ())?.ok_or(())?;
        serde_json::from_str(&reply).map_err(|_| ())
    }
}

#[derive(Default)]
struct Memory(Mutex<Option<Pipe>>);
impl Memory {
    async fn call(&self, action: &str, input: Value) -> Response {
        let mut conn = self.0.lock().await;
        if conn.is_none() {
            *conn = Some(Pipe::start()?)
        }
        match conn.as_mut().unwrap().send(action, input).await {
            Ok(value) => {
                if let Some(error) = value["error"].as_str() {
                    Err(error.into())
                } else {
                    Ok(value["result"].clone())
                }
            }
            Err(()) => {
                *conn = None;
                Err(STOPPED.into())
            }
        }
    }
}
#[tauri::command]
async fn memory(db: tauri::State<'_, Memory>, action: String, input: Value) -> Response {
    match action.as_str() {
        "sample" => {
            db.call(
                "ingest",
                json!({
                    "uri":"desktop/000000000000000000000000/Orchard.md","trust":true,
                    "text":include_str!("../Orchard.md")
                }),
            )
            .await
        }
        "search" | "home" | "thread" | "document" | "pin" | "unpin" | "forget" => {
            db.call(&action, input).await
        }
        _ => Err("Invalid memory action".into()),
    }
}

#[tauri::command]
async fn ingest(db: tauri::State<'_, Memory>, trust: bool) -> Response {
    let Some(paths) = rfd::AsyncFileDialog::new()
        .set_title("Ingest into QuixiMind")
        .add_filter("Documents, images and code", files::TYPES)
        .pick_files()
        .await
    else {
        return Ok(json!([]));
    };
    let mut results = Vec::new();
    for item in paths {
        let name = item.file_name();
        let path = item.path().to_owned();
        let parsed = tauri::async_runtime::spawn_blocking(move || files::read(&path, trust))
            .await
            .map_err(|_| "Could not process document")?;
        let outcome = match parsed {
            Ok(file) => db.call("ingest", file).await,
            Err(e) => Err(e),
        };
        results.push(match outcome{
            Ok(r)=>json!({"name":name,"id":r["source_id"],"chunks":r["chunks_created"],"unchanged":r["unchanged"]}),
            Err(e)=>json!({"name":name,"error":e}),
        });
    }
    Ok(Value::Array(results))
}

fn local_answer(text: &str, recall: &Value, pinned: bool) -> String {
    if pinned {
        return "Saved to core memory. I’ll include this in new chats, too.".into();
    }
    let mut output = Vec::new();
    for (i, item) in recall["refs"]
        .as_array()
        .into_iter()
        .flatten()
        .take(3)
        .enumerate()
    {
        let body = item["text"].as_str().unwrap_or("");
        let mut snippet = body.chars().take(500).collect::<String>();
        if snippet.len() < body.len() {
            snippet.push('…')
        }
        output.push(format!("{snippet} [{}]", i + 1));
    }
    if output.is_empty() {
        if text.ends_with('?') {
            "I couldn’t find a matching passage. Try a keyword from a chat, or ingest a document to search it.".into()
        } else {
            "Saved this conversation. Ask me about it in a new chat, or pin the message to keep it in core memory.".into()
        }
    } else {
        format!(
            "Here’s what I found in your memory:\n\n{}",
            output.join("\n\n")
        )
    }
}

#[tauri::command]
async fn ask(
    db: tauri::State<'_, Memory>,
    providers: tauri::State<'_, Providers>,
    id: String,
    message: String,
    reply: String,
    text: String,
    provider: String,
    model: String,
) -> Response {
    let text = text.trim();
    if text.is_empty() || text.chars().count() > 16000 {
        return Err("Enter a message up to 16,000 characters.".into());
    }
    // Commit the user's words before network inference, including on provider failure.
    let saved = db
        .call(
            "record",
            json!({"id":id,"message":message,"role":"user","text":text}),
        )
        .await?;
    let intent = text.to_lowercase();
    let pin = saved["safe"] == true
        && text.chars().count() <= 1375
        && (intent.starts_with("remember ") || intent.starts_with("remember:"))
        && !intent.ends_with('?');
    if pin {
        db.call("pin", json!({"id":saved["chunk_id"]})).await?;
    }
    let recall = if saved["safe"] == true {
        db.call(
            "recall",
            json!({"id":id,"turn":saved["chunk_id"],"text":text}),
        )
        .await?
    } else {
        json!({"refs":[],"recent":[],"hybrid":false})
    };
    let mut used_model = model.clone();
    let answer = if saved["safe"] != true {
        used_model = "Safety screen".into();
        "Saved locally. This message triggered the safety screen, so I skipped recall and chat generation.".into()
    } else if provider == "Memory" || pin {
        used_model = "Memory search".into();
        local_answer(text, &recall, pin)
    } else if provider == "Apple" {
        #[cfg(target_os = "macos")]
        let generated = apple::generate(text, &recall).await;
        #[cfg(not(target_os = "macos"))]
        let generated: Option<String> = None;
        generated.unwrap_or_else(|| {
            used_model = "Memory search · Apple model unavailable".into();
            local_answer(text, &recall, pin)
        })
    } else {
        providers.complete(&provider, &model, text, &recall).await?
    };
    let mut citations = recall["refs"].clone();
    for r in citations.as_array_mut().unwrap() {
        r.as_object_mut().unwrap().remove("text");
    }
    db.call("record",json!({"id":id,"message":reply,"role":"assistant","text":answer,"model":used_model,"citations":citations})).await?;
    Ok(recall)
}

fn main() {
    tauri::Builder::default()
        .manage(Memory::default())
        .manage(Providers::default())
        .invoke_handler(tauri::generate_handler![
            memory, ingest, discover, configure, ask
        ])
        .run(tauri::generate_context!())
        .expect("QuixiMind could not start");
}
