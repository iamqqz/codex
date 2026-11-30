//! Integration test for the text encoding fix for issue #6178.
//!
//! These tests simulate VSCode's shell preview on Windows/WSL where the output
//! may be encoded with a legacy code page before it reaches Codex.

use super::StreamingTextDecoder;
use super::bytes_to_string_smart;
use encoding_rs::GBK;
use pretty_assertions::assert_eq;

#[test]
fn test_utf8_shell_output() {
    // Baseline: UTF-8 output should bypass the detector and remain unchanged.
    assert_eq!(decode_shell_output("пример".as_bytes()), "пример");
}

#[test]
fn test_cp1251_shell_output() {
    // VS Code shells on Windows frequently surface CP1251 bytes for Cyrillic text.
    assert_eq!(decode_shell_output(b"\xEF\xF0\xE8\xEC\xE5\xF0"), "пример");
}

#[test]
fn test_cp866_shell_output() {
    // Native cmd.exe still defaults to CP866; make sure we recognize that too.
    assert_eq!(decode_shell_output(b"\xAF\xE0\xA8\xAC\xA5\xE0"), "пример");
}

#[test]
fn test_windows_1252_smart_decoding() {
    // Smart detection should turn fancy quotes/dashes into the proper Unicode glyphs.
    assert_eq!(
        decode_shell_output(b"\x93\x94 test \x96 dash"),
        "\u{201C}\u{201D} test \u{2013} dash"
    );
}

#[test]
fn test_smart_decoding_improves_over_lossy_utf8() {
    // Regression guard: String::from_utf8_lossy() alone used to emit replacement chars here.
    let bytes = b"\x93\x94 test \x96 dash";
    assert!(
        String::from_utf8_lossy(bytes).contains('\u{FFFD}'),
        "lossy UTF-8 should inject replacement chars"
    );
    assert_eq!(
        decode_shell_output(bytes),
        "\u{201C}\u{201D} test \u{2013} dash",
        "smart decoding should keep curly quotes intact"
    );
}

#[test]
fn test_mixed_ascii_and_legacy_encoding() {
    // Commands tend to mix ASCII status text with Latin-1 bytes (e.g. café).
    assert_eq!(decode_shell_output(b"Output: caf\xE9"), "Output: café"); // codespell:ignore caf
}

#[test]
fn test_pure_latin1_shell_output() {
    // Latin-1 by itself should still decode correctly (regression coverage for the older tests).
    assert_eq!(decode_shell_output(b"caf\xE9"), "café"); // codespell:ignore caf
}

#[test]
fn test_invalid_bytes_use_the_platform_or_detected_fallback() {
    // The exact fallback depends on the Windows console code page; it must still produce text.
    let bytes = b"\xFF\xFE\xFD";
    assert!(!decode_shell_output(bytes).is_empty());
}

#[test]
fn streaming_decoder_preserves_utf8_scalars_split_across_chunks() {
    let mut decoder = StreamingTextDecoder::new();
    let bytes = "\u{4e2d}\u{6587}\u{1f600}".as_bytes();

    let mut output = String::new();
    for byte in bytes {
        output.push_str(&decoder.push(std::slice::from_ref(byte)));
    }
    output.push_str(&decoder.finish());

    assert_eq!(output, "\u{4e2d}\u{6587}\u{1f600}");
    assert!(!output.contains('\u{FFFD}'));
}

#[test]
fn streaming_decoder_preserves_split_cp936_scalars() {
    let mut decoder = StreamingTextDecoder::with_fallback(GBK);

    assert_eq!(decoder.push(b"\xD6"), "");
    assert_eq!(decoder.push(b"\xD0"), "\u{4e2d}");
    assert_eq!(decoder.push(b"\xCE"), "");
    assert_eq!(decoder.push(b"\xC4"), "\u{6587}");
    assert_eq!(decoder.finish(), "");
}

#[test]
fn smart_decoding_recognizes_utf16le_with_bom() {
    let text = "\u{62d2}\u{7edd}\u{8bbf}\u{95ee}\u{3002}";
    let mut bytes = vec![0xFF, 0xFE];
    bytes.extend(text.encode_utf16().flat_map(u16::to_le_bytes));

    assert_eq!(bytes_to_string_smart(&bytes), text);
}

#[test]
fn smart_decoding_recognizes_bomless_utf16le_wsl_diagnostic() {
    let text = "\x1b[?9001h\x1b[2J\x1b[H\u{62d2}\u{7edd}\u{8bbf}\u{95ee}\u{3002}\r\n\
\u{9519}\u{8bef}\u{4ee3}\u{7801}\u{ff1a} Bash/E_ACCESSDENIED\r\n";
    let bytes: Vec<u8> = text.encode_utf16().flat_map(u16::to_le_bytes).collect();

    assert_eq!(bytes_to_string_smart(&bytes), text);
}

#[test]
fn streaming_decoder_preserves_utf16le_scalars_split_across_chunks() {
    let text = "OK\r\n\u{62d2}\u{7edd}\u{8bbf}\u{95ee}\u{3002} Bash/E_ACCESSDENIED";
    let bytes: Vec<u8> = text.encode_utf16().flat_map(u16::to_le_bytes).collect();
    let split = 13;
    let mut decoder = StreamingTextDecoder::new();
    let mut output = decoder.push(&bytes[..split]);
    output.push_str(&decoder.push(&bytes[split..]));
    output.push_str(&decoder.finish());

    assert_eq!(output, text);
}

#[test]
fn windows_code_page_maps_to_exact_encoding() {
    assert_eq!(super::encoding_for_windows_code_page(936), Some(GBK));
    assert_eq!(
        super::encoding_for_windows_code_page(932),
        Some(encoding_rs::SHIFT_JIS)
    );
    assert_eq!(super::encoding_for_windows_code_page(65001), None);
}

#[cfg(windows)]
#[test]
fn active_windows_codepage_decodes_cp936_without_replacement() {
    if super::native_legacy_encoding() == Some(GBK) {
        let decoded = bytes_to_string_smart(b"\xD6\xD0\xCE\xC4");
        assert_eq!(decoded, "\u{4e2d}\u{6587}");
        assert!(!decoded.contains('\u{FFFD}'));
    }
}

#[test]
fn streaming_decoder_drops_incomplete_scalar_at_finish() {
    let mut decoder = StreamingTextDecoder::new();

    assert_eq!(decoder.push(&[0xE4]), "");
    assert_eq!(decoder.finish(), "");
}

#[test]
fn smart_decoding_drops_truncated_utf8_tail_instead_of_replacing_it() {
    let bytes = b"prefix\xE4\xB8";

    assert_eq!(bytes_to_string_smart(bytes), "prefix");
}

fn decode_shell_output(bytes: &[u8]) -> String {
    if let Ok(text) = std::str::from_utf8(bytes) {
        return text.to_owned();
    }
    super::bytes_to_string_detected(bytes)
}
