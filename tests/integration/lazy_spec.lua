----------------------------------------------------------------------
-- Integration tests — lazy directory loading (config.lazy_load).
--
-- The tree is scanned two levels deep; after that, every directory that is
-- visible on screen gets its children loaded, triggered from the
-- decoration provider on redraw.  These tests drive that real path: change
-- folds, :redraw!, let the scheduled load run, then assert on the buffer.
----------------------------------------------------------------------
local helpers = require("tests.helpers")
local config = require("filebuf.config")

describe("lazy loading", function()
	local tmpdir
	local buf

	before_each(function()
		tmpdir = helpers.create_temp_dir()
		config.lazy_load = true
		config.save_confirmation = false
		require("filebuf.fold").open_folds = {}
		helpers.populate_dir(tmpdir, {
			["a"] = {},
			["a/b"] = {},
			["a/b/c"] = {},
			["a/b/c/f.txt"] = "",
			["a/b/g.txt"] = "",
			["a/e"] = {},
			["a/h.txt"] = "",
			["z"] = {},
		})
	end)

	after_each(function()
		helpers.close_filebuf(buf)
		helpers.cleanup_dir(tmpdir)
		config.save_confirmation = true
	end)

	--- Redraw, then run the load the decoration provider scheduled.
	local function settle()
		vim.cmd("redraw!")
		vim.wait(20, function()
			return false
		end)
	end

	local function lnum(path)
		local e = helpers.entry_for(buf, tmpdir .. "/" .. path)
		return e and e.lnum
	end

	local function fold_at(path, cmd)
		vim.api.nvim_win_set_cursor(0, { lnum(path), 0 })
		vim.cmd("silent! normal! " .. cmd)
		settle()
	end

	it("scans two levels up front", function()
		buf = helpers.open_filebuf(tmpdir)
		settle()
		assert.is_not_nil(lnum("a/b"))
		assert.is_not_nil(lnum("a/h.txt"))
		-- b is inside a's closed fold, so it is not visible and not loaded.
		assert.is_nil(lnum("a/b/g.txt"))
	end)

	it("loads the subfolders of a folder when its fold opens", function()
		buf = helpers.open_filebuf(tmpdir)
		settle()
		fold_at("a", "zo")
		assert.is_not_nil(lnum("a/b/c"))
		assert.is_not_nil(lnum("a/b/g.txt"))
		-- One level only: c is not visible yet.
		assert.is_nil(lnum("a/b/c/f.txt"))
		-- The newly loaded folder is closed, the empty one has no fold.
		assert.equals(lnum("a/b"), vim.fn.foldclosed(lnum("a/b")))
		assert.equals(-1, vim.fn.foldclosed(lnum("a/e")))
		assert.equals(0, vim.fn.foldlevel(lnum("a/e")) - 1)
	end)

	it("leaves the buffer unmodified with no undo history", function()
		buf = helpers.open_filebuf(tmpdir)
		settle()
		fold_at("a", "zo")
		assert.is_not_nil(lnum("a/b/g.txt"))
		assert.is_false(vim.bo[buf].modified)
		assert.equals(0, vim.fn.undotree().seq_last)
		assert.is_true(helpers.state(buf).snap_clean)
	end)

	it("zR reveals one more level per press", function()
		buf = helpers.open_filebuf(tmpdir)
		settle()
		vim.cmd("silent! normal! zR")
		settle()
		assert.is_not_nil(lnum("a/b/c"))
		assert.is_nil(lnum("a/b/c/f.txt"))
		vim.cmd("silent! normal! zR")
		settle()
		assert.is_not_nil(lnum("a/b/c/f.txt"))
	end)

	it("does not load while the buffer has unsaved edits", function()
		buf = helpers.open_filebuf(tmpdir)
		settle()
		vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "new.txt" })
		local before = helpers.get_buffer_lines(buf)
		vim.api.nvim_win_set_cursor(0, { 1, 0 })
		vim.cmd("silent! normal! zo")
		settle()
		assert.same(before, helpers.get_buffer_lines(buf))
		-- The save re-renders, and the now-visible folder loads.
		helpers.save_buffer(buf)
		settle()
		assert.is_not_nil(lnum("a/b/g.txt"))
	end)

	it("restores deep open folds on reopen without waiting for redraws", function()
		buf = helpers.open_filebuf(tmpdir)
		settle()
		fold_at("a", "zo")
		fold_at("a/b", "zo")
		fold_at("a/b/c", "zo")
		assert.is_not_nil(lnum("a/b/c/f.txt"))
		-- Not helpers.close_filebuf: that also wipes the saved fold state.
		vim.api.nvim_buf_delete(buf, { force = true })

		buf = helpers.open_filebuf(tmpdir)
		-- No settle(): the render itself preloads what the open set shows.
		assert.is_not_nil(lnum("a/b/c/f.txt"))
		assert.equals(-1, vim.fn.foldclosed(lnum("a/b/c/f.txt")))
	end)

	it("does not duplicate a file saved into a folder that was not loaded", function()
		buf = helpers.open_filebuf(tmpdir)
		settle()
		-- z is loaded (empty); a/e is not visible.  Create a/e/new.txt by
		-- typing it under e while a is closed in the buffer text.
		local e = lnum("a/e")
		local indent = require("filebuf.line").indent_str(2)
		vim.api.nvim_buf_set_lines(buf, e, e, false, { indent .. "new.txt" })
		helpers.save_buffer(buf)
		assert.is_not_nil(helpers.fs_stat(tmpdir .. "/a/e/new.txt"))
		fold_at("a", "zo")
		fold_at("a/e", "zo")
		local count = 0
		for _, ent in ipairs(helpers.display_entries(buf)) do
			if ent.path == tmpdir .. "/a/e/new.txt" then
				count = count + 1
			end
		end
		assert.equals(1, count)
	end)

	it("reveal loads the ancestor chain of a deep path", function()
		buf = helpers.open_filebuf(tmpdir)
		local entry = require("filebuf.fold").reveal_path(buf, tmpdir .. "/a/b/c/f.txt")
		assert.is_not_nil(entry)
		assert.equals(-1, vim.fn.foldclosed(entry.lnum))
	end)

	it("full-depth mode still scans everything when lazy_load is off", function()
		config.lazy_load = false
		buf = helpers.open_filebuf(tmpdir)
		vim.wait(2000, function()
			return lnum("a/b/c/f.txt") ~= nil
		end)
		config.lazy_load = true
		assert.is_not_nil(lnum("a/b/c/f.txt"))
	end)
end)
