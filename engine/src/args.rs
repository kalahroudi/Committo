//! Tiny argument parser: positionals plus `--key value` and bare `--flag` switches.

use std::collections::HashMap;

/// Switches that take no value.
const BOOLEAN: &[&str] = &["paths-from-stdin"];

#[derive(Debug, Default)]
pub struct Args {
    pub positional: Vec<String>,
    flags: HashMap<String, Option<String>>,
}

impl Args {
    pub fn parse(raw: &[String]) -> Result<Args, String> {
        let mut out = Args::default();
        let mut it = raw.iter();
        while let Some(a) = it.next() {
            if let Some(key) = a.strip_prefix("--") {
                if BOOLEAN.contains(&key) {
                    out.flags.insert(key.to_string(), None);
                } else {
                    let v = it.next().ok_or_else(|| format!("--{key} needs a value"))?;
                    out.flags.insert(key.to_string(), Some(v.clone()));
                }
            } else {
                out.positional.push(a.clone());
            }
        }
        Ok(out)
    }

    pub fn has(&self, key: &str) -> bool {
        self.flags.contains_key(key)
    }

    pub fn flag_str(&self, key: &str) -> Option<&str> {
        self.flags.get(key).and_then(|v| v.as_deref())
    }

    pub fn flag_usize(&self, key: &str, default: usize) -> Result<usize, String> {
        match self.flag_str(key) {
            None => Ok(default),
            Some(v) => v
                .parse()
                .map_err(|_| format!("--{key} expects a number, got `{v}`")),
        }
    }

    pub fn path(&self) -> Result<&str, String> {
        self.positional
            .first()
            .map(String::as_str)
            .ok_or_else(|| "missing <dir>".to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(v: &[&str]) -> Vec<String> {
        v.iter().map(|x| x.to_string()).collect()
    }

    #[test]
    fn parses_positionals_values_and_switches() {
        let a = Args::parse(&s(&["/tmp/x", "--large-mb", "20", "--paths-from-stdin"])).unwrap();
        assert_eq!(a.path().unwrap(), "/tmp/x");
        assert_eq!(a.flag_usize("large-mb", 50).unwrap(), 20);
        assert_eq!(a.flag_usize("threads", 3).unwrap(), 3);
        assert!(a.has("paths-from-stdin"));
    }

    #[test]
    fn rejects_missing_value_and_bad_number() {
        assert!(Args::parse(&s(&["--batch"])).is_err());
        let a = Args::parse(&s(&["--batch", "many"])).unwrap();
        assert!(a.flag_usize("batch", 1).is_err());
    }
}
