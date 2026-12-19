use crate::function_tool::FunctionCallError;
use crate::sandboxing::SandboxPermissions;
use crate::session::turn_context::TurnEnvironment;
use crate::shell::Shell;
use crate::shell::ShellInvocation;
#[cfg(windows)]
use crate::shell::ShellType;
use crate::shell::get_shell_by_model_provided_path;
use crate::tools::context::ToolEnvironments;
use crate::tools::context::ToolInvocation;
use crate::tools::context::ToolOutput;
use crate::tools::context::ToolPayload;
use crate::tools::handlers::parse_arguments;
use crate::tools::hook_names::HookToolName;
use crate::tools::registry::PostToolUsePayload;
use codex_protocol::models::AdditionalPermissionProfile;
use codex_shell_command::shell_detect::detect_shell_type;
use codex_utils_path_uri::PathUri;
use futures::future::BoxFuture;
use serde::Deserialize;
use std::path::PathBuf;
use std::sync::Arc;

mod exec_command;
pub(crate) mod preparation;
mod write_stdin;

pub use exec_command::ExecCommandHandler;
pub(crate) use exec_command::ExecCommandHandlerOptions;
pub use write_stdin::WriteStdinHandler;

/// Terminal tools expose the unified-exec process ID as `session_id`.
pub(crate) fn terminal_session_for_input(
    invocation: &ToolInvocation,
) -> BoxFuture<'_, Result<ToolEnvironments, FunctionCallError>> {
    #[derive(Deserialize)]
    struct TerminalSessionArgs {
        session_id: i32,
    }

    Box::pin(async move {
        let ToolPayload::Function { arguments } = &invocation.payload else {
            return Err(FunctionCallError::Fatal(
                "expected function arguments for terminal session".to_string(),
            ));
        };
        let args: TerminalSessionArgs = parse_arguments(arguments)?;
        let snapshot = &invocation.step_context.environments;
        if snapshot.environments.len() <= 1 {
            snapshot.resolve_env(/*target*/ None)?;
        }
        let terminal = invocation
            .session
            .services
            .unified_exec_manager
            .resolve_terminal(args.session_id)
            .await
            .map_err(|err| {
                FunctionCallError::RespondToModel(format!(
                    "{} failed: {err}",
                    invocation.tool_name.name
                ))
            })?;
        snapshot.resolve_env(Some(&terminal.environment_id))?;
        Ok(ToolEnvironments::Terminal(terminal))
    })
}

#[derive(Debug, Deserialize)]
pub(crate) struct ExecCommandArgs {
    pub(crate) cmd: String,
    #[serde(default)]
    shell: Option<String>,
    #[serde(default)]
    login: Option<bool>,
    #[serde(default = "default_tty")]
    tty: bool,
    #[serde(default = "default_exec_yield_time_ms")]
    yield_time_ms: u64,
    #[serde(default)]
    timeout_ms: Option<u64>,
    #[serde(default)]
    max_output_tokens: Option<usize>,
    #[serde(default)]
    sandbox_permissions: Option<SandboxPermissions>,
    #[serde(default)]
    additional_permissions: Option<AdditionalPermissionProfile>,
    #[serde(default)]
    justification: Option<String>,
    #[serde(default)]
    prefix_rule: Option<Vec<String>>,
}

#[derive(Debug, Deserialize)]
struct ExecCommandWorkdirArgs {
    // Keep this raw until after environment selection; relative paths must be
    // resolved against the selected environment cwd, not the process cwd.
    #[serde(default)]
    workdir: Option<String>,
}

impl ExecCommandWorkdirArgs {
    /// Share cwd resolution between hooks and execution after environment selection.
    fn resolve_cwd(&self, environment: &TurnEnvironment) -> Result<PathUri, FunctionCallError> {
        self.workdir
            .as_deref()
            .filter(|workdir| !workdir.is_empty())
            .map_or_else(
                || Ok(environment.cwd().clone()),
                |workdir| environment.cwd().join(workdir),
            )
            .map_err(|err| FunctionCallError::RespondToModel(err.to_string()))
    }
}

fn default_exec_yield_time_ms() -> u64 {
    10_000
}

fn default_write_stdin_yield_time_ms() -> u64 {
    250
}

fn default_tty() -> bool {
    false
}

#[derive(Debug)]
pub(crate) struct ResolvedCommand {
    pub(crate) command: Vec<String>,
    pub(crate) shell: ShellInvocation,
}

fn post_unified_exec_tool_use_payload(
    invocation: &ToolInvocation,
    result: &dyn ToolOutput,
) -> Option<PostToolUsePayload> {
    let ToolPayload::Function { .. } = &invocation.payload else {
        return None;
    };

    let tool_input = result.post_tool_use_input(&invocation.payload)?;
    let tool_use_id = result.post_tool_use_id(&invocation.call_id);
    let tool_response = result.post_tool_use_response(&tool_use_id, &invocation.payload)?;
    let committed_tool = result.committed_tool_name();
    Some(PostToolUsePayload {
        tool_cwd: result.post_tool_use_cwd(),
        tool_name: match committed_tool {
            Some("apply_patch") => HookToolName::apply_patch(),
            Some(name) => HookToolName::new(name),
            None => HookToolName::bash(),
        },
        tool_use_id,
        parent_tool_use_id: committed_tool.map(|_| invocation.call_id.to_string()),
        tool_input,
        tool_response,
    })
}

pub(crate) fn get_command(
    args: &ExecCommandArgs,
    session_shell: Arc<Shell>,
    allow_login_shell: bool,
) -> Result<ResolvedCommand, String> {
    let use_login_shell = match args.login {
        Some(true) if !allow_login_shell => {
            return Err(
                "login shell is disabled by config; omit `login` or set it to false.".to_string(),
            );
        }
        Some(use_login_shell) => use_login_shell,
        None => allow_login_shell,
    };

    let session_shell_type = session_shell.shell_type;
    let shell = match args.shell.as_deref() {
        Some(requested) if detect_shell_type(requested) != Some(session_shell_type) => {
            get_shell_by_model_provided_path(&PathBuf::from(requested))
        }
        _ => Arc::unwrap_or_clone(session_shell),
    };
    #[cfg(windows)]
    let requests_bash = shell.shell_type == ShellType::Bash
        || args
            .shell
            .as_deref()
            .is_some_and(|requested| detect_shell_type(requested) == Some(ShellType::Bash));
    #[cfg(windows)]
    if requests_bash && session_shell_type == ShellType::PowerShell {
        if looks_like_windows_native_command(&args.cmd) {
            return Err(
                "`cmd` uses a Windows-native executable or path but `shell` requests Bash. Omit \
                 `shell` to use the default PowerShell, or set `shell` to `powershell`."
                    .to_string(),
            );
        }
        if looks_like_powershell_script(&args.cmd) {
            return Err(
                "`cmd` uses PowerShell syntax but `shell` requests Bash. Omit `shell` to use the \
                 default PowerShell, or set `shell` to `powershell`."
                    .to_string(),
            );
        }
    }
    Ok(ResolvedCommand {
        command: shell.derive_exec_args(&args.cmd, use_login_shell),
        shell: ShellInvocation {
            shell,
            use_login_shell,
        },
    })
}

#[cfg(windows)]
fn looks_like_windows_native_command(command: &str) -> bool {
    let command = command.trim_start_matches('&').trim_start();
    let mut words = command
        .split_whitespace()
        .map(|word| word.trim_matches(|character| character == '"' || character == '\''))
        .filter(|word| !word.is_empty());
    let Some(mut executable) = words.next() else {
        return false;
    };

    // `call` and `start` wrap the actual Windows executable.
    if executable.eq_ignore_ascii_case("call") || executable.eq_ignore_ascii_case("start") {
        let Some(wrapped_executable) = words.next() else {
            return false;
        };
        executable = wrapped_executable;
    }

    let executable_lower = executable.to_ascii_lowercase();
    executable.starts_with(r".\")
        || executable.starts_with(r"..\")
        || executable.starts_with(r"\\")
        || is_windows_drive_path(executable)
        || executable_lower.ends_with(".exe")
        || executable_lower.ends_with(".cmd")
        || executable_lower.ends_with(".bat")
        || executable_lower.ends_with(".ps1")
        || matches!(executable_lower.as_str(), "cmd" | "powershell" | "pwsh")
}

#[cfg(windows)]
fn is_windows_drive_path(value: &str) -> bool {
    let bytes = value.as_bytes();
    bytes.len() >= 3
        && bytes[0].is_ascii_alphabetic()
        && bytes[1] == b':'
        && matches!(bytes[2], b'\\' | b'/')
}

#[cfg(windows)]
fn looks_like_powershell_script(command: &str) -> bool {
    let command = command.trim_start();
    command.starts_with('$')
        || ["Get-", "Set-", "New-", "Remove-", "Test-"]
            .iter()
            .any(|prefix| command.starts_with(prefix))
        || [
            "| Select-Object",
            "| Where-Object",
            "| ForEach-Object",
            "| Format-Table",
            "| Format-List",
        ]
        .iter()
        .any(|marker| command.contains(marker))
}

#[cfg(test)]
#[path = "unified_exec_tests.rs"]
mod tests;
