//! Safe process execution wrapper.

use crate::config::XtaskError;
use std::path::Path;
use std::process::Command;

/// Resolves program name for Windows compatibility.
#[must_use]
pub fn resolve_program(program: &str) -> String {
    if std::env::consts::OS == "windows" && program == "markdownlint-cli2" {
        return format!("{program}.cmd");
    }
    program.to_string()
}

/// Safely execute a command without shell interpretation.
/// Captures status and returns `XtaskError::CommandFailure` if not successful.
///
/// # Errors
/// Returns `XtaskError::CommandFailure` if the command fails to spawn or returns non-zero.
pub fn execute(program: &str, args: &[&str]) -> Result<(), XtaskError> {
    let resolved = resolve_program(program);
    println!("  → {resolved} {}", args.join(" "));
    let status =
        Command::new(&resolved)
            .args(args)
            .status()
            .map_err(|_e| XtaskError::CommandFailure {
                command: format!("{resolved} {}", args.join(" ")),
                exit_code: None,
            })?;

    if status.success() {
        Ok(())
    } else {
        Err(XtaskError::CommandFailure {
            command: format!("{resolved} {}", args.join(" ")),
            exit_code: status.code(),
        })
    }
}

/// Safely execute a command with extra environment variables set.
///
/// # Errors
/// Returns `XtaskError::CommandFailure` if the command fails to spawn or returns non-zero.
pub fn execute_with_env(
    program: &str,
    args: &[&str],
    env: &[(&str, &str)],
) -> Result<(), XtaskError> {
    let resolved = resolve_program(program);
    let rendered = args.join(" ");
    println!("  → {resolved} {rendered}");
    let status = Command::new(&resolved)
        .args(args)
        .envs(env.iter().copied())
        .status()
        .map_err(|_e| XtaskError::CommandFailure {
            command: format!("{resolved} {rendered}"),
            exit_code: None,
        })?;

    if status.success() {
        Ok(())
    } else {
        Err(XtaskError::CommandFailure {
            command: format!("{resolved} {rendered}"),
            exit_code: status.code(),
        })
    }
}

/// Safely execute a command and capture its stdout as a String.
///
/// # Errors
/// Returns `XtaskError::CommandFailure` if the command fails to spawn or returns non-zero.
pub fn execute_captured(program: &str, args: &[&str]) -> Result<String, XtaskError> {
    execute_captured_bytes_in(None, program, args)
        .map(|stdout| String::from_utf8_lossy(&stdout).into_owned())
}

/// Safely execute a command in an optional working directory and capture raw stdout bytes.
///
/// # Errors
/// Returns `XtaskError::CommandFailure` if the command fails to spawn or returns non-zero.
pub fn execute_captured_bytes_in(
    dir: Option<&Path>,
    program: &str,
    args: &[&str],
) -> Result<Vec<u8>, XtaskError> {
    let resolved = resolve_program(program);
    let mut command = Command::new(&resolved);
    command.args(args);
    if let Some(dir) = dir {
        command.current_dir(dir);
    }
    let output = command.output().map_err(|_e| XtaskError::CommandFailure {
        command: format!("{resolved} {}", args.join(" ")),
        exit_code: None,
    })?;

    if output.status.success() {
        Ok(output.stdout)
    } else {
        Err(XtaskError::CommandFailure {
            command: format!("{resolved} {}", args.join(" ")),
            exit_code: output.status.code(),
        })
    }
}

#[cfg(test)]
mod tests {
    #![allow(
        clippy::unwrap_used,
        reason = "unit tests assert on known-good fixtures, so panicking is the failure signal"
    )]

    use super::*;

    #[test]
    fn test_resolve_program() {
        let prog = "markdownlint-cli2";
        let resolved = resolve_program(prog);
        if std::env::consts::OS == "windows" {
            assert_eq!(resolved, "markdownlint-cli2.cmd");
        } else {
            assert_eq!(resolved, "markdownlint-cli2");
        }
    }

    #[test]
    fn test_execute_echo() {
        // Ensure running a simple standard command works
        let res = execute("git", &["--version"]);
        assert!(res.is_ok());
    }

    #[test]
    fn test_execute_captured() {
        let res = execute_captured("git", &["--version"]);
        assert!(res.is_ok());
        assert!(res.unwrap().contains("git version"));
    }

    #[test]
    fn test_execute_fail() {
        let res = execute("git", &["non-existent-subcommand"]);
        assert!(res.is_err());
    }
}
