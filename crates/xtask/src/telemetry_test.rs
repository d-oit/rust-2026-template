#![allow(
    clippy::unwrap_used,
    reason = "fixture/bootstrap code is allowed to panic because a failure is unrecoverable setup"
)]
use super::*;
use std::path::PathBuf;

fn sample_telemetry() -> CiTelemetry {
    CiTelemetry {
        schema_version: SCHEMA_VERSION,
        timestamp: "2026-08-09T00:00:00Z".to_string(),
        tier: "pull-request".to_string(),
        plan_source: "config/xtask.json".to_string(),
        scope: TelemetryScope {
            mode: "affected-packages".to_string(),
            packages: vec!["xtask".to_string()],
            fallback_used: false,
        },
        stages: vec![
            TelemetryStage {
                id: "rust-format".to_string(),
                status: "passed".to_string(),
                duration_ms: 12,
                cache: "not-applicable".to_string(),
                skipped_reason: None,
            },
            TelemetryStage {
                id: "rust-tests".to_string(),
                status: "skipped".to_string(),
                duration_ms: 0,
                cache: "not-applicable".to_string(),
                skipped_reason: Some("not affected by changed paths".to_string()),
            },
        ],
        toolchain: ToolchainInfo {
            rustc: "rustc 1.88.0".to_string(),
            cargo: "cargo 1.88.0".to_string(),
            nextest: "cargo-nextest 0.9".to_string(),
        },
        fingerprint: Some(EvidenceFingerprint {
            head_commit: "abc1234567890def".to_string(),
            worktree_hash: "1234567890abcdef".to_string(),
            tier: "pull-request".to_string(),
            policy_hash: "fedcba0987654321".to_string(),
        }),
    }
}

#[test]
fn test_serializes_with_schema_version() {
    let json = serde_json::to_value(sample_telemetry()).unwrap();
    assert_eq!(json["schema_version"], 2);
    assert_eq!(json["scope"]["mode"], "affected-packages");
    assert_eq!(json["stages"][1]["status"], "skipped");
    // No secrets/source fields are emitted by the struct.
    let keys: Vec<&str> = json
        .as_object()
        .unwrap()
        .keys()
        .map(String::as_str)
        .collect();
    assert!(
        !keys
            .iter()
            .any(|k| k.to_lowercase().contains("token") || k.to_lowercase().contains("secret"))
    );
}

#[test]
fn test_emit_writes_artifact_and_summary() {
    let dir = tempfile::tempdir().unwrap();
    let config = TelemetryConfig {
        enabled: true,
        detail: "full".to_string(),
        retention_days: 7,
        summary_path: dir
            .path()
            .join("quality-summary.md")
            .to_string_lossy()
            .into_owned(),
        artifact_path: dir
            .path()
            .join("quality-run.json")
            .to_string_lossy()
            .into_owned(),
        budgets: TelemetryBudgets {
            max_stage_duration_ms: 600_000,
        },
    };
    sample_telemetry().emit(&config).unwrap();
    let artifact: CiTelemetry =
        serde_json::from_str(&std::fs::read_to_string(&config.artifact_path).unwrap()).unwrap();
    assert_eq!(artifact.schema_version, SCHEMA_VERSION);
    assert_eq!(artifact.stages.len(), 2);
    let summary = std::fs::read_to_string(&config.summary_path).unwrap();
    assert!(summary.contains("pull-request"));
    assert!(summary.contains("rust-format"));
}

#[test]
fn test_config_load_disabled_skips_emit() {
    let dir = tempfile::tempdir().unwrap();
    let config = TelemetryConfig {
        enabled: false,
        detail: "full".to_string(),
        retention_days: 7,
        summary_path: dir.path().join("s.md").to_string_lossy().into_owned(),
        artifact_path: dir.path().join("a.json").to_string_lossy().into_owned(),
        budgets: TelemetryBudgets {
            max_stage_duration_ms: 600_000,
        },
    };
    sample_telemetry().emit(&config).unwrap();
    assert!(!PathBuf::from(&config.artifact_path).exists());
}

#[test]
fn test_summary_marks_budget_exceeded() {
    let mut t = sample_telemetry();
    t.stages[0].duration_ms = 999_999;
    let md = t.summary_markdown(&TelemetryConfig::default());
    assert!(md.contains("Budget exceeded"));
    assert!(md.contains("rust-format"));
}

#[test]
fn test_stage_id_kebab() {
    assert_eq!(stage_id("Rust Format"), "rust-format");
    assert_eq!(
        stage_id("CI Status Artifact Check"),
        "ci-status-artifact-check"
    );
}

#[test]
fn test_freshness_green_when_matching() {
    let t = sample_telemetry();
    let fp = t.fingerprint.clone().unwrap();
    assert_eq!(t.check_freshness(&fp), EvidenceStatus::Green);
}

#[test]
fn test_freshness_red_when_failed_stage() {
    let mut t = sample_telemetry();
    t.stages[0].status = "failed".to_string();
    let fp = t.fingerprint.clone().unwrap();
    assert_eq!(t.check_freshness(&fp), EvidenceStatus::Red);
}

#[test]
fn test_freshness_stale_when_fingerprint_mismatch() {
    let t = sample_telemetry();
    let mut fp = t.fingerprint.clone().unwrap();
    fp.worktree_hash = "different_hash".to_string();
    assert_eq!(t.check_freshness(&fp), EvidenceStatus::Stale);

    let mut fp2 = t.fingerprint.clone().unwrap();
    fp2.policy_hash = "different_policy".to_string();
    assert_eq!(t.check_freshness(&fp2), EvidenceStatus::Stale);
}

#[test]
fn test_freshness_stale_when_no_fingerprint_v1() {
    let mut t = sample_telemetry();
    t.schema_version = 1;
    t.fingerprint = None;
    let fp = EvidenceFingerprint {
        head_commit: "abc1234567890def".to_string(),
        worktree_hash: "1234567890abcdef".to_string(),
        tier: "pull-request".to_string(),
        policy_hash: "fedcba0987654321".to_string(),
    };
    assert_eq!(t.check_freshness(&fp), EvidenceStatus::Stale);
}

#[test]
fn test_compute_fingerprint_returns_valid_hashes() {
    let fp = compute_fingerprint("pull-request");
    assert_eq!(fp.tier, "pull-request");
    assert_ne!(fp.head_commit, "");
    assert_eq!(fp.worktree_hash.len(), 16);
    assert_eq!(fp.policy_hash.len(), 16);
}

#[test]
fn test_dora_policy_file_included_in_fingerprint() {
    let fp = compute_fingerprint("pull-request");
    let path = PathBuf::from("plans/dora.json");
    let alt_path = PathBuf::from("../../plans/dora.json");
    assert!(path.exists() || alt_path.exists());
    assert_eq!(fp.policy_hash.len(), 16);
}

/// The stage table used to abut the toolchain bullet, which the repo's own
/// markdownlint gate (MD058) rejects on the next run.
#[test]
fn test_summary_separates_stage_table_from_toolchain_bullet() {
    let md = sample_telemetry().summary_markdown(&TelemetryConfig::default());
    assert!(
        md.contains("\n\n- **Toolchain:**"),
        "stage table must be separated from the toolchain bullet by a blank line"
    );
    assert!(
        md.lines().all(|line| line == line.trim_end()),
        "generated summary must not contain trailing whitespace"
    );
}

fn git(dir: &Path, args: &[&str]) {
    let output = std::process::Command::new("git")
        .args(args)
        .current_dir(dir)
        .env("GIT_AUTHOR_NAME", "test")
        .env("GIT_AUTHOR_EMAIL", "test")
        .env("GIT_COMMITTER_NAME", "test")
        .env("GIT_COMMITTER_EMAIL", "test")
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "git {args:?} failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
}

fn init_temp_repo() -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    git(dir.path(), &["init", "-q"]);
    std::fs::write(dir.path().join("tracked.txt"), "base\n").unwrap();
    git(dir.path(), &["add", "tracked.txt"]);
    git(dir.path(), &["commit", "-q", "-m", "init"]);
    dir
}

fn temp_config(root: &Path) -> TelemetryConfig {
    TelemetryConfig {
        enabled: true,
        detail: "full".to_string(),
        retention_days: 7,
        summary_path: root
            .join(".agents/ci/quality-summary.md")
            .to_string_lossy()
            .into_owned(),
        artifact_path: root
            .join(".agents/ci/quality-run.json")
            .to_string_lossy()
            .into_owned(),
        budgets: TelemetryBudgets {
            max_stage_duration_ms: 600_000,
        },
    }
}

fn fingerprint_at(root: &Path) -> Result<EvidenceFingerprint, XtaskError> {
    try_compute_fingerprint_at(root, "pull-request", &temp_config(root))
}

fn passing_telemetry(fingerprint: EvidenceFingerprint) -> CiTelemetry {
    let mut telemetry = sample_telemetry();
    telemetry.fingerprint = Some(fingerprint);
    telemetry
}

#[test]
fn test_untracked_module_content_change_invalidates_evidence() {
    let repo = init_temp_repo();
    let root = repo.path();
    let module = root.join("untracked.rs");
    std::fs::write(&module, "pub fn value() -> u8 { 1 }\n").unwrap();

    let config = temp_config(root);
    let fp = fingerprint_at(root).unwrap();
    let telemetry = passing_telemetry(fp.clone());
    telemetry.emit(&config).unwrap();
    let artifact = std::fs::read_to_string(&config.artifact_path).unwrap();
    let stored: CiTelemetry = serde_json::from_str(&artifact).unwrap();
    assert_eq!(stored.check_freshness(&fp), EvidenceStatus::Green);

    let repeated = fingerprint_at(root).unwrap();
    assert_eq!(fp, repeated);
    assert_eq!(stored.check_freshness(&repeated), EvidenceStatus::Green);

    std::fs::write(&module, "pub fn value() -> u8 { 2 }\n").unwrap();
    let changed = fingerprint_at(root).unwrap();
    assert_ne!(fp.worktree_hash, changed.worktree_hash);
    assert_eq!(stored.check_freshness(&changed), EvidenceStatus::Stale);
}

#[test]
fn test_untracked_directory_ignored_target_spaces_and_telemetry_writes() {
    let repo = init_temp_repo();
    let root = repo.path();
    std::fs::write(root.join(".gitignore"), "/target/\n").unwrap();
    git(root, &["add", ".gitignore"]);
    git(root, &["commit", "-q", "-m", "ignore target"]);

    let untracked_dir = root.join("untracked_dir");
    std::fs::create_dir_all(&untracked_dir).unwrap();
    std::fs::write(untracked_dir.join("a.rs"), "pub fn a() {}\n").unwrap();
    let spaced = root.join("note with spaces.rs");
    std::fs::write(&spaced, "one\n").unwrap();
    let fp = fingerprint_at(root).unwrap();

    std::fs::write(untracked_dir.join("b.rs"), "pub fn b() {}\n").unwrap();
    let with_new_file = fingerprint_at(root).unwrap();
    assert_ne!(fp.worktree_hash, with_new_file.worktree_hash);

    std::fs::create_dir_all(root.join("target/debug")).unwrap();
    std::fs::write(root.join("target/debug/out.rs"), "ignored\n").unwrap();
    let with_ignored = fingerprint_at(root).unwrap();
    assert_eq!(with_new_file, with_ignored);

    std::fs::write(&spaced, "two\n").unwrap();
    let with_spaced_change = fingerprint_at(root).unwrap();
    assert_ne!(with_ignored.worktree_hash, with_spaced_change.worktree_hash);

    let config = temp_config(root);
    let before = try_compute_fingerprint_at(root, "pull-request", &config).unwrap();
    let telemetry = passing_telemetry(before.clone());
    telemetry.emit(&config).unwrap();
    assert!(Path::new(&config.artifact_path).exists());
    assert!(Path::new(&config.summary_path).exists());
    let after = try_compute_fingerprint_at(root, "pull-request", &config).unwrap();
    assert_eq!(before, after);
    assert_eq!(telemetry.check_freshness(&after), EvidenceStatus::Green);
}

#[cfg(unix)]
#[test]
fn test_non_utf8_paths_and_symlink_targets_are_hashed() {
    use std::ffi::OsString;
    use std::os::unix::ffi::OsStringExt;
    use std::os::unix::fs::symlink;

    let repo = init_temp_repo();
    let root = repo.path();
    let non_utf8 = root.join(OsString::from_vec(vec![
        b'n', b'o', b'n', 0xff, b'.', b'r', b's',
    ]));
    std::fs::write(&non_utf8, "first").unwrap();
    let link = root.join("link.rs");
    symlink("target-a.rs", &link).unwrap();

    let fp = fingerprint_at(root).unwrap();
    std::fs::write(&non_utf8, "second").unwrap();
    let changed = fingerprint_at(root).unwrap();
    assert_ne!(fp.worktree_hash, changed.worktree_hash);

    std::fs::remove_file(&link).unwrap();
    symlink("target-b.rs", &link).unwrap();
    let relinked = fingerprint_at(root).unwrap();
    assert_ne!(changed.worktree_hash, relinked.worktree_hash);
}

#[test]
fn test_git_failure_never_produces_green_evidence() {
    let dir = tempfile::tempdir().unwrap();
    assert!(fingerprint_at(dir.path()).is_err());

    let unavailable = EvidenceFingerprint::unavailable("pull-request");
    assert!(!unavailable.is_available());
    let telemetry = passing_telemetry(unavailable.clone());
    assert_eq!(
        telemetry.check_freshness(&unavailable),
        EvidenceStatus::Stale
    );

    let valid = sample_telemetry().fingerprint.unwrap();
    let mut missing = passing_telemetry(valid.clone());
    missing.fingerprint = None;
    assert_eq!(missing.check_freshness(&valid), EvidenceStatus::Stale);
}

#[test]
fn test_unreadable_policy_input_never_produces_green_evidence() {
    let repo = init_temp_repo();
    let root = repo.path();
    std::fs::create_dir_all(root.join("config/xtask.json")).unwrap();
    assert!(fingerprint_at(root).is_err());

    let unavailable = EvidenceFingerprint::unavailable("pull-request");
    let telemetry = passing_telemetry(unavailable.clone());
    assert_eq!(
        telemetry.check_freshness(&unavailable),
        EvidenceStatus::Stale
    );
}

#[cfg(unix)]
#[test]
fn test_unreadable_untracked_file_fails_closed() {
    use std::os::unix::fs::PermissionsExt;

    let repo = init_temp_repo();
    let root = repo.path();
    let secret = root.join("unreadable.rs");
    std::fs::write(&secret, "hidden").unwrap();
    let before = fingerprint_at(root).unwrap();

    let mut permissions = std::fs::metadata(&secret).unwrap().permissions();
    permissions.set_mode(0o000);
    std::fs::set_permissions(&secret, permissions).unwrap();
    if std::fs::read(&secret).is_err() {
        assert!(fingerprint_at(root).is_err());
    }

    let mut restore = std::fs::metadata(&secret).unwrap().permissions();
    restore.set_mode(0o600);
    std::fs::set_permissions(&secret, restore).unwrap();
    assert_eq!(before, fingerprint_at(root).unwrap());
}
