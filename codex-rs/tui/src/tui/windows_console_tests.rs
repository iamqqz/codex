#![cfg(test)]
//! Exercise native input handling in a separate process with its own Windows console.

use super::TuiEvent;
use super::alternate_screen::AlternateScreen;
use crate::app_event_sender::AppEventSender;
use crate::bottom_pane::ChatComposer;
use crate::bottom_pane::InputResult;
use crate::terminal_capabilities::terminal_probe::release_may_be_queued;
use crossterm::event::Event;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use futures::StreamExt;
use pretty_assertions::assert_eq;
use std::fs::File;
use std::fs::OpenOptions;
use std::os::windows::io::AsRawHandle;
use std::os::windows::process::CommandExt;
use std::process::Command;
use std::process::Stdio;
use std::time::Duration;
use windows_sys::Win32::Foundation::HANDLE;
use windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE;
use windows_sys::Win32::System::Console::ENABLE_MOUSE_INPUT;
use windows_sys::Win32::System::Console::ENABLE_VIRTUAL_TERMINAL_INPUT;
use windows_sys::Win32::System::Console::FOCUS_EVENT;
use windows_sys::Win32::System::Console::FlushConsoleInputBuffer;
use windows_sys::Win32::System::Console::GetConsoleMode;
use windows_sys::Win32::System::Console::GetNumberOfConsoleInputEvents;
use windows_sys::Win32::System::Console::GetStdHandle;
use windows_sys::Win32::System::Console::INPUT_RECORD;
use windows_sys::Win32::System::Console::KEY_EVENT;
use windows_sys::Win32::System::Console::ReadConsoleInputW;
use windows_sys::Win32::System::Console::STD_INPUT_HANDLE;
use windows_sys::Win32::System::Console::SetConsoleMode;
use windows_sys::Win32::System::Console::SetStdHandle;
use windows_sys::Win32::System::Console::WriteConsoleInputW;
use windows_sys::Win32::System::Threading::CREATE_NEW_CONSOLE;

const CHILD_ENV: &str = "CODEX_TUI_CONSOLE_TEST_CHILD";
const EDITOR_CHILD_OUTPUT_ENV: &str = "CODEX_TUI_EDITOR_CHILD_OUTPUT";
const EDITOR_CHILD_READY_ENV: &str = "CODEX_TUI_EDITOR_CHILD_READY";
const EDITOR_CHILD_TEST: &str =
    "tui::windows_console_tests::editor_handoff_child_reads_backspace_and_enter";

fn console_mode(input: &File) -> u32 {
    let mut mode = 0;
    // SAFETY: input is an open console handle and mode points to writable storage.
    let result = unsafe { GetConsoleMode(input.as_raw_handle(), &mut mode) };
    assert_ne!(result, 0, "{}", std::io::Error::last_os_error());
    mode
}

fn private_console(test: &str) -> Option<File> {
    if std::env::var_os(CHILD_ENV).is_none() {
        let output = Command::new(std::env::current_exe().expect("test binary"))
            .args([
                "--exact",
                &format!("tui::windows_console_tests::{test}"),
                "--nocapture",
            ])
            .env(CHILD_ENV, "1")
            .creation_flags(CREATE_NEW_CONSOLE)
            .output()
            .expect("run isolated console test");
        assert!(
            output.status.success() && String::from_utf8_lossy(&output.stdout).contains("1 passed"),
            "stdout: {}\nstderr: {}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr),
        );
        return None;
    }

    let input = OpenOptions::new()
        .read(true)
        .write(true)
        .open("CONIN$")
        .expect("open console input");
    Some(input)
}

#[test]
fn release_probe_preserves_console_input() {
    let Some(input) = private_console("release_probe_preserves_console_input") else {
        return;
    };
    let handle = input.as_raw_handle();
    let mut release = INPUT_RECORD {
        EventType: KEY_EVENT as u16,
        ..Default::default()
    };
    release.Event.KeyEvent.wRepeatCount = 1;
    release.Event.KeyEvent.wVirtualKeyCode = u16::from(b'X');
    release.Event.KeyEvent.uChar.UnicodeChar = u16::from(b'x');
    let mut press = release;
    press.Event.KeyEvent.bKeyDown = 1;
    let focus = INPUT_RECORD {
        EventType: FOCUS_EVENT as u16,
        ..Default::default()
    };

    assert!(release_may_be_queued(INVALID_HANDLE_VALUE));
    for (record, expected) in [(release, true), (press, false), (focus, false)] {
        // SAFETY: This test owns the console. All output parameters are writable.
        assert_ne!(unsafe { FlushConsoleInputBuffer(handle) }, 0);
        assert!(!release_may_be_queued(handle));
        let mut count = 0;
        assert_ne!(
            unsafe { WriteConsoleInputW(handle, &record, 1, &mut count) },
            0
        );
        assert_eq!(count, 1);
        let detected = release_may_be_queued(handle);
        assert_ne!(
            unsafe { GetNumberOfConsoleInputEvents(handle, &mut count) },
            0
        );
        assert_eq!((detected, count), (expected, 1));
    }
}

#[test]
fn mouse_capture_restores_console_mode_and_encoding() {
    let Some(input) = private_console("mouse_capture_restores_console_mode_and_encoding") else {
        return;
    };
    let initial_mode = console_mode(&input) & !ENABLE_MOUSE_INPUT;
    // SAFETY: input is an open console handle and initial_mode is a valid console input mode.
    let result = unsafe { SetConsoleMode(input.as_raw_handle(), initial_mode) };
    assert_ne!(result, 0, "{}", std::io::Error::last_os_error());
    let original_mode = console_mode(&input);
    assert_eq!(original_mode & ENABLE_MOUSE_INPUT, 0);
    let screen = AlternateScreen::default();
    let mut output = Vec::new();
    let mut terminal = vt100::Parser::new(
        /*rows*/ 24, /*cols*/ 80, /*scrollback_len*/ 0,
    );

    screen
        .configure_input(&mut output, /*capture_mouse*/ true)
        .unwrap();
    terminal.process(&std::mem::take(&mut output));
    assert_ne!(console_mode(&input) & ENABLE_MOUSE_INPUT, 0);
    assert_eq!(
        terminal.screen().mouse_protocol_encoding(),
        vt100::MouseProtocolEncoding::Sgr,
    );

    screen
        .configure_input(&mut output, /*capture_mouse*/ false)
        .unwrap();
    terminal.process(&output);
    assert_eq!(
        (
            console_mode(&input),
            terminal.screen().mouse_protocol_encoding()
        ),
        (original_mode, vt100::MouseProtocolEncoding::Default),
    );
}

struct InputConsole {
    input: File,
    original: HANDLE,
}

impl InputConsole {
    fn with_initial_vt(test: &str, vt_enabled: bool) -> Option<Self> {
        let input = private_console(test)?;
        // SAFETY: this isolated process owns the console until the handle is restored.
        let original = unsafe { GetStdHandle(STD_INPUT_HANDLE) };
        assert_ne!(
            unsafe { SetStdHandle(STD_INPUT_HANDLE, input.as_raw_handle()) },
            0
        );
        if vt_enabled {
            // SAFETY: input is an open console handle and the mode contains valid input flags.
            assert_ne!(
                unsafe {
                    SetConsoleMode(
                        input.as_raw_handle(),
                        console_mode(&input) | ENABLE_VIRTUAL_TERMINAL_INPUT,
                    )
                },
                0
            );
        }
        let console = Self { input, original };
        super::windows_console::set_input_record_mode().unwrap();
        Some(console)
    }

    fn framed(test: &str) -> Option<Self> {
        Self::framed_with_initial_vt(test, false)
    }

    fn framed_with_initial_vt(test: &str, vt_enabled: bool) -> Option<Self> {
        let console = Self::with_initial_vt(test, vt_enabled)?;
        console.inject("\x1b[?2004;1$y\x1b[?9001;2$y");
        super::windows_console::negotiate_framed_paste();
        assert!(super::windows_console::framed_paste_enabled());
        Some(console)
    }

    fn inject(&self, text: &str) {
        let records: Vec<_> = text
            .encode_utf16()
            .map(|unit| {
                let mut record = INPUT_RECORD {
                    EventType: KEY_EVENT as u16,
                    ..Default::default()
                };
                record.Event.KeyEvent.bKeyDown = 1;
                record.Event.KeyEvent.wRepeatCount = 1;
                record.Event.KeyEvent.uChar.UnicodeChar = unit;
                if unit == u16::from(b'\r') {
                    record.Event.KeyEvent.wVirtualKeyCode = 0x0d; // VK_RETURN
                }
                record
            })
            .collect();
        let mut written = 0;
        // SAFETY: the input handle and record storage are valid for this synchronous write.
        assert_ne!(
            unsafe {
                WriteConsoleInputW(
                    self.input.as_raw_handle(),
                    records.as_ptr(),
                    records.len() as u32,
                    &mut written,
                )
            },
            0
        );
        assert_eq!(written as usize, records.len());
    }

    fn inject_key(&self, virtual_key_code: u16, unicode_char: u16) {
        let mut record = INPUT_RECORD {
            EventType: KEY_EVENT as u16,
            ..Default::default()
        };
        record.Event.KeyEvent.bKeyDown = 1;
        record.Event.KeyEvent.wRepeatCount = 1;
        record.Event.KeyEvent.wVirtualKeyCode = virtual_key_code;
        record.Event.KeyEvent.uChar.UnicodeChar = unicode_char;
        let mut written = 0;
        // SAFETY: the input handle and record storage are valid for this synchronous write.
        assert_ne!(
            unsafe { WriteConsoleInputW(self.input.as_raw_handle(), &record, 1, &mut written) },
            0
        );
        assert_eq!(written, 1);
    }

    fn inject_key_press_release(&self, virtual_key_code: u16, unicode_char: u16) {
        let mut records = [INPUT_RECORD {
            EventType: KEY_EVENT as u16,
            ..Default::default()
        }; 2];
        records[0].Event.KeyEvent.bKeyDown = 1;
        records[0].Event.KeyEvent.wRepeatCount = 1;
        records[0].Event.KeyEvent.wVirtualKeyCode = virtual_key_code;
        records[0].Event.KeyEvent.uChar.UnicodeChar = unicode_char;
        records[1] = records[0];
        records[1].Event.KeyEvent.bKeyDown = 0;
        let mut written = 0;
        // SAFETY: the input handle and record storage are valid for this synchronous write.
        assert_ne!(
            unsafe {
                WriteConsoleInputW(
                    self.input.as_raw_handle(),
                    records.as_ptr(),
                    records.len() as u32,
                    &mut written,
                )
            },
            0
        );
        assert_eq!(written, records.len() as u32);
    }

    fn assert_batch_decoded(&self) {
        let mut pending = 0;
        // SAFETY: the console handle is valid and pending is writable.
        assert_ne!(
            unsafe { GetNumberOfConsoleInputEvents(self.input.as_raw_handle(), &mut pending) },
            0
        );
        assert_eq!(pending, 0, "Crossterm must own the rest of the input batch");
    }
}

fn read_editor_child_keys(input: &File) -> Vec<(u16, u16)> {
    let deadline = std::time::Instant::now() + Duration::from_secs(/*secs*/ 3);
    let mut received = Vec::new();
    while received.len() < 2 && std::time::Instant::now() < deadline {
        let mut pending = 0;
        // SAFETY: the console handle is valid and pending is writable.
        assert_ne!(
            unsafe { GetNumberOfConsoleInputEvents(input.as_raw_handle(), &mut pending) },
            0
        );
        if pending == 0 {
            std::thread::sleep(Duration::from_millis(/*millis*/ 10));
            continue;
        }

        let mut records = [INPUT_RECORD::default(); 16];
        let mut read = 0;
        // SAFETY: the console handle and record storage are valid for this synchronous read.
        assert_ne!(
            unsafe {
                ReadConsoleInputW(
                    input.as_raw_handle(),
                    records.as_mut_ptr(),
                    records.len() as u32,
                    &mut read,
                )
            },
            0
        );
        for record in records.into_iter().take(read as usize) {
            if record.EventType != KEY_EVENT as u16 {
                continue;
            }
            // SAFETY: EventType selects the key-event member of the input-record union.
            let key = unsafe { record.Event.KeyEvent };
            if key.bKeyDown != 0 && matches!(key.wVirtualKeyCode, 0x08 | 0x0d) {
                // SAFETY: KEY_EVENT_RECORD uses the UnicodeChar member for key events.
                let unicode_char = unsafe { key.uChar.UnicodeChar };
                received.push((key.wVirtualKeyCode, unicode_char));
            }
        }
    }
    received
}

#[tokio::test(flavor = "current_thread")]
async fn editor_handoff_child_reads_backspace_and_enter() {
    if let (Ok(output_path), Ok(ready_path)) = (
        std::env::var(EDITOR_CHILD_OUTPUT_ENV),
        std::env::var(EDITOR_CHILD_READY_ENV),
    ) {
        let input = OpenOptions::new()
            .read(true)
            .write(true)
            .open("CONIN$")
            .expect("open editor child console input");
        std::fs::write(ready_path, b"ready").expect("signal editor child readiness");
        let keys = read_editor_child_keys(&input);
        let output = keys
            .iter()
            .map(|(virtual_key, unicode_char)| format!("{virtual_key:04x}:{unicode_char:04x}"))
            .collect::<Vec<_>>()
            .join("\n");
        std::fs::write(output_path, output).expect("write editor child result");
        return;
    }

    let Some(console) = InputConsole::framed("editor_handoff_child_reads_backspace_and_enter")
    else {
        return;
    };
    let mut tui = super::test_support::make_test_tui().unwrap();
    let unique = format!(
        "codex-tui-editor-child-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    );
    let output_path = std::env::temp_dir().join(format!("{unique}.txt"));
    let ready_path = std::env::temp_dir().join(format!("{unique}.ready"));

    let result: std::io::Result<()> = tui
        .with_restored(super::TerminalHandoff::KeepScreen, || async {
            let mut child = Command::new(std::env::current_exe().expect("test binary"))
                .args(["--exact", EDITOR_CHILD_TEST, "--nocapture"])
                .env(EDITOR_CHILD_OUTPUT_ENV, &output_path)
                .env(EDITOR_CHILD_READY_ENV, &ready_path)
                .spawn()
                .expect("start editor child");

            let deadline = std::time::Instant::now() + Duration::from_secs(/*secs*/ 2);
            while !ready_path.exists() {
                if let Some(status) = child.try_wait()? {
                    panic!("editor child exited before reading input: {status}");
                }
                assert!(
                    std::time::Instant::now() < deadline,
                    "timed out waiting for editor child"
                );
                std::thread::sleep(Duration::from_millis(/*millis*/ 10));
            }

            console.inject_key(0x08, 0x08); // VK_BACK
            console.inject_key(0x0d, 0x0d); // VK_RETURN

            let deadline = std::time::Instant::now() + Duration::from_secs(/*secs*/ 3);
            loop {
                if let Some(status) = child.try_wait()? {
                    assert!(status.success(), "editor child failed: {status}");
                    break;
                }
                if std::time::Instant::now() >= deadline {
                    let _ = child.kill();
                    let _ = child.wait();
                    panic!("timed out waiting for editor child input");
                }
                std::thread::sleep(Duration::from_millis(/*millis*/ 10));
            }
            Ok(())
        })
        .await;
    result.unwrap();

    let received = std::fs::read_to_string(&output_path).expect("read editor child result");
    let _ = std::fs::remove_file(output_path);
    let _ = std::fs::remove_file(ready_path);
    assert_eq!(received, "0008:0008\n000d:000d");
}

#[tokio::test(flavor = "current_thread")]
async fn editor_handoff_accepts_real_nvim_special_keys() {
    let Ok(nvim) = std::env::var("CODEX_TEST_NVIM") else {
        return;
    };
    let Some(console) =
        InputConsole::framed_with_initial_vt("editor_handoff_accepts_real_nvim_special_keys", true)
    else {
        return;
    };
    let mut tui = super::test_support::make_test_tui().unwrap();
    let unique = format!(
        "codex-tui-nvim-handoff-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    );
    let draft_path = std::env::temp_dir().join(format!("{unique}.md"));
    std::fs::write(&draft_path, b"").unwrap();

    let result: std::io::Result<()> = tui
        .with_restored(super::TerminalHandoff::KeepScreen, || async {
            let stdin = OpenOptions::new()
                .read(true)
                .write(true)
                .open("CONIN$")
                .expect("open Neovim console input");
            let stdout = OpenOptions::new()
                .write(true)
                .open("CONOUT$")
                .expect("open Neovim console output");
            let stderr = stdout.try_clone().expect("clone Neovim console output");
            let mut child = Command::new(&nvim)
                .args(["--clean", "-u", "NONE", "-i", "NONE", "-n"])
                .arg(&draft_path)
                .stdin(Stdio::from(stdin))
                .stdout(Stdio::from(stdout))
                .stderr(Stdio::from(stderr))
                .spawn()
                .expect("start Neovim");

            std::thread::sleep(Duration::from_millis(/*millis*/ 1_000));
            for (virtual_key, character) in [
                (0, b'i' as u16),
                (0, b'a' as u16),
                (0, b'b' as u16),
                (0x08, 0x08), // VK_BACK
                (0x0d, 0x0d), // VK_RETURN
                (0, b'c' as u16),
                (0, b'd' as u16),
                (0x1b, 0x1b), // VK_ESCAPE
                (0, b':' as u16),
                (0, b'w' as u16),
                (0, b'q' as u16),
                (0x0d, 0x0d), // VK_RETURN
            ] {
                console.inject_key_press_release(virtual_key, character);
            }

            let deadline = std::time::Instant::now() + Duration::from_secs(/*secs*/ 8);
            loop {
                if let Some(status) = child.try_wait()? {
                    assert!(status.success(), "Neovim failed: {status}");
                    break;
                }
                if std::time::Instant::now() >= deadline {
                    let _ = child.kill();
                    let _ = child.wait();
                    panic!("timed out waiting for Neovim");
                }
                std::thread::sleep(Duration::from_millis(/*millis*/ 20));
            }
            Ok(())
        })
        .await;
    result.unwrap();

    let edited = std::fs::read_to_string(&draft_path)
        .unwrap()
        .replace("\r\n", "\n");
    let _ = std::fs::remove_file(draft_path);
    assert_eq!(edited, "a\ncd\n");
}

impl Drop for InputConsole {
    fn drop(&mut self) {
        let _ = super::windows_console::restore_input_mode();
        // SAFETY: restore the original standard handle before the console file closes.
        unsafe { SetStdHandle(STD_INPUT_HANDLE, self.original) };
    }
}

async fn next_input(events: &mut super::TuiEventStream) -> Event {
    tokio::time::timeout(Duration::from_secs(/*secs*/ 2), async {
        loop {
            match events.next().await.expect("TUI input stream ended") {
                TuiEvent::Key(key) => break Event::Key(key),
                TuiEvent::Paste(text) => break Event::Paste(text),
                _ => {}
            }
        }
    })
    .await
    .expect("timed out waiting for console input")
}

#[tokio::test(flavor = "current_thread")]
async fn editor_handoff_forces_native_input_mode_for_inherited_vt_console() {
    let Some(console) = InputConsole::framed_with_initial_vt(
        "editor_handoff_forces_native_input_mode_for_inherited_vt_console",
        true,
    ) else {
        return;
    };
    let mut tui = super::test_support::make_test_tui().unwrap();
    let framed_mode = console_mode(&console.input);
    assert_ne!(framed_mode & ENABLE_VIRTUAL_TERMINAL_INPUT, 0);

    let result: std::io::Result<()> = tui
        .with_restored(super::TerminalHandoff::KeepScreen, || async {
            let editor_mode = console_mode(&console.input);
            assert_eq!(
                editor_mode & ENABLE_VIRTUAL_TERMINAL_INPUT,
                0,
                "an external editor must receive native Win32 input records"
            );
            assert!(!super::windows_console::framed_paste_enabled());
            Ok(())
        })
        .await;
    result.unwrap();
}

#[tokio::test(flavor = "current_thread")]
async fn editor_handoff_preserves_partial_paste_and_discards_queued_enter() {
    let Some(console) =
        InputConsole::framed("editor_handoff_preserves_partial_paste_and_discards_queued_enter")
    else {
        return;
    };
    let mut tui = super::test_support::make_test_tui().unwrap();
    let framed_mode = console_mode(&console.input);
    assert_ne!(framed_mode & ENABLE_VIRTUAL_TERMINAL_INPUT, 0);
    let mut events = tui.input_stream();
    let open_editor = KeyEvent::new(KeyCode::Char('g'), KeyModifiers::CONTROL);
    console.inject("\x07\x1b[200~first\n");
    assert_eq!(next_input(&mut events).await, Event::Key(open_editor));
    console.assert_batch_decoded();
    let result: std::io::Result<()> = tui
        .with_restored(super::TerminalHandoff::KeepScreen, || async {
            panic!("an editor must not receive an incomplete input frame")
        })
        .await;
    assert_eq!(result.unwrap_err().kind(), std::io::ErrorKind::TimedOut);
    assert_eq!(console_mode(&console.input), framed_mode);
    assert!(super::windows_console::framed_paste_enabled());

    console.inject("last\x1b[201~x");
    assert_eq!(
        next_input(&mut events).await,
        Event::Paste("first\nlast".to_string())
    );
    assert_eq!(
        next_input(&mut events).await,
        Event::Key(KeyEvent::new(KeyCode::Char('x'), KeyModifiers::NONE))
    );

    // Retry with Enter already decoded behind Ctrl+G. A console flush alone
    // cannot remove this Enter, so it would submit the edited draft.
    console.inject("\x07\r");
    assert_eq!(next_input(&mut events).await, Event::Key(open_editor));
    console.assert_batch_decoded();
    // Both the redraw that schedules the launch and the wait for its dispatch
    // must leave the next key with Crossterm.
    for _ in 0..2 {
        tui.frame_requester().schedule_frame();
        let frame = tokio::time::timeout(
            Duration::from_secs(/*secs*/ 2),
            events.next_event(/*draw_only*/ true),
        )
        .await
        .unwrap();
        assert!(
            matches!(
                frame,
                Some(crate::tui::TerminalInput::Event(
                    TuiEvent::Draw | TuiEvent::Resize(_)
                ))
            ),
            "queued key reached the draft before launch: {frame:?}"
        );
    }
    let edited = tui
        .with_restored(super::TerminalHandoff::KeepScreen, || async {
            Ok::<_, std::io::Error>("edited".to_string())
        })
        .await
        .unwrap();
    let (tx, _rx) = tokio::sync::mpsc::unbounded_channel();
    let mut composer = ChatComposer::new(
        /*has_input_focus*/ true,
        AppEventSender::new(tx),
        /*enhanced_keys_supported*/ false,
        String::new(),
        /*disable_paste_burst*/ true,
    );
    composer.apply_external_edit(edited);
    console.inject("!");
    let key = next_input(&mut events).await.as_key_event().unwrap();
    let (result, _) = composer.handle_key_event(key);
    assert_eq!(result, InputResult::None, "stale Enter submitted the draft");
    assert_eq!(composer.current_text(), "edited!");
    console.inject("\r");
    let key = next_input(&mut events).await.as_key_event().unwrap();
    let (result, _) = composer.handle_key_event(key);
    let InputResult::Submitted { text, .. } = result else {
        panic!("fresh Enter must submit the draft");
    };
    assert_eq!(text, "edited!");
}

#[path = "windows_startup_handoff_tests.rs"]
mod startup_handoff_tests;
