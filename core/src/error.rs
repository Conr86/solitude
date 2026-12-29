//! The one error type every fallible export returns. Swift sees it as `throws`.

/// Something the core couldn't do.
#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum CoreError {
    /// SQLite failed: disk full, permissions, a locked or damaged file.
    #[error("storage error: {message}")]
    Storage { message: String },

    /// The store was last opened by a newer version of the app, which changed
    /// its format.
    #[error(
        "the store was made by a newer version of Solitude (format {found}, this version reads up to {supported})"
    )]
    NewerStore { found: i64, supported: i64 },

    /// Stored Loro data couldn't be read back.
    #[error("document {id} is damaged: {message}")]
    Corrupt { id: String, message: String },

    /// No workspace or document has this ID.
    #[error("not found: {id}")]
    NotFound { id: String },

    /// An ID that isn't a UUID.
    #[error("invalid ID: {id}")]
    InvalidId { id: String },

    /// A UTF-16 range outside the text, or one that splits a surrogate pair.
    #[error("invalid range {start}..{end} in text of length {len}")]
    InvalidRange { start: u64, end: u64, len: u64 },

    /// A change the domain model forbids, such as a project inside a project.
    #[error("not allowed: {reason}")]
    NotAllowed { reason: String },

    /// A file or folder outside the store couldn't be read, such as a vault to import.
    #[error("couldn't read {path}: {message}")]
    Io { path: String, message: String },

    /// A document an export can't do without couldn't be read.
    #[error("couldn't read “{title}”: {message}")]
    Unreadable { title: String, message: String },

    /// A file or folder outside the store couldn't be written, such as an export.
    #[error("couldn't write {path}: {message}")]
    Write { path: String, message: String },

    /// The store's background thread has stopped, so nothing can be saved.
    #[error("the store is closed")]
    Closed,
}

impl From<rusqlite::Error> for CoreError {
    fn from(e: rusqlite::Error) -> Self {
        CoreError::Storage {
            message: e.to_string(),
        }
    }
}

pub type Result<T, E = CoreError> = std::result::Result<T, E>;
