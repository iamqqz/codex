#![cfg_attr(test, allow(dead_code))]

//! Input-method status indicator driven by the faqiao (ime-qiao) daemon.
//!
//! Subscribes to the daemon's line protocol and keeps the latest IME state
//! (Chinese/English with Caps Lock, full/half width, and Chinese/English
//! punctuation) in a snapshot that the composer renders as fixed-width blocks
//! on the input box's bottom border.
//!
//! The indicator is always present while the input is active. Connection
//! settings can be tuned with `CODEX_IME_HOST`, `CODEX_IME_PORT` (default
//! 41234), and `CODEX_IME_TOKEN`.

use std::io::BufRead;
use std::io::BufReader;
use std::io::Write;
use std::net::TcpStream;
use std::net::ToSocketAddrs;
use std::sync::Mutex;
use std::sync::OnceLock;
use std::thread;
use std::time::Duration;

use ratatui::style::Color;
use ratatui::style::Modifier;
use ratatui::style::Style;
use ratatui::text::Line;
use ratatui::text::Span;

use crate::tui::FrameRequester;

const CONNECT_TIMEOUT: Duration = Duration::from_millis(300);
const READ_TIMEOUT: Duration = Duration::from_millis(1000);
const RETRY_DELAY: Duration = Duration::from_secs(2);

/// Active Chinese/English input mode.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum ImeMode {
    Chinese,
    English,
}

/// Active Chinese/English punctuation mode.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum ImePunctuation {
    Chinese,
    English,
}

/// The daemon-reported input-method state. Fields are `Option` where the
/// daemon can report `unknown`.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub(crate) struct ImeState {
    pub(crate) mode: Option<ImeMode>,
    pub(crate) caps_lock: bool,
    pub(crate) full_width: Option<bool>,
    pub(crate) punctuation: Option<ImePunctuation>,
}

struct DaemonConfig {
    host: String,
    port: u16,
    token: String,
}

impl DaemonConfig {
    fn from_env() -> Self {
        Self {
            host: std::env::var("CODEX_IME_HOST").unwrap_or_else(|_| "127.0.0.1".to_string()),
            port: std::env::var("CODEX_IME_PORT")
                .ok()
                .and_then(|value| value.parse().ok())
                .unwrap_or(41234),
            token: std::env::var("CODEX_IME_TOKEN").unwrap_or_default(),
        }
    }
}

static SNAPSHOT: OnceLock<Mutex<Option<ImeState>>> = OnceLock::new();
static CLIENT_STARTED: OnceLock<()> = OnceLock::new();
static FRAME_REQUESTER: OnceLock<Mutex<Option<FrameRequester>>> = OnceLock::new();

/// Attach the TUI's shared frame requester and start the background client.
pub(crate) fn attach(frame_requester: FrameRequester) {
    let slot = FRAME_REQUESTER.get_or_init(|| Mutex::new(None));
    if let Ok(mut slot) = slot.lock() {
        *slot = Some(frame_requester);
    }
    ensure_started();
    request_redraw();
}

/// Latest IME state. Missing fields remain unknown and render as placeholders.
pub(crate) fn snapshot() -> ImeState {
    SNAPSHOT
        .get()
        .and_then(|cell| cell.lock().ok())
        .and_then(|snapshot| *snapshot)
        .unwrap_or_default()
}

/// The bracketed three-slot status row: `[中/英/A 半/角 。/.]`.
/// Unknown slots use fixed-width `··` placeholders.
pub(crate) fn indicator_line(state: ImeState) -> Line<'static> {
    let marker_style = Style::default().fg(Color::DarkGray);
    let mut spans = vec![Span::styled("[", marker_style)];
    for (index, span) in [
        chinese_english_block(state.mode, state.caps_lock),
        width_block(state.full_width),
        punctuation_block(state.punctuation),
    ]
    .into_iter()
    .enumerate()
    {
        if index > 0 {
            spans.push(Span::raw(" "));
        }
        spans.push(span);
    }
    spans.push(Span::styled("]", marker_style));
    Line::from(spans)
}

fn chinese_english_block(mode: Option<ImeMode>, caps_lock: bool) -> Span<'static> {
    if caps_lock {
        return colored_block("A ", RGB_A, Color::Black);
    }
    match mode {
        Some(ImeMode::Chinese) => colored_block("中", RGB_ORANGE, Color::Black),
        Some(ImeMode::English) => colored_block("英", RGB_BLUE, Color::Black),
        None => dim_block(),
    }
}

fn width_block(full_width: Option<bool>) -> Span<'static> {
    match full_width {
        Some(false) => colored_block("半", RGB_BLUE, Color::Black),
        Some(true) => colored_block("角", RGB_RED, Color::White),
        None => dim_block(),
    }
}

fn punctuation_block(punctuation: Option<ImePunctuation>) -> Span<'static> {
    match punctuation {
        Some(ImePunctuation::Chinese) => colored_block("。", RGB_ORANGE, Color::Black),
        Some(ImePunctuation::English) => colored_block(". ", RGB_BLUE, Color::Black),
        None => dim_block(),
    }
}

fn colored_block(label: &'static str, background: Color, foreground: Color) -> Span<'static> {
    Span::styled(
        label,
        Style::default()
            .fg(foreground)
            .bg(background)
            .add_modifier(Modifier::BOLD),
    )
}

fn dim_block() -> Span<'static> {
    Span::styled("··", Style::default().fg(Color::Black).bg(RGB_GRAY))
}

// Skin palette, mirroring the status-bar indicator colors.
const RGB_ORANGE: Color = Color::Rgb(0xFF, 0x78, 0x00);
const RGB_BLUE: Color = Color::Rgb(0x00, 0x78, 0xFF);
const RGB_A: Color = Color::Rgb(0x5A, 0x96, 0xDC);
const RGB_RED: Color = Color::Rgb(0xDC, 0x28, 0x28);
const RGB_GRAY: Color = Color::Rgb(0x80, 0x80, 0x80);

/// Parse a `STATE mode=… caps=… width=… punct=… script=… scheme=…` payload.
/// Fields the daemon reports as `unknown` map to `None`.
fn parse_state(payload: &str) -> Option<ImeState> {
    let mut state = ImeState::default();
    let mut seen = false;
    for field in payload.split_whitespace() {
        let (key, value) = field.split_once('=')?;
        seen = true;
        match key {
            "mode" => {
                state.mode = match value {
                    "zh" => Some(ImeMode::Chinese),
                    "en" => Some(ImeMode::English),
                    _ => None,
                };
            }
            "caps" => state.caps_lock = value == "on",
            "width" => {
                state.full_width = match value {
                    "full" => Some(true),
                    "half" => Some(false),
                    _ => None,
                };
            }
            "punct" => {
                state.punctuation = match value {
                    "cn" => Some(ImePunctuation::Chinese),
                    "en" => Some(ImePunctuation::English),
                    _ => None,
                };
            }
            // `script` and `scheme` remain in the wire protocol but are
            // intentionally not displayed until their sources are restored.
            _ => {}
        }
    }
    seen.then_some(state)
}

fn parse_event_state_line(line: &str) -> Option<ImeState> {
    let trimmed = line.trim();
    let payload = trimmed
        .strip_prefix("EVENT ")
        .unwrap_or(trimmed)
        .strip_prefix("STATE ")
        .unwrap_or("");
    if payload.is_empty() {
        return None;
    }
    parse_state(payload)
}

fn ensure_started() {
    CLIENT_STARTED.get_or_init(|| {
        let config = DaemonConfig::from_env();
        let _ = thread::Builder::new()
            .name("codex-ime-status".to_string())
            .spawn(move || run_client(&config));
    });
}

fn set_snapshot(state: Option<ImeState>) {
    let mut changed = false;
    let cell = SNAPSHOT.get_or_init(|| Mutex::new(None));
    if let Ok(mut snapshot) = cell.lock()
        && *snapshot != state
    {
        *snapshot = state;
        changed = true;
    }
    if changed {
        request_redraw();
    }
}

fn request_redraw() {
    let requester = FRAME_REQUESTER
        .get()
        .and_then(|slot| slot.lock().ok())
        .and_then(|slot| slot.clone());
    if let Some(requester) = requester {
        requester.schedule_frame();
    }
}

fn run_client(config: &DaemonConfig) {
    loop {
        let _ = subscribe(config);
        set_snapshot(None);
        thread::sleep(RETRY_DELAY);
    }
}

fn subscribe(config: &DaemonConfig) -> std::io::Result<()> {
    let address = (config.host.as_str(), config.port)
        .to_socket_addrs()?
        .next()
        .ok_or_else(|| std::io::Error::other("no address resolved"))?;
    let stream = TcpStream::connect_timeout(&address, CONNECT_TIMEOUT)?;
    stream.set_read_timeout(Some(READ_TIMEOUT))?;
    stream.set_nodelay(true)?;
    let mut writer = stream.try_clone()?;
    if !config.token.is_empty() {
        writeln!(writer, "AUTH {}", config.token)?;
    }
    writeln!(writer, "PING")?;
    writeln!(writer, "HELLO codex-status 1")?;
    writeln!(writer, "SUB")?;
    writer.flush()?;

    let mut reader = BufReader::new(stream);
    let mut line = String::new();
    loop {
        line.clear();
        match reader.read_line(&mut line) {
            Ok(0) => return Ok(()),
            Ok(_) => {}
            Err(error)
                if error.kind() == std::io::ErrorKind::WouldBlock
                    || error.kind() == std::io::ErrorKind::TimedOut =>
            {
                continue;
            }
            Err(error) => return Err(error),
        }
        if let Some(state) = parse_event_state_line(&line) {
            set_snapshot(Some(state));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::ImeMode;
    use super::ImePunctuation;
    use super::ImeState;
    use super::indicator_line;
    use super::parse_event_state_line;
    use super::parse_state;
    use ratatui::style::Color;

    #[test]
    fn parses_full_state_payload() {
        let state =
            parse_state("mode=zh caps=off width=half punct=cn script=unknown scheme=unknown")
                .unwrap();
        assert_eq!(state.mode, Some(ImeMode::Chinese));
        assert!(!state.caps_lock);
        assert_eq!(state.full_width, Some(false));
        assert_eq!(state.punctuation, Some(ImePunctuation::Chinese));
    }

    #[test]
    fn unknown_fields_parse_as_none() {
        let state =
            parse_state("mode=en caps=off width=full punct=unknown script=unknown scheme=unknown")
                .unwrap();
        assert_eq!(state.mode, Some(ImeMode::English));
        assert_eq!(state.full_width, Some(true));
        assert_eq!(state.punctuation, None);
    }

    #[test]
    fn rejects_malformed_payloads() {
        assert!(parse_state("not a state line").is_none());
        assert!(parse_state("").is_none());
    }

    #[test]
    fn parses_subscription_events_and_ignores_legacy_mode_events() {
        let state = parse_event_state_line(
            "EVENT STATE mode=zh caps=off width=half punct=cn script=unknown scheme=unknown",
        )
        .unwrap();
        assert_eq!(state.mode, Some(ImeMode::Chinese));
        assert_eq!(state.punctuation, Some(ImePunctuation::Chinese));

        let state = parse_event_state_line(
            "STATE mode=en caps=on width=full punct=en script=unknown scheme=unknown",
        )
        .unwrap();
        assert_eq!(state.mode, Some(ImeMode::English));
        assert!(state.caps_lock);
        assert_eq!(state.full_width, Some(true));
        assert_eq!(state.punctuation, Some(ImePunctuation::English));
        assert!(parse_event_state_line("EVENT MODE zh").is_none());
    }

    #[test]
    fn indicator_line_uses_skin_palette() {
        let state = ImeState {
            mode: Some(ImeMode::Chinese),
            caps_lock: false,
            full_width: Some(false),
            punctuation: Some(ImePunctuation::Chinese),
        };
        let line = indicator_line(state);
        let labels = line
            .spans
            .iter()
            .map(|span| span.content.as_ref())
            .collect::<Vec<_>>();
        assert_eq!(labels, ["[", "中", " ", "半", " ", "。", "]"]);
        assert_eq!(line.width(), 10);
        assert_eq!(line.spans[0].style.fg, Some(Color::DarkGray));
        assert_eq!(line.spans[6].style.fg, Some(Color::DarkGray));
        assert_eq!(line.spans[1].style.bg, Some(Color::Rgb(0xFF, 0x78, 0x00)));
        assert_eq!(line.spans[3].style.bg, Some(Color::Rgb(0x00, 0x78, 0xFF)));
        assert_eq!(line.spans[5].style.bg, Some(Color::Rgb(0xFF, 0x78, 0x00)));
    }

    #[test]
    fn indicator_line_shows_dim_unknown_blocks() {
        let line = indicator_line(ImeState::default());
        let labels = line
            .spans
            .iter()
            .map(|span| span.content.as_ref())
            .collect::<Vec<_>>();
        assert_eq!(labels, ["[", "··", " ", "··", " ", "··", "]"]);
        assert_eq!(line.width(), 10);
        assert_eq!(line.spans[1].style.bg, Some(Color::Rgb(0x80, 0x80, 0x80)));
    }

    #[test]
    fn caps_lock_replaces_the_language_slot_with_a() {
        let state = ImeState {
            mode: Some(ImeMode::Chinese),
            caps_lock: true,
            full_width: Some(false),
            punctuation: Some(ImePunctuation::Chinese),
        };
        let line = indicator_line(state);
        let labels = line
            .spans
            .iter()
            .map(|span| span.content.as_ref())
            .collect::<Vec<_>>();
        assert_eq!(labels, ["[", "A ", " ", "半", " ", "。", "]"]);
        assert_eq!(line.width(), 10);
        assert_eq!(line.spans[1].style.bg, Some(Color::Rgb(0x5A, 0x96, 0xDC)));
        assert_eq!(line.spans[1].style.fg, Some(Color::Black));
    }

    #[test]
    fn partial_state_keeps_unknown_slots_visible() {
        let state = ImeState {
            mode: Some(ImeMode::English),
            caps_lock: false,
            full_width: None,
            punctuation: Some(ImePunctuation::English),
        };
        let line = indicator_line(state);
        let labels = line
            .spans
            .iter()
            .map(|span| span.content.as_ref())
            .collect::<Vec<_>>();
        assert_eq!(labels, ["[", "英", " ", "··", " ", ". ", "]"]);
        assert_eq!(line.width(), 10);
    }

    #[test]
    fn maps_full_width_and_english_punctuation_to_the_palette() {
        let line = indicator_line(ImeState {
            mode: Some(ImeMode::English),
            caps_lock: false,
            full_width: Some(true),
            punctuation: Some(ImePunctuation::English),
        });
        assert_eq!(line.spans[1].content.as_ref(), "英");
        assert_eq!(line.spans[3].content.as_ref(), "角");
        assert_eq!(line.spans[5].content.as_ref(), ". ");
        assert_eq!(line.width(), 10);
        assert_eq!(line.spans[3].style.bg, Some(Color::Rgb(0xDC, 0x28, 0x28)));
        assert_eq!(line.spans[3].style.fg, Some(Color::White));
        assert_eq!(line.spans[5].style.bg, Some(Color::Rgb(0x00, 0x78, 0xFF)));
    }
}
