//! `secrets`: look for credentials in every file of the working tree (not in history).
//!
//! The rules come as JSON on stdin so the app's `SecurityScanner` stays the only place they are
//! written. In a git repository the files are what git sees (tracked, plus untracked and not
//! ignored); elsewhere the folder is walked honouring ignore files. Binary files and files over
//! `--max-mb` are skipped, as are lines of 2000 characters or more (minified code).

use crate::args::Args;
use crate::emit;
use crate::priority;
use ignore::WalkBuilder;
use regex::Regex;
use serde::{Deserialize, Serialize};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Mutex;
use std::time::Instant;

const MAX_LINE_CHARS: usize = 2000;

#[derive(Deserialize)]
struct Input {
    rules: Vec<RuleSpec>,
    #[serde(default)]
    sensitive_files: Vec<String>,
}

#[derive(Deserialize)]
struct RuleSpec {
    id: String,
    pattern: String,
    #[serde(default)]
    redact: bool,
}

struct Rule {
    id: String,
    regex: Regex,
    redact: bool,
}

#[derive(Serialize)]
struct Finding {
    rule: String,
    file: String,
    line: usize,
    snippet: String,
}

fn repo_files(root: &Path) -> Result<Vec<String>, String> {
    if root.join(".git").exists() {
        let out = Command::new("git")
            .current_dir(root)
            .args([
                "ls-files",
                "-z",
                "--cached",
                "--others",
                "--exclude-standard",
            ])
            .output()
            .map_err(|e| format!("could not run git: {e}"))?;
        if !out.status.success() {
            return Err(String::from_utf8_lossy(&out.stderr).trim().to_string());
        }
        let mut files: Vec<String> = out
            .stdout
            .split(|b| *b == 0)
            .filter(|p| !p.is_empty())
            .map(|p| String::from_utf8_lossy(p).into_owned())
            .collect();
        // A conflicted file is listed once per stage.
        files.dedup();
        return Ok(files);
    }
    Ok(WalkBuilder::new(root)
        .hidden(false)
        .require_git(false)
        .filter_entry(|e| e.file_name() != ".git")
        .build()
        .flatten()
        .filter(|e| e.file_type().is_some_and(|t| t.is_file()))
        .filter_map(|e| {
            e.path()
                .strip_prefix(root)
                .ok()
                .map(|p| p.to_string_lossy().into_owned())
        })
        .collect())
}

fn scan_text(rules: &[Rule], file: &str, text: &str, out: &mut Vec<Finding>) {
    for (index, line) in text.split('\n').enumerate() {
        if line.len() >= MAX_LINE_CHARS && line.chars().count() >= MAX_LINE_CHARS {
            continue;
        }
        for rule in rules {
            let Some(m) = rule.regex.find(line) else {
                continue;
            };
            let snippet = if rule.redact {
                let head: String = m.as_str().chars().take(6).collect();
                format!("{head}…[redacted]")
            } else {
                m.as_str().to_string()
            };
            out.push(Finding {
                rule: rule.id.clone(),
                file: file.to_string(),
                line: index + 1,
                snippet,
            });
        }
    }
}

pub fn run(args: &Args) -> Result<(), String> {
    let root = PathBuf::from(args.path()?);
    if !root.is_dir() {
        return Err(format!("{} is not a folder", root.display()));
    }
    let max_bytes = args.flag_usize("max-mb", 5)? as u64 * 1024 * 1024;
    let max_findings = args.flag_usize("max-findings", 1000)?;
    let threads = args
        .flag_usize("threads", priority::default_threads())?
        .max(1);
    let mut input = String::new();
    std::io::stdin()
        .read_to_string(&mut input)
        .map_err(|e| e.to_string())?;
    let input: Input = serde_json::from_str(&input).map_err(|e| format!("bad rules: {e}"))?;
    let rules = input
        .rules
        .into_iter()
        .map(|r| {
            Ok(Rule {
                regex: Regex::new(&r.pattern).map_err(|e| format!("rule {}: {e}", r.id))?,
                id: r.id,
                redact: r.redact,
            })
        })
        .collect::<Result<Vec<_>, String>>()?;

    let started = Instant::now();
    let files = repo_files(&root)?;
    let next = AtomicUsize::new(0);
    let (scanned, skipped) = (AtomicUsize::new(0), AtomicUsize::new(0));
    let findings: Mutex<Vec<Finding>> = Mutex::new(Vec::new());
    std::thread::scope(|s| {
        for _ in 0..threads {
            s.spawn(|| {
                let mut found = Vec::new();
                while let Some(file) = files.get(next.fetch_add(1, Ordering::Relaxed)) {
                    let full = root.join(file);
                    // Deleted files, submodule folders and symlinks have no content of their own.
                    let Ok(meta) = std::fs::symlink_metadata(&full) else {
                        continue;
                    };
                    if !meta.is_file() {
                        continue;
                    }
                    let name = full.file_name().and_then(|n| n.to_str()).unwrap_or("");
                    if input
                        .sensitive_files
                        .iter()
                        .any(|s| name.ends_with(s.as_str()))
                    {
                        found.push(Finding {
                            rule: "file.sensitive".into(),
                            file: file.clone(),
                            line: 1,
                            snippet: name.to_string(),
                        });
                    }
                    let data = if meta.len() <= max_bytes {
                        std::fs::read(&full).ok()
                    } else {
                        None
                    };
                    match data {
                        Some(d) if !d.iter().take(8192).any(|b| *b == 0) => {
                            scanned.fetch_add(1, Ordering::Relaxed);
                            scan_text(&rules, file, &String::from_utf8_lossy(&d), &mut found);
                        }
                        _ => {
                            skipped.fetch_add(1, Ordering::Relaxed);
                        }
                    }
                }
                findings
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .append(&mut found);
            });
        }
    });

    let mut findings = findings.into_inner().unwrap_or_else(|e| e.into_inner());
    findings.sort_by(|a, b| (&a.file, a.line, &a.rule).cmp(&(&b.file, b.line, &b.rule)));
    let total = findings.len();
    findings.truncate(max_findings);
    emit::event(
        "done",
        serde_json::json!({
            "files": scanned.load(Ordering::Relaxed),
            "skipped": skipped.load(Ordering::Relaxed),
            "total": total,
            "findings": findings,
            "elapsed_ms": started.elapsed().as_millis() as u64,
        }),
    );
    Ok(())
}
