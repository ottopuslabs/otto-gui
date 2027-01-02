//! Operation log for undo: one JSON line per write in `<git-dir>/otto/oplog.jsonl`.
//! Each entry carries the git commands that invert it, computed before the write ran.

use std::{
    fs,
    io::Write,
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

use serde::{Deserialize, Serialize};

use crate::CoreError;

const KEEP: usize = 100;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Entry {
    pub ts: u64,
    /// User-facing name, e.g. "Commit", "Discard Changes".
    pub op: String,
    /// git argv lists that undo the operation, run in order.
    pub undo: Vec<Vec<String>>,
    /// Where HEAD was when it finished (see write.rs).
    #[serde(default)]
    pub head: Option<Head>,
    /// What it was a step of. Steps are undone together.
    #[serde(default)]
    pub group: Option<Group>,
}

/// Several operations the user asked for as one.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Group {
    pub id: u64,
    /// Shown instead of the last step's name; empty to show that.
    pub name: String,
}

/// The checked-out branch (full ref name; empty when detached) and its commit (empty before the first).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Head {
    pub branch: String,
    pub commit: String,
}

fn file(git_dir: &Path) -> PathBuf {
    git_dir.join("otto").join("oplog.jsonl")
}

fn io(e: std::io::Error) -> CoreError {
    CoreError::Git { msg: format!("oplog: {e}") }
}

fn read(git_dir: &Path) -> Vec<Entry> {
    // A corrupt line (e.g. a crash mid-write) is skipped, never fatal.
    fs::read_to_string(file(git_dir))
        .unwrap_or_default()
        .lines()
        .filter_map(|l| serde_json::from_str(l).ok())
        .collect()
}

fn write_all(git_dir: &Path, entries: &[Entry]) -> Result<(), CoreError> {
    let body: String = entries.iter().map(|e| serde_json::to_string(e).unwrap() + "\n").collect();
    let tmp = file(git_dir).with_extension("tmp");
    fs::write(&tmp, body).map_err(io)?;
    fs::rename(tmp, file(git_dir)).map_err(io) // atomic replace
}

pub fn record(git_dir: &Path, op: &str, undo: Vec<Vec<String>>, head: Option<Head>, group: Option<Group>) -> Result<(), CoreError> {
    fs::create_dir_all(git_dir.join("otto")).map_err(io)?;
    let ts = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or_default();
    let entry = Entry { ts, op: op.to_string(), undo, head, group };
    let mut f = fs::OpenOptions::new().create(true).append(true).open(file(git_dir)).map_err(io)?;
    writeln!(f, "{}", serde_json::to_string(&entry).unwrap()).map_err(io)?;
    drop(f);
    let entries = read(git_dir);
    if entries.len() > KEEP * 2 {
        write_all(git_dir, &entries[entries.len() - KEEP..])?;
    }
    Ok(())
}

/// The most recent operation, if any.
pub fn last(git_dir: &Path) -> Option<Entry> {
    read(git_dir).pop()
}

/// Removes the most recent entry, after its undo ran.
pub fn pop(git_dir: &Path) -> Result<(), CoreError> {
    let mut entries = read(git_dir);
    entries.pop();
    write_all(git_dir, &entries)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn record_last_pop_and_cap() {
        let dir = std::env::temp_dir().join(format!("otto-oplog-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(last(&dir), None);

        record(&dir, "A", vec![vec!["reset".into()]], None, None).unwrap();
        record(&dir, "B", vec![], None, None).unwrap();
        assert_eq!(last(&dir).unwrap().op, "B");
        pop(&dir).unwrap();
        assert_eq!(last(&dir).unwrap().undo, vec![vec!["reset".to_string()]]);

        fs::write(file(&dir), format!("{}not json\n", fs::read_to_string(file(&dir)).unwrap())).unwrap();
        assert_eq!(last(&dir).unwrap().op, "A", "corrupt lines are skipped");

        for i in 0..KEEP * 2 + 1 {
            record(&dir, &i.to_string(), vec![], None, None).unwrap();
        }
        assert!((KEEP..=KEEP * 2).contains(&read(&dir).len()), "trimmed back to KEEP once it passes 2×KEEP");
        assert_eq!(last(&dir).unwrap().op, (KEEP * 2).to_string());
        fs::remove_dir_all(&dir).unwrap();
    }
}
