//! Loro docs that save themselves, and the content `Document` Swift edits.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex};

use loro::{LoroDoc, LoroText, VersionVector};

use crate::error::{CoreError, Result};
use crate::worker::{self, Msg};

/// The container that holds a content doc's Markdown.
const CONTENT: &str = "content";

/// A Loro doc tied to its row in the store. Edits mark it unsaved and the
/// worker saves it soon after; dropping it hands the last changes to the worker.
pub struct PersistedDoc {
    pub id: String,
    pub workspace_id: String,
    pub loro: LoroDoc,
    /// The version last written to the store. Only the worker and `Drop` touch it.
    pub saved: Mutex<VersionVector>,
    unsaved: AtomicBool,
    tx: Sender<Msg>,
}

impl PersistedDoc {
    pub fn new(
        id: String,
        workspace_id: String,
        loro: LoroDoc,
        saved: VersionVector,
        tx: Sender<Msg>,
    ) -> Self {
        Self {
            id,
            workspace_id,
            loro,
            saved: Mutex::new(saved),
            unsaved: AtomicBool::new(false),
            tx,
        }
    }

    /// A fresh Loro doc, configured the way every Solitude doc is. Each gets a
    /// random peer ID, so two devices (or two loads) never share one.
    pub fn new_loro() -> LoroDoc {
        let doc = LoroDoc::new();
        // Timestamps on changes, for browsing history later.
        doc.set_record_timestamp(true);
        doc
    }

    /// Call after every local edit. Cheap: it messages the worker only when
    /// the doc goes from saved to unsaved.
    fn edited(self: &Arc<Self>) {
        if !self.unsaved.swap(true, Ordering::AcqRel) {
            let _ = self.tx.send(Msg::Dirty(Arc::downgrade(self)));
        }
    }

    /// The worker calls this just before exporting changes to save.
    pub fn clear_unsaved(&self) {
        self.unsaved.store(false, Ordering::Release);
    }

    /// The worker calls this when a save failed and it has already rescheduled one.
    pub fn mark_unsaved_without_notify(&self) {
        self.unsaved.store(true, Ordering::Release);
    }
}

impl Drop for PersistedDoc {
    fn drop(&mut self) {
        let saved = self.saved.get_mut().unwrap_or_else(|e| e.into_inner());
        match worker::unsaved_changes(&self.loro, saved, &self.id) {
            Ok(Some((update, _))) => {
                let _ = self.tx.send(Msg::Write {
                    doc_id: self.id.clone(),
                    update,
                });
            }
            Ok(None) => {}
            Err(e) => eprintln!(
                "solitude: couldn't export the last changes to {}: {e}",
                self.id
            ),
        }
    }
}

/// An open content document: one Markdown text. All positions are UTF-16
/// code units, as in `NSString` and `NSRange`.
#[derive(uniffi::Object)]
pub struct Document {
    doc: Arc<PersistedDoc>,
    text: LoroText,
}

impl Document {
    pub fn new(doc: Arc<PersistedDoc>) -> Self {
        let text = doc.loro.get_text(CONTENT);
        Self { doc, text }
    }

    pub fn persisted(&self) -> &Arc<PersistedDoc> {
        &self.doc
    }
}

#[uniffi::export]
impl Document {
    pub fn id(&self) -> String {
        self.doc.id.clone()
    }

    pub fn workspace_id(&self) -> String {
        self.doc.workspace_id.clone()
    }

    /// The whole text. For loading into the editor, not for every keystroke.
    pub fn text(&self) -> String {
        self.text.to_string()
    }

    /// The text's length in UTF-16 code units.
    pub fn len_utf16(&self) -> u64 {
        self.text.len_utf16() as u64
    }

    /// Replaces `delete_len` code units at `start` with `insert`, like
    /// `NSTextStorage.replaceCharacters(in:with:)`.
    pub fn splice(&self, start: u64, delete_len: u64, insert: String) -> Result<()> {
        let len = self.len_utf16();
        let end = start.saturating_add(delete_len);
        let invalid = || CoreError::InvalidRange { start, end, len };
        if end > len {
            return Err(invalid());
        }
        if delete_len == 0 && insert.is_empty() {
            return Ok(());
        }
        self.text
            .splice_utf16(start as usize, delete_len as usize, &insert)
            .map_err(|_| invalid())?;
        self.doc.edited();
        Ok(())
    }
}
