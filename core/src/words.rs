//! Counting words, following "Word counts" in docs/MARKDOWN.md.

/// The number of words in some Solitude Markdown.
///
/// A word is a run of text between spaces, line breaks and dashes (`—`, `--`)
/// with at least one letter or digit in it. No Markdown marker is a letter or
/// a digit, so markers never count, and never split the word they're in.
pub fn count(text: &str) -> u64 {
    text.split_whitespace()
        .flat_map(|run| run.split('—'))
        .flat_map(|run| run.split("--"))
        .filter(|word| word.chars().any(char::is_alphanumeric))
        .count() as u64
}

#[cfg(test)]
mod tests {
    use super::count;

    #[test]
    fn words_are_separated_by_whitespace() {
        assert_eq!(count(""), 0);
        assert_eq!(count("  one\ttwo\nthree  "), 3);
        assert_eq!(count("café naïve 日本語"), 3);
        assert_eq!(count("It's half-past 9."), 3);
    }

    #[test]
    fn markers_are_not_words() {
        assert_eq!(count("# Chapter One"), 2);
        assert_eq!(count("#"), 0);
        assert_eq!(count("***"), 0);
        assert_eq!(count("* * *\n---\n_ _ _"), 0);
        assert_eq!(count("> He *said* **so**."), 3);
        assert_eq!(count("un*frigging*believable"), 1);
        assert_eq!(count(r"\* a footnote"), 2);
    }

    #[test]
    fn dashes_separate_words_but_are_not_words() {
        assert_eq!(count("the tide—it turned"), 4);
        assert_eq!(count("the tide -- it turned"), 4);
        assert_eq!(count("the tide--it turned"), 4);
        assert_eq!(count("“Wait—”"), 1);
        assert_eq!(count("the tide — it turned …"), 4);
    }
}
