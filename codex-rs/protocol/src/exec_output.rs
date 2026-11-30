//! Text encoding detection and conversion utilities for shell output.
//!
//! Windows users frequently run into code pages such as CP1251 or CP866 when invoking commands
//! through VS Code. Those bytes show up as invalid UTF-8 and used to be replaced with the standard
//! Unicode replacement character. We prefer the active Windows console/OEM code page, then use
//! `chardetng` when that page is unavailable, and decode incrementally with `encoding_rs` so a
//! scalar split across producer chunks is never destroyed. WSL's launcher also emits localized
//! diagnostics as UTF-16, so its BOM and ASCII-heavy NUL pattern are recognized before fallback
//! detection can mistake the bytes for a legacy single-byte code page.

use chardetng::EncodingDetector;
use encoding_rs::BIG5;
use encoding_rs::CoderResult;
use encoding_rs::Decoder;
use encoding_rs::EUC_KR;
use encoding_rs::Encoding;
use encoding_rs::GBK;
use encoding_rs::IBM866;
use encoding_rs::SHIFT_JIS;
use encoding_rs::UTF_16BE;
use encoding_rs::UTF_16LE;
use encoding_rs::WINDOWS_874;
use encoding_rs::WINDOWS_1250;
use encoding_rs::WINDOWS_1251;
use encoding_rs::WINDOWS_1252;
use encoding_rs::WINDOWS_1253;
use encoding_rs::WINDOWS_1254;
use encoding_rs::WINDOWS_1255;
use encoding_rs::WINDOWS_1256;
use encoding_rs::WINDOWS_1257;
use encoding_rs::WINDOWS_1258;
use std::time::Duration;

#[derive(Debug, Clone)]
pub struct StreamOutput<T: Clone> {
    pub text: T,
    pub truncated_after_lines: Option<u32>,
}

impl StreamOutput<String> {
    pub fn new(text: String) -> Self {
        Self {
            text,
            truncated_after_lines: None,
        }
    }
}

impl StreamOutput<Vec<u8>> {
    pub fn from_utf8_lossy(&self) -> StreamOutput<String> {
        StreamOutput {
            text: bytes_to_string_smart(&self.text),
            truncated_after_lines: self.truncated_after_lines,
        }
    }
}

#[derive(Clone, Debug)]
pub struct ExecToolCallOutput {
    pub exit_code: i32,
    pub stdout: StreamOutput<String>,
    pub stderr: StreamOutput<String>,
    pub aggregated_output: StreamOutput<String>,
    pub duration: Duration,
    pub timed_out: bool,
}

impl Default for ExecToolCallOutput {
    fn default() -> Self {
        Self {
            exit_code: 0,
            stdout: StreamOutput::new(String::new()),
            stderr: StreamOutput::new(String::new()),
            aggregated_output: StreamOutput::new(String::new()),
            duration: Duration::ZERO,
            timed_out: false,
        }
    }
}

/// Incremental text decoder for process output.
///
/// UTF-8 is preferred because modern shells and tools commonly emit it. An incomplete UTF-8
/// scalar is retained until the next chunk. If the stream contains bytes that cannot be UTF-8,
/// the decoder falls back once to the platform output encoding (or `chardetng` when it is
/// unknown) and keeps that state for the rest of the stream.
///
/// Trailing incomplete input is dropped on [`Self::finish`]. A byte boundary must not become a
/// visible replacement character. Malformed complete sequences are still represented with U+FFFD
/// by `encoding_rs`.
pub struct StreamingTextDecoder {
    pending: Vec<u8>,
    fallback_encoding: Option<&'static Encoding>,
    decoder: Option<Decoder>,
    initial_probe_complete: bool,
}

impl Default for StreamingTextDecoder {
    fn default() -> Self {
        Self {
            pending: Vec::new(),
            fallback_encoding: None,
            decoder: None,
            initial_probe_complete: false,
        }
    }
}

impl StreamingTextDecoder {
    pub fn new() -> Self {
        Self::default()
    }

    fn with_fallback(encoding: &'static Encoding) -> Self {
        Self {
            fallback_encoding: Some(encoding),
            initial_probe_complete: true,
            ..Self::default()
        }
    }

    /// Decode one producer chunk and return only complete Unicode text.
    pub fn push(&mut self, bytes: &[u8]) -> String {
        if bytes.is_empty() {
            return String::new();
        }
        self.pending.extend_from_slice(bytes);

        if self.decoder.is_some() {
            return self.decode_fallback();
        }

        if !self.initial_probe_complete {
            if self.pending.len() < UTF16_MIN_PROBE_BYTES {
                return String::new();
            }
            if let Some(encoding) = detect_utf16_encoding(&self.pending) {
                return self.start_decoder(encoding);
            }
            self.initial_probe_complete = true;
        }

        match std::str::from_utf8(&self.pending) {
            Ok(_) => {
                let text = String::from_utf8(std::mem::take(&mut self.pending))
                    .expect("the UTF-8 validation above succeeded");
                text
            }
            Err(error) if error.error_len().is_none() => {
                let complete = error.valid_up_to();
                let trailing = self.pending.split_off(complete);
                let text = String::from_utf8(std::mem::replace(&mut self.pending, trailing))
                    .expect("from_utf8 reported a complete UTF-8 prefix");
                text
            }
            Err(_) => {
                let fallback = self
                    .fallback_encoding
                    .unwrap_or_else(|| choose_fallback_encoding(&self.pending));
                self.start_decoder(fallback)
            }
        }
    }

    /// Flush complete text and discard any scalar left incomplete by the producer.
    pub fn finish(&mut self) -> String {
        if self.decoder.is_some() {
            let text = self.decode_fallback();
            self.pending.clear();
            return text;
        }

        if !self.initial_probe_complete {
            if let Some(encoding) = detect_utf16_encoding(&self.pending) {
                let text = self.start_decoder(encoding);
                self.pending.clear();
                return text;
            }
            self.initial_probe_complete = true;
        }

        match std::str::from_utf8(&self.pending) {
            Ok(_) => String::from_utf8(std::mem::take(&mut self.pending))
                .expect("the UTF-8 validation above succeeded"),
            Err(error) if error.error_len().is_none() => {
                let complete = error.valid_up_to();
                let text = String::from_utf8(self.pending[..complete].to_vec())
                    .expect("from_utf8 reported a complete UTF-8 prefix");
                self.pending.clear();
                text
            }
            Err(_) => {
                let fallback = self
                    .fallback_encoding
                    .unwrap_or_else(|| choose_fallback_encoding(&self.pending));
                let text = self.start_decoder(fallback);
                self.pending.clear();
                text
            }
        }
    }

    fn start_decoder(&mut self, encoding: &'static Encoding) -> String {
        self.fallback_encoding = Some(encoding);
        self.decoder = Some(if encoding == UTF_16LE || encoding == UTF_16BE {
            // Let encoding_rs consume a matching BOM. Its absence does not change the selected endian.
            encoding.new_decoder()
        } else {
            encoding.new_decoder_without_bom_handling()
        });
        self.decode_fallback()
    }

    fn decode_fallback(&mut self) -> String {
        let Self {
            pending,
            decoder: Some(decoder),
            ..
        } = self
        else {
            return String::new();
        };
        let mut output = String::new();

        loop {
            let capacity = decoder
                .max_utf8_buffer_length(pending.len())
                .unwrap_or_else(|| pending.len().saturating_mul(4))
                .max(/*rhs*/ 4);
            output.reserve(capacity);
            let (result, read, _) =
                decoder.decode_to_string(pending, &mut output, /*last*/ false);
            if read > 0 {
                pending.drain(..read);
            }
            match result {
                CoderResult::InputEmpty => break,
                CoderResult::OutputFull => continue,
            }
        }

        output
    }
}

/// Attempts to convert arbitrary complete bytes to UTF-8 with best-effort encoding detection.
///
/// This is the whole-value counterpart to [`StreamingTextDecoder`]. A trailing incomplete scalar
/// is intentionally ignored so truncation does not manufacture a U+FFFD character.
pub fn bytes_to_string_smart(bytes: &[u8]) -> String {
    if bytes.is_empty() {
        return String::new();
    }

    if let Some(encoding) = detect_utf16_encoding(bytes) {
        let mut decoder = StreamingTextDecoder::with_fallback(encoding);
        let mut output = decoder.push(bytes);
        output.push_str(&decoder.finish());
        return output;
    }

    match std::str::from_utf8(bytes) {
        Ok(text) => return text.to_owned(),
        Err(error) if error.error_len().is_none() => {
            return std::str::from_utf8(&bytes[..error.valid_up_to()])
                .expect("from_utf8 reported a complete UTF-8 prefix")
                .to_owned();
        }
        Err(_) => {}
    }

    if let Some(encoding) = native_legacy_encoding() {
        let mut decoder = StreamingTextDecoder::with_fallback(encoding);
        let mut output = decoder.push(bytes);
        output.push_str(&decoder.finish());
        return output;
    }

    bytes_to_string_detected(bytes)
}

const UTF16_MIN_PROBE_BYTES: usize = 8;
const UTF16_MAX_PROBE_BYTES: usize = 128;

fn detect_utf16_encoding(bytes: &[u8]) -> Option<&'static Encoding> {
    if bytes.starts_with(&[0xFF, 0xFE]) {
        return Some(UTF_16LE);
    }
    if bytes.starts_with(&[0xFE, 0xFF]) {
        return Some(UTF_16BE);
    }
    if bytes.len() < UTF16_MIN_PROBE_BYTES {
        return None;
    }

    let sample = &bytes[..bytes.len().min(UTF16_MAX_PROBE_BYTES)];
    let code_units = sample.len() / 2;
    let even_nuls = sample.iter().step_by(2).filter(|&&byte| byte == 0).count();
    let odd_nuls = sample
        .iter()
        .skip(1)
        .step_by(2)
        .filter(|&&byte| byte == 0)
        .count();

    // BOM-less UTF-16 is common in WSL launcher diagnostics. ASCII characters occupy every other
    // byte, while valid UTF-8 text almost never has this sustained alternating-NUL pattern.
    if odd_nuls.saturating_mul(4) >= code_units && even_nuls.saturating_mul(8) <= code_units {
        Some(UTF_16LE)
    } else if even_nuls.saturating_mul(4) >= code_units && odd_nuls.saturating_mul(8) <= code_units
    {
        Some(UTF_16BE)
    } else {
        None
    }
}

fn bytes_to_string_detected(bytes: &[u8]) -> String {
    let encoding = detect_encoding(bytes);
    let (decoded, _, had_errors) = encoding.decode(bytes);
    if had_errors {
        String::from_utf8_lossy(bytes).into_owned()
    } else {
        decoded.into_owned()
    }
}

// Windows-1252 reassigns a handful of 0x80-0x9F slots to smart punctuation (curly quotes, dashes,
// ™). CP866 uses those *same byte values* for uppercase Cyrillic letters. When chardetng sees shell
// snippets that mix these bytes with ASCII it sometimes guesses IBM866, so “smart quotes” render as
// Cyrillic garbage (“УФЦ”) in VS Code. However, CP866 uppercase tokens are perfectly valid output
// (e.g., `ПРИ test`) so we cannot flip every 0x80-0x9F byte to Windows-1252 either. The compromise
// is to only coerce IBM866 to Windows-1252 when (a) the high bytes are exclusively the punctuation
// values listed below and (b) we spot adjacent ASCII. This targets the real failure case without
// clobbering legitimate Cyrillic text. If another code page has a similar collision, introduce a
// dedicated allowlist (like this one) plus unit tests that capture the actual shell output we want
// to preserve. Windows-1252 byte values for smart punctuation.
const WINDOWS_1252_PUNCT_BYTES: [u8; 8] = [
    0x91, // ‘ (left single quotation mark)
    0x92, // ’ (right single quotation mark)
    0x93, // “ (left double quotation mark)
    0x94, // ” (right double quotation mark)
    0x95, // • (bullet)
    0x96, // – (en dash)
    0x97, // — (em dash)
    0x99, // ™ (trade mark sign)
];

fn detect_encoding(bytes: &[u8]) -> &'static Encoding {
    let mut detector = EncodingDetector::new();
    detector.feed(bytes, true);
    let (encoding, _is_confident) = detector.guess_assess(None, true);

    // chardetng occasionally reports IBM866 for short strings that only contain Windows-1252 “smart
    // punctuation” bytes (0x80-0x9F) because that range maps to Cyrillic letters in IBM866. When
    // those bytes show up alongside an ASCII word (typical shell output: `"“`test), we know the
    // intent was likely CP1252 quotes/dashes. Prefer WINDOWS_1252 in that specific situation so we
    // render the characters users expect instead of Cyrillic junk. References:
    // - Windows-1252 reserving 0x80-0x9F for curly quotes/dashes:
    //   https://en.wikipedia.org/wiki/Windows-1252
    // - CP866 mapping 0x93/0x94/0x96 to Cyrillic letters, so the same bytes show up as “УФЦ” when
    //   mis-decoded: https://www.unicode.org/Public/MAPPINGS/VENDORS/MICSFT/PC/CP866.TXT
    if encoding == IBM866 && looks_like_windows_1252_punctuation(bytes) {
        return WINDOWS_1252;
    }

    encoding
}

fn choose_fallback_encoding(bytes: &[u8]) -> &'static Encoding {
    if let Some(encoding) = native_legacy_encoding() {
        return encoding;
    }
    detect_encoding(bytes)
}

#[cfg(windows)]
fn native_legacy_encoding() -> Option<&'static Encoding> {
    use windows_sys::Win32::Globalization::GetACP;
    use windows_sys::Win32::Globalization::GetOEMCP;
    use windows_sys::Win32::System::Console::GetConsoleOutputCP;

    let console_code_page = unsafe { GetConsoleOutputCP() };
    let code_page = if console_code_page != 0 {
        console_code_page
    } else {
        let oem_code_page = unsafe { GetOEMCP() };
        if oem_code_page != 0 {
            oem_code_page
        } else {
            unsafe { GetACP() }
        }
    };
    encoding_for_windows_code_page(code_page)
}

#[cfg(not(windows))]
fn native_legacy_encoding() -> Option<&'static Encoding> {
    None
}

fn encoding_for_windows_code_page(code_page: u32) -> Option<&'static Encoding> {
    match code_page {
        // UTF-8 uses the strict path; invalid input should be detected instead of decoded as UTF-8.
        65001 => None,
        874 => Some(WINDOWS_874),
        932 => Some(SHIFT_JIS),
        936 => Some(GBK),
        949 => Some(EUC_KR),
        950 => Some(BIG5),
        866 => Some(IBM866),
        1250 => Some(WINDOWS_1250),
        1251 => Some(WINDOWS_1251),
        1252 => Some(WINDOWS_1252),
        1253 => Some(WINDOWS_1253),
        1254 => Some(WINDOWS_1254),
        1255 => Some(WINDOWS_1255),
        1256 => Some(WINDOWS_1256),
        1257 => Some(WINDOWS_1257),
        1258 => Some(WINDOWS_1258),
        _ => None,
    }
}

/// Detect whether the byte stream looks like Windows-1252 “smart punctuation” wrapped around
/// otherwise-ASCII text.
///
/// Context: IBM866 and Windows-1252 share the 0x80-0x9F slot range. In IBM866 these bytes decode to
/// Cyrillic letters, whereas Windows-1252 maps them to curly quotes and dashes. chardetng can guess
/// IBM866 for short snippets that only contain those bytes, which turns shell output such as
/// `“test”` into unreadable Cyrillic. To avoid that, we treat inputs comprising a handful of bytes
/// from the problematic range plus ASCII letters as CP1252 punctuation. We deliberately do *not*
/// cap how many of those punctuation bytes we accept: VS Code frequently prints several quoted
/// phrases (e.g., `"foo" - "bar"`), and truncating the count would once again mis-decode those as
/// Cyrillic. If we discover additional encodings with overlapping byte ranges, prefer adding
/// encoding-specific byte allowlists like `WINDOWS_1252_PUNCT` and tests that exercise real-world
/// shell snippets.
fn looks_like_windows_1252_punctuation(bytes: &[u8]) -> bool {
    let mut saw_extended_punctuation = false;
    let mut saw_ascii_word = false;

    for &byte in bytes {
        if byte >= 0xA0 {
            return false;
        }
        if (0x80..=0x9F).contains(&byte) {
            if !is_windows_1252_punct(byte) {
                return false;
            }
            saw_extended_punctuation = true;
        }
        if byte.is_ascii_alphabetic() {
            saw_ascii_word = true;
        }
    }

    saw_extended_punctuation && saw_ascii_word
}

fn is_windows_1252_punct(byte: u8) -> bool {
    WINDOWS_1252_PUNCT_BYTES.contains(&byte)
}

#[cfg(test)]
#[path = "exec_output_tests.rs"]
mod tests;
