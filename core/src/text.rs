//! What a commit says, read the way git does: whatever is wrong with it, there is something to show.
//! gix refuses a commit whose author line isn't well-formed, and one such commit would take the
//! whole history with it.

use std::borrow::Cow;

use gix::bstr::ByteSlice;
use unicode_normalization::UnicodeNormalization;

/// A commit's raw text, as in `git cat-file commit`.
pub struct Text<'a> {
    headers: &'a [u8],
    message: &'a [u8],
}

/// Who and when. Empty and 0 for what isn't there.
pub struct Signature<'a> {
    pub name: &'a [u8],
    pub email: &'a [u8],
    pub time: i64,
}

impl<'a> Text<'a> {
    pub fn new(data: &'a [u8]) -> Self {
        let (headers, message) = data.split_once_str("\n\n").unwrap_or((data, b""));
        Self { headers, message }
    }

    fn header(&self, name: &str) -> &'a [u8] {
        self.headers.lines().find_map(|l| l.strip_prefix(name.as_bytes())?.strip_prefix(b" ")).unwrap_or(b"")
    }

    /// The `author` or `committer`.
    pub fn signature(&self, who: &str) -> Signature<'a> {
        let line = self.header(who);
        let (who, time) = line.rsplit_once_str(">").unwrap_or((line, b""));
        let (name, email) = who.split_once_str("<").unwrap_or((who, b""));
        let time = time.fields().next().and_then(|t| t.to_str().ok()?.parse().ok()).unwrap_or_default();
        Signature { name: name.trim(), email: email.trim(), time }
    }

    pub fn raw_message(&self) -> &'a [u8] {
        self.message
    }

    pub fn message(&self) -> Cow<'a, str> {
        self.decode(self.message)
    }

    /// The first paragraph on one line, as git shows it.
    pub fn summary(&self) -> String {
        let message = self.message();
        let lines = message.lines().map(str::trim).skip_while(|l| l.is_empty()).take_while(|l| !l.is_empty());
        lines.collect::<Vec<_>>().join(" ")
    }

    /// UTF-8, else what the commit's `encoding` says it is written in.
    pub fn decode(&self, text: &'a [u8]) -> Cow<'a, str> {
        if let Ok(text) = text.to_str() {
            return text.into();
        }
        match encoding_rs::Encoding::for_label(self.header("encoding")) {
            Some(encoding) => encoding.decode_without_bom_handling(text).0,
            None => text.to_str_lossy(),
        }
    }
}

/// A commit's text without the lines that say who worked on it: they have addresses in them.
pub fn without_credits(body: &str) -> String {
    let credit = |l: &str| l.split_once(": ").is_some_and(|(k, _)| k.to_ascii_lowercase().ends_with("-by") && !k.contains(' '));
    let kept: Vec<&str> = body.lines().filter(|l| !credit(l)).collect();
    kept.join("\n").trim().to_string()
}

/// `text` as a search compares it: no difference between upper and lower case, line breaks and spaces, or
/// two ways to write the same accent. The four Turkish i's are one letter, since a keyboard in either
/// language should find İstanbul and IŞIK.
pub fn fold(text: &str) -> String {
    text.nfc()
        .flat_map(char::to_lowercase)
        .filter(|c| !matches!(c, '\u{307}' | '\r')) // the dot that lowercasing İ leaves behind
        .map(|c| match c {
            'ı' => 'i',
            'ς' => 'σ',
            '\n' | '\t' => ' ',
            c => c,
        })
        .collect()
}

/// `fold(hay).contains(needle)` for a folded `needle`, without the copy when both are ASCII.
pub fn contains(hay: &[u8], needle: &str, decode: impl FnOnce() -> String) -> bool {
    let n = needle.as_bytes();
    if !hay.is_ascii() || hay.contains(&b'\r') {
        return fold(&decode()).contains(needle);
    }
    let same = |h: u8| if matches!(h, b'\n' | b'\t') { b' ' } else { h.to_ascii_lowercase() };
    needle.is_ascii() && hay.windows(n.len()).any(|w| same(w[0]) == n[0] && w.iter().zip(n).all(|(h, n)| same(*h) == *n))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn credits_are_not_part_of_what_a_commit_says() {
        assert_eq!(without_credits("Why\n\nCo-Authored-By: A <a@b>\nSigned-off-by: C <c@d>\nnote: kept"), "Why\n\nnote: kept");
    }

    #[test]
    fn reads_what_it_can() {
        let who = |line: &str| {
            let data = format!("tree x\nauthor {line}\n\nm");
            let s = Text::new(data.as_bytes()).signature("author");
            (s.name.to_str_lossy().into_owned(), s.email.to_str_lossy().into_owned(), s.time)
        };
        assert_eq!(who("A B <a@b> 12 +0300"), ("A B".into(), "a@b".into(), 12));
        assert_eq!(who("A <a@b> -5 +0000"), ("A".into(), "a@b".into(), -5));
        assert_eq!(who("A <<a@b>> 12 +0300"), ("A".into(), "<a@b>".into(), 12));
        assert_eq!(who("A <a@b>"), ("A".into(), "a@b".into(), 0));
        assert_eq!(who("nobody"), ("nobody".into(), "".into(), 0));
        assert_eq!(Text::new(b"tree x").signature("author").time, 0);
        assert_eq!(Text::new(b"tree x\n\n\n one\n two \n\nbody").summary(), "one two");
        assert_eq!(Text::new(b"tree x").summary(), "");
    }

    #[test]
    fn reads_other_encodings() {
        let turkish = Text::new(b"tree x\nencoding ISO-8859-9\n\n\xDEi\xFElik"); // Şişlik
        assert_eq!(turkish.message(), "Şişlik");
        assert_eq!(Text::new(b"tree x\n\n\xDEa").message(), "\u{fffd}a");
    }

    #[test]
    fn folds() {
        assert_eq!(fold("İIıi"), "iiii");
        assert_eq!(fold("u\u{308}"), "ü");
        assert_eq!(fold("ΣΊΣΥΦΟΣ"), fold("Σίσυφος"));
        assert!(contains(b"one\nTwo", "e two", || unreachable!()));
        assert!(contains(b"one\r\ntwo", "one two", || "one\r\ntwo".into()));
        assert!(!contains(b"one", "one two", || unreachable!()));
    }
}
