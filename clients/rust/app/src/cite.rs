//! Cite-with-Comments and the commands of the composer. A citation is a
//! Markdown block of a file range with an optional comment, for the
//! composer. A composer text that starts with `/btw` asks a side question of
//! the session (`session.aside`), and `/handoff` drafts the first prompt of a
//! fresh session (`session.handoff`); any other text is a prompt.
//!
//! This module holds no GPUI: it is compiled and tested on every platform.

/// What a composer text asks for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ComposerCommand {
    /// `/btw <question>`: a side question that leaves the transcript as it is.
    Aside(String),
    /// `/handoff [goal]`: a draft prompt for a fresh session.
    Handoff(Option<String>),
    /// Any other text.
    Prompt(String),
}

/// The command of a composer text. `/btw` needs a question; a bare `/btw`,
/// or a word that only starts with a command name, is a prompt.
pub fn parse_composer_command(text: &str) -> ComposerCommand {
    let trimmed = text.trim();
    if let Some(question) = argument(trimmed, "/btw").flatten() {
        return ComposerCommand::Aside(question);
    }
    if let Some(goal) = argument(trimmed, "/handoff") {
        return ComposerCommand::Handoff(goal);
    }
    ComposerCommand::Prompt(text.to_owned())
}

/// `Some(argument)` when `text` is the command `name`, with the trimmed
/// argument or none; `None` when it is not the command.
fn argument(text: &str, name: &str) -> Option<Option<String>> {
    let rest = text.strip_prefix(name)?;
    if rest.is_empty() {
        return Some(None);
    }
    if !rest.starts_with(char::is_whitespace) {
        return None;
    }
    Some(Some(rest.trim().to_owned()).filter(|argument| !argument.is_empty()))
}

/// A Markdown citation of the lines `start_line..=end_line` of `path`: a
/// heading line with the place, the snippet in a code fence, and the
/// comment, when it has one, as a quote under it.
pub fn format_citation(
    path: &str,
    start_line: usize,
    end_line: usize,
    snippet: &str,
    comment: &str,
) -> String {
    let place = match end_line > start_line {
        true => format!("{path}:{start_line}-{end_line}"),
        false => format!("{path}:{start_line}"),
    };
    let fence = "`".repeat(longest_backtick_run(snippet).max(2) + 1);
    let language = std::path::Path::new(path)
        .extension()
        .and_then(|extension| extension.to_str())
        .unwrap_or_default();
    let snippet = snippet.trim_end_matches('\n');
    let mut out = format!("`{place}`\n{fence}{language}\n{snippet}\n{fence}\n");
    let comment = comment.trim();
    if !comment.is_empty() {
        for line in comment.lines() {
            match line.is_empty() {
                true => out.push_str(">\n"),
                false => out.push_str(&format!("> {line}\n")),
            }
        }
    }
    out
}

fn longest_backtick_run(text: &str) -> usize {
    text.split(|c| c != '`').map(str::len).max().unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn btw_with_a_question_is_an_aside() {
        assert_eq!(
            parse_composer_command("/btw what does this test cover?"),
            ComposerCommand::Aside("what does this test cover?".into())
        );
        assert_eq!(
            parse_composer_command("  /btw\n  multi\nline  "),
            ComposerCommand::Aside("multi\nline".into())
        );
    }

    #[test]
    fn btw_with_no_question_or_a_longer_word_is_a_prompt() {
        for text in ["/btw", "/btw   ", "/btwx why", "say /btw later"] {
            assert_eq!(
                parse_composer_command(text),
                ComposerCommand::Prompt(text.into()),
                "{text}"
            );
        }
    }

    #[test]
    fn handoff_takes_an_optional_goal() {
        assert_eq!(
            parse_composer_command("/handoff"),
            ComposerCommand::Handoff(None)
        );
        assert_eq!(
            parse_composer_command("/handoff   "),
            ComposerCommand::Handoff(None)
        );
        assert_eq!(
            parse_composer_command("/handoff finish the parser"),
            ComposerCommand::Handoff(Some("finish the parser".into()))
        );
        assert_eq!(
            parse_composer_command("/handoffs"),
            ComposerCommand::Prompt("/handoffs".into())
        );
    }

    #[test]
    fn a_plain_text_is_a_prompt_as_written() {
        assert_eq!(
            parse_composer_command(" fix the bug \n"),
            ComposerCommand::Prompt(" fix the bug \n".into())
        );
    }

    #[test]
    fn a_citation_of_a_range_with_a_comment() {
        let cited = format_citation(
            "src/lib.rs",
            10,
            12,
            "fn a() {}\nfn b() {}\n",
            "Why two?\n\nMerge them.",
        );
        assert_eq!(
            cited,
            "`src/lib.rs:10-12`\n```rs\nfn a() {}\nfn b() {}\n```\n> Why two?\n>\n> Merge them.\n"
        );
    }

    #[test]
    fn a_citation_of_one_line_with_no_comment() {
        assert_eq!(
            format_citation("Makefile", 3, 3, "all:", "  "),
            "`Makefile:3`\n```\nall:\n```\n"
        );
    }

    #[test]
    fn the_fence_is_longer_than_any_backtick_run_of_the_snippet() {
        let cited = format_citation("a.md", 1, 2, "````\ncode\n````", "");
        assert!(cited.contains("\n`````md\n"), "{cited}");
        assert!(cited.ends_with("\n`````\n"), "{cited}");
    }
}
