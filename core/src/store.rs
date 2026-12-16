//! The store: one SQLite file holding workspaces and their Loro docs.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex, Weak};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use uuid::Uuid;

use crate::db::{self, DocKind, WorkspaceRow};
use crate::doc::{self, Document, PersistedDoc};
use crate::error::{CoreError, Result};
use crate::tree::WorkspaceTree;
use crate::worker::{self, Msg};

/// A workspace: the top-level scope for a tree of projects, worlds, folders
/// and documents.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct Workspace {
    pub id: String,
    pub name: String,
    pub created_at: SystemTime,
}

impl From<WorkspaceRow> for Workspace {
    fn from(row: WorkspaceRow) -> Self {
        Self {
            id: row.id,
            name: row.name,
            created_at: UNIX_EPOCH + Duration::from_millis(row.created_at.max(0) as u64),
        }
    }
}

/// An open store. Every method that touches the disk is `async` and runs on
/// the store's own thread; edits to open documents are saved automatically.
#[derive(uniffi::Object)]
pub struct Store {
    tx: Sender<Msg>,
    /// Open docs, so opening one twice returns the same doc instead of two
    /// copies that would each save their own edits.
    open_docs: Mutex<HashMap<String, Weak<PersistedDoc>>>,
}

#[uniffi::export]
impl Store {
    /// Opens the store at `path`, creating it if it doesn't exist.
    #[uniffi::constructor]
    pub async fn open(path: String) -> Result<Arc<Self>> {
        let tx = worker::spawn(PathBuf::from(path)).await?;
        Ok(Arc::new(Self {
            tx,
            open_docs: Mutex::default(),
        }))
    }

    pub async fn create_workspace(&self, name: String) -> Result<Workspace> {
        let row = WorkspaceRow {
            id: new_id(),
            name,
            created_at: db::now_ms(),
        };
        worker::run(&self.tx, move |w| {
            db::insert_workspace(&mut w.conn, &row, &new_id())?;
            Ok(row.into())
        })
        .await
    }

    /// Every workspace, oldest first.
    pub async fn workspaces(&self) -> Result<Vec<Workspace>> {
        worker::run(&self.tx, |w| {
            Ok(db::workspaces(&w.conn)?
                .into_iter()
                .map(Into::into)
                .collect())
        })
        .await
    }

    /// Creates an empty content document in a workspace.
    pub async fn create_document(&self, workspace_id: String) -> Result<Arc<Document>> {
        let workspace_id = parse_id(workspace_id)?;
        let id = new_id();
        let (doc_id, ws_id) = (id.clone(), workspace_id.clone());
        worker::run(&self.tx, move |w| {
            if !db::workspace_exists(&w.conn, &ws_id)? {
                return Err(CoreError::NotFound { id: ws_id });
            }
            db::insert_doc(&w.conn, &doc_id, &ws_id, DocKind::Content)
        })
        .await?;
        let loro = PersistedDoc::new_loro();
        let saved = loro.oplog_vv();
        Ok(Arc::new(Document::new(self.register(PersistedDoc::new(
            id,
            workspace_id,
            loro,
            saved,
            self.tx.clone(),
        )))))
    }

    /// The IDs of a workspace's content documents, oldest first.
    pub async fn documents(&self, workspace_id: String) -> Result<Vec<String>> {
        let workspace_id = parse_id(workspace_id)?;
        worker::run(&self.tx, move |w| {
            if !db::workspace_exists(&w.conn, &workspace_id)? {
                return Err(CoreError::NotFound { id: workspace_id });
            }
            db::content_docs(&w.conn, &workspace_id)
        })
        .await
    }

    /// Opens a content document, or returns it if it's already open.
    pub async fn open_document(&self, id: String) -> Result<Arc<Document>> {
        let id = parse_id(id)?;
        if let Some(doc) = self.already_open(&id) {
            return Ok(Arc::new(Document::new(doc)));
        }
        let doc_id = id.clone();
        let (workspace_id, loro, saved) = worker::run(&self.tx, move |w| {
            let workspace_id = db::doc_workspace(&w.conn, &doc_id, DocKind::Content)?
                .ok_or_else(|| CoreError::NotFound { id: doc_id.clone() })?;
            let (loro, saved) = w.load(&doc_id)?;
            Ok((workspace_id, loro, saved))
        })
        .await?;
        Ok(Arc::new(Document::new(self.register(PersistedDoc::new(
            id,
            workspace_id,
            loro,
            saved,
            self.tx.clone(),
        )))))
    }

    /// How many words each of these content documents has, by document ID,
    /// counting unsaved edits. One that can't be read is left out, so it
    /// doesn't hide the others' counts.
    ///
    /// Each document is its own job on the store's thread, so opening and
    /// saving documents doesn't wait for a whole workspace to be counted.
    pub async fn word_counts(&self, ids: Vec<String>) -> Result<HashMap<String, u64>> {
        let mut counts = HashMap::with_capacity(ids.len());
        for id in ids {
            let words = if let Some(open) = self.already_open(&id) {
                Ok(doc::words_in(&open.loro))
            } else {
                let id = id.clone();
                worker::run(&self.tx, move |w| {
                    if db::doc_workspace(&w.conn, &id, DocKind::Content)?.is_none() {
                        return Err(CoreError::NotFound { id });
                    }
                    Ok(doc::words_in(&w.load(&id)?.0))
                })
                .await
            };
            match words {
                Ok(words) => {
                    counts.insert(id, words);
                }
                Err(CoreError::Closed) => return Err(CoreError::Closed),
                Err(e) => eprintln!("solitude: couldn't count the words in {id}: {e}"),
            }
        }
        Ok(counts)
    }

    /// Opens a workspace's tree, or returns it if it's already open.
    pub async fn open_workspace(&self, workspace_id: String) -> Result<Arc<WorkspaceTree>> {
        let workspace_id = parse_id(workspace_id)?;
        let ws_id = workspace_id.clone();
        let doc_id = worker::run(&self.tx, move |w| {
            db::workspace_doc(&w.conn, &ws_id)?.ok_or(CoreError::NotFound { id: ws_id })
        })
        .await?;
        if let Some(doc) = self.already_open(&doc_id) {
            return Ok(Arc::new(WorkspaceTree::new(doc)));
        }
        let id = doc_id.clone();
        let (loro, saved) = worker::run(&self.tx, move |w| w.load(&id)).await?;
        Ok(Arc::new(WorkspaceTree::new(self.register(
            PersistedDoc::new(doc_id, workspace_id, loro, saved, self.tx.clone()),
        ))))
    }

    /// Writes a consistent copy of the whole store to `path`, a new file,
    /// after saving every unsaved change. The copy is one self-contained file
    /// that appears complete or not at all, so it's safe to write into a
    /// folder that a sync service or backup tool is watching.
    pub async fn back_up(&self, path: String) -> Result<()> {
        worker::run(&self.tx, move |w| {
            // A doc that won't save is retried later; back up everything else now.
            let saved = w.save_all();
            db::back_up(&w.conn, std::path::Path::new(&path))?;
            saved
        })
        .await
    }

    /// Saves every unsaved change now. Call before the app quits.
    pub async fn flush(&self) -> Result<()> {
        worker::run(&self.tx, |w| w.save_all()).await
    }
}

impl Store {
    fn already_open(&self, id: &str) -> Option<Arc<PersistedDoc>> {
        let open = self.open_docs.lock().unwrap_or_else(|e| e.into_inner());
        open.get(id).and_then(Weak::upgrade)
    }

    /// Records a newly loaded doc as open. If another call opened the same doc
    /// meanwhile, keeps that one and drops this copy (it has no edits yet).
    fn register(&self, doc: PersistedDoc) -> Arc<PersistedDoc> {
        let mut open = self.open_docs.lock().unwrap_or_else(|e| e.into_inner());
        open.retain(|_, d| d.strong_count() > 0);
        if let Some(existing) = open.get(&doc.id).and_then(Weak::upgrade) {
            return existing;
        }
        let doc = Arc::new(doc);
        open.insert(doc.id.clone(), Arc::downgrade(&doc));
        doc
    }
}

pub(crate) fn new_id() -> String {
    Uuid::now_v7().to_string()
}

/// Checks an ID from Swift and puts it in the canonical form the store uses.
fn parse_id(id: String) -> Result<String> {
    match Uuid::parse_str(&id) {
        Ok(uuid) => Ok(uuid.to_string()),
        Err(_) => Err(CoreError::InvalidId { id }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::TextEdit;
    use crate::worker::{COMPACT_AFTER, SAVE_DELAY};
    use pollster::block_on;
    use std::path::Path;

    fn open(path: &Path) -> Arc<Store> {
        block_on(Store::open(path.to_str().unwrap().into())).unwrap()
    }

    /// A store in a temp dir, with one workspace.
    fn setup() -> (tempfile::TempDir, PathBuf, Arc<Store>, Workspace) {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("solitude.db");
        let store = open(&path);
        let ws = block_on(store.create_workspace("Novel".into())).unwrap();
        (dir, path, store, ws)
    }

    /// Reads the database behind the worker's back (WAL allows a second reader).
    fn counts(path: &Path, doc_id: &str) -> (usize, usize) {
        let conn = db::open(path).unwrap();
        let (blobs, updates) = db::doc_blobs(&conn, doc_id).unwrap();
        (blobs.len() - updates, updates)
    }

    #[test]
    fn workspaces_persist() {
        let (_dir, path, store, ws) = setup();
        let ws2 = block_on(store.create_workspace("Notes".into())).unwrap();
        drop(store);
        let store = open(&path);
        assert_eq!(block_on(store.workspaces()).unwrap(), vec![ws, ws2]);
    }

    #[test]
    fn flushed_text_survives_reopening_the_store() {
        let (_dir, path, store, ws) = setup();
        let doc = block_on(store.create_document(ws.id.clone())).unwrap();
        doc.splice(0, 0, "# Chapter One\n".into()).unwrap();
        doc.splice(14, 0, "It was a dark night.".into()).unwrap();
        block_on(store.flush()).unwrap();
        let id = doc.id();
        let store = open(&path); // a second store on the same file
        let reopened = block_on(store.open_document(id)).unwrap();
        assert_eq!(reopened.text(), "# Chapter One\nIt was a dark night.");
        assert_eq!(reopened.workspace_id(), ws.id);
    }

    #[test]
    fn dropping_a_document_saves_its_last_edits() {
        let (_dir, _path, store, ws) = setup();
        let doc = block_on(store.create_document(ws.id)).unwrap();
        let id = doc.id();
        doc.splice(0, 0, "unsaved".into()).unwrap();
        drop(doc);
        // Not in the open set any more, so this reads it back from SQLite.
        let doc = block_on(store.open_document(id)).unwrap();
        assert_eq!(doc.text(), "unsaved");
    }

    #[test]
    fn dropping_the_store_keeps_open_documents_saving() {
        let (_dir, path, store, ws) = setup();
        let doc = block_on(store.create_document(ws.id)).unwrap();
        let id = doc.id();
        drop(store);
        doc.splice(0, 0, "still saved".into()).unwrap();
        drop(doc);
        // The worker exits once the last document's write is done.
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while counts(&path, &id) != (0, 1) {
            assert!(std::time::Instant::now() < deadline, "never saved");
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    #[test]
    fn edits_autosave_without_flush() {
        let (_dir, path, store, ws) = setup();
        let doc = block_on(store.create_document(ws.id)).unwrap();
        doc.splice(0, 0, "a".into()).unwrap();
        doc.splice(1, 0, "b".into()).unwrap();
        assert_eq!(counts(&path, &doc.id()), (0, 0));
        std::thread::sleep(SAVE_DELAY + Duration::from_millis(500));
        // Both edits in one update: saving is batched, not per keystroke.
        assert_eq!(counts(&path, &doc.id()), (0, 1));
    }

    #[test]
    fn many_saves_compact_into_a_snapshot() {
        let (_dir, path, store, ws) = setup();
        let doc = block_on(store.create_document(ws.id)).unwrap();
        let mut expected = String::new();
        for i in 0..COMPACT_AFTER + 5 {
            let word = format!("w{i} ");
            doc.splice(doc.len_utf16(), 0, word.clone()).unwrap();
            expected.push_str(&word);
            block_on(store.flush()).unwrap();
        }
        assert_eq!(counts(&path, &doc.id()), (1, 5));
        let id = doc.id();
        drop(doc);
        let doc = block_on(store.open_document(id)).unwrap();
        assert_eq!(doc.text(), expected);
    }

    #[test]
    fn loading_compacts_a_long_update_log() {
        let (_dir, path, store, ws) = setup();
        let doc = block_on(store.create_document(ws.id)).unwrap();
        let id = doc.id();
        doc.splice(0, 0, "x".into()).unwrap();
        drop(doc);
        block_on(store.flush()).unwrap();
        // Simulate a log that grew while the doc was closed.
        let conn = db::open(&path).unwrap();
        let (blobs, _) = db::doc_blobs(&conn, &id).unwrap();
        for _ in 1..COMPACT_AFTER {
            db::append_update(&conn, &id, &blobs[0]).unwrap();
        }
        let doc = block_on(store.open_document(id.clone())).unwrap();
        assert_eq!(doc.text(), "x"); // duplicate updates import once
        assert_eq!(counts(&path, &id), (1, 0));
    }

    #[test]
    fn opening_twice_shares_one_document() {
        let (_dir, _path, store, ws) = setup();
        let a = block_on(store.create_document(ws.id)).unwrap();
        let b = block_on(store.open_document(a.id())).unwrap();
        a.splice(0, 0, "shared".into()).unwrap();
        assert_eq!(b.text(), "shared");
    }

    #[test]
    fn positions_are_utf16() {
        let (_dir, _path, store, ws) = setup();
        let doc = block_on(store.create_document(ws.id)).unwrap();
        doc.splice(0, 0, "a👩‍👩‍👧b".into()).unwrap();
        assert_eq!(doc.len_utf16(), "a👩‍👩‍👧b".encode_utf16().count() as u64);
        let b = doc.len_utf16() - 1;
        doc.splice(b, 1, "c".into()).unwrap();
        doc.splice(1, b - 1, "é".into()).unwrap();
        assert_eq!(doc.text(), "aéc");
    }

    #[test]
    fn bad_input_is_an_error_not_a_crash() {
        let (_dir, path, store, ws) = setup();
        let doc = block_on(store.create_document(ws.id)).unwrap();
        doc.splice(0, 0, "😀".into()).unwrap();
        assert!(matches!(
            doc.splice(1, 5, String::new()),
            Err(CoreError::InvalidRange { .. })
        ));
        assert!(matches!(
            doc.splice(u64::MAX, 2, String::new()),
            Err(CoreError::InvalidRange { .. })
        ));
        assert!(matches!(
            doc.splice(1, 0, "x".into()), // inside the surrogate pair
            Err(CoreError::InvalidRange { .. })
        ));
        assert_eq!(doc.text(), "😀");
        assert!(matches!(
            block_on(store.open_document("nope".into())),
            Err(CoreError::InvalidId { .. })
        ));
        let missing = Uuid::now_v7().to_string();
        assert!(matches!(
            block_on(store.open_document(missing.clone())),
            Err(CoreError::NotFound { .. })
        ));
        assert!(matches!(
            block_on(store.create_document(missing)),
            Err(CoreError::NotFound { .. })
        ));
        assert!(matches!(
            block_on(Store::open(
                path.join("no/such/dir").to_str().unwrap().into()
            )),
            Err(CoreError::Storage { .. })
        ));
    }

    #[test]
    fn a_backup_holds_everything_including_unsaved_edits() {
        let (dir, _path, store, ws) = setup();
        let doc = block_on(store.create_document(ws.id.clone())).unwrap();
        doc.splice(0, 0, "Not yet saved.".into()).unwrap();
        let backup = dir.path().join("backup.db");
        block_on(store.back_up(backup.to_str().unwrap().into())).unwrap();
        assert!(!dir.path().join("backup.db.partial").exists());

        let restored = open(&backup);
        assert_eq!(block_on(restored.workspaces()).unwrap(), vec![ws]);
        let copy = block_on(restored.open_document(doc.id())).unwrap();
        assert_eq!(copy.text(), "Not yet saved.");
        // An existing file is never overwritten.
        assert!(matches!(
            block_on(store.back_up(backup.to_str().unwrap().into())),
            Err(CoreError::Io { .. })
        ));
    }

    #[test]
    fn lists_a_workspaces_documents() {
        let (_dir, _path, store, ws) = setup();
        assert!(block_on(store.documents(ws.id.clone())).unwrap().is_empty());
        let a = block_on(store.create_document(ws.id.clone())).unwrap();
        let b = block_on(store.create_document(ws.id.clone())).unwrap();
        assert_eq!(
            block_on(store.documents(ws.id)).unwrap(),
            vec![a.id(), b.id()]
        );
        assert!(matches!(
            block_on(store.documents(Uuid::now_v7().to_string())),
            Err(CoreError::NotFound { .. })
        ));
    }

    #[test]
    fn counts_words_in_open_and_closed_documents() {
        let (_dir, _path, store, ws) = setup();
        let closed = block_on(store.create_document(ws.id.clone())).unwrap();
        closed
            .splice(0, 0, "# Landfall\nThe tide came in.".into())
            .unwrap();
        let closed_id = closed.id();
        drop(closed);
        let open = block_on(store.create_document(ws.id.clone())).unwrap();
        open.splice(0, 0, "Not *yet* saved.".into()).unwrap();
        assert_eq!(open.word_count(), 3);
        let empty = block_on(store.create_document(ws.id)).unwrap().id();

        let missing = new_id();
        let ids = vec![closed_id.clone(), open.id(), empty.clone(), missing];
        let counts = block_on(store.word_counts(ids)).unwrap();
        assert_eq!(
            counts,
            HashMap::from([(closed_id, 5), (open.id(), 3), (empty, 0)])
        );
    }

    /// Records what a listener hears.
    #[derive(Default)]
    struct Recorder(Mutex<Vec<TextEdit>>);
    impl crate::TextListener for Recorder {
        fn text_changed(&self, edits: Vec<TextEdit>) {
            self.0.lock().unwrap().extend(edits);
        }
    }

    #[test]
    fn listeners_hear_other_handles_edits_in_utf16() {
        let (_dir, _path, store, ws) = setup();
        let a = block_on(store.create_document(ws.id)).unwrap();
        a.splice(0, 0, "🌊 waves".into()).unwrap();
        let b = block_on(store.open_document(a.id())).unwrap();
        let (heard_a, heard_b) = (Arc::new(Recorder::default()), Arc::new(Recorder::default()));
        a.set_listener(Some(heard_a.clone()));
        b.set_listener(Some(heard_b.clone()));

        a.splice(3, 5, "tide".into()).unwrap(); // after the 2-unit emoji and a space
        b.splice(0, 2, "🌙".into()).unwrap();
        assert_eq!(a.text(), "🌙 tide");

        let edit = |start, delete_len, insert: &str| TextEdit {
            start,
            delete_len,
            insert: insert.into(),
        };
        // Each handle hears only the other's edit, synchronously.
        assert_eq!(*heard_b.0.lock().unwrap(), vec![edit(3, 5, "tide")]);
        assert_eq!(*heard_a.0.lock().unwrap(), vec![edit(0, 2, "🌙")]);

        b.set_listener(None);
        a.splice(0, 0, "x".into()).unwrap();
        assert_eq!(heard_b.0.lock().unwrap().len(), 1);
    }

    #[test]
    fn workspace_docs_are_not_content_documents() {
        let (_dir, path, store, ws) = setup();
        let conn = db::open(&path).unwrap();
        let ws_doc: String = conn
            .query_row(
                "SELECT id FROM docs WHERE workspace_id = ?1 AND kind = 'workspace'",
                [&ws.id],
                |r| r.get(0),
            )
            .unwrap();
        assert!(matches!(
            block_on(store.open_document(ws_doc)),
            Err(CoreError::NotFound { .. })
        ));
    }
}
