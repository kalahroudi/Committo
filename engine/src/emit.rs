//! NDJSON events on stdout. Each line is flushed so the app sees progress immediately.

use std::io::Write;

pub fn event(kind: &str, mut body: serde_json::Value) {
    if let Some(obj) = body.as_object_mut() {
        obj.insert("event".into(), serde_json::Value::String(kind.into()));
    }
    let mut out = std::io::stdout().lock();
    // A closed stdout means the app went away; there is nobody left to tell.
    let _ = serde_json::to_writer(&mut out, &body);
    let _ = out.write_all(b"\n");
    let _ = out.flush();
}
