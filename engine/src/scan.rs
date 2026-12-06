//! `scan`: walk a project in parallel (honouring .gitignore, .git/info/exclude and the global
//! excludes file) and report what a first commit would contain: file count, size, the largest files,
//! the heaviest top-level folders, folders that are almost always a mistake to commit (node_modules,
//! build output, virtualenvs) and file types that belong in Git LFS.
//!
//! Memory stays flat: counters are atomics, per-folder totals are kept per thread and merged once,
//! and only files above the large-file threshold are remembered.

use crate::args::Args;
use crate::emit;
use crate::priority;
use ignore::{DirEntry, ParallelVisitor, ParallelVisitorBuilder, WalkBuilder, WalkState};
use serde::Serialize;
use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// Folder names that are generated, downloaded or machine-local. `needs` names a sibling file that
/// must exist for the rule to apply (so a hand-written `target/` folder is left alone).
pub struct HeavyRule {
    pub name: &'static str,
    pub reason: &'static str,
    pub needs: Option<&'static str>,
}

pub const HEAVY_DIRS: &[HeavyRule] = &[
    HeavyRule {
        name: "node_modules",
        reason: "npm/yarn/pnpm packages, restored by install",
        needs: None,
    },
    HeavyRule {
        name: ".venv",
        reason: "Python virtual environment",
        needs: None,
    },
    HeavyRule {
        name: "venv",
        reason: "Python virtual environment",
        needs: Some("pyvenv.cfg"),
    },
    HeavyRule {
        name: "__pycache__",
        reason: "Python bytecode cache",
        needs: None,
    },
    HeavyRule {
        name: ".pytest_cache",
        reason: "pytest cache",
        needs: None,
    },
    HeavyRule {
        name: ".mypy_cache",
        reason: "mypy cache",
        needs: None,
    },
    HeavyRule {
        name: "target",
        reason: "Rust/Cargo build output",
        needs: Some("../Cargo.toml"),
    },
    HeavyRule {
        name: ".build",
        reason: "Swift Package Manager build output",
        needs: Some("../Package.swift"),
    },
    HeavyRule {
        name: "DerivedData",
        reason: "Xcode build output",
        needs: None,
    },
    HeavyRule {
        name: "Pods",
        reason: "CocoaPods, restored by pod install",
        needs: Some("../Podfile"),
    },
    HeavyRule {
        name: ".gradle",
        reason: "Gradle cache",
        needs: None,
    },
    HeavyRule {
        name: ".next",
        reason: "Next.js build output",
        needs: None,
    },
    HeavyRule {
        name: ".nuxt",
        reason: "Nuxt build output",
        needs: None,
    },
    HeavyRule {
        name: ".svelte-kit",
        reason: "SvelteKit build output",
        needs: None,
    },
    HeavyRule {
        name: ".turbo",
        reason: "Turborepo cache",
        needs: None,
    },
    HeavyRule {
        name: ".parcel-cache",
        reason: "Parcel cache",
        needs: None,
    },
    HeavyRule {
        name: "dist",
        reason: "build output",
        needs: Some("../package.json"),
    },
    HeavyRule {
        name: "build",
        reason: "build output",
        needs: Some("../package.json"),
    },
    HeavyRule {
        name: "coverage",
        reason: "test coverage reports",
        needs: None,
    },
    HeavyRule {
        name: ".terraform",
        reason: "Terraform providers and state cache",
        needs: None,
    },
    HeavyRule {
        name: ".idea",
        reason: "JetBrains IDE settings (machine-local)",
        needs: None,
    },
];

pub const JUNK_FILES: &[(&str, &str)] = &[
    (".DS_Store", "macOS Finder metadata"),
    ("Thumbs.db", "Windows thumbnail cache"),
];

/// The rule that makes this folder a suggested ignore, if any.
pub fn heavy_rule(dir: &Path) -> Option<&'static HeavyRule> {
    let name = dir.file_name()?.to_str()?;
    let rule = HEAVY_DIRS.iter().find(|r| r.name == name)?;
    match rule.needs {
        None => Some(rule),
        Some(rel) => {
            let p = match rel.strip_prefix("../") {
                Some(sib) => dir.parent()?.join(sib),
                None => dir.join(rel),
            };
            p.exists().then_some(rule)
        }
    }
}

#[derive(Default)]
struct DirTotals {
    files: u64,
    bytes: u64,
}

#[derive(Default)]
struct Shared {
    top_dirs: HashMap<String, DirTotals>,
    large: Vec<(String, u64)>,
}

struct Counters {
    files: AtomicU64,
    dirs: AtomicU64,
    bytes: AtomicU64,
}

#[derive(Default)]
struct Suggestions {
    /// pattern -> (reason, how many folders/files matched)
    map: BTreeMap<String, (&'static str, u64)>,
}

struct Builder {
    root: PathBuf,
    large: u64,
    counters: Arc<Counters>,
    shared: Arc<Mutex<Shared>>,
}

struct Visitor {
    root: PathBuf,
    large_threshold: u64,
    counters: Arc<Counters>,
    shared: Arc<Mutex<Shared>>,
    top: HashMap<String, DirTotals>,
    large: Vec<(String, u64)>,
}

impl<'s> ParallelVisitorBuilder<'s> for Builder {
    fn build(&mut self) -> Box<dyn ParallelVisitor + 's> {
        Box::new(Visitor {
            root: self.root.clone(),
            large_threshold: self.large,
            counters: self.counters.clone(),
            shared: self.shared.clone(),
            top: HashMap::new(),
            large: Vec::new(),
        })
    }
}

impl ParallelVisitor for Visitor {
    fn visit(&mut self, entry: Result<DirEntry, ignore::Error>) -> WalkState {
        let Ok(entry) = entry else {
            return WalkState::Continue;
        };
        let Some(ft) = entry.file_type() else {
            return WalkState::Continue;
        };
        if ft.is_dir() {
            if entry.depth() > 0 {
                self.counters.dirs.fetch_add(1, Ordering::Relaxed);
            }
            return WalkState::Continue;
        }
        let size = if ft.is_file() {
            entry.metadata().map(|m| m.len()).unwrap_or(0)
        } else {
            0
        };
        self.counters.files.fetch_add(1, Ordering::Relaxed);
        self.counters.bytes.fetch_add(size, Ordering::Relaxed);
        let rel = entry
            .path()
            .strip_prefix(&self.root)
            .unwrap_or(entry.path());
        let mut comps = rel.components();
        let first = comps
            .next()
            .map(|c| c.as_os_str().to_string_lossy().into_owned())
            .unwrap_or_default();
        let key = if comps.next().is_some() {
            format!("{first}/")
        } else {
            "(root files)".to_string()
        };
        let t = self.top.entry(key).or_default();
        t.files += 1;
        t.bytes += size;
        if size >= self.large_threshold {
            self.large.push((rel.to_string_lossy().into_owned(), size));
        }
        WalkState::Continue
    }
}

impl Drop for Visitor {
    fn drop(&mut self) {
        let mut s = self.shared.lock().unwrap_or_else(|e| e.into_inner());
        for (k, v) in self.top.drain() {
            let t = s.top_dirs.entry(k).or_default();
            t.files += v.files;
            t.bytes += v.bytes;
        }
        s.large.append(&mut self.large);
    }
}

#[derive(Serialize)]
struct LargeFile {
    path: String,
    bytes: u64,
}
#[derive(Serialize)]
struct TopDir {
    path: String,
    files: u64,
    bytes: u64,
}
#[derive(Serialize)]
struct Suggestion {
    pattern: String,
    reason: String,
    matches: u64,
}
#[derive(Serialize)]
struct LfsCandidate {
    pattern: String,
    files: u64,
    bytes: u64,
}

/// Groups large files into `git lfs track` patterns: by extension where there is one, else the path.
pub fn lfs_patterns(large: &[(String, u64)]) -> Vec<(String, u64, u64)> {
    let mut by: BTreeMap<String, (u64, u64)> = BTreeMap::new();
    for (path, bytes) in large {
        let p = Path::new(path);
        let pattern = match p.extension().and_then(|e| e.to_str()) {
            Some(ext) if !ext.is_empty() => format!("*.{}", ext.to_lowercase()),
            _ => path.clone(),
        };
        let e = by.entry(pattern).or_default();
        e.0 += 1;
        e.1 += bytes;
    }
    let mut v: Vec<_> = by.into_iter().map(|(k, (f, b))| (k, f, b)).collect();
    v.sort_by_key(|a| std::cmp::Reverse(a.2));
    v
}

pub fn run(args: &Args) -> Result<(), String> {
    let root = PathBuf::from(args.path()?);
    if !root.is_dir() {
        return Err(format!("{} is not a folder", root.display()));
    }
    let root = root.canonicalize().map_err(|e| e.to_string())?;
    let large_threshold = args.flag_usize("large-mb", 50)? as u64 * 1024 * 1024;
    let threads = args
        .flag_usize("threads", priority::default_threads())?
        .max(1);
    let top_n = args.flag_usize("top", 25)?;

    let counters = Arc::new(Counters {
        files: AtomicU64::new(0),
        dirs: AtomicU64::new(0),
        bytes: AtomicU64::new(0),
    });
    let shared = Arc::new(Mutex::new(Shared::default()));
    let suggestions = Arc::new(Mutex::new(Suggestions::default()));
    let started = Instant::now();
    emit::event(
        "start",
        serde_json::json!({ "root": root, "threads": threads }),
    );

    let done = Arc::new(AtomicBool::new(false));
    let ticker = {
        let (c, done) = (counters.clone(), done.clone());
        std::thread::spawn(move || {
            while !done.load(Ordering::Relaxed) {
                std::thread::sleep(Duration::from_millis(150));
                if done.load(Ordering::Relaxed) {
                    break;
                }
                emit::event(
                    "progress",
                    serde_json::json!({
                        "files": c.files.load(Ordering::Relaxed),
                        "dirs": c.dirs.load(Ordering::Relaxed),
                        "bytes": c.bytes.load(Ordering::Relaxed),
                    }),
                );
            }
        })
    };

    let filter_sugg = suggestions.clone();
    let mut wb = WalkBuilder::new(&root);
    wb.hidden(false)
        .git_ignore(true)
        .git_global(true)
        .git_exclude(true)
        .require_git(false)
        .parents(true)
        .follow_links(false)
        .threads(threads)
        .filter_entry(move |e| {
            let name = e.file_name();
            if name == ".git" {
                return false;
            }
            let is_dir = e.file_type().is_some_and(|t| t.is_dir());
            let hit: Option<(String, &'static str)> = if is_dir {
                heavy_rule(e.path()).map(|r| (format!("{}/", r.name), r.reason))
            } else {
                JUNK_FILES
                    .iter()
                    .find(|(n, _)| name == *n)
                    .map(|(n, why)| (n.to_string(), *why))
            };
            match hit {
                Some((pattern, reason)) => {
                    let mut s = filter_sugg.lock().unwrap_or_else(|p| p.into_inner());
                    s.map.entry(pattern).or_insert((reason, 0)).1 += 1;
                    false
                }
                None => true,
            }
        });
    let mut builder = Builder {
        root: root.clone(),
        large: large_threshold,
        counters: counters.clone(),
        shared: shared.clone(),
    };
    wb.build_parallel().visit(&mut builder);
    drop(builder);
    done.store(true, Ordering::Relaxed);
    let _ = ticker.join();

    let s = std::mem::take(&mut *shared.lock().unwrap_or_else(|e| e.into_inner()));
    let mut large = s.large;
    large.sort_by_key(|a| std::cmp::Reverse(a.1));
    let lfs = lfs_patterns(&large);
    let mut top: Vec<_> = s.top_dirs.into_iter().collect();
    top.sort_by_key(|a| std::cmp::Reverse(a.1.bytes));
    let sugg = std::mem::take(&mut suggestions.lock().unwrap_or_else(|e| e.into_inner()).map);

    emit::event(
        "done",
        serde_json::json!({
            "root": root,
            "files": counters.files.load(Ordering::Relaxed),
            "dirs": counters.dirs.load(Ordering::Relaxed),
            "bytes": counters.bytes.load(Ordering::Relaxed),
            "elapsed_ms": started.elapsed().as_millis() as u64,
            "threads": threads,
            "is_repo": root.join(".git").exists(),
            "has_gitignore": root.join(".gitignore").exists(),
            "large_file_threshold": large_threshold,
            "large_files": large.iter().take(top_n).map(|(p, b)| LargeFile { path: p.clone(), bytes: *b }).collect::<Vec<_>>(),
            "large_file_count": large.len(),
            "top_dirs": top.into_iter().take(top_n).map(|(p, t)| TopDir { path: p, files: t.files, bytes: t.bytes }).collect::<Vec<_>>(),
            "suggested_ignores": sugg.into_iter().map(|(p, (r, m))| Suggestion { pattern: p, reason: r.to_string(), matches: m }).collect::<Vec<_>>(),
            "lfs_candidates": lfs.into_iter().map(|(p, f, b)| LfsCandidate { pattern: p, files: f, bytes: b }).collect::<Vec<_>>(),
        }),
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lfs_groups_by_lowercased_extension_largest_first() {
        let v = lfs_patterns(&[
            ("a/x.PSD".into(), 10),
            ("y.psd".into(), 5),
            ("z.mov".into(), 100),
            ("blob".into(), 1),
        ]);
        assert_eq!(v[0], ("*.mov".to_string(), 1, 100));
        assert_eq!(v[1], ("*.psd".to_string(), 2, 15));
        assert_eq!(v[2], ("blob".to_string(), 1, 1));
    }

    #[test]
    fn heavy_rules_respect_sibling_markers() {
        let base = std::env::temp_dir().join(format!("ce-heavy-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        std::fs::create_dir_all(base.join("target")).unwrap();
        std::fs::create_dir_all(base.join("node_modules")).unwrap();
        assert!(heavy_rule(&base.join("node_modules")).is_some());
        assert!(
            heavy_rule(&base.join("target")).is_none(),
            "no Cargo.toml, so target/ is not build output"
        );
        std::fs::write(base.join("Cargo.toml"), "").unwrap();
        assert!(heavy_rule(&base.join("target")).is_some());
        let _ = std::fs::remove_dir_all(&base);
    }
}
