//! Loro docs that save themselves, and the content `Document` Swift edits.

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex};

use loro::event::Diff;
use loro::{
    CommitOptions, ContainerTrait, LoroDoc, LoroText, Subscription, TextDelta, VersionVector,
};

use crate::error::{CoreError, Result};
use crate::words;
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
    pub tx: Sender<Msg>,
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
    pub fn edited(self: &Arc<Self>) {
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

/// A new content doc holding `text`, exported as a snapshot to store.
pub fn content_snapshot(id: &str, text: &str) -> Result<Vec<u8>> {
    let corrupt = |message: String| CoreError::Corrupt {
        id: id.to_owned(),
        message,
    };
    let doc = PersistedDoc::new_loro();
    doc.get_text(CONTENT)
        .insert(0, text)
        .map_err(|e| corrupt(e.to_string()))?;
    doc.commit();
    doc.export(loro::ExportMode::Snapshot)
        .map_err(|e| corrupt(e.to_string()))
}

/// A content doc's Markdown.
pub fn text_of(loro: &LoroDoc) -> String {
    loro.get_text(CONTENT).to_string()
}

/// How many words a content doc has.
pub fn words_in(loro: &LoroDoc) -> u64 {
    words::count(&text_of(loro))
}

/// One change to a text, in UTF-16 code units: replace `delete_len` units at
/// `start` with `insert`. A list of edits applies in order, each to the text
/// the previous one left.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct TextEdit {
    pub start: u64,
    pub delete_len: u64,
    pub insert: String,
}

/// Told about changes to a document's text that didn't come through the
/// `Document` it's attached to: another handle on the same document now,
/// sync later.
///
/// Called on the thread that made the change, synchronously, before that
/// change's `splice` returns. Don't call back into the core from it.
#[uniffi::export(with_foreign)]
pub trait TextListener: Send + Sync {
    fn text_changed(&self, edits: Vec<TextEdit>);
}

/// An open content document: one Markdown text. All positions are UTF-16
/// code units, as in `NSString` and `NSRange`.
///
/// Each `Document` is one handle. Opening a document twice gives two handles
/// on the same text, and each one's listener hears about the other's edits.
#[derive(uniffi::Object)]
pub struct Document {
    doc: Arc<PersistedDoc>,
    text: LoroText,
    /// Tags this handle's commits, so its own listener can skip them.
    origin: String,
    subscription: Mutex<Option<Subscription>>,
}

impl Document {
    pub fn new(doc: Arc<PersistedDoc>) -> Self {
        static HANDLES: AtomicU64 = AtomicU64::new(0);
        let text = doc.loro.get_text(CONTENT);
        Self {
            doc,
            text,
            origin: format!("handle-{}", HANDLES.fetch_add(1, Ordering::Relaxed)),
            subscription: Mutex::default(),
        }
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

    /// How many words the text has, not counting Markdown markers.
    pub fn word_count(&self) -> u64 {
        words_in(&self.doc.loro)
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
        // Committing now sends the change to other handles' listeners straight away.
        self.doc
            .loro
            .commit_with(CommitOptions::new().origin(&self.origin));
        self.doc.edited();
        Ok(())
    }

    /// Calls `listener` with every change to the text that doesn't come from
    /// this handle, from now on. Replaces any earlier listener; `None` stops.
    /// Read `text()` just before, on the same thread, to start in step.
    pub fn set_listener(&self, listener: Option<Arc<dyn TextListener>>) {
        let mut slot = self.subscription.lock().unwrap_or_else(|e| e.into_inner());
        *slot = None;
        let Some(listener) = listener else { return };

        // Loro counts event positions in Unicode scalars, not UTF-16. Converting
        // a deletion needs the text it deleted, so keep a copy in step with the
        // events. Commit first so no event for an earlier change is still due.
        self.doc.loro.commit();
        let mirror = Mutex::new(self.text.to_string());
        let origin = self.origin.clone();
        let subscription = self.doc.loro.subscribe(
            &self.text.id(),
            Arc::new(move |event| {
                let mut mirror = mirror.lock().unwrap_or_else(|e| e.into_inner());
                let mut edits = Vec::new();
                for diff in &event.events {
                    if let Diff::Text(delta) = &diff.diff {
                        edits.extend(apply_delta(&mut mirror, delta));
                    }
                }
                if event.origin != origin && !edits.is_empty() {
                    listener.text_changed(edits);
                }
            }),
        );
        *slot = Some(subscription);
    }
}

/// Applies a Loro text delta (positions in Unicode scalars) to `text`, and
/// returns the same change as UTF-16 edits.
fn apply_delta(text: &mut String, delta: &[TextDelta]) -> Vec<TextEdit> {
    /// Byte and UTF-16 lengths of the first `chars` scalars of `s`.
    fn measure(s: &str, chars: usize) -> (usize, u64) {
        s.chars().take(chars).fold((0, 0), |(bytes, units), c| {
            (bytes + c.len_utf8(), units + c.len_utf16() as u64)
        })
    }

    let mut edits: Vec<TextEdit> = Vec::new();
    let (mut byte, mut pos) = (0, 0);
    for item in delta {
        let (delete_len, insert) = match item {
            TextDelta::Retain { retain, .. } => {
                let (bytes, units) = measure(&text[byte..], *retain);
                byte += bytes;
                pos += units;
                continue;
            }
            TextDelta::Insert { insert, .. } => {
                text.insert_str(byte, insert);
                byte += insert.len();
                (0, insert.as_str())
            }
            TextDelta::Delete { delete } => {
                let (bytes, units) = measure(&text[byte..], *delete);
                text.replace_range(byte..byte + bytes, "");
                (units, "")
            }
        };
        // Loro sends a replacement as an insert and a delete, in either order.
        // An op that starts where the last edit's text ends joins that edit.
        match edits.last_mut() {
            Some(last) if last.start + utf16_len(&last.insert) == pos => {
                last.delete_len += delete_len;
                last.insert.push_str(insert);
            }
            _ => edits.push(TextEdit {
                start: pos,
                delete_len,
                insert: insert.to_owned(),
            }),
        }
        pos += utf16_len(insert);
    }
    edits
}

fn utf16_len(s: &str) -> u64 {
    s.encode_utf16().count() as u64
}

#[cfg(test)]
mod tests {
    use super::*;

    fn retain(n: usize) -> TextDelta {
        TextDelta::Retain {
            retain: n,
            attributes: None,
        }
    }
    fn insert(s: &str) -> TextDelta {
        TextDelta::Insert {
            insert: s.into(),
            attributes: None,
        }
    }
    fn delete(n: usize) -> TextDelta {
        TextDelta::Delete { delete: n }
    }
    fn edit(start: u64, delete_len: u64, insert: &str) -> TextEdit {
        TextEdit {
            start,
            delete_len,
            insert: insert.into(),
        }
    }

    #[test]
    fn deltas_become_utf16_edits() {
        // 🌊 is one scalar but two UTF-16 units; é is one of each.
        let mut text = String::from("🌊é and 🌊");
        let edits = apply_delta(
            &mut text,
            &[retain(1), delete(1), retain(5), insert("👩‍👩‍👧"), delete(1)],
        );
        assert_eq!(text, "🌊 and 👩‍👩‍👧");
        assert_eq!(edits, vec![edit(2, 1, ""), edit(7, 2, "👩‍👩‍👧")]);
        let mut text = String::from("abc");
        let edits = apply_delta(&mut text, &[retain(1), delete(1), insert("XY")]);
        assert_eq!((text.as_str(), edits), ("aXYc", vec![edit(1, 1, "XY")]));
    }

    #[test]
    fn edits_apply_in_order() {
        let mut text = String::from("abc");
        let edits = apply_delta(&mut text, &[insert("x"), retain(1), delete(1), insert("y")]);
        assert_eq!(text, "xayc");
        let mut utf16: Vec<u16> = "abc".encode_utf16().collect();
        for e in &edits {
            let (s, d) = (e.start as usize, e.delete_len as usize);
            utf16.splice(s..s + d, e.insert.encode_utf16());
        }
        assert_eq!(String::from_utf16(&utf16).unwrap(), text);
    }
}
