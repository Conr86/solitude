//! The store's background thread. It owns the SQLite connection, so no I/O
//! ever happens on the caller's (Swift's main) thread, and it runs autosave.
//!
//! Everything reaches it as a [`Msg`] on one channel, so work happens in the
//! order it was sent: a closed document's last changes are written before a
//! later `open_document` of the same ID reads them back.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Weak;
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::thread;
use std::time::{Duration, Instant};

use loro::{ExportMode, LoroDoc, VersionVector};
use rusqlite::Connection;

use crate::db;
use crate::doc::PersistedDoc;
use crate::error::{CoreError, Result};

/// Unsaved edits are written at most this long after the first one. A
/// throttle, not a debounce: continuous typing still saves every interval.
pub const SAVE_DELAY: Duration = Duration::from_secs(1);
/// After a failed write, wait this long before trying again.
const RETRY_DELAY: Duration = Duration::from_secs(5);
/// Once a doc has this many updates, fold them into a new snapshot.
pub const COMPACT_AFTER: usize = 100;

pub type Task = Box<dyn FnOnce(&mut Worker) + Send>;

pub enum Msg {
    /// Run a closure on the worker, with the connection.
    Task(Task),
    /// A doc went from saved to unsaved. Sent once per transition, not per edit.
    Dirty(Weak<PersistedDoc>),
    /// The last unsaved changes of a doc that has been dropped.
    Write { doc_id: String, update: Vec<u8> },
}

pub struct Worker {
    pub conn: Connection,
    /// Docs with unsaved changes, and when to save each.
    pending: HashMap<String, (Weak<PersistedDoc>, Instant)>,
}

/// Starts the worker on its own thread, opening (and migrating) the database
/// there. Returns once the database is open.
pub async fn spawn(path: PathBuf) -> Result<Sender<Msg>> {
    let (tx, rx) = mpsc::channel();
    let (ready_tx, ready_rx) = oneshot::channel();
    thread::Builder::new()
        .name("solitude-store".into())
        .spawn(move || match db::open(&path) {
            Ok(conn) => {
                let _ = ready_tx.send(Ok(()));
                Worker {
                    conn,
                    pending: HashMap::new(),
                }
                .run(rx);
            }
            Err(e) => {
                let _ = ready_tx.send(Err(e));
            }
        })
        .map_err(|e| CoreError::Storage {
            message: format!("couldn't start the store thread: {e}"),
        })?;
    ready_rx.await.map_err(|_| CoreError::Closed)??;
    Ok(tx)
}

impl Worker {
    fn run(mut self, rx: Receiver<Msg>) {
        loop {
            let msg = match self.next_deadline() {
                Some(at) => rx.recv_timeout(at.saturating_duration_since(Instant::now())),
                None => rx.recv().map_err(|_| RecvTimeoutError::Disconnected),
            };
            match msg {
                Ok(msg) => self.handle(msg),
                Err(RecvTimeoutError::Timeout) => {}
                // Every Store and Document is gone, and their last writes were queued first.
                Err(RecvTimeoutError::Disconnected) => break,
            }
            self.save_due(Instant::now());
        }
    }

    fn handle(&mut self, msg: Msg) {
        match msg {
            Msg::Task(task) => task(self),
            Msg::Dirty(doc) => {
                if let Some(d) = doc.upgrade() {
                    self.pending
                        .entry(d.id.clone())
                        .or_insert((doc, Instant::now() + SAVE_DELAY));
                }
            }
            Msg::Write { doc_id, update } => {
                self.pending.remove(&doc_id);
                if let Err(e) = db::append_update(&self.conn, &doc_id, &update) {
                    // Nothing holds these changes any more, so this is the one way to lose text.
                    eprintln!("solitude: couldn't save the last changes to {doc_id}: {e}");
                }
            }
        }
    }

    fn next_deadline(&self) -> Option<Instant> {
        self.pending.values().map(|(_, at)| *at).min()
    }

    fn save_due(&mut self, now: Instant) {
        let due: Vec<String> = self
            .pending
            .iter()
            .filter(|(_, (_, at))| *at <= now)
            .map(|(id, _)| id.clone())
            .collect();
        for id in due {
            // A failure is logged and rescheduled inside.
            let _ = self.save_pending(&id);
        }
    }

    /// Saves every doc with unsaved changes now.
    pub fn save_all(&mut self) -> Result<()> {
        let ids: Vec<String> = self.pending.keys().cloned().collect();
        let mut result = Ok(());
        for id in ids {
            if let Err(e) = self.save_pending(&id) {
                result = Err(e);
            }
        }
        result
    }

    fn save_pending(&mut self, id: &str) -> Result<()> {
        let Some((weak, _)) = self.pending.remove(id) else {
            return Ok(());
        };
        // If the doc is gone, its Drop has already queued a Write.
        let Some(doc) = weak.upgrade() else {
            return Ok(());
        };
        let result = self.save(&doc);
        if let Err(e) = &result {
            eprintln!("solitude: couldn't save {id}, will retry: {e}");
            doc.mark_unsaved_without_notify();
            self.pending
                .insert(id.to_owned(), (weak, Instant::now() + RETRY_DELAY));
        }
        result
    }

    /// Appends the doc's changes since its last save, then compacts if it's time.
    fn save(&mut self, doc: &PersistedDoc) -> Result<()> {
        doc.clear_unsaved();
        let mut saved = doc.saved.lock().unwrap_or_else(|e| e.into_inner());
        let Some((update, version)) = unsaved_changes(&doc.loro, &saved, &doc.id)? else {
            return Ok(());
        };
        db::append_update(&self.conn, &doc.id, &update)?;
        *saved = version;
        if db::update_count(&self.conn, &doc.id)? >= COMPACT_AFTER {
            *saved = compact(&mut self.conn, &doc.loro, &doc.id)?;
        }
        Ok(())
    }

    /// Reads a doc back from its snapshot and updates.
    pub fn load(&mut self, id: &str) -> Result<(LoroDoc, VersionVector)> {
        let (blobs, updates) = db::doc_blobs(&self.conn, id)?;
        let doc = PersistedDoc::new_loro();
        if !blobs.is_empty() {
            let corrupt = |message: String| CoreError::Corrupt {
                id: id.to_owned(),
                message,
            };
            let status = doc
                .import_batch(&blobs)
                .map_err(|e| corrupt(e.to_string()))?;
            if let Some(missing) = status.pending {
                return Err(corrupt(format!(
                    "updates depend on missing changes: {missing:?}"
                )));
            }
        }
        let saved = if updates >= COMPACT_AFTER {
            compact(&mut self.conn, &doc, id)?
        } else {
            doc.oplog_vv()
        };
        Ok((doc, saved))
    }
}

/// The doc's changes since `saved`, and the version they bring it to, or
/// `None` if there are none.
///
/// The version is read before exporting, so an edit landing in between is in
/// the export but not the version, and the next save writes it again.
/// Importing a change twice is harmless.
pub fn unsaved_changes(
    doc: &LoroDoc,
    saved: &VersionVector,
    id: &str,
) -> Result<Option<(Vec<u8>, VersionVector)>> {
    doc.commit();
    let version = doc.oplog_vv();
    if version == *saved {
        return Ok(None);
    }
    let update = doc
        .export(ExportMode::updates(saved))
        .map_err(|e| CoreError::Corrupt {
            id: id.to_owned(),
            message: e.to_string(),
        })?;
    Ok(Some((update, version)))
}

/// Replaces the doc's stored snapshot and updates with one new snapshot.
/// Returns the version it saved (at least; see [`unsaved_changes`]).
fn compact(conn: &mut Connection, doc: &LoroDoc, id: &str) -> Result<VersionVector> {
    doc.commit();
    let version = doc.oplog_vv();
    let snapshot = doc
        .export(ExportMode::Snapshot)
        .map_err(|e| CoreError::Corrupt {
            id: id.to_owned(),
            message: e.to_string(),
        })?;
    db::replace_snapshot(conn, id, &snapshot)?;
    Ok(version)
}

/// Runs `f` on the worker and waits for its result.
pub async fn run<T: Send + 'static>(
    tx: &Sender<Msg>,
    f: impl FnOnce(&mut Worker) -> Result<T> + Send + 'static,
) -> Result<T> {
    let (reply, result) = oneshot::channel();
    tx.send(Msg::Task(Box::new(move |w| {
        let _ = reply.send(f(w));
    })))
    .map_err(|_| CoreError::Closed)?;
    result.await.map_err(|_| CoreError::Closed)?
}

/// Runs `f` on a thread of its own and waits for it, so reading and
/// writing files outside the store never blocks the caller or the worker.
pub async fn off_thread<T: Send + 'static>(f: impl FnOnce() -> T + Send + 'static) -> Result<T> {
    let (tx, rx) = oneshot::channel();
    thread::Builder::new()
        .name("solitude-files".into())
        .spawn(move || {
            let _ = tx.send(f());
        })
        .map_err(|e| CoreError::Io {
            path: String::new(),
            message: format!("couldn't start a thread: {e}"),
        })?;
    rx.await.map_err(|_| CoreError::Closed)
}
