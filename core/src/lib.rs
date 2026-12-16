//! Solitude's core: storage, CRDT, parsing and export, exposed to Swift via UniFFI.

mod db;
mod doc;
mod error;
mod export;
mod import;
mod store;
mod tree;
mod words;
mod worker;

pub use doc::{Document, TextEdit, TextListener};
pub use error::CoreError;
pub use export::ExportSummary;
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
