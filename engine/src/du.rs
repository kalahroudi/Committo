//! `du`: the size and file count of each given path, for previews such as "what would clean remove".
//!
//! Paths arrive NUL-separated on stdin, relative to `<root>`. A folder counts its regular files at
//! any depth (hidden ones and nested `.git` included); symlinks inside it are not followed or
//! counted. Anything that is not a folder counts as one file of its own (link) size.

use crate::args::Args;
use crate::emit;
use crate::priority;
use std::io::Read;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Condvar, Mutex};

#[derive(Default)]
struct Total {
    bytes: AtomicU64,
    files: AtomicU64,
}

/// Folders waiting to be read, and how many are being read right now (they may add more).
struct Queue {
    pending: Vec<(usize, PathBuf)>,
    busy: usize,
}

fn walk(queue: &Mutex<Queue>, wake: &Condvar, totals: &[Total]) {
    loop {
        let (index, dir) = {
            let mut q = queue.lock().unwrap_or_else(|e| e.into_inner());
            loop {
                if let Some(job) = q.pending.pop() {
                    q.busy += 1;
                    break job;
                }
                if q.busy == 0 {
                    return;
                }
                q = wake.wait(q).unwrap_or_else(|e| e.into_inner());
            }
        };
        let mut subdirs = Vec::new();
        let (mut bytes, mut files) = (0u64, 0u64);
        // An unreadable folder contributes nothing, like the app's own walk.
        if let Ok(entries) = std::fs::read_dir(&dir) {
            for entry in entries.flatten() {
                let Ok(kind) = entry.file_type() else {
                    continue;
                };
                if kind.is_dir() {
                    subdirs.push((index, entry.path()));
                } else if kind.is_file() {
                    bytes += entry.metadata().map(|m| m.len()).unwrap_or(0);
                    files += 1;
                }
            }
        }
        totals[index].bytes.fetch_add(bytes, Ordering::Relaxed);
        totals[index].files.fetch_add(files, Ordering::Relaxed);
        let mut q = queue.lock().unwrap_or_else(|e| e.into_inner());
        q.pending.append(&mut subdirs);
        q.busy -= 1;
        drop(q);
        wake.notify_all();
    }
}

pub fn run(args: &Args) -> Result<(), String> {
    let root = PathBuf::from(args.path()?);
    if !root.is_dir() {
        return Err(format!("{} is not a folder", root.display()));
    }
    let mut input = String::new();
    std::io::stdin()
        .read_to_string(&mut input)
        .map_err(|e| e.to_string())?;
    let paths: Vec<&str> = input.split('\0').filter(|p| !p.is_empty()).collect();
    let threads = args
        .flag_usize("threads", priority::default_threads())?
        .max(1);

    let totals: Vec<Total> = paths.iter().map(|_| Total::default()).collect();
    let mut pending = Vec::new();
    for (i, rel) in paths.iter().enumerate() {
        let full = root.join(rel.trim_end_matches('/'));
        match std::fs::symlink_metadata(&full) {
            Ok(m) if m.is_dir() => pending.push((i, full)),
            meta => {
                totals[i]
                    .bytes
                    .store(meta.map(|m| m.len()).unwrap_or(0), Ordering::Relaxed);
                totals[i].files.store(1, Ordering::Relaxed);
            }
        }
    }
    let queue = Mutex::new(Queue { pending, busy: 0 });
    let wake = Condvar::new();
    std::thread::scope(|s| {
        for _ in 0..threads {
            s.spawn(|| walk(&queue, &wake, &totals));
        }
    });

    let sizes: Vec<[u64; 2]> = totals
        .iter()
        .map(|t| {
            [
                t.bytes.load(Ordering::Relaxed),
                t.files.load(Ordering::Relaxed),
            ]
        })
        .collect();
    emit::event("done", serde_json::json!({ "sizes": sizes }));
    Ok(())
}
