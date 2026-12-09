//! The Markdown of the assistant prose that Helyx Code draws
//! (`docs/features/helyx-code-design.md`, "GPUI 0.2.2 guardrails"): headings,
//! bullet and numbered lists, inline code, and fenced code blocks drawn as
//! plain monospace. Anything else is a paragraph of its own text. The module
//! holds no GPUI, so the rules are tested on every platform.

/// One block of the prose.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Block {
    /// A `#` heading, with its level from 1 to 6.
    Heading(u8, Vec<Span>),
    Paragraph(Vec<Span>),
    /// A list item, with its marker: `•` or `3.`.
    Item(String, Vec<Span>),
    /// A fenced code block, with the language of its fence.
    Code {
        language: String,
        text: String,
    },
}

/// A run of inline text.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Span {
    Text(String),
    Code(String),
}

/// The blocks of `text`. An open fence runs to the end, as it streams.
pub fn parse(text: &str) -> Vec<Block> {
    let mut blocks = vec![];
    let mut paragraph: Vec<&str> = vec![];
    let mut lines = text.lines();
    let flush = |paragraph: &mut Vec<&str>, blocks: &mut Vec<Block>| {
        if !paragraph.is_empty() {
            blocks.push(Block::Paragraph(spans(&paragraph.join(" "))));
            paragraph.clear();
        }
    };
    while let Some(line) = lines.next() {
        let trimmed = line.trim_start();
        if let Some(fence) = trimmed.strip_prefix("```") {
            flush(&mut paragraph, &mut blocks);
            let mut code = vec![];
            for line in lines.by_ref() {
                if line.trim_start().starts_with("```") {
                    break;
                }
                code.push(line);
            }
            blocks.push(Block::Code {
                language: fence.trim().to_owned(),
                text: code.join("\n"),
            });
        } else if trimmed.is_empty() {
            flush(&mut paragraph, &mut blocks);
        } else if let Some((level, rest)) = heading(trimmed) {
            flush(&mut paragraph, &mut blocks);
            blocks.push(Block::Heading(level, spans(rest)));
        } else if let Some((marker, rest)) = item(trimmed) {
            flush(&mut paragraph, &mut blocks);
            blocks.push(Block::Item(marker, spans(rest)));
        } else {
            paragraph.push(trimmed);
        }
    }
    flush(&mut paragraph, &mut blocks);
    blocks
}

fn heading(line: &str) -> Option<(u8, &str)> {
    let level = line.bytes().take_while(|b| *b == b'#').count();
    let rest = line[level..].strip_prefix(' ')?;
    (1..=6)
        .contains(&level)
        .then_some((level as u8, rest.trim()))
}

fn item(line: &str) -> Option<(String, &str)> {
    for bullet in ["- ", "* ", "+ "] {
        if let Some(rest) = line.strip_prefix(bullet) {
            return Some(("•".into(), rest));
        }
    }
    let digits = line.bytes().take_while(u8::is_ascii_digit).count();
    if digits == 0 || digits > 9 {
        return None;
    }
    let rest = line[digits..]
        .strip_prefix(". ")
        .or_else(|| line[digits..].strip_prefix(") "))?;
    Some((format!("{}.", &line[..digits]), rest))
}

/// The inline spans of `text`: backtick code and the text between. An
/// unclosed backtick is text.
pub fn spans(text: &str) -> Vec<Span> {
    let mut spans = vec![];
    let mut rest = text;
    while let Some(start) = rest.find('`') {
        let Some(len) = rest[start + 1..].find('`') else {
            break;
        };
        if start > 0 {
            spans.push(Span::Text(rest[..start].to_owned()));
        }
        spans.push(Span::Code(rest[start + 1..start + 1 + len].to_owned()));
        rest = &rest[start + len + 2..];
    }
    if !rest.is_empty() {
        spans.push(Span::Text(rest.to_owned()));
    }
    spans
}

#[cfg(test)]
mod tests {
    use super::*;

    fn text(s: &str) -> Span {
        Span::Text(s.into())
    }

    #[test]
    fn prose_has_headings_lists_and_paragraphs() {
        let blocks = parse("# Plan\n\nFirst we\nread it.\n\n- one\n2. two\n### Done");
        assert_eq!(
            blocks,
            vec![
                Block::Heading(1, vec![text("Plan")]),
                Block::Paragraph(vec![text("First we read it.")]),
                Block::Item("•".into(), vec![text("one")]),
                Block::Item("2.".into(), vec![text("two")]),
                Block::Heading(3, vec![text("Done")]),
            ]
        );
    }

    #[test]
    fn a_fence_keeps_its_lines_and_language() {
        let blocks = parse("Run:\n```sh\ncargo test\n  --locked\n```\nok");
        assert_eq!(
            blocks,
            vec![
                Block::Paragraph(vec![text("Run:")]),
                Block::Code {
                    language: "sh".into(),
                    text: "cargo test\n  --locked".into()
                },
                Block::Paragraph(vec![text("ok")]),
            ]
        );
    }

    #[test]
    fn an_open_fence_runs_to_the_end() {
        assert_eq!(
            parse("```\nfn main() {"),
            vec![Block::Code {
                language: String::new(),
                text: "fn main() {".into()
            }]
        );
    }

    #[test]
    fn inline_code_is_its_own_span() {
        assert_eq!(
            spans("run `cargo` now `x"),
            vec![text("run "), Span::Code("cargo".into()), text(" now `x")]
        );
        assert_eq!(
            spans("`a``b`"),
            vec![Span::Code("a".into()), Span::Code("b".into())]
        );
    }

    #[test]
    fn a_hash_without_a_space_is_text() {
        assert_eq!(parse("#tag"), vec![Block::Paragraph(vec![text("#tag")])]);
        assert_eq!(
            parse("2024 was"),
            vec![Block::Paragraph(vec![text("2024 was")])]
        );
    }
}
