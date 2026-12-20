//! committo-engine: a small worker the app runs for jobs that touch every file in a project.
//!
//! Output is one JSON object per line on stdout (`{"event": ...}`), so the app can stream progress
//! without buffering. Exit code 0 on success, 1 on failure (with an `error` event), 2 on bad usage.
//! The engine lowers its own CPU and disk priority by default so the UI stays responsive.

mod args;
mod du;
mod emit;
mod priority;
mod scan;
mod secrets;
mod stage;

use std::process::ExitCode;

const USAGE: &str = "usage:
  committo-engine scan <dir> [--large-mb N] [--threads N] [--top N] [--priority background|normal]
  committo-engine stage <repo> [--paths-from-stdin] [--priority background|normal]
  committo-engine du <dir> [--threads N] [--priority background|normal]          (paths on stdin)
  committo-engine secrets <dir> [--max-mb N] [--max-findings N] [--threads N]    (rules on stdin)
  committo-engine version";

fn main() -> ExitCode {
    let argv: Vec<String> = std::env::args().skip(1).collect();
    let Some((cmd, rest)) = argv.split_first() else {
        eprintln!("{USAGE}");
        return ExitCode::from(2);
    };
    let parsed = match args::Args::parse(rest) {
        Ok(a) => a,
        Err(e) => {
            eprintln!("{e}\n{USAGE}");
            return ExitCode::from(2);
        }
    };
    if parsed.flag_str("priority").unwrap_or("background") == "background" {
        priority::lower();
    }
    let result = match cmd.as_str() {
        "scan" => scan::run(&parsed),
        "stage" => stage::run(&parsed),
        "du" => du::run(&parsed),
        "secrets" => secrets::run(&parsed),
        "version" => {
            emit::event(
                "version",
                serde_json::json!({ "version": env!("CARGO_PKG_VERSION") }),
            );
            Ok(())
        }
        _ => {
            eprintln!("unknown command `{cmd}`\n{USAGE}");
            return ExitCode::from(2);
        }
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            emit::event("error", serde_json::json!({ "message": e }));
            ExitCode::from(1)
        }
    }
}
