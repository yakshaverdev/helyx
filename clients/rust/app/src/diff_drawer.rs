//! The state of the right-side Diff & Git drawer (#982): the scope of the
//! diff, its files with expand and collapse, a search across the lines
//! (`Mod+F`), review comments that attach to the composer as chips, and the
//! commit message with Commit and Push. The window draws it on macOS
//! (`ui/drawer.rs`); this file holds no drawing, so it tests on every host.

use crate::input::Press;
use helyx_client_core::frame::{GitFile, Reply};
use helyx_client_core::operation::{DiffScope, Operation};

/// The field of the drawer that takes the keys.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Field {
    Search,
    Message,
    Comment,
}

/// The request of the drawer that waits for its reply.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Busy {
    Loading,
    Committing,
    Pushing,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RowKind {
    Hunk,
    Context,
    Added,
    Removed,
}

/// One line of the diff of a file, with its old and new line numbers.
#[derive(Debug, Clone, PartialEq)]
pub struct Row {
    pub kind: RowKind,
    pub text: String,
    pub old: Option<u64>,
    pub new: Option<u64>,
}

/// A changed file and the lines of its diff; an untracked or binary file
/// has none.
#[derive(Debug, Clone, PartialEq)]
pub struct FileDiff {
    pub file: GitFile,
    pub rows: Vec<Row>,
    pub expanded: bool,
}

/// A review comment on a line, which waits to attach to the composer.
#[derive(Debug, Clone, PartialEq)]
pub struct Chip {
    pub path: String,
    /// The new line number, or the old one for a removed line.
    pub line: Option<u64>,
    pub quote: String,
    pub text: String,
}

/// The comment that the user writes on a row of a file.
#[derive(Debug, Clone, PartialEq)]
struct Draft {
    file: usize,
    row: usize,
    text: String,
}

/// A file that the drawer shows, with the rows that it shows of it.
#[derive(Debug, Clone, PartialEq)]
pub struct Shown {
    pub file: usize,
    pub rows: Vec<usize>,
}

/// What the window does after a key or a click in the drawer.
#[derive(Debug, Clone, PartialEq)]
pub enum Intent {
    None,
    Send(Operation),
    /// Put this text in the composer.
    Attach(String),
}

#[derive(Debug, Clone, PartialEq)]
pub struct DiffDrawer {
    cwd: String,
    scope: DiffScope,
    files: Vec<FileDiff>,
    truncated: bool,
    search: String,
    focus: Option<Field>,
    draft: Option<Draft>,
    chips: Vec<Chip>,
    message: String,
    busy: Option<Busy>,
    line: Option<String>,
}

impl DiffDrawer {
    pub fn new(cwd: &str) -> DiffDrawer {
        DiffDrawer {
            cwd: cwd.to_owned(),
            scope: DiffScope::Uncommitted,
            files: vec![],
            truncated: false,
            search: String::new(),
            focus: None,
            draft: None,
            chips: vec![],
            message: String::new(),
            busy: None,
            line: None,
        }
    }

    pub fn cwd(&self) -> &str {
        &self.cwd
    }
    pub fn scope(&self) -> DiffScope {
        self.scope
    }
    pub fn files(&self) -> &[FileDiff] {
        &self.files
    }
    pub fn truncated(&self) -> bool {
        self.truncated
    }
    pub fn search(&self) -> &str {
        &self.search
    }
    pub fn focus(&self) -> Option<Field> {
        self.focus
    }
    pub fn chips(&self) -> &[Chip] {
        &self.chips
    }
    pub fn message(&self) -> &str {
        &self.message
    }
    pub fn busy(&self) -> Option<Busy> {
        self.busy
    }
    pub fn line(&self) -> Option<&str> {
        self.line.as_deref()
    }
    /// The comment that the user writes, and the file and row it is on.
    pub fn draft(&self) -> Option<(usize, usize, &str)> {
        (self.draft.as_ref()).map(|draft| (draft.file, draft.row, draft.text.as_str()))
    }

    /// The `git.diff` of the scope.
    pub fn refresh(&mut self) -> Intent {
        match Operation::git_diff(&self.cwd, self.scope, None) {
            Ok(operation) => {
                self.busy = Some(Busy::Loading);
                Intent::Send(operation)
            }
            Err(invalid) => {
                self.line = Some(invalid.text().to_owned());
                Intent::None
            }
        }
    }

    pub fn set_scope(&mut self, scope: DiffScope) -> Intent {
        if scope == self.scope && self.busy == Some(Busy::Loading) {
            return Intent::None;
        }
        self.scope = scope;
        self.refresh()
    }

    /// Takes a reply of a git op. A commit refreshes the diff.
    pub fn apply(&mut self, reply: &Reply) -> Intent {
        match reply {
            Reply::GitDiff {
                diff,
                truncated,
                files,
            } => {
                self.busy = None;
                self.truncated = *truncated;
                self.files = split(diff, files);
                self.draft = None;
                self.line = None;
                Intent::None
            }
            Reply::GitCommit(sha) => {
                self.busy = None;
                self.message.clear();
                self.line = Some(format!("committed {}", &sha[..sha.len().min(7)]));
                self.refresh()
            }
            Reply::GitPush(output) => {
                self.busy = None;
                self.line = Some(match output.lines().last() {
                    Some(last) => format!("pushed: {last}"),
                    None => "pushed".to_owned(),
                });
                Intent::None
            }
            _ => Intent::None,
        }
    }

    /// A git op of the drawer failed: `text` is the reason.
    pub fn failed(&mut self, text: &str) {
        self.busy = None;
        self.line = Some(text.to_owned());
    }

    pub fn toggle(&mut self, file: usize) {
        if let Some(file) = self.files.get_mut(file) {
            file.expanded = !file.expanded;
        }
    }

    /// The files and rows to draw. With no search, every file and the rows
    /// of the expanded ones; with a search, the files whose path or lines
    /// hold it, and the lines that hold it, ignoring case.
    pub fn shown(&self) -> Vec<Shown> {
        let needle = self.search.to_lowercase();
        (self.files.iter().enumerate())
            .filter_map(|(index, file)| {
                if needle.is_empty() {
                    let rows = match file.expanded {
                        true => (0..file.rows.len()).collect(),
                        false => vec![],
                    };
                    return Some(Shown { file: index, rows });
                }
                let rows: Vec<usize> = (file.rows.iter().enumerate())
                    .filter(|(_, row)| row.text.to_lowercase().contains(&needle))
                    .map(|(row, _)| row)
                    .collect();
                let path = file.file.path.to_lowercase().contains(&needle);
                (path || !rows.is_empty()).then_some(Shown { file: index, rows })
            })
            .collect()
    }

    /// Starts a comment on a row of a file.
    pub fn comment(&mut self, file: usize, row: usize) {
        let exists = self.files.get(file).is_some_and(|f| row < f.rows.len());
        if exists {
            self.draft = Some(Draft {
                file,
                row,
                text: String::new(),
            });
            self.focus = Some(Field::Comment);
        }
    }

    pub fn remove_chip(&mut self, chip: usize) {
        if chip < self.chips.len() {
            self.chips.remove(chip);
        }
    }

    /// The text of the chips for the composer; the chips leave the drawer.
    pub fn attach(&mut self) -> Intent {
        if self.chips.is_empty() {
            return Intent::None;
        }
        let text = (self.chips.drain(..))
            .map(|chip| {
                let at = match chip.line {
                    Some(line) => format!("{}:{line}", chip.path),
                    None => chip.path,
                };
                format!("{at}\n> {}\n{}", chip.quote, chip.text)
            })
            .collect::<Vec<_>>()
            .join("\n\n");
        Intent::Attach(text)
    }

    /// A commit waits for a message and a change, and for no other request.
    pub fn can_commit(&self) -> bool {
        self.busy.is_none() && !self.message.trim().is_empty() && !self.files.is_empty()
    }

    pub fn commit(&mut self) -> Intent {
        if !self.can_commit() {
            return Intent::None;
        }
        match Operation::git_commit(&self.cwd, &self.message, None) {
            Ok(operation) => {
                self.busy = Some(Busy::Committing);
                Intent::Send(operation)
            }
            Err(invalid) => {
                self.line = Some(invalid.text().to_owned());
                Intent::None
            }
        }
    }

    pub fn push(&mut self) -> Intent {
        if self.busy.is_some() {
            return Intent::None;
        }
        match Operation::git_push(&self.cwd) {
            Ok(operation) => {
                self.busy = Some(Busy::Pushing);
                Intent::Send(operation)
            }
            Err(invalid) => {
                self.line = Some(invalid.text().to_owned());
                Intent::None
            }
        }
    }

    pub fn set_focus(&mut self, field: Option<Field>) {
        self.focus = field;
    }

    /// A key of the window while the drawer is open. `Mod+F` (Cmd or Ctrl)
    /// focuses the search; a focused field takes the text, Backspace,
    /// Enter, and Escape. Answers whether the drawer took the key.
    pub fn press(&mut self, press: Press<'_>) -> Option<Intent> {
        if (press.platform || press.control) && press.key == "f" {
            self.focus = Some(Field::Search);
            return Some(Intent::None);
        }
        let field = self.focus?;
        match press.key {
            "escape" => {
                match field {
                    Field::Search => self.search.clear(),
                    Field::Comment => self.draft = None,
                    Field::Message => {}
                }
                self.focus = None;
            }
            "backspace" => {
                if let Some(text) = self.text(field) {
                    text.pop();
                }
            }
            "enter" if field == Field::Message && press.shift => self.message.push('\n'),
            "enter" => {
                return Some(match field {
                    Field::Message => self.commit(),
                    Field::Comment => {
                        self.save_comment();
                        Intent::None
                    }
                    Field::Search => Intent::None,
                });
            }
            _ if press.platform || press.control => return None,
            _ => match press.text {
                Some(typed) if !typed.chars().any(char::is_control) => {
                    if let Some(text) = self.text(field) {
                        text.push_str(typed);
                    }
                }
                _ => {}
            },
        }
        Some(Intent::None)
    }

    fn text(&mut self, field: Field) -> Option<&mut String> {
        match field {
            Field::Search => Some(&mut self.search),
            Field::Message => Some(&mut self.message),
            Field::Comment => self.draft.as_mut().map(|draft| &mut draft.text),
        }
    }

    fn save_comment(&mut self) {
        let Some(draft) = self.draft.take() else {
            return;
        };
        self.focus = None;
        let (Some(file), false) = (self.files.get(draft.file), draft.text.trim().is_empty()) else {
            return;
        };
        let Some(row) = file.rows.get(draft.row) else {
            return;
        };
        self.chips.push(Chip {
            path: file.file.path.clone(),
            line: row.new.or(row.old),
            quote: row.text.clone(),
            text: draft.text.trim().to_owned(),
        });
    }
}

/// Splits a unified diff by file (the server diffs with no renames, so a
/// header is `diff --git a/P b/P`), and gives each file of the list its rows.
fn split(diff: &str, files: &[GitFile]) -> Vec<FileDiff> {
    let mut sections: Vec<(String, Vec<Row>)> = vec![];
    let (mut old, mut new) = (0u64, 0u64);
    for line in diff.lines() {
        if let Some(rest) = line.strip_prefix("diff --git ") {
            sections.push((header_path(rest).unwrap_or_default(), vec![]));
            continue;
        }
        let Some((_, rows)) = sections.last_mut() else {
            continue;
        };
        if line.starts_with("@@") {
            if let Some((o, n)) = hunk_starts(line) {
                (old, new) = (o, n);
                rows.push(row(RowKind::Hunk, line, None, None));
            }
            continue;
        }
        // The lines before the first hunk are the header of the file.
        if rows.is_empty() {
            continue;
        }
        match line.as_bytes().first() {
            Some(b'+') => {
                rows.push(row(RowKind::Added, &line[1..], None, Some(new)));
                new += 1;
            }
            Some(b'-') => {
                rows.push(row(RowKind::Removed, &line[1..], Some(old), None));
                old += 1;
            }
            Some(b' ') => {
                rows.push(row(RowKind::Context, &line[1..], Some(old), Some(new)));
                (old, new) = (old + 1, new + 1);
            }
            _ => {}
        }
    }
    (files.iter())
        .map(|file| FileDiff {
            file: file.clone(),
            rows: (sections.iter())
                .find(|(path, _)| path == &file.path)
                .map(|(_, rows)| rows.clone())
                .unwrap_or_default(),
            expanded: false,
        })
        .collect()
}

fn row(kind: RowKind, text: &str, old: Option<u64>, new: Option<u64>) -> Row {
    Row {
        kind,
        text: text.to_owned(),
        old,
        new,
    }
}

/// `a/P b/P` gives `P`.
fn header_path(rest: &str) -> Option<String> {
    let len = rest.len().checked_sub(5)?;
    let path = rest.get(2..2 + len / 2)?;
    (rest.starts_with("a/") && rest.get(2 + len / 2..)? == format!(" b/{path}"))
        .then(|| path.to_owned())
}

/// `@@ -a,b +c,d @@` gives `(a, c)`.
fn hunk_starts(line: &str) -> Option<(u64, u64)> {
    let mut parts = line.split(' ').skip(1);
    let start = |part: Option<&str>, sign: char| -> Option<u64> {
        part?.strip_prefix(sign)?.split(',').next()?.parse().ok()
    };
    Some((start(parts.next(), '-')?, start(parts.next(), '+')?))
}

#[cfg(test)]
mod tests {
    use super::*;

    const DIFF: &str = "diff --git a/src/a.rs b/src/a.rs\n\
        index 1..2 100644\n\
        --- a/src/a.rs\n\
        +++ b/src/a.rs\n\
        @@ -1,2 +1,3 @@\n \
        fn main() {}\n\
        -old\n\
        +new\n\
        +Needle\n\
        diff --git a/b.txt b/b.txt\n\
        deleted file mode 100644\n\
        @@ -1 +0,0 @@\n\
        -gone\n";

    fn file(path: &str, status: &str) -> GitFile {
        GitFile {
            path: path.into(),
            status: status.into(),
            added: None,
            removed: None,
        }
    }

    fn press(key: &str, text: Option<&str>, platform: bool) -> Press<'static> {
        let key: &'static str = Box::leak(key.to_owned().into_boxed_str());
        let text = text.map(|text| &*Box::leak(text.to_owned().into_boxed_str()));
        Press {
            key,
            shift: false,
            alt: false,
            platform,
            control: false,
            text,
        }
    }

    fn typed(drawer: &mut DiffDrawer, text: &str) {
        for ch in text.chars() {
            drawer.press(press(&ch.to_string(), Some(&ch.to_string()), false));
        }
    }

    fn loaded() -> DiffDrawer {
        let mut drawer = DiffDrawer::new("/r");
        let reply = Reply::GitDiff {
            diff: DIFF.into(),
            truncated: false,
            files: vec![
                file("src/a.rs", "modified"),
                file("b.txt", "deleted"),
                file("n", "untracked"),
            ],
        };
        assert_eq!(drawer.apply(&reply), Intent::None);
        drawer
    }

    #[test]
    fn the_scope_asks_its_diff() {
        let mut drawer = DiffDrawer::new("/r");
        let Intent::Send(operation) = drawer.set_scope(DiffScope::Branch) else {
            panic!()
        };
        assert_eq!(operation.name(), "git.diff");
        assert_eq!(drawer.busy(), Some(Busy::Loading));
        assert_eq!(drawer.scope(), DiffScope::Branch);
    }

    #[test]
    fn the_diff_splits_by_file_with_line_numbers() {
        let mut drawer = loaded();
        let rows = &drawer.files()[0].rows;
        assert_eq!(rows.len(), 5);
        assert_eq!(
            rows[1],
            row(RowKind::Context, "fn main() {}", Some(1), Some(1))
        );
        assert_eq!(rows[2], row(RowKind::Removed, "old", Some(2), None));
        assert_eq!(rows[4], row(RowKind::Added, "Needle", None, Some(3)));
        assert_eq!(drawer.files()[1].rows.len(), 2);
        assert!(drawer.files()[2].rows.is_empty());
        // Collapsed files show no rows; a toggle shows them.
        assert!(drawer.shown().iter().all(|shown| shown.rows.is_empty()));
        drawer.toggle(0);
        assert_eq!(drawer.shown()[0].rows.len(), 5);
    }

    #[test]
    fn mod_f_searches_the_lines_and_escape_clears_it() {
        let mut drawer = loaded();
        assert_eq!(
            drawer.press(press("f", Some("f"), true)),
            Some(Intent::None)
        );
        assert_eq!(drawer.focus(), Some(Field::Search));
        typed(&mut drawer, "needle");
        assert_eq!(
            drawer.shown(),
            vec![Shown {
                file: 0,
                rows: vec![4]
            }]
        );
        drawer.press(press("escape", None, false));
        assert_eq!(drawer.search(), "");
        assert_eq!(drawer.focus(), None);
        // With no focus the drawer leaves a key to the window.
        assert_eq!(drawer.press(press("a", Some("a"), false)), None);
    }

    #[test]
    fn a_comment_becomes_a_chip_that_attaches_to_the_composer() {
        let mut drawer = loaded();
        drawer.comment(0, 3);
        typed(&mut drawer, "why?");
        drawer.press(press("enter", None, false));
        assert_eq!(drawer.chips().len(), 1);
        assert_eq!(drawer.chips()[0].line, Some(2));
        assert_eq!(
            drawer.attach(),
            Intent::Attach("src/a.rs:2\n> new\nwhy?".into())
        );
        assert!(drawer.chips().is_empty());
        assert_eq!(drawer.attach(), Intent::None);
    }

    #[test]
    fn commit_needs_a_message_then_refreshes_and_push_reports() {
        let mut drawer = loaded();
        assert!(!drawer.can_commit());
        assert_eq!(drawer.commit(), Intent::None);
        drawer.set_focus(Some(Field::Message));
        typed(&mut drawer, "fix it");
        let Some(Intent::Send(operation)) = drawer.press(press("enter", None, false)) else {
            panic!()
        };
        assert_eq!(operation.name(), "git.commit");
        assert_eq!(drawer.busy(), Some(Busy::Committing));
        assert_eq!(drawer.push(), Intent::None);
        let Intent::Send(refresh) = drawer.apply(&Reply::GitCommit("0123456789".into())) else {
            panic!()
        };
        assert_eq!(refresh.name(), "git.diff");
        assert_eq!(drawer.line(), Some("committed 0123456"));
        assert_eq!(drawer.message(), "");
        drawer.apply(&Reply::GitDiff {
            diff: String::new(),
            truncated: false,
            files: vec![],
        });
        let Intent::Send(push) = drawer.push() else {
            panic!()
        };
        assert_eq!(push.name(), "git.push");
        drawer.apply(&Reply::GitPush("To origin\n   a..b  main -> main\n".into()));
        assert_eq!(drawer.line(), Some("pushed:    a..b  main -> main"));
        drawer.failed("failed: rejected");
        assert_eq!(drawer.line(), Some("failed: rejected"));
    }
}
