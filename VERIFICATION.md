# Verification — 2026-09-08

Local environment: Linux x86_64, Neovim 0.12.5, companion Rust CLI built with
Rust/Cargo 1.98.1.

- `nvim --headless -u NONE -l tests/gate_spec.lua`: all 13 tests passed.
- All three plugin Lua modules parse successfully.
- Companion `cargo test --locked`: five tests passed; `cargo build --locked` passed.
- The real Neovim/daemon integration and six daemon protocol tests passed in
  [the companion CI run](https://github.com/Chr1sC0de/tandem/actions/runs/34231032123).
- Standalone Lua tests also passed in
  [this repository's CI run](https://github.com/Chr1sC0de/tandem.nvim/actions/runs/34230865330).

The initial full integration used CLI `d9b03abb71c6f56fa269903695212d61b30a12b0`
and plugin `2742eb16f5ab09d977e60c5761536876cf52bed8`. It verified save waiting,
stale rejection, live buffer updates, undo leases, file creation, UTF-8, empty
files, and files without a final newline. The current harness also checks
automatic daemon startup and edits to another file while a buffer is unsaved.
Subsequent integration results appear in the
[companion CI workflow](https://github.com/Chr1sC0de/tandem/actions/workflows/ci.yml).

## Local integration limitation

The local real-editor harness was attempted, but the workspace rejects Unix
socket creation with `Operation not permitted`. The daemon cannot start its
listener there. The 13 local gate tests run inside real Neovim with controlled
gate dependencies; they do not substitute for transport integration. The full
transport was verified separately on GitHub's Linux runner with Neovim 0.12.5.

macOS, a full Herdr session, and interception of native agent tools have not been
verified. Participating agents must use Tandem's gateway; native edit and shell
write tools still require adapters.

## Codex edit routing — 2026-09-10

- Reproduced the missing launch-guidance failure with a regression test before
  adding the fix.
- Nine Codex launch tests pass, including instruction preservation, edit versus
  analysis behavior, escaping, configuration failures, and project-root selection.
- Seven configuration tests pass, including a real subprocess-pipe handshake,
  fragmented responses, missing configuration, transport errors, and timeouts.
- All 13 existing gateway tests pass. `git diff --check` passes.
- The opt-in smoke test correctly reports not run with exit status 77 by default.
  The opt-in run with the installed Tandem executable reached fixture setup, then
  failed with EROFS creating its temporary project. Its credentialed edit/analysis
  cases have not been verified in this environment.
- Installed Codex CLI: 0.154.0. A real `codex app-server` configuration probe
  cannot start here because SQLite initialization requires writes outside the
  native read-only sandbox. Therefore the passing transport fixture is not
  evidence that the installed Codex configuration API or model routing passed.
- Repository edits were successfully applied through the connected Tandem writer.
  Rust daemon, lease, and protocol code did not change.

## Lease lifecycle and guided recovery — 2026-09-11

Local environment: Neovim 0.12.0, installed Tandem CLI 0.2.0.

- Reproduced undo-to-saved, forced buffer deletion, immediate save/exit, stale
  bridge callbacks, renamed-buffer ownership, and queued rename/save failures
  with failing regressions before their fixes.
- 16 lifecycle tests pass, using real buffers/autocmds with disk and daemon
  boundaries replaced. Separate Neovim subprocesses cover actual normal exits
  and SIGTERM; those subprocess tests do not use a real daemon.
- 12 recovery tests pass, covering cancellation, selective release, changed
  ownership/file lists, connected owners, duplicate/stale dialogs, startup
  notices, API compatibility, malformed responses, missing CLI and timeouts.
- Existing suites pass: 13 gateway, nine Codex launch, seven configuration tests.
- The real-daemon harness now covers lifecycle and crash/recovery scenarios.
  Local execution remains blocked at temporary-directory creation by EROFS;
  these new transport scenarios have not passed in this environment.
- CI builds unchanged CLI 0.2.0 at
  `1b30de8709a320879efa8e6c498cab6f14508b10` and runs all Lua suites plus the
  real-daemon harness. No remote CI result is claimed here.
- Project edits were applied through Tandem. The Rust daemon, protocol,
  persisted lease format and Codex launch protections were not changed.

## Protocol v2 and multiple editors — 2026-10-04

Local environment: Neovim 0.12.0. Companion source and CI pin:
`6fafe49c779cc2ab219ffa55096e4624cb84c9d1` (protocol v2; package version
still `0.2.0`). The current live project daemon remains on protocol v1;
it was not restarted during implementation.

| Check | Result |
| --- | --- |
| Gateway suite | 13 passed |
| Lifecycle suite | 24 passed, including real normal-exit and fatal-signal subprocesses |
| Recovery suite | 16 passed |
| Codex launch suite | 9 passed |
| Codex configuration suite | 7 passed |
| StyLua check of changed Lua files | Passed |
| Workflow YAML parse and integration command check | Passed |
| Single-editor and companion two-editor Python syntax | Passed |
| `git diff --check` | Passed |
| Matching CLI build | Blocked opening `target/debug/.cargo-build-lock`: read-only filesystem |
| Single-editor integration | Blocked creating its temporary directory: read-only filesystem |
| Two-editor integration | All five cases blocked in setup creating temporary directories |
| Remote CI | Not triggered or observed for this change |

The Lua checks used `nvim --headless -u NONE -i NONE -n -l tests/NAME_spec.lua`
for `gate`, `lifecycle`, `recovery`, `codex`, and `codex_config`.
Neovim reported sandbox restrictions on logging and its automatic server socket;
the 69 tests completed successfully. Lifecycle and recovery fixtures replace disk
and daemon boundaries, so those passes do not establish real-daemon integration.

Coverage added beyond the companion patch includes initial and reconnect
inventories with hidden buffers, v1 ready/status rejection, the old daemon's
actual handshake rejection, malformed and duplicate editor identities, an empty
editor registry, and shutdown while another editor remains connected. Recovery
also checks a selected owner reconnecting alongside the existing live editor.

CI builds the pinned CLI with `cargo build --locked`, runs all five Lua suites,
then runs this repository's single-editor harness and the pinned companion's
two-editor harness against this checkout. Integration must pass in CI or an
environment allowing build artifacts, temporary files and Unix sockets before
live cutover. No real transport success is claimed here.

All project edits were saved through Tandem. Agent read/write inputs, synchronous
Lua status fields, Codex launch protections, and the persisted lease format are
unchanged. Follow the README's protocol v1 upgrade sequence to switch the daemon,
plugin and agent sessions together. Publishing and replacement of the companion
repository's temporary CI patch remain separate release work.

## Optional live buffers — 2026-11-07

Local environment: Linux, Neovim 0.12.0. Built the companion CLI using
`cargo build --locked --manifest-path ../tandem/Cargo.toml`. The source is the
local live-buffer working tree based on `6fafe49c779cc2ab219ffa55096e4624cb84c9d1`,
not a published live-capable commit. Integration fixtures used
`TANDEM_TEST_TMPDIR=/tmp/opencode` and isolated daemons.

| Check | Result |
| --- | --- |
| Gateway / lifecycle / recovery Lua suites | 13 / 24 / 16 passed |
| Codex launch / configuration Lua suites | 9 / 7 passed |
| Live-buffer Lua suite | 20 passed |
| `tests/live_e2e.py` against the local live-capable CLI | 10 passed |
| `tests/e2e.py` in default legacy mode | Passed |
| Companion `tests/multi_editor.py` in legacy mode | 5 passed |
| StyLua checks of changed Lua files | Passed |
| Python syntax / workflow YAML parse / `git diff --check` | Passed |

Live integration exercised real dirty-buffer reads, conflict atomicity,
concurrent agents, independent peer drafts, Unicode refinement, insert/delete
mapping, eviction, reload/unload/reconnect invalidation, formatter changes,
explicit saves, crash-retained claims, new/empty/no-EOL files and multi-hunk undo.
The checkout is tested directly; the companion's staged patch is not reapplied.

The legacy harness exposed a pre-existing invalid assignment passed to `luaeval`
and a claim-delivery polling race; both were corrected. It then reproduced a
retained claim after reloading a buffer whose modified flag was already clear.
Scheduling reconciliation after load/enter events fixes that shared lifecycle
case. The complete legacy harness now passes, including recovery and shutdown.

Live mode is opt-in (`live_buffers = true`) while the companion changes remain
unpublished. CI retains the published legacy pin, always runs the live Lua suite,
and accepts a `tandem_ref` workflow-dispatch input for live-capable integration.
Once the companion changes are published, pin that commit and enable live
integration on ordinary CI runs. No remote CI or credentialed Codex smoke result
is claimed for this change. The user's running project daemon was not replaced.
