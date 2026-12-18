// Framework availability is optional, including on macOS. Keep the desktop
// usable on machines without Apple Intelligence or on older versions of macOS.
use serde_json::Value;
use std::{process::Stdio, time::Duration};
use tokio::{io::AsyncWriteExt, process::Command, time::timeout};

fn command() -> Option<Command> {
    let exe = std::env::current_exe()
        .ok()?
        .with_file_name("qm-apple-model");
    if !exe.is_file() {
        return None;
    }
    let mut c = Command::new(exe);
    c.kill_on_drop(true);
    Some(c)
}

pub async fn available() -> bool {
    let Some(mut c) = command() else { return false };
    matches!(timeout(Duration::from_secs(3),c.arg("--check").status()).await,Ok(Ok(status)) if status.success())
}

pub async fn generate(text: &str, recall: &Value) -> Option<String> {
    let mut prompt = String::from("Evidence:\n");
    for (i, item) in recall["refs"].as_array()?.iter().take(6).enumerate() {
        let excerpt: String = item["text"].as_str()?.chars().take(660).collect();
        prompt.push_str(&format!("[{}] {}\n", i + 1, excerpt));
    }
    prompt.push_str("\nRecent chat:\n");
    let messages = recall["recent"].as_array()?;
    for m in messages.iter().skip(messages.len().saturating_sub(4)) {
        prompt.push_str(m["role"].as_str()?);
        prompt.push_str(": ");
        prompt.extend(m["content"].as_str()?.chars().take(400));
        prompt.push('\n');
    }
    prompt.push_str("\nUser request: ");
    prompt.push_str(text);
    let mut task = command()?
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .ok()?;
    task.stdin.take()?.write_all(prompt.as_bytes()).await.ok()?;
    let output = timeout(Duration::from_secs(90), task.wait_with_output())
        .await
        .ok()?
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let answer = String::from_utf8(output.stdout).ok()?.trim().to_owned();
    (!answer.is_empty()).then_some(answer)
}
