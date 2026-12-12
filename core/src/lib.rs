//! Strand core: platform-independent git logic. No macOS-specific code here (see docs/DESIGN.md §4.7).

mod diff;
mod graph;
mod ops;
mod repo;

pub use diff::{DiffLine, FileDiff, Hunk, LineKind};
pub use repo::{ChangeKind, ChangeRow, Edge, LogRow, RepoHandle};

uniffi::setup_scaffolding!();

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum CoreError {
    #[error("{msg}")]
    Git { msg: String },
}

impl CoreError {
    fn git(e: impl std::fmt::Display) -> Self {
        CoreError::Git { msg: e.to_string() }
    }
}
