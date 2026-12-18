use base64::{engine::general_purpose::STANDARD, Engine};
use quick_xml::{events::Event, Reader};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{io::Read, path::Path};

pub const TYPES: &[&str] = &[
    "md", "markdown", "txt", "pdf", "docx", "csv", "json", "yaml", "yml", "log", "py", "js", "ts",
    "rs", "go", "java", "cpp", "html", "css", "png", "jpg", "jpeg", "bmp",
];
const MAX: u64 = 12 * 1024 * 1024;

fn word(bytes: &[u8]) -> Result<String, String> {
    let mut archive =
        zip::ZipArchive::new(std::io::Cursor::new(bytes)).map_err(|_| "Invalid Word document")?;
    let file = archive
        .by_name("word/document.xml")
        .map_err(|_| "Missing Word document body")?;
    let mut data = String::new();
    file.take(MAX + 1)
        .read_to_string(&mut data)
        .map_err(|_| "Could not read Word document")?;
    if data.len() as u64 > MAX {
        return Err("Word document is too large".into());
    }
    let mut reader = Reader::from_str(&data);
    let mut text = String::new();
    let mut visible = false;
    loop {
        match reader.read_event().map_err(|_| "Invalid Word markup")? {
            Event::Start(e) if e.local_name().as_ref() == b"t" => visible = true,
            Event::Text(e) if visible => text.push_str(&e.decode().map_err(|_| "Invalid text")?),
            Event::GeneralRef(e) if visible => {
                let entity = format!("&{};", e.decode().map_err(|_| "Invalid entity")?);
                text.push_str(
                    &quick_xml::escape::unescape(&entity).map_err(|_| "Invalid XML entity")?,
                );
            }
            Event::End(e) if e.local_name().as_ref() == b"t" => visible = false,
            Event::End(e) if e.local_name().as_ref() == b"p" => text.push('\n'),
            Event::Empty(e) if matches!(e.local_name().as_ref(), b"tab" | b"br") => text.push(' '),
            Event::Eof => break,
            _ => {}
        }
    }
    Ok(text)
}

pub fn read(path: &Path, trust: bool) -> Result<Value, String> {
    let name = path
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or("Invalid filename")?;
    let ext = path
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_lowercase();
    if !TYPES.contains(&ext.as_str()) {
        return Err("Unsupported file type".into());
    }
    let file = std::fs::File::open(path).map_err(|_| "Cannot open file")?;
    let mut bytes = Vec::new();
    file.take(MAX + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| "Cannot read file")?;
    if bytes.len() as u64 > MAX {
        return Err("Choose a file under 12 MiB".into());
    }
    let hash = format!("{:x}", Sha256::digest(path.to_string_lossy().as_bytes()));
    let uri = format!("desktop/{}/{name}", &hash[..24]);
    let text = match ext.as_str() {
        "pdf" => {
            let pdf = lopdf::Document::load_mem(&bytes).map_err(|_| "Cannot open PDF")?;
            if pdf.is_encrypted() {
                return Err("Unlock the PDF before importing".into());
            }
            pdf.extract_text_with_limit(
                &pdf.get_pages().into_keys().collect::<Vec<_>>(),
                MAX as usize,
            )
            .map_err(|_| "No readable PDF text layer")?
        }
        "docx" => word(&bytes)?,
        "png" | "jpg" | "jpeg" | "bmp" => {
            return Ok(json!({"uri":uri,"image":STANDARD.encode(bytes),"trust":trust}))
        }
        _ => String::from_utf8(bytes).map_err(|_| "Expected a UTF-8 text file")?,
    };
    if text.trim().is_empty() {
        return Err("No text found. Scanned documents need OCR first.".into());
    }
    if text.len() > 8_000_000 {
        return Err("Split the document into smaller parts (8 MB of text each)".into());
    }
    Ok(json!({"uri":uri,"text":text.replace('\0',""),"trust":trust}))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Cursor, Write};
    #[test]
    fn word_text_and_paragraphs() {
        let mut archive = zip::ZipWriter::new(Cursor::new(Vec::new()));
        archive
            .start_file(
                "word/document.xml",
                zip::write::SimpleFileOptions::default(),
            )
            .unwrap();
        archive.write_all(b"<w:document><w:p><w:t>tea &amp; coffee</w:t></w:p><w:p><w:t>breakfast</w:t></w:p></w:document>").unwrap();
        let bytes = archive.finish().unwrap().into_inner();
        assert_eq!(word(&bytes).unwrap(), "tea & coffee\nbreakfast\n");
        assert!(word(b"invalid").is_err());
    }
}
