//! Worktree state hashing for quality evidence freshness.
//!
//! Version 2 fixes the untracked-content collision in the original `git status`
//! plus `git diff HEAD` hash: nonignored untracked files are listed with
//! `git ls-files --others --exclude-standard -z`, sorted by raw path bytes, and
//! their contents are streamed into per-file digests. Paths, symlink targets,
//! and digests are length-framed so adjacent inputs cannot collide. Any Git,
//! metadata, or read failure propagates as an error so callers fail closed.

use crate::commands;
use crate::config::XtaskError;
use crate::telemetry::Fnv1aHasher;
use std::fs::{self, File};
use std::io::Read;
use std::path::{Component, Path, PathBuf};

/// Version of the worktree fingerprint algorithm mixed into every hash.
pub const WORKTREE_FINGERPRINT_VERSION: &str = "v2";

const HASH_CHUNK_SIZE: usize = 64 * 1024;

/// Result of hashing the current worktree state.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorktreeState {
    /// Resolved Git commit SHA.
    pub head_commit: String,
    /// Versioned worktree hash.
    pub worktree_hash: String,
}

/// Computes the worktree hash rooted at `root`.
///
/// `excluded` paths are resolved relative to `root` when not absolute and are
/// omitted from the untracked-file scan (used to ignore generated telemetry).
///
/// # Errors
/// Returns `XtaskError` if Git commands fail or an input cannot be read.
pub fn compute_worktree_state(
    root: &Path,
    head_override: Option<&str>,
    excluded: &[PathBuf],
) -> Result<WorktreeState, XtaskError> {
    let head_commit = resolve_head(root, head_override)?;
    let root_abs = std::path::absolute(root).map_err(|error| {
        cache_error(format!(
            "Failed to resolve repository root '{}': {error}",
            root.display()
        ))
    })?;
    let root_norm = normalize_lexically(&root_abs);
    let excluded = normalize_exclusions(&root_norm, excluded);

    // Untracked files are hashed from `ls-files` below, so ignore them in
    // `status`; otherwise generated telemetry paths would leak into the hash.
    let status = git_bytes(
        root,
        &["status", "--porcelain=v1", "-z", "--untracked-files=no"],
    )?;
    let diff = git_bytes(root, &["diff", "--binary", "HEAD"])?;
    let untracked = git_bytes(root, &["ls-files", "--others", "--exclude-standard", "-z"])?;

    let mut hasher = Fnv1aHasher::new();
    hasher.update(WORKTREE_FINGERPRINT_VERSION.as_bytes());
    hasher.update(&[0]);
    feed_framed(&mut hasher, head_commit.as_bytes());
    feed_framed(&mut hasher, &status);
    feed_framed(&mut hasher, &diff);

    let mut raw_paths: Vec<&[u8]> = untracked
        .split(|byte| *byte == 0)
        .filter(|path| !path.is_empty())
        .collect();
    raw_paths.sort_unstable();
    raw_paths.dedup();

    for raw_path in raw_paths {
        #[cfg(unix)]
        let rel_path = path_from_git_bytes(raw_path);
        #[cfg(not(unix))]
        let rel_path = path_from_git_bytes(raw_path)?;
        let full_path = root_norm.join(&rel_path);
        if excluded.contains(&full_path) {
            continue;
        }
        let metadata = fs::symlink_metadata(&full_path)
            .map_err(|error| io_error(&full_path, "inspect untracked path", &error))?;
        let file_type = metadata.file_type();
        feed_framed(&mut hasher, raw_path);
        if file_type.is_symlink() {
            hasher.update(&[1]);
            let target = fs::read_link(&full_path)
                .map_err(|error| io_error(&full_path, "read symlink target", &error))?;
            feed_framed(&mut hasher, &os_str_bytes(target.as_os_str()));
        } else if file_type.is_file() {
            hasher.update(&[2]);
            let (digest, length) = stream_file_digest(&full_path)?;
            hasher.update(&digest.to_le_bytes());
            hasher.update(&length.to_le_bytes());
        } else {
            return Err(cache_error(format!(
                "Unsupported untracked path type: '{}'",
                full_path.display()
            )));
        }
    }

    Ok(WorktreeState {
        head_commit,
        worktree_hash: format!("{:016x}", hasher.finish()),
    })
}

fn resolve_head(root: &Path, head_override: Option<&str>) -> Result<String, XtaskError> {
    if let Some(head) = head_override {
        let trimmed = head.trim();
        if trimmed.is_empty() {
            return Err(cache_error("HEAD commit is empty"));
        }
        return Ok(trimmed.to_string());
    }
    if let Ok(sha) = std::env::var("GITHUB_SHA") {
        let trimmed = sha.trim();
        if !trimmed.is_empty() {
            return Ok(trimmed.to_string());
        }
    }
    let output = git_bytes(root, &["rev-parse", "HEAD"])?;
    let text = std::str::from_utf8(&output)
        .map_err(|error| cache_error(format!("HEAD is not valid UTF-8: {error}")))?;
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return Err(cache_error("git rev-parse HEAD returned an empty commit"));
    }
    Ok(trimmed.to_string())
}

fn git_bytes(root: &Path, args: &[&str]) -> Result<Vec<u8>, XtaskError> {
    commands::execute_captured_bytes_in(Some(root), "git", args)
}

fn feed_framed(hasher: &mut Fnv1aHasher, bytes: &[u8]) {
    let length = u64::try_from(bytes.len()).unwrap_or(u64::MAX);
    hasher.update(&length.to_le_bytes());
    hasher.update(bytes);
}

fn stream_file_digest(path: &Path) -> Result<(u64, u64), XtaskError> {
    let mut file =
        File::open(path).map_err(|error| io_error(path, "open untracked file", &error))?;
    let mut hasher = Fnv1aHasher::new();
    let mut buffer = vec![0_u8; HASH_CHUNK_SIZE];
    let mut total: u64 = 0;
    loop {
        let read = file
            .read(&mut buffer)
            .map_err(|error| io_error(path, "read untracked file", &error))?;
        if read == 0 {
            break;
        }
        hasher.update(&buffer[..read]);
        let read_u64 = u64::try_from(read).unwrap_or(u64::MAX);
        total = total.saturating_add(read_u64);
    }
    Ok((hasher.finish(), total))
}

fn normalize_exclusions(root: &Path, excluded: &[PathBuf]) -> Vec<PathBuf> {
    excluded
        .iter()
        .map(|path| {
            let absolute = if path.is_absolute() {
                path.clone()
            } else {
                root.join(path)
            };
            normalize_lexically(&absolute)
        })
        .collect()
}

fn normalize_lexically(path: &Path) -> PathBuf {
    let mut normalized = PathBuf::new();
    for component in path.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                if !normalized.pop() {
                    normalized.push(component.as_os_str());
                }
            }
            other => normalized.push(other.as_os_str()),
        }
    }
    normalized
}

#[cfg(unix)]
fn path_from_git_bytes(bytes: &[u8]) -> PathBuf {
    use std::ffi::OsString;
    use std::os::unix::ffi::OsStringExt;
    PathBuf::from(OsString::from_vec(bytes.to_vec()))
}

#[cfg(not(unix))]
fn path_from_git_bytes(bytes: &[u8]) -> Result<PathBuf, XtaskError> {
    String::from_utf8(bytes.to_vec())
        .map(PathBuf::from)
        .map_err(|error| cache_error(format!("Untracked path is not valid UTF-8: {error}")))
}

#[cfg(unix)]
fn os_str_bytes(value: &std::ffi::OsStr) -> Vec<u8> {
    use std::os::unix::ffi::OsStrExt;
    value.as_bytes().to_vec()
}

#[cfg(not(unix))]
fn os_str_bytes(value: &std::ffi::OsStr) -> Vec<u8> {
    value.to_string_lossy().into_owned().into_bytes()
}

fn io_error(path: &Path, action: &str, error: &std::io::Error) -> XtaskError {
    cache_error(format!("Failed to {action} '{}': {error}", path.display()))
}

fn cache_error(message: impl Into<String>) -> XtaskError {
    XtaskError::CacheIssue {
        message: message.into(),
    }
}
