//! Export to standard Markdown files, as described in PLAN.md (Milestone 5)
//! and docs/MARKDOWN.md.
//!
//! The tree and the texts are read first, on the store's thread. Everything
//! is then arranged in memory and written on a thread of its own, so a slow
//! disk never holds up saving.

use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{self, ErrorKind, Write};
use std::path::{Path, PathBuf};

use crate::db::{self, DocKind};
use crate::doc::text_of;
use crate::error::{CoreError, Result};
use crate::tree::{Node, NodeKind, WorkspaceTree};
use crate::worker::{self, off_thread};

/// What an export wrote.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ExportSummary {
    /// The folder or file it made.
    pub path: String,
    pub documents: u64,
    /// What the user should know about: documents that couldn't be read.
    pub warnings: Vec<String>,
}

#[uniffi::export]
impl WorkspaceTree {
    /// Writes everything in a project, world or folder as Markdown files with
    /// frontmatter, in a new folder inside `into` named after it. Never
    /// touches what's already there: if the name is taken, it gets a number.
    /// If this fails, nothing is left behind.
    pub async fn export_files(&self, id: String, into: String) -> Result<ExportSummary> {
        let (root, nodes) = self.subtree(&id)?;
        if root.kind == NodeKind::Document {
            return Err(CoreError::NotAllowed {
                reason: "only projects, worlds and folders can be exported as files".into(),
            });
        }
        let texts = self.texts(&nodes).await?;
        off_thread(move || write_files(&root, &nodes, &texts, Path::new(&into))).await?
    }

    /// Joins a project's manuscript, in order, into one Markdown file at
    /// `path`, replacing any file there once the new one is complete. With
    /// `titles`, folders and documents that don't start with a heading of
    /// their own get one from their title.
    ///
    /// Fails if any of the manuscript can't be read, rather than leave a gap.
    pub async fn export_manuscript(
        &self,
        project: String,
        path: String,
        titles: bool,
    ) -> Result<ExportSummary> {
        let (root, mut nodes) = self.subtree(&project)?;
        if root.kind != NodeKind::Project {
            return Err(CoreError::NotAllowed {
                reason: "only a project has a manuscript".into(),
            });
        }
        nodes.retain(|n| n.manuscript || n.kind == NodeKind::Folder);
        let mut texts = self.texts(&nodes).await?;
        let mut read = HashMap::new();
        for node in nodes.iter().filter(|n| n.manuscript) {
            let text = texts.remove(&node.id).unwrap_or_else(|| {
                Err(CoreError::NotFound {
                    id: node.id.clone(),
                })
            });
            let text = text.map_err(|e| CoreError::Unreadable {
                title: one_line(&node.title),
                message: e.to_string(),
            })?;
            read.insert(node.id.clone(), text);
        }
        let documents = read.len() as u64;
        if documents == 0 {
            return Err(CoreError::NotAllowed {
                reason: format!("“{}” has nothing in its manuscript", root.title),
            });
        }
        let text = compile(&root.id, &nodes, &read, titles);
        off_thread(move || {
            replace_file(Path::new(&path), &text).map_err(|e| write_error(Path::new(&path), e))?;
            Ok(ExportSummary {
                path,
                documents,
                warnings: Vec::new(),
            })
        })
        .await?
    }
}

/// Each document's text by tree ID, or why it couldn't be read.
type Texts = HashMap<String, Result<String>>;

impl WorkspaceTree {
    /// A node, and everything under it in tree order.
    fn subtree(&self, id: &str) -> Result<(Node, Vec<Node>)> {
        let id = self.live(id)?.to_string();
        let mut root = None;
        let mut inside = HashSet::from([id.clone()]);
        let mut nodes = Vec::new();
        for node in self.nodes() {
            if node.id == id {
                root = Some(node);
            } else if node.parent.as_ref().is_some_and(|p| inside.contains(p)) {
                inside.insert(node.id.clone());
                nodes.push(node);
            }
        }
        let root = root.ok_or(CoreError::NotFound { id })?;
        Ok((root, nodes))
    }

    /// Reads the text of every document in `nodes`, after saving every
    /// unsaved edit, so what's open is exported as it is now.
    async fn texts(&self, nodes: &[Node]) -> Result<Texts> {
        let docs: Vec<(String, Option<String>)> = nodes
            .iter()
            .filter(|n| n.kind == NodeKind::Document)
            .map(|n| (n.id.clone(), n.doc_id.clone()))
            .collect();
        worker::run(&self.doc.tx, move |w| {
            w.save_all()?;
            Ok(docs
                .into_iter()
                .map(|(node, doc_id)| {
                    let text = (|| {
                        let missing = || CoreError::NotFound { id: node.clone() };
                        let id = doc_id.ok_or_else(missing)?;
                        db::doc_workspace(&w.conn, &id, DocKind::Content)?.ok_or_else(missing)?;
                        Ok(text_of(&w.load(&id)?.0))
                    })();
                    (node, text)
                })
                .collect())
        })
        .await
    }
}

// MARK: Markdown

/// What a line of stored text is. See "Blocks" in docs/MARKDOWN.md.
#[derive(Debug, Clone, Copy, PartialEq)]
enum Block<'a> {
    SceneBreak,
    Heading(&'a str),
    /// The text after the marker.
    Quote(&'a str),
    Paragraph(&'a str),
}

const BLANK: [char; 2] = [' ', '\t'];

impl<'a> Block<'a> {
    /// `None` for a line with nothing to export.
    fn parse(line: &'a str) -> Option<Self> {
        let line = line.trim_end_matches(BLANK);
        if line.is_empty() {
            None
        } else if is_scene_break(line) {
            Some(Block::SceneBreak)
        } else if is_heading(line) {
            Some(Block::Heading(line))
        } else if let Some(text) = line.strip_prefix('>') {
            let text = text.trim_start_matches(BLANK);
            (!text.is_empty()).then_some(Block::Quote(text))
        } else {
            Some(Block::Paragraph(line.trim_start_matches(BLANK)))
        }
    }

    fn render(self) -> String {
        match self {
            Block::SceneBreak => "***".into(),
            Block::Heading(line) => line.into(),
            Block::Quote(text) => format!("> {}", literal(text)),
            Block::Paragraph(text) => literal(text),
        }
    }
}

fn is_scene_break(line: &str) -> bool {
    let mut marks = line.chars().filter(|c| !BLANK.contains(c));
    let Some(first) = marks.next() else {
        return false;
    };
    matches!(first, '*' | '-' | '_') && marks.clone().count() >= 2 && marks.all(|c| c == first)
}

fn is_heading(line: &str) -> bool {
    let rest = line.trim_start_matches('#');
    (1..=6).contains(&(line.len() - rest.len())) && (rest.is_empty() || rest.starts_with(' '))
}

/// Text that is inside a block, and so isn't one itself. Once its leading
/// spaces or its `>` are gone, CommonMark could take it for a heading, quote or
/// scene break; a backslash stops that.
fn literal(text: &str) -> String {
    if is_heading(text) || text.starts_with('>') || is_scene_break(text) {
        format!("\\{text}")
    } else {
        text.to_owned()
    }
}

/// Stored text as CommonMark, following "Export" in docs/MARKDOWN.md. Ends
/// with a line break, unless there's nothing in it.
fn to_commonmark(text: &str) -> String {
    let mut out = String::new();
    let mut previous = None;
    for block in text.lines().filter_map(Block::parse) {
        match (previous, block) {
            (None, _) => {}
            (Some(Block::Quote(_)), Block::Quote(_)) => out.push_str(">\n"),
            _ => out.push('\n'),
        }
        out.push_str(&block.render());
        out.push('\n');
        previous = Some(block);
    }
    out
}

/// A project's manuscript as one CommonMark text. `nodes` are its manuscript
/// documents and its folders, in tree order.
fn compile(project: &str, nodes: &[Node], texts: &HashMap<String, String>, titles: bool) -> String {
    let by_id: HashMap<&str, &Node> = nodes.iter().map(|n| (n.id.as_str(), n)).collect();
    let mut titled = HashSet::new();
    // In the stored form; converted once, at the end.
    let mut lines: Vec<String> = Vec::new();
    for node in nodes {
        let Some(text) = texts.get(&node.id) else {
            continue;
        };
        let first = text.lines().find_map(Block::parse);
        if titles {
            // The folders it's in, outermost first.
            let mut path = Vec::new();
            let mut parent = node.parent.as_deref();
            while let Some(folder) = parent.filter(|p| *p != project).and_then(|p| by_id.get(p)) {
                path.push(*folder);
                parent = folder.parent.as_deref();
            }
            path.reverse();
            for (depth, folder) in path.iter().enumerate() {
                if titled.insert(folder.id.as_str()) {
                    lines.push(title_heading(&folder.title, depth));
                }
            }
            if !matches!(first, Some(Block::Heading(_))) {
                lines.push(title_heading(&node.title, path.len()));
            }
        } else if first.is_none() {
            continue;
        } else if !lines.is_empty()
            && !matches!(first, Some(Block::Heading(_) | Block::SceneBreak))
            && lines
                .iter()
                .rev()
                .flat_map(|l| l.lines().rev())
                .find_map(Block::parse)
                != Some(Block::SceneBreak)
        {
            // Nothing else would show where one document ends and the next starts.
            lines.push("***".into());
        }
        lines.push(text.clone());
    }
    to_commonmark(&lines.join("\n"))
}

fn title_heading(title: &str, depth: usize) -> String {
    let mut out = "#".repeat((depth + 1).min(6));
    out.push(' ');
    // A title is plain text, so nothing in it is emphasis.
    for c in one_line(title).chars() {
        if matches!(c, '*' | '_' | '\\' | '#') {
            out.push('\\');
        }
        out.push(c);
    }
    out
}

fn one_line(title: &str) -> String {
    let title = title.split_whitespace().collect::<Vec<_>>().join(" ");
    if title.is_empty() {
        "Untitled".into()
    } else {
        title
    }
}

// MARK: Files

fn write_files(root: &Node, nodes: &[Node], texts: &Texts, into: &Path) -> Result<ExportSummary> {
    let folder = new_folder(into, &root.title)?;
    let mut warnings = Vec::new();
    match write_nodes(root, nodes, texts, &folder, &mut warnings) {
        Ok(documents) => Ok(ExportSummary {
            path: folder.to_string_lossy().into_owned(),
            documents,
            warnings,
        }),
        Err(e) => {
            // It was made just now, by us, so there's nothing else in it.
            let _ = fs::remove_dir_all(&folder);
            Err(e)
        }
    }
}

/// Makes a folder named after `title` in `into`, numbered if the name is taken.
fn new_folder(into: &Path, title: &str) -> Result<PathBuf> {
    let name = file_name(title);
    for n in 1.. {
        let path = into.join(numbered(&name, n));
        match fs::create_dir(&path) {
            Ok(()) => return Ok(path),
            Err(e) if e.kind() == ErrorKind::AlreadyExists => {}
            Err(e) => return Err(write_error(&path, e)),
        }
    }
    unreachable!("some number is free")
}

/// Writes every node under `root` into `folder`. Returns how many documents.
fn write_nodes(
    root: &Node,
    nodes: &[Node],
    texts: &Texts,
    folder: &Path,
    warnings: &mut Vec<String>,
) -> Result<u64> {
    // Where each folder's children go, and the names taken there. Nodes come
    // parents first, so a parent is always here before its children.
    let mut folders: HashMap<&str, (PathBuf, HashSet<String>)> = HashMap::new();
    folders.insert(&root.id, (folder.to_owned(), HashSet::new()));
    let (mut order, mut written) = (0, 0);
    for node in nodes {
        let Some((dir, taken)) = node.parent.as_deref().and_then(|p| folders.get_mut(p)) else {
            continue;
        };
        let extension = if node.kind == NodeKind::Document {
            ".md"
        } else {
            ""
        };
        let name = file_name(&node.title);
        let mut n = 1;
        let file = loop {
            let file = numbered(&name, n) + extension;
            // Most Mac disks ignore case in names.
            if taken.insert(file.to_lowercase()) {
                break file;
            }
            n += 1;
        };
        let path = dir.join(file);
        if node.kind != NodeKind::Document {
            fs::create_dir(&path).map_err(|e| write_error(&path, e))?;
            folders.insert(&node.id, (path, HashSet::new()));
            continue;
        }
        order += 1;
        let text = match texts.get(&node.id) {
            Some(Ok(text)) => text,
            other => {
                let reason = match other {
                    Some(Err(e)) => e.to_string(),
                    _ => "it has no text".into(),
                };
                warnings.push(format!("Left out “{}”: {reason}.", one_line(&node.title)));
                continue;
            }
        };
        let body = to_commonmark(text);
        let gap = if body.is_empty() { "" } else { "\n" };
        let contents = format!("{}{gap}{body}", frontmatter(node, order));
        // `create_new` so that two names the disk takes for the same one are an
        // error, not a lost document.
        File::create_new(&path)
            .and_then(|mut f| f.write_all(contents.as_bytes()))
            .map_err(|e| write_error(&path, e))?;
        written += 1;
    }
    Ok(written)
}

/// See "Exported files" in docs/MARKDOWN.md.
fn frontmatter(node: &Node, order: u64) -> String {
    format!(
        "---\nid: {}\nkind: {}\ntitle: {}\norder: {order}\nin_manuscript: {}\n---\n",
        node.doc_id.as_deref().unwrap_or_default(),
        node.kind.as_str(),
        yaml_string(&node.title),
        node.manuscript,
    )
}

/// A double-quoted YAML string, so no title can be read as anything else.
fn yaml_string(s: &str) -> String {
    let mut out = String::from("\"");
    for c in s.chars() {
        match c {
            '"' | '\\' => out.extend(['\\', c]),
            c if c.is_control() || matches!(c, '\u{2028}' | '\u{2029}') => {
                out.push_str(&format!("\\u{:04X}", c as u32));
            }
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

/// A title as a file name that macOS, Windows and sync services all accept,
/// without an extension.
fn file_name(title: &str) -> String {
    /// File names can be 255 bytes; this leaves room for a number and `.md`.
    const MAX_BYTES: usize = 200;
    let safe: String = one_line(title)
        .chars()
        .filter(|c| !c.is_control())
        .map(|c| match c {
            '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|' => '-',
            c => c,
        })
        .collect();
    // A leading dot would hide the file.
    let mut safe = safe.trim_start_matches(['.', ' ']);
    if safe.len() > MAX_BYTES {
        safe = &safe[..safe.floor_char_boundary(MAX_BYTES)];
    }
    let safe = safe.trim_end_matches(['.', ' ']);
    if safe.is_empty() {
        "Untitled".into()
    } else {
        safe.into()
    }
}

fn numbered(name: &str, n: u32) -> String {
    if n == 1 {
        name.into()
    } else {
        format!("{name} {n}")
    }
}

/// Writes a file beside `path`, then moves it into place, so `path` is only
/// ever the old file or the complete new one.
fn replace_file(path: &Path, text: &str) -> io::Result<()> {
    let name = path
        .file_name()
        .ok_or_else(|| io::Error::new(ErrorKind::InvalidInput, "not a file name"))?;
    let partial = path.with_file_name(format!(
        ".solitude-{}-{}",
        crate::store::new_id(),
        name.to_string_lossy().chars().take(40).collect::<String>()
    ));
    let result = File::create_new(&partial)
        .and_then(|mut f| {
            f.write_all(text.as_bytes())?;
            f.sync_all()
        })
        .and_then(|()| fs::rename(&partial, path));
    if result.is_err() {
        let _ = fs::remove_file(&partial);
    }
    result
}

fn write_error(path: &Path, e: io::Error) -> CoreError {
    CoreError::Write {
        path: path.display().to_string(),
        message: e.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{ImportPlan, Store};
    use pollster::block_on;
    use std::sync::Arc;
    use yaml_rust2::YamlLoader;

    use NodeKind::{Document, Folder, Project, World};

    struct Fixture {
        dir: tempfile::TempDir,
        store: Arc<Store>,
        tree: Arc<WorkspaceTree>,
    }

    impl Fixture {
        fn new() -> Self {
            let dir = tempfile::tempdir().unwrap();
            let db = dir.path().join("solitude.db");
            let store = block_on(Store::open(db.to_str().unwrap().into())).unwrap();
            let ws = block_on(store.create_workspace("Writing".into())).unwrap();
            let tree = block_on(store.open_workspace(ws.id)).unwrap();
            fs::create_dir(dir.path().join("out")).unwrap();
            Self { dir, store, tree }
        }

        fn out(&self) -> PathBuf {
            self.dir.path().join("out")
        }

        fn add(&self, kind: NodeKind, title: &str, parent: Option<&str>) -> String {
            block_on(
                self.tree
                    .create(kind, title.into(), parent.map(Into::into), u64::MAX),
            )
            .unwrap()
        }

        fn write(&self, title: &str, parent: &str, text: &str) -> String {
            let id = self.add(Document, title, Some(parent));
            let doc = block_on(self.store.open_document(self.doc_id(&id))).unwrap();
            doc.splice(0, 0, text.into()).unwrap();
            id
        }

        fn doc_id(&self, id: &str) -> String {
            let nodes = self.tree.nodes();
            nodes
                .iter()
                .find(|n| n.id == id)
                .unwrap()
                .doc_id
                .clone()
                .unwrap()
        }

        /// Stops a document's text being readable, as a damaged file would.
        fn damage(&self, id: &str) {
            let doc_id = self.doc_id(id);
            block_on(worker::run(&self.tree.doc.tx, move |w| {
                db::append_update(&w.conn, &doc_id, b"not loro")
            }))
            .unwrap();
        }

        /// A novel with an outline, a part of two chapters, and an epilogue.
        fn novel(&self) -> String {
            let novel = self.add(Project, "The Lighthouse", None);
            let outline = self.write("Outline", &novel, "A keeper.");
            self.tree.set_in_manuscript(outline, false).unwrap();
            self.write("Prologue", &novel, "Fog.\nMore fog.");
            let part = self.add(Folder, "Part One", Some(&novel));
            self.write("Landfall", &part, "# The Landing\nThe boat came in.");
            self.write("The Long Stair", &part, "Up and up.");
            self.write("Epilogue", &novel, "Clear skies.");
            novel
        }

        fn files(&self, id: &str) -> Result<ExportSummary> {
            let out = self.out().to_str().unwrap().to_owned();
            block_on(self.tree.export_files(id.into(), out))
        }

        fn manuscript(&self, id: &str, titles: bool) -> Result<String> {
            let path = self.out().join("book.md");
            let path = path.to_str().unwrap().to_owned();
            block_on(self.tree.export_manuscript(id.into(), path.clone(), titles))?;
            Ok(fs::read_to_string(path).unwrap())
        }
    }

    /// Every file and folder under `dir`, as sorted relative paths.
    fn listing(dir: &Path) -> Vec<String> {
        fn walk(dir: &Path, root: &Path, out: &mut Vec<String>) {
            for entry in fs::read_dir(dir).unwrap() {
                let path = entry.unwrap().path();
                out.push(path.strip_prefix(root).unwrap().to_str().unwrap().into());
                if path.is_dir() {
                    walk(&path, root, out);
                }
            }
        }
        let mut out = Vec::new();
        walk(dir, dir, &mut out);
        out.sort();
        out
    }

    #[test]
    fn blocks_are_separated_by_one_blank_line() {
        assert_eq!(to_commonmark(""), "");
        assert_eq!(to_commonmark(" \n\t\n"), "");
        assert_eq!(
            to_commonmark("# One\nFog.\n\n\n  \tMore *fog*.  \n- - -\nEnd"),
            "# One\n\nFog.\n\nMore *fog*.\n\n***\n\nEnd\n"
        );
    }

    #[test]
    fn consecutive_quote_lines_are_one_quote() {
        assert_eq!(
            to_commonmark("He read:\n>a\n>\n> b\n\n> c\nThen."),
            "He read:\n\n> a\n>\n> b\n>\n> c\n\nThen.\n"
        );
    }

    #[test]
    fn text_is_never_turned_into_another_block() {
        // One level of quote only, and leading spaces make it a paragraph.
        assert_eq!(to_commonmark(">> a"), "> \\> a\n");
        assert_eq!(to_commonmark("> # a"), "> \\# a\n");
        assert_eq!(to_commonmark("> ***"), "> \\***\n");
        assert_eq!(to_commonmark("  # a"), "\\# a\n");
        assert_eq!(to_commonmark("  > a"), "\\> a\n");
        assert_eq!(to_commonmark("#hashtag"), "#hashtag\n");
        assert_eq!(to_commonmark("*a* **b**"), "*a* **b**\n");
    }

    #[test]
    fn a_project_becomes_a_folder_of_files() {
        let f = Fixture::new();
        let novel = f.novel();
        let summary = f.files(&novel).unwrap();
        assert_eq!((summary.documents, summary.warnings), (5, vec![]));
        assert_eq!(Path::new(&summary.path), f.out().join("The Lighthouse"));
        assert_eq!(
            listing(Path::new(&summary.path)),
            [
                "Epilogue.md",
                "Outline.md",
                "Part One",
                "Part One/Landfall.md",
                "Part One/The Long Stair.md",
                "Prologue.md"
            ]
        );
        let nodes = f.tree.nodes();
        let landfall = nodes.iter().find(|n| n.title == "Landfall").unwrap();
        assert_eq!(
            fs::read_to_string(f.out().join("The Lighthouse/Part One/Landfall.md")).unwrap(),
            format!(
                "---\nid: {}\nkind: document\ntitle: \"Landfall\"\norder: 3\nin_manuscript: true\n---\n\n# The Landing\n\nThe boat came in.\n",
                landfall.doc_id.as_ref().unwrap()
            )
        );
        let outline = fs::read_to_string(f.out().join("The Lighthouse/Outline.md")).unwrap();
        assert!(outline.contains("\norder: 1\nin_manuscript: false\n"));
    }

    #[test]
    fn exporting_again_never_touches_the_last_export() {
        let f = Fixture::new();
        let novel = f.novel();
        let first = f.files(&novel).unwrap().path;
        fs::write(Path::new(&first).join("Prologue.md"), "edited since").unwrap();
        let second = f.files(&novel).unwrap().path;
        assert_eq!(Path::new(&second), f.out().join("The Lighthouse 2"));
        assert_eq!(
            fs::read_to_string(Path::new(&first).join("Prologue.md")).unwrap(),
            "edited since"
        );
    }

    #[test]
    fn awkward_titles_make_safe_distinct_names() {
        assert_eq!(file_name("Who/What: a *story*?"), "Who-What- a -story--");
        assert_eq!(file_name("...hidden."), "hidden");
        assert_eq!(file_name(" \n "), "Untitled");
        assert_eq!(file_name("../.."), "-");
        assert!(file_name(&"é".repeat(300)).len() <= 200);

        let f = Fixture::new();
        let world = f.add(World, "Coast", None);
        for title in ["Tide", "tide", "Tide 2", "a/b", "a:b", ""] {
            f.write(title, &world, title);
        }
        f.add(Folder, "Tide.md", Some(&world));
        let summary = f.files(&world).unwrap();
        assert_eq!(summary.documents, 6);
        let names = listing(Path::new(&summary.path));
        assert_eq!(names.len(), 7, "{names:?}");
    }

    #[test]
    fn frontmatter_is_valid_yaml_for_any_title() {
        for title in [
            "yes",
            "12",
            "a: b # c",
            "\"quoted\" \\ back",
            "two\nlines\t",
            "“x” 👩‍👩‍👧",
        ] {
            let yaml = format!("title: {}", yaml_string(title));
            let docs = YamlLoader::load_from_str(&yaml).unwrap();
            assert_eq!(docs[0]["title"].as_str(), Some(title));
        }
    }

    #[test]
    fn exported_text_imports_back_unchanged() {
        let f = Fixture::new();
        let world = f.add(World, "Coast", None);
        let text = "# One\n> a\n> b\n***\n“Wait—” *she* said.\n\\*Not* a list.\n## Two\nEnd.";
        f.write("Scene", &world, text);
        f.files(&world).unwrap();
        let plan = ImportPlan {
            path: f.out().to_str().unwrap().into(),
            worlds: vec!["Coast".into()],
            outlines: None,
            outline_projects: vec![],
        };
        block_on(f.tree.import_vault(plan)).unwrap();
        let scene = f.tree.nodes().last().unwrap().clone();
        assert_eq!(scene.title, "Scene");
        let doc = block_on(f.store.open_document(scene.doc_id.unwrap())).unwrap();
        assert_eq!(doc.text(), text);
    }

    #[test]
    fn unsaved_edits_are_exported() {
        let f = Fixture::new();
        let novel = f.add(Project, "Tide", None);
        let id = f.add(Document, "One", Some(&novel));
        let doc = block_on(f.store.open_document(f.doc_id(&id))).unwrap();
        doc.splice(0, 0, "Just typed.".into()).unwrap();
        assert_eq!(f.manuscript(&novel, false).unwrap(), "Just typed.\n");
    }

    #[test]
    fn a_manuscript_compiles_with_titles_where_there_are_none() {
        let f = Fixture::new();
        let novel = f.novel();
        assert_eq!(
            f.manuscript(&novel, true).unwrap(),
            "# Prologue\n\nFog.\n\nMore fog.\n\n# Part One\n\n# The Landing\n\nThe boat came in.\n\n\
             ## The Long Stair\n\nUp and up.\n\n# Epilogue\n\nClear skies.\n"
        );
    }

    #[test]
    fn without_titles_scene_breaks_separate_documents() {
        let f = Fixture::new();
        let novel = f.novel();
        assert_eq!(
            f.manuscript(&novel, false).unwrap(),
            "Fog.\n\nMore fog.\n\n# The Landing\n\nThe boat came in.\n\n***\n\nUp and up.\n\n***\n\nClear skies.\n"
        );
        // Not doubled where the text has its own.
        let tide = f.add(Project, "Tide", None);
        for text in ["One.\n***\n", "Two.", "", "***\nThree."] {
            f.write("x", &tide, text);
        }
        assert_eq!(
            f.manuscript(&tide, false).unwrap(),
            "One.\n\n***\n\nTwo.\n\n***\n\nThree.\n"
        );
    }

    #[test]
    fn a_damaged_document_is_reported_not_skipped_silently() {
        let f = Fixture::new();
        let novel = f.novel();
        f.manuscript(&novel, true).unwrap();
        let before = fs::read_to_string(f.out().join("book.md")).unwrap();
        let bad = f.write("Bad", &novel, "Lost.");
        f.damage(&bad);
        // A manuscript with a hole in it is worse than none.
        let error = f.manuscript(&novel, true).unwrap_err();
        assert!(error.to_string().contains("Bad"), "{error}");
        assert_eq!(fs::read_to_string(f.out().join("book.md")).unwrap(), before);
        // But one bad file doesn't trap the rest.
        let summary = f.files(&novel).unwrap();
        assert_eq!((summary.documents, summary.warnings.len()), (5, 1));
        assert!(summary.warnings[0].contains("Bad"));
    }

    #[test]
    fn failures_leave_nothing_behind() {
        let f = Fixture::new();
        let novel = f.novel();
        let gone = f.out().join("missing");
        let files = f
            .tree
            .export_files(novel.clone(), gone.to_str().unwrap().into());
        assert!(matches!(block_on(files), Err(CoreError::Write { .. })));
        let book = f.tree.export_manuscript(
            novel.clone(),
            gone.join("book.md").to_str().unwrap().into(),
            true,
        );
        assert!(matches!(block_on(book), Err(CoreError::Write { .. })));

        let empty = f.add(Project, "Empty", None);
        assert!(matches!(
            f.manuscript(&empty, true),
            Err(CoreError::NotAllowed { .. })
        ));
        let folder = f.add(Folder, "Notes", None);
        assert!(f.manuscript(&folder, true).is_err());
        let note = f.write("Note", &folder, "x");
        assert!(f.files(&note).is_err());
        assert_eq!(listing(&f.out()), Vec::<String>::new());
    }
}
