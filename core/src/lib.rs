//! Strand core: platform-independent git logic. No macOS-specific code here (see docs/DESIGN.md §4.7).

mod repo;

pub use repo::{ChangeKind, ChangeRow, RepoHandle};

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
