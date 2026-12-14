//! Solitude's core: storage, CRDT, parsing and export, exposed to Swift via UniFFI.

mod db;
mod doc;
mod error;
mod import;
mod store;
mod tree;
mod worker;

pub use doc::{Document, TextEdit, TextListener};
pub use error::CoreError;
pub use import::{
    ImportPlan, ImportSummary, OutlineChoice, VaultFolder, VaultProject, VaultScan, scan_vault,
};
pub use store::{Store, Workspace};
pub use tree::{Node, NodeKind, WorkspaceTree};

uniffi::setup_scaffolding!();

/// The core library's version, for checking that the bridge is wired up.
#[uniffi::export]
pub fn core_version() -> String {
    env!("CARGO_PKG_VERSION").to_string()
}

/// Counts words: runs of characters separated by Unicode whitespace.
#[uniffi::export]
pub fn word_count(text: String) -> u64 {
    text.split_whitespace().count() as u64
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn counts_words() {
        assert_eq!(word_count(String::new()), 0);
        assert_eq!(word_count("  one\ttwo\nthree  ".into()), 3);
        assert_eq!(word_count("café naïve 日本語".into()), 3);
    }
}
