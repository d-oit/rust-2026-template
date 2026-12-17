# Harness Engineering

> Agent = Model + Harness. This document is the harness map for rust-2026-template.
> Based on: https://martinfowler.com/articles/harness-engineering.html

## Mental Model

The harness has two axes:
- **Feedforward (guides):** What to do *before* writing code — context, constraints, conventions
- **Feedback (sensors):** What fires *after* writing code — automated checks that catch violations

And two modes:
- **Computational:** Deterministic (clippy, tests, deny) — always trust the output
- **Inferential:** LLM-based (skill docs, agent context) — direction, not commands

## Tool Ownership & `do-harness` Integration Boundary

To avoid duplicating quality checks or running duplicate compiler pipelines, responsibility is split cleanly between `xtask` and `do-harness`:

| System | Role & Ownership | Canonical Commands |
|---|---|---|
| **`xtask`** | **Project Quality Engine (Single Source of Truth):** Owns lifecycle verification tiers (`pull-request`, `protected-branch`, `scheduled`, `release`), Rust compilation, Clippy, nextest, security audits (`cargo audit`/`deny`), MSRV, ShellCheck, MarkdownLint, and quality telemetry (`.agents/ci/quality-run.json`). | `./scripts/quality-gates.sh`<br>`cargo run -p xtask -- quality run` |
| **`do-harness`** | **Agent Workflow & PR Diagnostics (Optional):** Owns agent environment diagnostics (`do-harness doctor`), PR readiness/review (`do-harness pr review`, `do-harness pr ready`), and harness evidence recording. Delegated via `do-harness.toml` (`language = "generic"`). | `do-harness doctor`<br>`do-harness pr ready <PR>`<br>`do-harness verify` (delegates to xtask) |

### Non-Duplication Principle
`do-harness.toml` is configured so that `do-harness verify` delegates directly to `./scripts/quality-gates.sh` rather than running a second duplicate Cargo test/clippy pass. Never treat a green result from one tool as proof that the other tool's checks ran if they were not executed.

### Sensor Applicability (`when-changed`) & Manifest Selection
The `quality-gates` sensor declares `when-changed` globs that decide whether `do-harness verify --changed` runs it. Manifest edits are covered by **two** globs, and both are required:

| Glob | Covers |
|---|---|
| `"Cargo.toml"` | The workspace **root** manifest |
| `"**/Cargo.toml"` | **Workspace member** manifests, inside and outside `crates/` (`crates/*/Cargo.toml`, `examples/*/Cargo.toml`, `benchmarks/Cargo.toml`) |

Rust sources match on the file shape (`"**/*.rs"`) rather than a fixed directory list, so a source file in a directory the repository does not know about still selects the sensor. Lockfiles are covered the same way (`"Cargo.lock"` plus `"**/Cargo.lock"`).

`"Cargo.toml"` alone does **not** select member manifests, so a member-manifest-only edit would silently skip verification. `"**/Cargo.toml"` alone relies on the glob engine treating a leading `**/` as optional at the repository root, so declaring both keeps the selection stable across glob dialects. Never replace these with bare wildcards such as `"**"` or `"**/*.toml"`: those match Markdown-only edits and defeat the documentation-only fast path.

`xtask` applies the same rule in `config/xtask.json` under `when_changed`; keep the two in sync.

### Missing Tools & Evidence Behavior
- **Binary absent:** If `do-harness` is not installed locally, standard workflow scripts (`./scripts/doctor.sh`, `./scripts/quality-gates.sh`) remain fully functional.
- **Optional installation:** `bash scripts/setup-harness.sh` installs the pinned `v0.11.0`
  release through a reviewed installer revision whose SHA-256 is checked before a
  single line of it runs, and the upstream installer verifies the downloaded asset
  against that release's `checksums.txt`. The requested destination is then probed
  with `--version`, so a missing or stale binary fails instead of printing a
  checkmark. The release and its published assets are listed at
  [do-harness v0.11.0](https://github.com/d-o-hub/do-harness/releases/tag/v0.11.0).
  To test the live installer path in an isolated test directory, run
  `DO_HARNESS_RELEASE_INTEGRATION=1 bash tests/do_harness_integration_test.sh`; the
  default integration test remains network-free.
- **Missing PR context:** Commands like `do-harness pr review` or `do-harness pr ready` require `gh` CLI and open PR context. When executed locally on a branch without a PR, they report missing PR context gracefully.
- **Stale/missing evidence:** Missing or stale evidence is explicitly reported as `stale` or `missing`, never as a successful quality verification.

## Feedforward Guides

### Inferential (read before coding)

| Guide | Path | Purpose |
|---|---|---|
| Agent contract | `AGENTS.md` | Root coding conventions, change workflow, quality gates |
| Skills index | `.agents/SKILLS.md` | Available executable task knowledge |
| Harness overview | `HARNESS.md` (this file) | How guides and sensors connect |
| Harness skill | `.agents/skills/harness/SKILL.md` | Sensor response protocol and self-correction |
| Clippy intent | `.clippy.toml` | Linting philosophy and allowed exceptions |
| Dependency rules | `deny.toml` | Crate layering rules (`*-types → *-core → *-adapters → *-cli`) |
| Architecture | `plans/adr/` | Architecture Decision Records |
| Cross-repo context | `.agents/context/shared-conventions.md` | Commit format, branch naming, PR requirements |

### Computational (structural constraints)

| Constraint | File | Enforced by |
|---|---|---|
| Crate layering | `deny.toml` | `cargo deny check` |
| No unsafe code | `Cargo.toml` `[workspace.lints.rust]` | `rustc` |
| Max 500 LOC/file | `AGENTS.md` | Agent self-check |
| Conventional commits | `commitlint.config.cjs` | `commitlint` pre-commit hook |

## Feedback Sensors

### Computational (deterministic — always trust)

| Sensor | Trigger | Config | LLM Fix Hint |
|---|---|---|---|
| `cargo fmt --check` | pre-commit | `.pre-commit-config.yaml` | Run `cargo fmt --all` |
| `cargo clippy --workspace --all-targets --all-features -- -D warnings` | pre-commit + CI | `.clippy.toml`, `.pre-commit-config.yaml` | Fix all warnings; see `.clippy.toml` for allowed exceptions |
| `cargo deny check` | pre-commit + Security CI | `deny.toml` | Check crate layering diagram in `Cargo.toml` comments |
| `cargo nextest run` | CI (`ci.yml`) | `Cargo.toml` | Fix failing tests before opening PR |
| `cargo mutants` | CI weekly (`mutants.yml`) | `[workspace.metadata.cargo-mutants]` in `Cargo.toml` | If score < threshold, add targeted unit tests |
| `shellcheck` | pre-commit | `.shellcheckrc` | Fix shell script issues at severity=warning |
| `gitleaks` | Security CI (`security-scan.yml`) | `.gitleaks.toml` | Remove secrets; use env vars or `.env` |
| Architecture fitness | `tests/arch_fitness.rs` | `Cargo.toml` dev-deps | HARNESS VIOLATION message includes fix instructions |
| Snapshot tests | `crates/workspace-tests/tests/behaviour_harness.rs` | Workspace requirement `insta = "1"` (`^1`) | Run `cargo insta review` to inspect pending snapshots |

The manifest requirement follows compatible Insta 1.x releases; `Cargo.lock` records the version resolved for this workspace. Do not describe that lockfile resolution as an exact manifest pin.

### Testing Responsibilities

| Tool | Use it for |
|---|---|
| `cargo nextest` | Running unit and integration tests |
| `proptest` | Checking invariants across generated inputs |
| Insta | Recording stable, observable behavior and structured output |
| `cargo-mutants` | Checking whether tests detect code changes |
| Clippy | Static analysis and Rust-specific diagnostics |
| `cargo-audit` / `cargo-deny` | Vulnerability, license, and dependency policy checks |

Use ordinary assertions for small invariants and snapshots for multi-field output:

```rust
let response = serde_json::json!({
    "success": true,
    "total": 100,
    "unit": "items",
});
assert_eq!(response["total"], 100);
insta::assert_yaml_snapshot!("response", response);
```

Snapshot files are reviewed behavior contracts. Inspect changes with `cargo insta review`; accept them only when an intentional implementation change produces deterministic output. CI runs the normal test suite without snapshot updates enabled, so missing or mismatched snapshots fail the tests. Never auto-accept snapshots in CI.

### Inferential (LLM-based — use for direction)

| Sensor | Path | Purpose |
|---|---|---|
| Codacy quality review | `.codacy.yml`, CI | Code quality suggestions |
| Codecov coverage | `.codecov.yml`, CI | Coverage regression detection |
| AI skill evaluator | `.agents/skills/skill-evaluator/` | Evaluate skill effectiveness |

## Steering Loop

When any sensor fires **repeatedly** (>2 times in one sprint):
1. Run `./scripts/distill-strikes.sh --threshold 3` to cluster failure signatures from `.agents/ci/regression-matrix.json` and recent quality run history.
2. If a sensor signature reaches the threshold and has no existing guide, `distill-strikes.sh` automatically drafts a starter skill skeleton (`.agents/skills/drafts/<subsystem>/SKILL.md`) containing verbatim failure outputs and HARNESS VIOLATION hints, alongside a red fixture sample. Existing skills are never overwritten; if a guide already exists, the script refuses to overwrite and points to it.
3. Review and refine the draft skill using `skill-creator` principles. Note that promotion requires human/agent review and a green sensor verification run.
4. Update the corresponding **feedforward guide** to prevent recurrence and document the update in `CHANGELOG.md`.

The steering loop closes the harness: sensors fire → `distill-strikes.sh` drafts starter skills → humans and agents update guides → sensors fire less.

## Self-Correction Protocol for Agents

When a computational sensor fires:
1. Read the full error message — it includes a fix hint
2. Identify category: fmt / lint / test / arch / security
3. Apply the minimal fix (do not refactor unrelated code)
4. Re-run the specific sensor: `cargo clippy`, `cargo test`, etc.
5. Only commit when the sensor is green
6. Write a metrics event to `.agents/events/YYYY/MM/DD/` per the `metrics-reporter` skill

## Agent-Optimised Error Output

The `scripts/harness-check.sh` wrapper runs each sensor and emits structured error output with `HARNESS VIOLATION` prefix and agent-parseable fix hints. Use it for richer feedback than raw sensor output:

```bash
bash scripts/harness-check.sh <fmt|clippy|deny|test|arch|all>
```

## Lint Policy

Workspace-level lints (`Cargo.toml`) set the **default** for all crates.
Individual crates may relax specific lints in their own `[lints.clippy]`
section when there is a documented reason. Never use `#[allow(...)]`
attributes in source code — this is enforced by `allow_attributes = "deny"`.

See `scripts/harness-check.sh` for the full sensor → hint mapping.
