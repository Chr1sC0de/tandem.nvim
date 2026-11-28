# tandem.nvim

Thin Neovim client for the Rust **Tandem** daemon. By default, participating AI
edits wait for your save. Opt into live buffers to merge agent edits with unsaved
human changes directly in Neovim, leaving the result unsaved.

The companion Rust daemon and CLI live in [tandem](https://github.com/Chr1sC0de/tandem).

## Status

The plugin implements editor protocol v2 for multiple Neovim processes per
project, including the optional `live_buffers` capability. See
[VERIFICATION.md](VERIFICATION.md) for recorded checks.

Requires Neovim 0.10+, Linux/macOS, and the `tandem` executable on PATH.
The legacy protocol v2 CLI is pinned in CI to commit
`6fafe49c779cc2ab219ffa55096e4624cb84c9d1`. Live mode requires a newer daemon
that acknowledges `live_buffers:true`; the legacy pin does not support it.
The companion's live-buffer changes are currently unpublished, so live mode
is opt-in and the CI pin remains on the published legacy revision. Protocol v1
is unsupported. The CLI package version `0.2.0` alone does not establish compatibility.

Supports multiple Neovim processes per project and multiple participating agents,
and ordinary UTF-8 text files up to 1 MiB with Unix newlines. Start a new Neovim
process for another project; changing cwd does not switch the daemon root.

## Install

Build/install the CLI from the companion repository with `cargo install --locked --path .`.
Use this lazy.nvim specification:

```lua
return {
  "Chr1sC0de/tandem.nvim",
  lazy = false,
  opts = {},
}
```

For local development, replace the repository string with a `dir` specification:

```lua
return {
  dir = "/absolute/path/tandem.nvim",
  lazy = false,
  opts = {},
}
```

In your dotfiles this can be a new `config/nvim/lua/plugins/tandem.lua` file.
Your existing Codex commands, chat panel, and Herdr launcher can remain in place.
They still need agent-side gateway configuration to participate.

The plugin automatically starts/reconnects the daemon. It claims a file on the
first text change and releases it after successful save, undo back to saved
content, or actual discard. There are no per-edit
commands to invoke and no proposal-acceptance flow.

## Configure

```lua
require("tandem").setup({
  command = "tandem",
  -- root = "/absolute/project", -- default: git root or cwd at setup
  -- state_home = "/short/private/state", -- override for CLI and plugin together
  reconnect_ms = 1000,
  live_buffers = false, -- set true with a live-capable daemon
})
```

With lazy.nvim, enable live mode using `opts = { live_buffers = true }`.
Restart Neovim after changing modes. Live mode rejects a daemon without the
capability acknowledgement and rejects legacy auto-saving `apply` requests.

An optional lualine component:

```lua
function() return require("tandem").statusline() end
```

`User TandemStatus` is emitted when connection/lease state changes.
`:TandemStatus` displays editor state and asynchronously fetches retained leases;
`:TandemRecover` reviews disconnected owners; `:TandemReconnect` reconnects the bridge;
`:checkhealth tandem` checks the connection. `tandem status` in a terminal also
shows daemon state, retained claims and Herdr pane identity.

## Connect agents

After the plugin connects, `require("tandem").codex_args({ cwd = project })`
returns Codex arguments for a required project MCP server and a read-only native
sandbox with escalation disabled. Append these arguments to a new Codex launch.
The enabled Tandem tools receive explicit per-tool permission to reach the
daemon under that sandbox. Other tools receive no additional permission.
The routing override uses Codex's documented `developer_instructions` setting
and its app-server `config/read` API. CLI 0.154.0 is the current local target;
the credentialed smoke test below verifies behavior for your installed version.
It returns `nil, error` when the editor is disconnected, the CLI is missing,
or the requested working directory belongs to another project. Treat that as a
launch failure; do not fall back to unrestricted editing.

The helper adds developer-level guidance selecting Tandem for project edits,
including discovery of deferred tools and recovery from busy, stale, or uncertain
writes. It explicitly replaces generic native-`apply_patch` guidance for this
project. A read-only native sandbox does **not** mean Tandem editing is unavailable.

By default, the helper starts a short-lived `codex app-server` in the launch cwd
to read the effective `developer_instructions`, then appends Tandem's guidance.
It starts no model turn and changes no Codex configuration files. This lookup
has a five-second timeout and returns `nil, error` if configuration cannot be
read, rather than silently losing existing instructions.

Optional launch fields:

- `codex_command`: the Codex executable to query (default: `"codex"`). Launch
  that same executable with the returned arguments.
- `developer_instructions`: the host's already-resolved instruction string.
  When supplied, the helper appends routing guidance without querying Codex.
  Use this when the host supplies a CLI profile or instruction override; include
  its complete effective value. An empty string explicitly means none.

Append the returned arguments **after** other launch configuration overrides,
and use the same cwd and environment for the lookup and actual launch. The
automatic lookup resolves on-disk configuration, not additional CLI profiles or
overrides supplied by the host. Higher-priority host rules that prohibit Tandem
must be corrected in that host; MCP descriptions cannot override them.

Set `read_only = true` for analysis jobs. Their MCP server both hides and rejects
the writer. Normal edit jobs use Tandem's writer while native patch and shell
writes remain blocked. This can also block build commands that write artifacts
into the project; it does not restrict other MCP servers or external programs.
The helper sets arguments only for that invocation and preserves the user's
model and instruction settings. Existing agents must be restarted to use it.

Register the CLI's MCP command, `tandem --root /absolute/project mcp`, with each
agent. Route reads and writes through `tandem_read_file` and `tandem_write_file`.
Always read first, including new files, and treat revisions as opaque tokens.
On `stale_revision`, reread and regenerate; on `outcome_unknown`, inspect current
content before retrying. On `busy`, inspect status for pending operations or
blocking claims.

**This does not automatically intercept native agent tools or shell writes.**
The agent needs an adapter/configuration that uses Tandem's gateway. Native
editing and shell write access must be restricted for enforceable protection.
Stock Codex jobs in the current dotfiles still bypass the gate until adapted.

Herdr can continue running Neovim and agent terminals. The plugin reports its
Herdr environment identity; it does not freeze pane processes or stop a write
midway through. Only participating file operations use the gateway.

## Live-buffer behavior

With `live_buffers = true`:

- Reads return current buffer text, including unsaved human changes. Files are
  loaded into hidden buffers if needed; new files also receive snapshot tokens.
- Writes merge snapshot-to-proposal changes with snapshot-to-current changes.
  Non-overlapping line edits merge automatically; identical edits are deduplicated.
  Overlapping line edits are refined at Unicode codepoint granularity when all
  three texts total at most 64 KiB. Conflicts return `stale_revision` atomically,
  without inserting conflict markers or applying only part of the proposal.
- Agent edits affect changed line ranges in one text undo step, with best-effort
  cursor/view preservation. No save hooks run. Results contain the actual buffer
  content, a fresh revision and `saved:false`. Unchanged proposals do not dirty
  clean buffers or add an undo step.
- **Agent edits remain unsaved. Save in Neovim before running disk-based builds,
  tests or other tools.** New files remain off disk until saved. Normal human
  saves run ordinary formatters and hooks.
- Snapshots are bounded to 64 entries and 16 MiB per editor. Eviction, reload,
  unload, buffer replacement or connection loss requires rereading. A save alone
  does not invalidate the snapshot; formatter changes participate in the merge.
- Connected live drafts do not block operations. Claims retained by disconnected
  editors, legacy editors, or editors no longer reporting the buffer loaded still
  block until released or recovered.

## Legacy save-gated behavior

With `live_buffers = false` (the default):

- Dirty files pause participating reads/writes; other files stay available.
- Reads return disk snapshots. Agent changes are applied to the buffer and saved
  with normal synchronous save hooks. Whole-buffer replacement is used; normal
  undo remains available.
- A buffer differing from disk is never silently overwritten, even if its
  modified flag is false. Reload or reconcile it before retrying.
- After a human save, an old disk revision requires the agent to reread and
  regenerate its edit. A new file read returns the legacy `missing` revision.

## Shared lifecycle and recovery

- Every agent write is checked in the Neovim event loop.
- Failed saves retain modified buffers and leases. Asynchronous formatter edits
  can create new unsaved work, which remains tracked until saved or discarded.
- Save, reload, and undo to saved content release a lease only when the buffer
  is unmodified and its contents match disk. Setting `nomodified` alone cannot
  release a draft's claim.
- Actual discards such as `:bd!` release their claims once the text is unloaded.
  Closing a window or tab, hiding a dirty buffer, or renaming it preserves claims
  while the unsaved text remains loaded. Reopening a renamed buffer's old path
  does not release the renamed buffer's unsaved work.
- Normal exit flushes pending saves/discards and closes the editor bridge, with
  up to one second for delivery and verification. This includes work deliberately
  abandoned by `:q!` or `:qa!` when those commands actually exit the process.
  Abnormal exits and failed delivery leave unresolved claims for recovery.
- Disconnects preserve claims. Reconnection replays known saves/discards and
  keeps the same owner for all Codex commands sharing this Neovim process.
  A new Neovim process cannot release an earlier owner's claims by saving.
- No automatic timeout releases an unsaved-file lease.

The protocol is cooperative and limited to the configured project. It does not
protect against unrelated programs writing files behind Neovim's back. Symlinks,
BOMs, CRLF, binary files, rename/delete and multi-file operations are unsupported.

## Review retained leases

After connection, Tandem notifies once per disconnected owner that retained work
needs review. `:TandemStatus` shows those owners and their files alongside the
current editor's claims. The synchronous `require("tandem").status()` API keeps
its existing fields and does not run a CLI request.

Use `:TandemRecover` after recovering or deliberately discarding the old work:

1. Select a disconnected owner and review its affected files.
1. Confirm that the work has been recovered or deliberately discarded. Cancel is
   the default; cancelling either dialog changes nothing.
1. Tandem refreshes ownership and file lists before releasing. If they changed,
   it returns to selection for a fresh review. The CLI also refuses to release
   an owner that is currently connected.
1. Review the completion report for any remaining blockers.

Recovery clears leases; it does not restore buffer contents. CLI requests use
the configured executable, root and state directory, with a five-second timeout
per request. Failures are reported without automatically retrying a release.
The existing `tandem release --owner OWNER` command remains available for manual
recovery. Never delete `leases.json`.

## Upgrade the daemon and plugin

This sequence applies to protocol v1 upgrades and enabling live mode on an older
v2 daemon. Updating the executable does not replace an already-running daemon,
and `:TandemReconnect` only restarts the editor bridge.

1. Finish agent operations and save or recover work in every Neovim session for
   the project. Record the project daemon's `pid` from `tandem status`, using
   the configured executable, root and state directory.
1. Close participating agents and Neovim sessions. Install this plugin and the
   matching CLI together. Set `live_buffers = true` to enable live mode.
1. Check that the recorded PID still belongs to this project's Tandem daemon,
   then stop that process with SIGTERM. Preserve the state directory and
   `leases.json`; no persisted-state migration is required.
1. Reopen Neovim with the same project root and state directory. The plugin starts
   the new daemon automatically. Confirm `tandem status` reports `protocol: 2`,
   the expected `editors` array and no fault. For live mode, the editor entry
   must report `live_buffers:true` and `:TandemStatus` must show it connected.
1. Review any retained claims with `:TandemRecover` after recovering or
   deliberately discarding that work. Start fresh agent sessions to load updated
   tool descriptions and routing instructions.

Each Neovim process remains attached to one project. Protocol v2 status contains
an `editors` array instead of v1's singular `editor` field.

## Tests

```sh
nvim --headless -u NONE -l tests/gate_spec.lua
nvim --headless -u NONE -i NONE -l tests/live_spec.lua
nvim --headless -u NONE -i NONE -l tests/lifecycle_spec.lua
nvim --headless -u NONE -i NONE -l tests/recovery_spec.lua
nvim --headless -u NONE -l tests/codex_spec.lua
nvim --headless -u NONE -l tests/codex_config_spec.lua
# Or use standalone Lua for the legacy gate:
lua tests/gate_spec.lua

# After building the companion Rust CLI, with Neovim on PATH:
python3 tests/e2e.py ../tandem/target/debug/tandem
python3 ../tandem/tests/multi_editor.py ../tandem/target/debug/tandem .
# Requires a live-capable daemon; tests this checkout directly:
python3 tests/live_e2e.py ../tandem/target/debug/tandem
```

The live Lua suite exercises negotiation, legacy-apply rejection, merging,
conflict atomicity, undo, no-op writes, snapshot eviction and text limits.
The live integration suite uses two real Neovim processes and checks dirty reads,
concurrent agents, independent peer drafts, Unicode, new/empty/no-EOL files,
reload/unload/reconnect invalidation, formatter changes, explicit saves and crash
retention. It does not apply the companion repository's staged plugin patch.

The legacy suites cover dirty-buffer races, stale revisions, save failures,
lifecycle and recovery, including actual exit subprocesses and real-daemon
integration. The companion two-editor harness checks legacy multi-editor routing.
Set `TANDEM_TEST_TMPDIR` to an existing, short writable directory when `/tmp`
is unavailable. Integration requires permission to create Unix sockets.

CI always runs all Lua suites and legacy integration against the published pin.
Until a live-capable companion revision is published and pinned, use the CI
workflow's `tandem_ref` dispatch input to select that commit and additionally run
live integration. The default legacy pin cannot run live integration.

The Codex launch tests cover editing/analysis guidance, preservation of existing
instructions, TOML escaping, and configuration lookup failures. Configuration
transport tests exercise initialization, fragmented JSON, errors, and timeouts
without model credentials. These checks run in CI.

To verify actual model tool selection in legacy mode, explicitly run the
credentialed smoke test from this checkout after `codex login`:

```sh
TANDEM_CODEX_SMOKE=1 TANDEM_CLI=/absolute/path/to/tandem \
  nvim --headless -u NONE -i NONE -l tests/codex_smoke.lua
```

It uses a temporary project and this headless Neovim as the attached editor,
sends a plain function-removal request in edit and analysis modes, and checks
Tandem tool-call events, saved content, and the live buffer. This small fixture
requires no native patch or shell calls. Each Codex turn has a 120-second limit.
The test uses the configured model and optionally `TANDEM_CODEX` for a different
Codex executable. Missing opt-in or credentials exits with status 77 (not run).
It prints the location of a local JSON evidence report and stops its isolated
daemon. It does not modify your project's source files.

A passing configuration suite alone does not establish successful model routing.
If a Codex version does not expose MCP calls in its JSON events, the smoke test
fails rather than claiming tool-selection coverage. See Codex's
[configuration reference](https://learn.chatgpt.com/docs/config-file/config-reference)
and [app-server protocol](https://learn.chatgpt.com/docs/app-server) for the
interfaces used by the instruction lookup.

## Multiple editors

Editors keep independent buffers. Human editing and saves use normal Neovim
behavior, including conflicts and autoread. Peer save notifications request
normal file-change checks without replacing drafts. Live merges do not save or
broadcast a disk change to peers.

The updated daemon routes reads to an editor claiming the path, then one with it
loaded, then the oldest connection. Ties use connection order, never focus.
Live revisions pin subsequent writes to that editor connection; an old snapshot
cannot be rerouted into another draft. Other live editors retain independent
unsaved work. Legacy and disconnected claims still block operations; in legacy
mode, every reported dirty claim must clear before operations resume.

Each save or discard releases only that editor's claim. There are no ownership
handoffs, typing locks, or extra checks on human saves.
