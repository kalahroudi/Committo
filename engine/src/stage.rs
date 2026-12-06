//! `stage`: add a very large set of paths to the index with live progress.
//!
//! `git add -A` over a few hundred thousand files is silent for its whole run. Here one
//! `git update-index --add --remove --replace -z --stdin` process is fed the path list in chunks;
//! the pipe's backpressure means the bytes we have written track what git has hashed, so progress is
//! real ("41,200 of 180,000 files"), and the index is still written exactly once.
//!
//! Measured on 150k files (Apple silicon): same wall time as `git add -A`. Batching `git add`
//! instead was 4x slower (every batch rewrites the whole index), and hashing objects in parallel
//! first did not help (the work is filesystem-bound). The gains are feedback, cancel, background
//! priority and a flat memory profile: paths live in one contiguous buffer, no per-path allocation.

use crate::args::Args;
use crate::emit;
use std::io::{Read, Write};
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

const CHUNK: usize = 256;
const TICK: Duration = Duration::from_millis(100);

/// NUL-separated paths stored back to back, sorted and deduplicated.
pub struct PathList {
    buf: Vec<u8>,
    spans: Vec<(u32, u32)>,
}

impl PathList {
    pub fn from_nul(raw: Vec<u8>) -> PathList {
        let mut spans = Vec::new();
        let mut start = 0usize;
        for (i, b) in raw.iter().enumerate() {
            if *b == 0 {
                if i > start {
                    spans.push((start as u32, (i - start) as u32));
                }
                start = i + 1;
            }
        }
        if start < raw.len() {
            spans.push((start as u32, (raw.len() - start) as u32));
        }
        let at = |s: &(u32, u32)| &raw[s.0 as usize..(s.0 + s.1) as usize];
        spans.sort_by(|a, b| at(a).cmp(at(b)));
        spans.dedup_by(|a, b| at(a) == at(b));
        PathList { buf: raw, spans }
    }
    pub fn get(&self, i: usize) -> &[u8] {
        let s = self.spans[i];
        &self.buf[s.0 as usize..(s.0 + s.1) as usize]
    }
    pub fn len(&self) -> usize {
        self.spans.len()
    }
    /// Paths `from..to` as one NUL-separated chunk; nested repositories (`dir/`) are left out.
    pub fn chunk(&self, from: usize, to: usize) -> Vec<u8> {
        let mut out = Vec::new();
        for i in from..to {
            let p = self.get(i);
            if !p.ends_with(b"/") {
                out.extend_from_slice(p);
                out.push(0);
            }
        }
        out
    }
    /// `ls-files --others` reports an untracked nested repository as `dir/`; git add turns it into a gitlink.
    pub fn nested_repos(&self) -> Vec<String> {
        (0..self.len())
            .map(|i| self.get(i))
            .filter(|p| p.ends_with(b"/"))
            .map(|p| String::from_utf8_lossy(&p[..p.len() - 1]).into_owned())
            .collect()
    }
}

fn git() -> String {
    std::env::var("COMMITTO_GIT").unwrap_or_else(|_| "git".into())
}

fn explain(stderr: &str) -> String {
    if stderr.contains("index.lock") {
        "Another git process is using this repository (index.lock exists). Wait for it to finish, or remove .git/index.lock if nothing else is running.".into()
    } else {
        stderr.trim().to_string()
    }
}

fn pending_paths(repo: &Path) -> Result<Vec<u8>, String> {
    let out = Command::new(git())
        .current_dir(repo)
        .args([
            "ls-files",
            "-z",
            "--others",
            "--modified",
            "--deleted",
            "--exclude-standard",
        ])
        .stderr(Stdio::piped())
        .output()
        .map_err(|e| format!("could not run git: {e}"))?;
    if !out.status.success() {
        return Err(explain(&String::from_utf8_lossy(&out.stderr)));
    }
    Ok(out.stdout)
}

pub fn run(args: &Args) -> Result<(), String> {
    let repo = Path::new(args.path()?);
    if !repo.join(".git").exists() {
        return Err(format!("{} is not a git repository", repo.display()));
    }
    let started = Instant::now();
    let raw = if args.has("paths-from-stdin") {
        let mut v = Vec::new();
        std::io::stdin()
            .read_to_end(&mut v)
            .map_err(|e| e.to_string())?;
        v
    } else {
        emit::event("listing", serde_json::json!({}));
        pending_paths(repo)?
    };
    let list = PathList::from_nul(raw);
    let total = list.len();
    emit::event("start", serde_json::json!({ "total": total }));

    let mut child = Command::new(git())
        .current_dir(repo)
        .args([
            "update-index",
            "--add",
            "--remove",
            "--replace",
            "-z",
            "--stdin",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("could not run git: {e}"))?;
    // Drain stderr on its own thread so a chatty git can never block on a full pipe.
    let mut err_pipe = child.stderr.take().ok_or("no stderr")?;
    let err_reader = std::thread::spawn(move || {
        let mut s = String::new();
        let _ = err_pipe.read_to_string(&mut s);
        s
    });
    let mut write_failed = false;
    {
        let mut stdin = child.stdin.take().ok_or("no stdin")?;
        let (mut done, mut last) = (0usize, Instant::now());
        while done < total {
            let to = (done + CHUNK).min(total);
            if stdin.write_all(&list.chunk(done, to)).is_err() {
                write_failed = true; // git exited early; its stderr says why
                break;
            }
            done = to;
            if last.elapsed() >= TICK || done == total {
                emit::event(
                    "progress",
                    serde_json::json!({ "done": done, "total": total }),
                );
                last = Instant::now();
            }
        }
    }
    let status = child.wait().map_err(|e| e.to_string())?;
    let stderr = err_reader.join().unwrap_or_default();
    if !status.success() || write_failed {
        return Err(explain(&stderr));
    }

    let nested = list.nested_repos();
    if !nested.is_empty() {
        let out = Command::new(git())
            .current_dir(repo)
            .args(["--literal-pathspecs", "add", "--"])
            .args(&nested)
            .output()
            .map_err(|e| e.to_string())?;
        if !out.status.success() {
            return Err(explain(&String::from_utf8_lossy(&out.stderr)));
        }
    }
    emit::event(
        "done",
        serde_json::json!({
            "staged": total,
            "nested_repos": nested,
            "elapsed_ms": started.elapsed().as_millis() as u64,
        }),
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn path_list_dedupes_sorts_and_chunks() {
        let l = PathList::from_nul(b"b\0a\0b\0c d\0".to_vec());
        assert_eq!(l.len(), 3);
        assert_eq!(l.chunk(0, 3), b"a\0b\0c d\0".to_vec());
        assert_eq!(l.chunk(1, 2), b"b\0".to_vec());
    }

    #[test]
    fn nested_repos_are_split_out() {
        let l = PathList::from_nul(b"x\0vendor/lib/\0y".to_vec());
        assert_eq!(l.nested_repos(), vec!["vendor/lib".to_string()]);
        assert_eq!(l.chunk(0, l.len()), b"x\0y\0".to_vec());
    }
}
