//! shortcut: no registry policies yet, so none apply; port/ledger.md M24 row app/src/policy.rs:9
//! (@vscode/policy-watcher's Windows side, `HKLM\Software\Policies`).

/// Nothing to watch until the registry is read.
pub const WATCHED_PATH: &str = "";

pub fn watch_policy_changes(_path: &str, _on_change: impl Fn() + Send + 'static) {}
