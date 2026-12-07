//! End-to-end: run the built binary against a throwaway project and check the NDJSON it prints.

use std::path::{Path, PathBuf};
use std::process::Command;

fn bin() -> &'static str {
    env!("CARGO_BIN_EXE_committo-engine")
}

fn tmp(name: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("ce-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    std::fs::create_dir_all(&d).unwrap();
    d
}

fn events(out: &[u8]) -> Vec<serde_json::Value> {
    String::from_utf8_lossy(out)
        .lines()
        .map(|l| serde_json::from_str(l).expect(l))
        .collect()
}

fn git(dir: &Path, args: &[&str]) -> String {
    let o = Command::new("git")
        .current_dir(dir)
        .args(args)
        .output()
        .unwrap();
    assert!(
        o.status.success(),
        "git {args:?}: {}",
        String::from_utf8_lossy(&o.stderr)
    );
    String::from_utf8_lossy(&o.stdout).into_owned()
}

#[test]
fn scan_reports_counts_heavy_dirs_and_large_files() {
    let d = tmp("scan");
    std::fs::write(d.join("package.json"), "{}").unwrap();
    std::fs::create_dir_all(d.join("src")).unwrap();
    std::fs::create_dir_all(d.join("node_modules/left-pad")).unwrap();
    std::fs::create_dir_all(d.join("ignored")).unwrap();
    std::fs::write(d.join(".gitignore"), "ignored/\n").unwrap();
    std::fs::write(d.join("src/a.ts"), "x").unwrap();
    std::fs::write(d.join("node_modules/left-pad/index.js"), "y").unwrap();
    std::fs::write(d.join("ignored/secret"), "z").unwrap();
    std::fs::write(d.join(".DS_Store"), "junk").unwrap();
    std::fs::write(d.join("big.PSD"), vec![0u8; 2 * 1024 * 1024]).unwrap();

    let out = Command::new(bin())
        .args([
            "scan",
            d.to_str().unwrap(),
            "--large-mb",
            "1",
            "--priority",
            "normal",
        ])
        .output()
        .unwrap();
    assert!(out.status.success());
    let ev = events(&out.stdout);
    let done = ev
        .iter()
        .find(|e| e["event"] == "done")
        .expect("done event");
    // package.json, .gitignore, src/a.ts, big.PSD (node_modules, ignored/ and .DS_Store are excluded)
    assert_eq!(done["files"], 4, "{done}");
    let sugg: Vec<_> = done["suggested_ignores"]
        .as_array()
        .unwrap()
        .iter()
        .map(|s| s["pattern"].as_str().unwrap().to_string())
        .collect();
    assert!(sugg.contains(&"node_modules/".to_string()), "{sugg:?}");
    assert!(sugg.contains(&".DS_Store".to_string()), "{sugg:?}");
    assert_eq!(done["large_files"][0]["path"], "big.PSD");
    assert_eq!(done["lfs_candidates"][0]["pattern"], "*.psd");
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn stage_adds_new_modified_deleted_and_glob_like_paths() {
    let d = tmp("stage");
    git(&d, &["init", "-q", "-b", "main"]);
    git(&d, &["config", "user.email", "t@example.com"]);
    git(&d, &["config", "user.name", "T"]);
    git(&d, &["config", "commit.gpgsign", "false"]);
    std::fs::write(d.join("keep.txt"), "1").unwrap();
    std::fs::write(d.join("gone.txt"), "1").unwrap();
    git(&d, &["add", "-A"]);
    git(&d, &["commit", "-qm", "base"]);
    std::fs::write(d.join("keep.txt"), "2").unwrap();
    std::fs::remove_file(d.join("gone.txt")).unwrap();
    std::fs::write(d.join("[weird]*.txt"), "glob chars").unwrap();
    std::fs::write(d.join("weird.txt"), "new").unwrap();
    for i in 0..1200 {
        std::fs::write(d.join(format!("f{i}.txt")), "n").unwrap();
    }

    let out = Command::new(bin())
        .args([
            "stage",
            d.to_str().unwrap(),
            "--batch",
            "250",
            "--priority",
            "normal",
        ])
        .output()
        .unwrap();
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stdout)
    );
    let ev = events(&out.stdout);
    assert_eq!(
        ev.iter().find(|e| e["event"] == "start").unwrap()["total"],
        1204
    );
    assert!(ev.iter().filter(|e| e["event"] == "progress").count() >= 1);
    let status = git(&d, &["status", "--porcelain"]);
    assert!(
        status
            .lines()
            .all(|l| !l.starts_with(' ') && !l.starts_with('?')),
        "everything staged:\n{status}"
    );
    assert!(status.contains("D  gone.txt"));
    assert!(status.contains("M  keep.txt"));
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn stage_from_stdin_only_touches_given_paths() {
    let d = tmp("stdin");
    git(&d, &["init", "-q", "-b", "main"]);
    std::fs::write(d.join("a"), "1").unwrap();
    std::fs::write(d.join("b"), "1").unwrap();
    let mut child = Command::new(bin())
        .args([
            "stage",
            d.to_str().unwrap(),
            "--paths-from-stdin",
            "--priority",
            "normal",
        ])
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    use std::io::Write;
    child.stdin.take().unwrap().write_all(b"a\0").unwrap();
    assert!(child.wait_with_output().unwrap().status.success());
    let status = git(&d, &["status", "--porcelain"]);
    assert!(status.contains("A  a"));
    assert!(status.contains("?? b"));
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn errors_are_reported_as_events_with_exit_1() {
    let d = tmp("norepo");
    let out = Command::new(bin())
        .args(["stage", d.to_str().unwrap()])
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(events(&out.stdout)[0]["event"], "error");
    let _ = std::fs::remove_dir_all(&d);
}
