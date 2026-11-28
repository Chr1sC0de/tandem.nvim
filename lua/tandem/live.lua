local M = {}
local snapshots, order, bytes, serial = {}, {}, 0, 0
local epochs = {}
local session = tostring((vim.uv or vim.loop).hrtime())
local namespace = vim.api.nvim_create_namespace("tandem-live")

local function failure(code, message)
	return { ok = false, error = { code = code, message = message } }
end

local function text(buf)
	local value = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
	if vim.bo[buf].endofline then
		value = value .. "\n"
	end
	return value
end

local function supported(value)
	return type(value) == "string"
		and #value <= 1024 * 1024
		and not value:find("%z")
		and not value:find("\r", 1, true)
		and value:sub(1, 3) ~= "\239\187\191"
end

local function remember(buf, path, content)
	if not epochs[buf] then
		epochs[buf] = {}
		vim.api.nvim_buf_attach(buf, false, {
			on_detach = function()
				epochs[buf] = nil
			end,
			on_reload = function()
				-- Invalidate snapshots without attaching another callback on every reload.
				epochs[buf] = {}
			end,
		})
	end
	serial = serial + 1
	local token = session .. ":" .. serial
	snapshots[token] = { buf = buf, path = path, content = content, epoch = epochs[buf] }
	order[#order + 1] = token
	bytes = bytes + #content
	while #order > 64 or bytes > 16 * 1024 * 1024 do
		local old = table.remove(order, 1)
		bytes = bytes - #snapshots[old].content
		snapshots[old] = nil
	end
	return token
end

local function lines(value)
	local result = vim.split(value, "\n", { plain = true })
	if value:sub(-1) == "\n" then
		table.remove(result)
	end
	if value == "" then
		return {}
	end
	return result
end

-- Half-open, zero-based ranges in the common ancestor. Insertions occupy a
-- boundary; touching edits are conservatively conflicting when order is unclear.
local function changes(base, target)
	local output, target_lines = {}, lines(target)
	for _, h in ipairs(vim.diff(base, target, { result_type = "indices", algorithm = "minimal" })) do
		local start = h[2] == 0 and h[1] or h[1] - 1
		local replacement = {}
		for i = h[3], h[3] + h[4] - 1 do
			replacement[#replacement + 1] = target_lines[i]
		end
		output[#output + 1] = { start = start, finish = start + h[2], replacement = replacement }
	end
	return output
end

local function overlap(a, b)
	if a.start == a.finish or b.start == b.finish then
		return a.start <= b.finish and b.start <= a.finish
	end
	return a.start < b.finish and b.start < a.finish
end

-- Encode Unicode codepoints as lines to refine overlapping line hunks without
-- ever splitting a UTF-8 character. Bound refinement work in the editor thread.
local function encode(value)
	local output = {}
	for char in value:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
		output[#output + 1] = (char:gsub(".", function(byte)
			return string.format("%02x", byte:byte())
		end)) .. "\n"
	end
	return table.concat(output)
end

local function refine(base, current, proposed)
	if #base + #current + #proposed > 65536 then
		return nil
	end
	local merged = M.merge(encode(base), encode(current), encode(proposed), true)
	if not merged then
		return nil
	end
	return (merged:gsub("\n", ""):gsub("%x%x", function(pair)
		return string.char(tonumber(pair, 16))
	end))
end

function M.merge(base, current, proposed, refined)
	if proposed == base or current == proposed then
		return current
	end
	if current == base then
		return proposed
	end
	local human, agent = changes(base, current), changes(base, proposed)
	local mapped = {}
	for _, edit in ipairs(agent) do
		local shift, duplicate = 0, false
		for _, other in ipairs(human) do
			if overlap(edit, other) then
				if vim.deep_equal(edit, other) then
					duplicate = true
				elseif not refined then
					return refine(base, current, proposed)
				else
					return nil
				end
			elseif other.finish <= edit.start then
				shift = shift + #other.replacement - (other.finish - other.start)
			end
		end
		if not duplicate then
			mapped[#mapped + 1] =
				{ start = edit.start + shift, finish = edit.finish + shift, replacement = edit.replacement }
		end
	end
	local result = lines(current)
	for i = #mapped, 1, -1 do
		local edit = mapped[i]
		for _ = edit.start + 1, edit.finish do
			table.remove(result, edit.start + 1)
		end
		for j = #edit.replacement, 1, -1 do
			table.insert(result, edit.start + 1, edit.replacement[j])
		end
	end
	local eol = current:sub(-1) == "\n"
	if (proposed:sub(-1) == "\n") ~= (base:sub(-1) == "\n") then
		eol = proposed:sub(-1) == "\n"
	end
	return table.concat(result, "\n") .. (eol and #result > 0 and "\n" or "")
end

local function update(buf, before, after)
	if before == after then
		return
	end
	local tick = vim.api.nvim_buf_get_changedtick(buf)
	local views = {}
	for _, win in ipairs(vim.fn.win_findbuf(buf)) do
		local cursor = vim.api.nvim_win_get_cursor(win)
		views[#views + 1] = {
			win = win,
			mark = vim.api.nvim_buf_set_extmark(buf, namespace, cursor[1] - 1, cursor[2], { right_gravity = false }),
			view = vim.api.nvim_win_call(win, vim.fn.winsaveview),
		}
	end
	local ok, why = pcall(vim.api.nvim_buf_call, buf, function()
		if vim.api.nvim_buf_get_changedtick(buf) ~= tick or text(buf) ~= before then
			error("buffer changed while entering its context; reread")
		end
		-- Assigning undolevels closes the previous undo block without clearing history.
		vim.cmd("let &l:undolevels = &l:undolevels")
		local edits = changes(before, after)
		for i = #edits, 1, -1 do
			if i < #edits then
				vim.cmd("undojoin")
			end
			local edit = edits[i]
			vim.api.nvim_buf_set_lines(buf, edit.start, edit.finish, false, edit.replacement)
		end
		vim.bo[buf].endofline = after:sub(-1) == "\n"
		vim.bo[buf].modified = true
		vim.cmd("let &l:undolevels = &l:undolevels")
	end)
	for _, saved in ipairs(views) do
		local pos = vim.api.nvim_buf_get_extmark_by_id(buf, namespace, saved.mark, {})
		vim.api.nvim_buf_del_extmark(buf, namespace, saved.mark)
		if #pos > 0 and vim.api.nvim_win_is_valid(saved.win) and vim.api.nvim_win_get_buf(saved.win) == buf then
			saved.view.topline = math.max(1, saved.view.topline + pos[1] + 1 - saved.view.lnum)
			saved.view.lnum, saved.view.col = pos[1] + 1, pos[2]
			vim.api.nvim_win_call(saved.win, function()
				vim.fn.winrestview(saved.view)
			end)
		end
	end
	if not ok then
		error(why)
	end
end

function M.handle(event, context)
	if context.now_ms() >= event.expires_ms then
		return failure("expired", "operation expired")
	end
	local path, why = context.validate_path(event.path)
	if not path then
		return failure("invalid_path", why)
	end
	local buf = context.find_buffer(path)
	local snapshot = snapshots[event.expected_revision]
	if
		event.event == "merge"
		and (not snapshot or snapshot.path ~= path or snapshot.buf ~= buf or snapshot.epoch ~= epochs[buf])
	then
		return failure("stale_revision", "snapshot expired or buffer was replaced; reread and regenerate")
	end
	if not buf then
		local disk, err = context.disk(path)
		if not disk then
			return failure("read_failed", err)
		end
		if disk.content and not supported(disk.content) then
			return failure("unsupported_text", "unsupported disk text")
		end
		buf = context.load(path)
	end
	local valid, reason = context.supported(buf)
	if not valid then
		return failure("unsupported_buffer", reason)
	end
	local current = text(buf)
	if not supported(current) then
		return failure("unsupported_text", "expected Unix UTF-8 text up to 1 MiB")
	end
	if context.now_ms() >= event.expires_ms then
		return failure("expired", "operation expired while loading")
	end
	if event.event == "merge" then
		if not supported(event.content) then
			return failure("unsupported_text", "invalid proposed text")
		end
		local merged = M.merge(snapshot.content, current, event.content)
		if not merged then
			return failure("stale_revision", "overlapping edits; reread and regenerate")
		end
		if not supported(merged) then
			return failure("unsupported_text", "merged buffer exceeds text limits")
		end
		if context.now_ms() >= event.expires_ms then
			return failure("expired", "operation expired while merging")
		end
		local ok, err = pcall(update, buf, current, merged)
		if vim.bo[buf].modified then
			context.claim(path)
		end
		if not ok then
			return failure("outcome_unknown", tostring(err))
		end
		current = text(buf)
	end
	return {
		ok = true,
		path = event.relative_path,
		content = current,
		revision = remember(buf, path, current),
		saved = false,
	}
end

return M
