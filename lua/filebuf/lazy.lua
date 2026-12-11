----------------------------------------------------------------------
-- Lazy directory loading.
--
-- With config.lazy_load the tree is scanned two levels deep, and after
-- that one rule is kept true:
--
--     every directory visible on screen has its children loaded.
--
-- That is what lets a folder show whether it is empty (a fold or no fold)
-- without its subtree having been read.  The rule is enforced from the
-- decoration provider's on_win, which already walks exactly the visible
-- lines and skips closed folds, so no fold event is needed: however a fold
-- was opened (zo, zO, zR, zv, a search, a mouse click, :foldopen), its
-- children are drawn, on_win sees a visible directory that is not loaded,
-- and M.request queues it.  The load runs on the next tick, since a
-- decoration provider may not change the buffer.
--
-- Loading never opens anything: the new folds are closed explicitly unless
-- the persisted open set (filebuf.fold.open_folds) says otherwise.  So zR
-- opens what is loaded and reveals one more level per press, instead of
-- cascading through the whole tree.
--
-- Loads only happen while the buffer is unedited (snap_clean and not
-- modified).  Inserting lines into an edited buffer would either become an
-- undo step the user could undo, or need an undo wipe that destroys their
-- history.  Directories that become visible mid-edit are loaded by the
-- re-render after :w.
----------------------------------------------------------------------
local config = require("filebuf.config")
local prof = require("filebuf.profiler")
local snapshot = require("filebuf.snapshot")
local state = require("filebuf.state")
local buffer = require("filebuf.buffer")

local uv = vim.uv or vim.loop

local M = {}

--- Scan depth on a lazy render: the root's entries and their children.
M.DEPTH = 2

---@return boolean
function M.enabled()
	return config.lazy_load == true
end

--- List one directory in the snapshot's find -printf format (depth 1).
--- libuv rather than a find(1) process: one directory is a single
--- scandir plus an lstat per entry, cheaper than spawning anything.
---@param path string
---@return string
local function list_dir(path)
	local fd = uv.fs_scandir(path)
	if not fd then
		return ""
	end
	local out = {}
	while true do
		local name, t = uv.fs_scandir_next(fd)
		if not name then
			break
		end
		-- A newline would split the row; find(1) output has the same limit.
		if not name:find("\n", 1, true) then
			local st = uv.fs_lstat(path .. "/" .. name)
			t = (st and st.type) or t
			local y = t == "directory" and "d" or (t == "link" and "l" or "f")
			local mt = st and (st.mtime.sec + st.mtime.nsec / 1e9) or 0
			local ct = st and (st.ctime.sec + st.ctime.nsec / 1e9) or 0
			out[#out + 1] = string.format("1\t%s\t%.6f\t%.6f\t%s\n", y, mt, ct, name)
		end
	end
	return table.concat(out)
end

local function make_is_open(open_dirs)
	if type(open_dirs) == "function" then
		return open_dirs
	end
	if type(open_dirs) == "table" and next(open_dirs) ~= nil then
		return function(path)
			return open_dirs[path] == true
		end
	end
	return function()
		return false
	end
end

local function is_visible(snap, row, show_hidden)
	if snapshot.has_flag(snap, row, snapshot.F_DEAD) then
		return false
	end
	if show_hidden then
		return true
	end
	return not (snapshot.has_flag(snap, row, snapshot.F_HIDDEN) or snapshot.has_flag(snap, row, snapshot.F_IGNORED))
end

--- Load `rows` and then everything the visibility rule requires below them:
--- the directory children of each loaded directory the open set keeps open,
--- recursively.  Rows only — the buffer is not touched.
---@param snap        table
---@param rows        number[]  directory rows to start from (0 = root)
---@param open_dirs   table|function|nil
---@param show_hidden boolean
---@param ignore_set  table|nil
---@return number[] newly  rows whose children were loaded by this call
function M.load_closure(snap, rows, open_dirs, show_hidden, ignore_set)
	if not snap.loaded then
		return {}
	end
	prof.start("lazy.load_closure")
	local is_open = make_is_open(open_dirs)
	local newly = {}
	local frontier = rows
	while #frontier > 0 do
		local batch, seen = {}, {}
		for _, r in ipairs(frontier) do
			if not seen[r] and not snapshot.is_loaded(snap, r) then
				seen[r] = true
				local path = r == 0 and snap.root or snapshot.path_of(snap, r)
				batch[#batch + 1] = { r, list_dir(path) }
				newly[#newly + 1] = r
			end
		end
		if #batch > 0 then
			snapshot.append_children(snap, batch, ignore_set)
		end
		if not snap.child_start then
			snapshot.build_index(snap)
		end

		local start, flat = snap.child_start, snap.child_flat
		local nxt = {}
		for _, r in ipairs(frontier) do
			if r == 0 or is_open(snapshot.path_of(snap, r)) then
				for i = start[r], start[r + 1] - 1 do
					local c = flat[i]
					if snapshot.is_dir(snap, c) and is_visible(snap, c, show_hidden) then
						nxt[#nxt + 1] = c
					end
				end
			end
		end
		frontier = nxt
	end
	prof.stop()
	return newly
end

--- Render-time preload: after a two-level scan, load whatever the open set
--- will make visible, so the first render already obeys the rule.
---@param snap        table
---@param open_dirs   table|function|nil
---@param show_hidden boolean
---@param ignore_set  table|nil
function M.preload(snap, open_dirs, show_hidden, ignore_set)
	M.load_closure(snap, { 0 }, open_dirs, show_hidden, ignore_set)
end

--- Whether `buf` can take a lazy load right now.
local function loadable(buf, st)
	return st
		and st.snap
		and st.snap.loaded
		and st.snap.view
		and st.snap.row_of
		and st.snap_clean
		and not st.rendering
		and st.mode ~= "find"
		and vim.api.nvim_buf_is_valid(buf)
		and not vim.bo[buf].modified
end

--- Set the fold state of freshly loaded directories in the current window:
--- closed, unless the open set has them open.  Inner folds are closed
--- first, so each :foldclose hits the directory's own fold; opening then
--- goes outer first, and only where the parent is already open.
local function settle_folds(snap, dir_lnums, is_open)
	for i = #dir_lnums, 1, -1 do
		local l = dir_lnums[i]
		if vim.fn.foldclosed(l) == -1 then
			vim.cmd(string.format("silent! %dfoldclose", l))
		end
	end
	for _, l in ipairs(dir_lnums) do
		if vim.fn.foldclosed(l) == l and is_open(snapshot.path_of(snap, snap.view[l])) then
			vim.cmd(string.format("silent! %dfoldopen", l))
		end
	end
end

--- Load the children of `rows` (and the closure below them) and insert the
--- new lines into the buffer.  Synchronous.
---
--- The insert is incremental: a directory that was just loaded had no child
--- lines, so its subtree lands as one contiguous block straight after it,
--- and every other line keeps its place, its fold state and the cursor.
--- If the buffer does not line up with the old projection (it should, but
--- this is checked rather than assumed) the whole buffer is rewritten and
--- folds are restored from the open set instead.
---@param buf  number
---@param rows number[]
---@return boolean changed
function M.load_into_buffer(buf, rows)
	local st = state.get(buf)
	if not loadable(buf, st) then
		return false
	end
	local snap = st.snap
	local old_row_of = snap.row_of
	local old_count = #snap.view
	local fold = require("filebuf.fold")
	local open_dirs = fold.open_folds[st.root]

	local newly = M.load_closure(snap, rows, open_dirs, st.show_hidden, st.ignore_set)
	if #newly == 0 then
		return false
	end
	prof.start("lazy.load_into_buffer")

	snapshot.project(snap, snap.sorted_by or config.sort_method, st.show_hidden)
	local lines = snapshot.lines(snap)
	local view, row_of, indent = snap.view, snap.row_of, snap.indent

	-- Blocks, in new line numbers: { anchor_lnum, last_lnum }.
	local blocks = {}
	for _, r in ipairs(newly) do
		local L = old_row_of[r] and row_of[r]
		if L then
			local e = L
			while view[e + 1] and indent[view[e + 1]] > indent[r] do
				e = e + 1
			end
			if e > L then
				blocks[#blocks + 1] = { L, e, old_row_of[r] }
			end
		end
	end
	table.sort(blocks, function(a, b)
		return a[1] < b[1]
	end)

	-- Check the buffer against the plan before touching it: each anchor must
	-- sit at its old line with the expected text, shifted by exactly the
	-- blocks before it, and the sizes must add up.
	local aligned = vim.api.nvim_buf_line_count(buf) == old_count
	local shift = 0
	for _, b in ipairs(blocks) do
		if not aligned then
			break
		end
		local L, e, old_l = b[1], b[2], b[3]
		if L - shift ~= old_l then
			aligned = false
		else
			local cur = vim.api.nvim_buf_get_lines(buf, old_l - 1, old_l, false)[1]
			aligned = cur == lines[L]
		end
		shift = shift + (e - L)
	end
	aligned = aligned and old_count + shift == #lines

	local wins = vim.fn.win_findbuf(buf)
	if not aligned then
		-- Record the live fold state while the old lines are still there.
		-- The rows already describe the new tree, so the walk must read the
		-- buffer text instead of the snapshot.
		st.snap_clean = false
		st._by_path_dirty = true
		if wins[1] then
			vim.api.nvim_win_call(wins[1], function()
				fold.capture_fold_state(buf)
			end)
		end
		open_dirs = fold.open_folds[st.root]
	end

	st.rendering = true
	st.snap_clean = false
	buffer.without_undo(buf, function()
		if aligned then
			for _, b in ipairs(blocks) do
				local L, e = b[1], b[2]
				vim.api.nvim_buf_set_lines(buf, L, L, false, vim.list_slice(lines, L + 1, e))
			end
		else
			vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
		end
	end)
	buffer.clear_undo(buf)
	st.rendering = false
	vim.bo[buf].modified = false
	st.snap_clean = true
	st._by_path_dirty = true
	st.dirty_lo, st.dirty_hi = nil, nil

	if aligned then
		-- Every directory line inside the blocks is new, and so is the fold of
		-- each anchor.
		local dir_lnums = {}
		for _, b in ipairs(blocks) do
			for l = b[1], b[2] do
				local r = view[l]
				local nr = view[l + 1]
				if snapshot.is_dir(snap, r) and nr and indent[nr] > indent[r] then
					dir_lnums[#dir_lnums + 1] = l
				end
			end
		end
		local is_open = make_is_open(open_dirs)
		for _, win in ipairs(wins) do
			vim.api.nvim_win_call(win, function()
				settle_folds(snap, dir_lnums, is_open)
			end)
		end
	else
		for _, win in ipairs(wins) do
			vim.api.nvim_win_call(win, function()
				local view_save = vim.fn.winsaveview()
				fold.restore_folds(buf, open_dirs)
				vim.fn.winrestview(view_save)
			end)
		end
	end

	prof.stop()
	return true
end

-- Directories queued by on_win, per buffer, flushed on the next tick.
local pending = {}

--- Queue a visible, unloaded directory row.  Called from the decoration
--- provider, which must not modify the buffer itself.
---@param buf number
---@param row number
function M.request(buf, row)
	local p = pending[buf]
	if not p then
		p = {}
		pending[buf] = p
		vim.schedule(function()
			local set = pending[buf]
			pending[buf] = nil
			if not set then
				return
			end
			local rows = {}
			for r in pairs(set) do
				rows[#rows + 1] = r
			end
			M.load_into_buffer(buf, rows)
		end)
	end
	p[row] = true
end

--- Load the ancestor chain of `path` into the buffer, so that every
--- ancestor directory has a line.  Used by reveal.
---@param buf  number
---@param path string
function M.ensure_path(buf, path)
	local st = state.get(buf)
	if not loadable(buf, st) then
		return
	end
	local snap = st.snap
	local rel = path:sub(#st.root + 2)
	local prefix = st.root
	for component in rel:gmatch("([^/]+)/") do
		prefix = prefix .. "/" .. component
		local row = snapshot.row_of_path(snap, prefix)
		if not row then
			return
		end
		if not snapshot.is_loaded(snap, row) then
			M.load_into_buffer(buf, { row })
			if not loadable(buf, st) then
				return
			end
		end
	end
	-- The target itself becomes visible too, so a directory target gets its
	-- children like any other visible directory.
	local row = snapshot.row_of_path(snap, path)
	if row and snapshot.is_dir(snap, row) and not snapshot.is_loaded(snap, row) then
		M.load_into_buffer(buf, { row })
	end
end

return M
