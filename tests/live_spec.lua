package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local live = require("tandem.live")
local count = 0
local function test(name, run)
	run()
	count = count + 1
	print("ok " .. count .. " - " .. name)
end

local cases = {
	{ "a\nb\n", "A\nb\n", "a\nB\n", "A\nB\n" },
	{ "a\nb\nc\n", "A\nb\nc\n", "A\nb\nC\n", "A\nb\nC\n" },
	{ "a\nb\n", "x\na\nb\n", "y\na\nb\n" },
	{ "a\nb\nc\n", "a\nc\n", "a\nB\nc\n" },
	{ "a\nb\n", "A\nb\n", "a\nb", "A\nb" },
	{ "a\nb", "A\nb", "a\nb\n", "A\nb\n" },
	{ "α = 1; ω = 2\n", "α = 10; ω = 2\n", "α = 1; Ω = 2\n", "α = 10; Ω = 2\n" },
	{ "α\nremove\nanchor\nω\n", "prefix\nα\nremove\nanchor\nω\n", "α\nanchor\nΩ\n", "prefix\nα\nanchor\nΩ\n" },
	{ "a\n", "A\n", "B\n" },
	{ "a\nb\n", "A\nb\n", "" },
	{ "", "", "new\n", "new\n" },
	{ "base\n", "human\n", "base\n", "human\n" },
}
for i, case in ipairs(cases) do
	test("three-way merge case " .. i, function()
		assert(live.merge(case[1], case[2], case[3]) == case[4])
	end)
end

test("large overlapping texts do not attempt codepoint refinement", function()
	local padding = string.rep("x", 22000)
	assert(live.merge("a" .. padding .. "z", "A" .. padding .. "z", "a" .. padding .. "Z") == nil)
end)

-- Real buffers and plugin dispatch; only the transport is replaced.
local root = vim.fn.getcwd()
local callbacks, messages = nil, {}
vim.fn.jobstart = function(_, handlers)
	callbacks = handlers
	return 123456
end
vim.fn.chansend = function(_, data)
	messages[#messages + 1] = vim.json.decode(data)
	return #data
end
package.loaded["tandem.recovery"] = {
	new = function()
		return { ready = function() end }
	end,
}
local plugin = require("tandem")
plugin.setup({ root = root, command = "fake-tandem", live_buffers = true })
-- This fixture has no bridge to shut down.
vim.api.nvim_clear_autocmds({ group = "Tandem", event = "VimLeavePre" })
local function deliver(event)
	callbacks.on_stdout(123456, { vim.json.encode(event), "" })
	vim.wait(20, function()
		return false
	end, 1)
	return messages[#messages]
end

test("live capability must be acknowledged before accepting operations", function()
	assert(messages[1].live_buffers == true)
	deliver({ event = "ready", protocol = 2 })
	assert(not plugin.status().connected)
	assert(plugin.status().error:find("restart", 1, true))
	local result = deliver({ event = "snapshot", id = 1 }).result
	assert(result.error.code == "unsupported_protocol")
	deliver({ event = "ready", protocol = 2, live_buffers = true })
	assert(plugin.status().connected)
end)

test("live mode rejects legacy apply without invoking a save", function()
	local response = deliver({ event = "apply", id = 2 })
	assert(response.id == 2 and response.method == "apply_result")
	assert(response.result.error.code == "unsupported_protocol")
end)

local buf = vim.api.nvim_create_buf(true, false)
local path = root .. "/tandem-live-fixture.txt"
vim.api.nvim_set_current_buf(buf)
vim.api.nvim_buf_set_name(buf, path)
vim.bo[buf].swapfile = false
vim.bo[buf].undolevels = -1
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "one", "keep", "two" })
vim.bo[buf].endofline = true
vim.bo[buf].modified = false
vim.bo[buf].undolevels = 1000
local id = 2
local function request(kind, revision, content)
	id = id + 1
	local response = deliver({
		event = kind,
		id = id,
		path = path,
		relative_path = "tandem-live-fixture.txt",
		expected_revision = revision,
		content = content,
		expires_ms = 9000000000000,
	})
	-- Inventory/claim messages may follow the result.
	for i = #messages, 1, -1 do
		if messages[i].method == "apply_result" and messages[i].id == id then
			return messages[i].result
		end
	end
	error(vim.inspect(response))
end
local function content()
	return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") .. (vim.bo[buf].endofline and "\n" or "")
end

test("unchanged proposals leave clean buffers and undo history alone", function()
	local snapshot = request("snapshot")
	assert(snapshot.ok and snapshot.saved == false)
	local sequence = vim.fn.undotree().seq_cur
	local result = request("merge", snapshot.revision, snapshot.content)
	assert(result.ok and result.revision ~= snapshot.revision)
	assert(not vim.bo[buf].modified)
	assert(vim.fn.undotree().seq_cur == sequence)
end)

test("multi-hunk changes have one undo step and never run save hooks", function()
	vim.api.nvim_create_autocmd("BufWritePre", {
		buffer = buf,
		callback = function()
			error("unexpected save")
		end,
	})
	local snapshot = request("snapshot")
	local result = request("merge", snapshot.revision, "ONE\nkeep\nTWO\n")
	assert(result.ok and result.saved == false, vim.inspect(result))
	assert(content() == "ONE\nkeep\nTWO\n" and vim.bo[buf].modified)
	vim.cmd.undo()
	assert(content() == "one\nkeep\ntwo\n")
	vim.cmd.redo()
	assert(content() == "ONE\nkeep\nTWO\n")
end)

test("conflicting edits are rejected atomically", function()
	local snapshot = request("snapshot")
	vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "human" })
	local result = request("merge", snapshot.revision, "agent\nkeep\nthird\n")
	assert(result.error.code == "stale_revision")
	assert(content() == "human\nkeep\nTWO\n")
end)

test("snapshot eviction and invalid proposed text cannot modify buffers", function()
	local snapshot = request("snapshot")
	for _ = 1, 65 do
		assert(request("snapshot").ok)
	end
	assert(request("merge", snapshot.revision, "old\n").error.code == "stale_revision")
	snapshot = request("snapshot")
	for _, value in ipairs({ "crlf\r\n", "nul\0", "\239\187\191bom", string.rep("x", 1024 * 1024 + 1) }) do
		assert(request("merge", snapshot.revision, value).error.code == "unsupported_text")
	end
	assert(content() == snapshot.content)
end)

test("Codex guidance describes both modes and opaque new-file revisions", function()
	local args = assert(require("tandem.codex").args({
		connected = true,
		root = root,
		command = vim.v.progpath,
		state_home = root,
	}, { developer_instructions = "" }))
	local guidance = vim.json.decode(args[8]:sub(#"developer_instructions=" + 1))
	assert(guidance:find("Treat revisions as opaque; read new files too", 1, true))
	assert(guidance:find("saved:false", 1, true))
	assert(guidance:find("disk-based builds and tests see only saved content", 1, true))
	assert(guidance:find("Legacy editors wait for save", 1, true))
	assert(not guidance:find("including missing for a new file", 1, true))
end)

print("passed " .. count .. " live-buffer tests")
