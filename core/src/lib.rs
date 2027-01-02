//! Otto core: platform-independent git logic. No macOS-specific code here (see docs/DESIGN.md §4.7).

mod ai;
mod ai_commit;
mod ai_conflicts;
mod ai_server;
mod ask_history;
mod branches;
mod checkpoint;
mod commit;
mod conflicts;
mod create;
mod diff;
mod discussion;
mod environments;
mod forge;
mod graph;
mod history;
mod hook;
mod oplog;
mod ops;
mod order;
mod outgoing;
mod plain_words;
mod plan_preview;
mod pool;
mod presence;
mod process;
mod pull_request;
mod release_notes;
mod repo;
mod review;
mod rewrite;
mod settings;
mod side_changes;
mod split;
mod staging;
mod stash;
mod summary;
mod sync;
mod tests_lost;
mod text;
mod tidy;
mod watch;
mod worktrees;
mod write;

pub use ai::{AgentKind, AgentModel, AgentSetup, agent_models, available_agents, check_api_key};
pub use ai_conflicts::{Confidence, Proposal};
pub use ai_server::ModelServer;
pub use ask_history::{HistoryAnswer, HistoryHit};
pub use branches::{BranchRow, TagRow};
pub use checkpoint::{Checkpoint, CheckpointChanges};
pub use conflicts::{ConflictFile, ConflictRegion, OperationKind, OperationState, Side};
pub use create::{clone_repo, init_repo};
pub use diff::{DiffLine, FileDiff, Hunk, LineKind, Span, SplitRow};
pub use discussion::{Discussion, PullRequestNote, PullRequestThread, ThreadLine, Verdict, place_threads};
pub use environments::{AppEnvironment, EnvironmentSource, EnvironmentPick};
pub use forge::Forge;
pub use history::{CommitDetail, FileChange};
pub use hook::{HookExplanation, HookStep};
pub use outgoing::Outgoing;
pub use plain_words::{GitAction, GitPlan, GitPlanPin, GitRun, GitStep, PlanCommit, StepWarning};
pub use plan_preview::{ExpectedConflict, GitPreview};
pub use pool::{PoolAdvice, PoolChoice, PoolItem, PoolItemKind, PoolPlan, PoolReason, PoolReplaced, PoolStep};
pub use presence::{BranchPlaces, EnvironmentCell, EnvironmentColumn, PlacedBranch, Presence, PresenceReason};
pub use process::StopSignal;
pub use pull_request::{PullRequest, PullRequestDraft, PullRequestOutcome, PullRequestPlace, PullRequestSetup};
pub use release_notes::{NoteCommit, ReleaseNote, ReleaseNotes};
pub use review::{CommentPlace, Review, ReviewComment, ReviewTarget, Severity, place_comments};
pub use side_changes::SideChange;
pub use split::{SplitCommit, SplitOutcome, SplitPiece, SplitPlan, SplitProblem};
pub use staging::HunkAction;
pub use stash::StashRow;
pub use rewrite::{ForeignCommit, Identity, PickOptions, RemoteRow, ResetMode};
pub use repo::{ChangeKind, ChangeRow, Edge, EdgeKind, LogRow, LogScope, RepoHandle};
pub use summary::{ChangeSummary, PullRequestText, SummaryPoint};
pub use tests_lost::{ChangeScope, LostTest, TestLoss, may_lose_tests};
pub use tidy::{TidyCommit, TidyGroup, TidyHint, TidyMode, TidyPlan};
pub use watch::{ChangeEvent, RepoObserver};
pub use worktrees::{WorktreePlan, WorktreeRow, WorktreeState};

uniffi::setup_scaffolding!();

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error, uniffi::Error)]
pub enum CoreError {
    #[error("{msg}")]
    Git { msg: String },
    /// A hook of the repository stopped the commit; `msg` is what it said.
    #[error("{msg}")]
    Hook { hook: String, msg: String },
    /// Another process (an agent, a terminal) is writing to the repository; try again shortly.
    #[error("Another process is writing to this repository: {msg}")]
    Locked { msg: String },
    /// The AI agent is missing, failed, timed out or gave an unusable answer.
    #[error("{msg}")]
    Agent { msg: String },
    /// An error the app can word in the user's language: `code` is stable, `args` fill the
    /// placeholders of the app's text for it, `msg` is the English text (fallback and logs).
    #[error("{msg}")]
    Coded { code: String, args: Vec<String>, msg: String },
}

impl CoreError {
    pub(crate) fn coded(code: &str, args: &[&str], msg: impl Into<String>) -> Self {
        CoreError::Coded { code: code.into(), args: args.iter().map(|a| a.to_string()).collect(), msg: msg.into() }
    }

    fn git(e: impl std::fmt::Display) -> Self {
        CoreError::Git { msg: e.to_string() }
    }
}
