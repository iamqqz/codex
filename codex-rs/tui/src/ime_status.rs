//! Optional input-method status indicator driven by the faqiao (ime-qiao) daemon.
//!
//! Subscribes to the daemon's line protocol and keeps the latest four-way IME
//! state (Chinese/English, simplified/traditional, full/half width, full/double
//! pinyin) in a snapshot that the composer renders as colored blocks on the
//! hint row directly below the input box.
//!
//! Enabled only when `CODEX_IME_STATUS=1` is set; `CODEX_IME_HOST`,
//! `CODEX_IME_PORT` (default 41234), and `CODEX_IME_TOKEN` tune the connection.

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

const CONNECT_TIMEOUT: Duration = Duration::from_millis(300);
const READ_TIMEOUT: Duration = Duration::from_millis(1000);
const RETRY_DELAY: Duration = Duration::from_secs(2);

/// Active Chinese/English input mode.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum ImeMode {
    Chinese,
    English,
}

/// The daemon-reported input-method state. Fields are `Option` where the
/// daemon can report `unknown` (for example while the Sogou status bar that
/// drives simplified/traditional detection is not on screen).
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub(crate) struct ImeState {
    pub(crate) mode: Option<ImeMode>,
    pub(crate) caps_lock: bool,
    pub(crate) full_width: Option<bool>,
    pub(crate) simplified: Option<bool>,
    pub(crate) shuangpin: Option<bool>,
}

struct DaemonConfig {
    host: String,
    port: u16,
    token: String,
}

impl DaemonConfig {
    fn from_env() -> Option<Self> {
        let enabled = std::env::var("CODEX_IME_STATUS")
            .ok()
            .is_some_and(|value| {
                matches!(
                    value.to_ascii_lowercase().as_str(),
                    "1" | "true" | "yes" | "on"
                )
            });
        if !enabled {
            return None;
        }
        Some(Self {
            host: std::env::var("CODEX_IME_HOST").unwrap_or_else(|_| "127.0.0.1".to_string()),
            port: std::env::var("CODEX_IME_PORT")
                .ok()
                .and_then(|value| value.parse().ok())
                .unwrap_or(41234),
            token: std::env::var("CODEX_IME_TOKEN").unwrap_or_default(),
        })
    }
}

static SNAPSHOT: OnceLock<Mutex<Option<ImeState>>> = OnceLock::new();
static CLIENT_STARTED: OnceLock<()> = OnceLock::new();

/// Latest IME state, if the feature is enabled and the daemon has reported.
pub(crate) fn snapshot() -> Option<ImeState> {
    ensure_started();
    SNAPSHOT
        .get()
        .and_then(|cell| cell.lock().ok())
        .and_then(|snapshot| *snapshot)
}

/// The four colored blocks rendered below the input box, in the same order as
/// the skin's status bar: 中/英(A) · 简/繁 · 半/角 · 全/双.
pub(crate) fn indicator_line(state: ImeState) -> Line<'static> {
    let mut spans: Vec<Span<'static>> = Vec::new();
    for (index, span) in [
        chinese_english_block(state.mode, state.caps_lock),
        script_block(state.simplified),
        width_block(state.full_width),
        scheme_block(state.shuangpin),
    ]
    .into_iter()
    .enumerate()
    {
        if index > 0 {
            spans.push(Span::raw(" "));
        }
        spans.push(span);
    }
    Line::from(spans)
}

fn chinese_english_block(mode: Option<ImeMode>, caps_lock: bool) -> Span<'static> {
    if caps_lock {
        return colored_block('A', RGB_A, Color::Black);
    }
    match mode {
        Some(ImeMode::Chinese) => colored_block('中', RGB_ORANGE, Color::Black),
        Some(ImeMode::English) => colored_block('英', RGB_BLUE, Color::Black),
        None => dim_block(),
    }
}

fn script_block(simplified: Option<bool>) -> Span<'static> {
    match simplified {
        Some(true) => colored_block('简', RGB_BLUE, Color::Black),
        Some(false) => colored_block('繁', RGB_RED, Color::White),
        None => dim_block(),
    }
}

fn width_block(full_width: Option<bool>) -> Span<'static> {
    match full_width {
        Some(false) => colored_block('半', RGB_BLUE, Color::Black),
        Some(true) => colored_block('角', RGB_RED, Color::White),
        None => dim_block(),
    }
}

fn scheme_block(shuangpin: Option<bool>) -> Span<'static> {
    match shuangpin {
        Some(false) => colored_block('全', RGB_GREEN, Color::Black),
        Some(true) => colored_block('双', RGB_PURPLE, Color::White),
        None => dim_block(),
    }
}

fn colored_block(label: char, background: Color, foreground: Color) -> Span<'static> {
    Span::styled(
        label.to_string(),
        Style::default()
            .fg(foreground)
            .bg(background)
            .add_modifier(Modifier::BOLD),
    )
}

fn dim_block() -> Span<'static> {
    Span::styled("·", Style::default().fg(Color::Black).bg(RGB_GRAY))
}

// Skin palette, mirroring the status-bar indicator colors.
const RGB_ORANGE: Color = Color::Rgb(0xFF, 0x78, 0x00);
const RGB_BLUE: Color = Color::Rgb(0x00, 0x78, 0xFF);
const RGB_A: Color = Color::Rgb(0x5A, 0x96, 0xDC);
const RGB_RED: Color = Color::Rgb(0xDC, 0x28, 0x28);
const RGB_GREEN: Color = Color::Rgb(0x00, 0x96, 0x5A);
const RGB_PURPLE: Color = Color::Rgb(0x96, 0x46, 0xBE);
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
            "script" => {
                state.simplified = match value {
                    "simp" => Some(true),
                    "trad" => Some(false),
                    _ => None,
                };
            }
            "scheme" => {
                state.shuangpin = match value {
                    "sp" => Some(true),
                    "qp" => Some(false),
                    _ => None,
                };
            }
            _ => {}
        }
    }
    seen.then_some(state)
}

fn ensure_started() {
    CLIENT_STARTED.get_or_init(|| {
        if let Some(config) = DaemonConfig::from_env() {
            let _ = thread::Builder::new()
                .name("codex-ime-status".to_string())
                .spawn(move || run_client(&config));
        }
    });
}

fn set_snapshot(state: Option<ImeState>) {
    if let Some(cell) = SNAPSHOT.get()
        && let Ok(mut snapshot) = cell.lock()
    {
        *snapshot = state;
    }
}

fn run_client(config: &DaemonConfig) {
    loop {
        // Normal disconnect: keep the last state and retry shortly.
        let _ = subscribe(config);
        thread::sleep(RETRY_DELAY);
    }
}

fn subscribe(config: &DaemonConfig) -> std::io::Result<()> {
    let address = (config.host.as_str(), config.port)
        .to_socket_addrs()?
        .next()
        .ok_or_else(|| std::io::Error::other("no address resolved"))?;
    let mut stream = TcpStream::connect_timeout(&address, CONNECT_TIMEOUT)?;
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
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock
                || error.kind() == std::io::ErrorKind::TimedOut =>
            {
                continue;
            }
            Err(error) => return Err(error),
        }
        let trimmed = line.trim();
        let payload = trimmed
            .strip_prefix("EVENT ")
            .unwrap_or(trimmed)
            .strip_prefix("STATE ")
            .unwrap_or("");
        if payload.is_empty() {
            continue;
        }
        if let Some(state) = parse_state(payload) {
            set_snapshot(Some(state));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::ImeMode;
    use super::ImeState;
    use super::indicator_line;
    use super::parse_state;
    use ratatui::style::Color;

    #[test]
    fn parses_full_state_payload() {
        let state =
            parse_state("mode=zh caps=off width=half punct=cn script=simp scheme=sp").unwrap();
        assert_eq!(state.mode, Some(ImeMode::Chinese));
        assert!(!state.caps_lock);
        assert_eq!(state.full_width, Some(false));
        assert_eq!(state.simplified, Some(true));
        assert_eq!(state.shuangpin, Some(true));
    }

    #[test]
    fn unknown_fields_parse_as_none() {
        let state =
            parse_state("mode=en caps=off width=full punct=en script=unknown scheme=unknown")
                .unwrap();
        assert_eq!(state.mode, Some(ImeMode::English));
        assert_eq!(state.full_width, Some(true));
        assert_eq!(state.simplified, None);
        assert_eq!(state.shuangpin, None);
    }

    #[test]
    fn rejects_malformed_payloads() {
        assert!(parse_state("not a state line").is_none());
        assert!(parse_state("").is_none());
    }

    #[test]
    fn indicator_line_uses_skin_palette() {
        let state = ImeState {
            mode: Some(ImeMode::Chinese),
            caps_lock: false,
            full_width: Some(false),
            simplified: Some(false),
            shuangpin: Some(true),
        };
        let line = indicator_line(state);
        let labels = line
            .spans
            .iter()
            .map(|span| span.content.as_ref())
            .collect::<Vec<_>>();
        assert_eq!(labels, ["中", " ", "繁", " ", "半", " ", "双"]);
        assert_eq!(line.spans[0].style.bg, Some(Color::Rgb(0xFF, 0x78, 0x00)));
        assert_eq!(line.spans[2].style.bg, Some(Color::Rgb(0xDC, 0x28, 0x28)));
        assert_eq!(line.spans[2].style.fg, Some(Color::White));
        assert_eq!(line.spans[6].style.bg, Some(Color::Rgb(0x96, 0x46, 0xBE)));
    }

    #[test]
    fn indicator_line_shows_dim_unknown_blocks() {
        let line = indicator_line(ImeState::default());
        let labels = line
            .spans
            .iter()
            .map(|span| span.content.as_ref())
            .collect::<Vec<_>>();
        assert_eq!(labels, ["·", " ", "·", " ", "·", " ", "·"]);
        assert_eq!(line.spans[0].style.bg, Some(Color::Rgb(0x80, 0x80, 0x80)));
    }
}
