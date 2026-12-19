local async = require("diffview.async")
local config = require("diffview.config")
local test_utils = require("diffview.tests.helpers")
local EventEmitter = require("diffview.events").EventEmitter

local CDiffView = require("diffview.api.views.diff.diff_view").CDiffView
local Rev = require("diffview.api.views.diff.diff_view").Rev
local RevType = require("diffview.api.views.diff.diff_view").RevType

local eq = test_utils.eq
local run = test_utils.run
local make_repo = test_utils.make_repo
local cleanup_repo = test_utils.cleanup_repo
local close_view = test_utils.close_view

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

local function make_files()
  return { working = {}, staged = {}, conflicting = {} }
end

-- ---------------------------------------------------------------------------
-- Tests
-- ---------------------------------------------------------------------------

describe("diffview.scene.views.diff.DiffView", function()
  local orig_emitter, original_config

  before_each(function()
    orig_emitter = DiffviewGlobal.emitter
    DiffviewGlobal.emitter = EventEmitter()
    original_config = vim.deepcopy(config.get_config())
    -- Disable icons so render does not require nvim-web-devicons.
    config.get_config().use_icons = false
  end)

  after_each(function()
    DiffviewGlobal.emitter = orig_emitter
    config.setup(original_config)
  end)

  describe("update_files", function()
    it("refreshes on explicit reopen without overwriting local edits", test_utils.async_test(function()
      local repo = test_utils.init_repo()
      local other_tab = vim.api.nvim_get_current_tabpage()
      local view, buf
      local ok, err = pcall(function()
        config.get_config().watch_index = false
        test_utils.write(repo, "a.txt", { "base" })
        test_utils.commit(repo, "base")
        buf = vim.fn.bufadd(repo .. "/a.txt")
        vim.fn.bufload(buf)
        local function content()
          return vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]
        end
        local function open()
          require("diffview").open({ "-C" .. repo })
          return require("diffview.lib").get_current_view()
        end

        test_utils.write(repo, "a.txt", { "first change" })
        view = open()
        assert.is_true(vim.wait(3000, function()
          return view.initialized and content() == "first change"
        end))

        vim.api.nvim_set_current_tabpage(other_tab)
        test_utils.write(repo, "a.txt", { "second external change" })
        test_utils.write(repo, "b.txt", { "new file" })
        run({ "git", "add", "b.txt" }, repo)
        assert.is_true(open() == view)
        assert.is_true(vim.wait(3000, function()
          return #view.files.staged == 1 and content() == "second external change"
        end))

        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "unsaved" })
        test_utils.write(repo, "a.txt", { "third change" })
        run({ "git", "reset", "--", "b.txt" }, repo)
        assert.is_true(open() == view)
        assert.is_true(vim.wait(3000, function()
          return #view.files.staged == 0
        end))
        eq("unsaved", content())
      end)
      close_view(view)
      if buf and vim.api.nvim_buf_is_valid(buf) then
        vim.api.nvim_buf_delete(buf, { force = true })
      end
      cleanup_repo(repo)
      if not ok then
        error(err)
      end
    end))

    it("keeps individual folds when returning to the diff tab", test_utils.async_test(function()
      local repo = test_utils.init_repo()
      local other_tab = vim.api.nvim_get_current_tabpage()
      local view
      local ok, err = pcall(function()
        config.get_config().watch_index = false
        local lines = test_utils.body("line", 120)
        test_utils.write(repo, "a.txt", lines)
        test_utils.commit(repo, "base")
        lines[60] = "changed"
        test_utils.write(repo, "a.txt", lines)

        require("diffview").open({ "-C" .. repo })
        view = require("diffview.lib").get_current_view()
        assert.is_true(vim.wait(3000, function()
          local opening = view:set_file_in_flight()
          return view.initialized and view.cur_entry and (not opening or opening:is_done())
        end))
        local win = view.cur_layout.b.id
        local next_file_map
        vim.api.nvim_win_call(win, function()
          next_file_map = vim.fn.maparg("<Tab>", "n", false, true)
          eq(1, next_file_map.buffer)
          vim.cmd("diffupdate")
          vim.cmd("normal! zMggzo")
          eq(-1, vim.fn.foldclosed(1))
          assert.is_true(vim.fn.foldclosed(120) > 0)
        end)

        vim.api.nvim_set_current_tabpage(other_tab)
        test_utils.write(repo, "b.txt", { "new staged file" })
        run({ "git", "add", "b.txt" }, repo)
        local generation = view._refresh_generation
        vim.api.nvim_set_current_tabpage(view.tabpage)
        vim.api.nvim_exec_autocmds("FocusGained", {})
        vim.wait(200)
        eq(generation, view._refresh_generation)
        eq(0, #view.files.staged)
        view.panel:focus()
        vim.api.nvim_feedkeys("r", "mx", false)
        assert.is_true(vim.wait(3000, function()
          local opening = view:set_file_in_flight()
          return #view.files.staged == 1 and (not opening or opening:is_done())
        end))
        eq("b.txt", view.files.staged[1].path)
        vim.api.nvim_win_call(win, function()
          eq(next_file_map.callback, vim.fn.maparg("<Tab>", "n", false, true).callback)
          eq(-1, vim.fn.foldclosed(1))
          assert.is_true(vim.fn.foldclosed(120) > 0)
        end)
      end)
      close_view(view)
      cleanup_repo(repo)
      if not ok then
        error(err)
      end
    end))

    it("updates inline hunks when the hidden index side changed in another tab", test_utils.async_test(function()
      local repo = test_utils.init_repo()
      local other_tab = vim.api.nvim_get_current_tabpage()
      local view
      local ok, err = pcall(function()
        config.get_config().watch_index = false
        config.get_config().view.inline.fold_unchanged = true
        local lines = test_utils.body("line", 120)
        test_utils.write(repo, "a.txt", lines)
        test_utils.commit(repo, "base")
        lines[60] = "changed"
        test_utils.write(repo, "a.txt", lines)
        require("diffview").open({ "-C" .. repo })
        view = require("diffview.lib").get_current_view()
        assert.is_true(vim.wait(3000, function()
          return view.cur_entry and view.cur_entry.opened
        end))

        -- Converting from a split leaves a loaded index buffer on the hidden side.
        require("diffview.actions").set_layout("diff1_inline")()
        assert.is_true(vim.wait(3000, function()
          return view.cur_layout.name == "diff1_inline"
        end))
        local win = view.cur_layout.b
        local function hunks()
          return require("diffview.scene.inline_diff").get_hunks(win.file.bufnr)
        end
        eq({ { 60, 1, 60, 1 } }, hunks())
        vim.api.nvim_win_call(win.id, function()
          vim.cmd("normal! zMggzo")
        end)
        vim.api.nvim_set_current_tabpage(other_tab)
        local staged = test_utils.body("line", 120)
        staged[80] = "index only"
        test_utils.write(repo, "a.txt", staged)
        run({ "git", "add", "a.txt" }, repo)
        test_utils.write(repo, "a.txt", lines)
        vim.api.nvim_set_current_tabpage(view.tabpage)
        eq(1, #hunks())
        require("diffview").emit("refresh_files")
        assert.is_true(vim.wait(3000, function()
          return #view.files.staged == 1 and #(hunks() or {}) == 2
        end))
        eq({ { 60, 1, 60, 1 }, { 80, 1, 80, 1 } }, hunks())
        vim.api.nvim_win_call(win.id, function()
          eq(-1, vim.fn.foldclosed(1))
          assert.is_true(vim.fn.foldclosed(120) > 0)
        end)
      end)
      close_view(view)
      cleanup_repo(repo)
      if not ok then
        error(err)
      end
    end))

    it("refreshes each filtered view against its own last index snapshot", function()
      local repo = test_utils.init_repo()
      local a, b
      local function open(path)
        require("diffview").open({ "-C" .. repo, "--", repo .. "/" .. path })
        local view = require("diffview.lib").get_current_view()
        assert.is_true(vim.wait(3000, function()
          return view.cur_entry and view.cur_entry.opened
        end))
        return view
      end
      local ok, err = pcall(function()
        for _, path in ipairs({ "a.txt", "b.txt" }) do
          test_utils.write(repo, path, { "base" })
        end
        test_utils.commit(repo, "base")
        for _, path in ipairs({ "a.txt", "b.txt" }) do
          test_utils.write(repo, path, { "working" })
        end
        a = open("a.txt")
        b = open("b.txt")

        run({ "git", "add", "a.txt" }, repo)
        test_utils.write(repo, "a.txt", { "another edit" })
        b.emitter:emit("stage_all")
        assert.is_true(vim.wait(3000, function()
          return b.cur_entry and b.cur_entry.kind == "staged" and b.cur_entry.opened
        end))
        eq(true, a.update_needed)
        vim.api.nvim_set_current_tabpage(a.tabpage)
        assert.is_true(vim.wait(3000, function()
          return not a.update_needed
        end))
        local buf = a.cur_layout.a.file.bufnr
        eq({ "working" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      end)
      close_view(b)
      close_view(a)
      cleanup_repo(repo)
      if not ok then
        error(err)
      end
    end)

    it("finishes an interrupted file open on tab return", test_utils.async_test(function()
      local repo = test_utils.init_repo()
      local other_tab = vim.api.nvim_get_current_tabpage()
      local view
      local ok, err = pcall(function()
        config.get_config().watch_index = false
        for _, path in ipairs({ "a.txt", "b.txt" }) do
          test_utils.write(repo, path, { "base" })
        end
        test_utils.commit(repo, "base")
        for _, path in ipairs({ "a.txt", "b.txt" }) do
          test_utils.write(repo, path, { "changed" })
        end
        require("diffview").open({ "-C" .. repo })
        view = require("diffview.lib").get_current_view()
        assert.is_true(vim.wait(3000, function()
          return view.cur_entry and view.cur_entry.opened
        end))

        local next_file = view.files.working[2]
        local use_entry = view.use_entry
        view.use_entry = async.void(function(self, ...)
          async.await(use_entry(self, ...))
          self.use_entry = use_entry
          vim.api.nvim_set_current_tabpage(other_tab)
        end)
        async.await(view:set_file(next_file))
        eq(other_tab, vim.api.nvim_get_current_tabpage())
        eq(false, next_file.opened)
        vim.api.nvim_set_current_tabpage(view.tabpage)
        assert.is_true(vim.wait(3000, function()
          return next_file.opened
        end))
        eq(next_file, view.cur_entry)
      end)
      close_view(view)
      cleanup_repo(repo)
      if not ok then
        error(err)
      end
    end))

    it("updates the displayed index without swapping buffers", test_utils.async_test(function()
      local repo = test_utils.init_repo()
      local view
      local ok, err = pcall(function()
        config.get_config().watch_index = false
        local lines = test_utils.body("line", 100)
        test_utils.write(repo, "a.txt", lines)
        test_utils.commit(repo, "base")
        lines[90] = "unstaged"
        test_utils.write(repo, "a.txt", lines)

        view = assert(require("diffview.lib").diffview_open({ "-C" .. repo }))
        view:open()
        assert.is_true(vim.wait(3000, function()
          return view.initialized and view.cur_entry and not view:set_file_in_flight()
        end))
        local left, right = view.cur_layout.a, view.cur_layout.b
        local buf = left.file.bufnr
        local left_buf_leaves = 0
        vim.api.nvim_create_autocmd("BufWinLeave", {
          buffer = buf,
          callback = function()
            left_buf_leaves = left_buf_leaves + 1
          end,
        })

        for _, key in ipairs({ "zr", "zm" }) do
          vim.api.nvim_win_call(right.id, function()
            vim.cmd("normal! " .. key)
          end)
          -- Update the index but keep a working-tree hunk for the same file.
          local staged = test_utils.body("line", 100)
          staged[20] = key
          test_utils.write(repo, "a.txt", staged)
          run({ "git", "add", "a.txt" }, repo)
          staged[90] = "unstaged"
          test_utils.write(repo, "a.txt", staged)
          local done = false
          view:update_files(function()
            done = true
          end)
          assert.is_true(vim.wait(3000, function()
            return done and not view:set_file_in_flight()
          end))
          eq(key, vim.api.nvim_buf_get_lines(buf, 19, 20, false)[1])
          eq(buf, vim.api.nvim_win_get_buf(left.id))
          eq(0, left_buf_leaves)
          eq(false, vim.bo[buf].modified)
          eq(key == "zr" and 1 or 0, vim.wo[left.id].foldlevel)
        end
      end)
      close_view(view)
      cleanup_repo(repo)
      if not ok then
        error(err)
      end
    end))

    for _, paths in ipairs({ { "a.txt" }, { "a.txt", "b.txt" } }) do
      it(
        "switches directly after staging the last hunk with " .. #paths .. " working entries",
        test_utils.async_test(function()
          config.get_config().watch_index = false
          local repo = test_utils.init_repo()
          local view, autocmd
          local ok, err = pcall(function()
            for _, path in ipairs(paths) do
              test_utils.write(repo, path, { "base " .. path })
            end
            test_utils.commit(repo, "base")
            for _, path in ipairs(paths) do
              test_utils.write(repo, path, { "edited " .. path })
            end

            view = assert(require("diffview.lib").diffview_open({ "-C" .. repo }))
            view:open()
            assert.is_true(vim.wait(3000, function()
              return view.initialized and view.cur_entry and not view:set_file_in_flight()
            end))
            eq("a.txt", view.cur_entry.path)
            local left, right = view.cur_layout.a.id, view.cur_layout.b.id
            local outgoing = vim.api.nvim_win_get_buf(left)
            vim.api.nvim_create_autocmd("BufFilePost", {
              buffer = outgoing,
              callback = function()
                error("external rename hook must not interrupt the index handoff")
              end,
            })
            local blanks = 0
            autocmd = vim.api.nvim_create_autocmd("BufWinEnter", {
              pattern = "diffview://null",
              callback = function()
                local win = vim.api.nvim_get_current_win()
                if win == left or win == right then
                  blanks = blanks + 1
                end
              end,
            })
            run({ "git", "add", "a.txt" }, repo)
            view:update_files()
            assert.is_true(vim.wait(3000, function()
              return #view.files.working == #paths - 1 and not view:set_file_in_flight()
            end))
            local next_path = paths[2] or "a.txt"
            eq(next_path, view.cur_entry.path)
            eq(paths[2] and "working" or "staged", view.cur_entry.kind)
            local a = vim.api.nvim_win_get_buf(left)
            local b = vim.api.nvim_win_get_buf(right)
            eq({ "base " .. next_path }, vim.api.nvim_buf_get_lines(a, 0, -1, false))
            eq({ "edited " .. next_path }, vim.api.nvim_buf_get_lines(b, 0, -1, false))
            eq(false, vim.api.nvim_buf_is_valid(outgoing))
            eq(0, blanks)
          end)
          if autocmd then
            vim.api.nvim_del_autocmd(autocmd)
          end
          close_view(view)
          cleanup_repo(repo)
          if not ok then
            error(err)
          end
        end)
      )
    end

    describe("refreshing a partially staged file", function()
      local repo, view
      before_each(test_utils.async_test(function()
        config.get_config().watch_index = false
        repo = make_repo()
        test_utils.write(repo, "init.txt", { "staged" })
        run({ "git", "add", "init.txt" }, repo)
        test_utils.write(repo, "init.txt", { "working" })
        view = assert(require("diffview.lib").diffview_open({ "-C" .. repo }))
        view:open()
        assert.is_true(vim.wait(3000, function()
          return view.initialized and view.cur_entry and not view:set_file_in_flight()
        end))
      end))
      after_each(test_utils.async_test(function()
        close_view(view)
        cleanup_repo(repo)
      end))

      it("refocuses the current entry when the panel cursor is on its staged counterpart", function()
        local panel = view.panel
        local current = view.cur_entry
        local generation = view._refresh_generation
        panel:focus()
        panel:highlight_file(view.files.staged[1])
        assert.is_true(panel:get_item_at_cursor() == view.files.staged[1])
        vim.api.nvim_set_current_win(view.cur_layout.b.id)

        view.emitter:emit("focus_files")

        eq(panel.winid, vim.api.nvim_get_current_win())
        assert.is_true(panel:get_item_at_cursor() == current)
        eq(generation, view._refresh_generation)
      end)

      it("preserves an edited index pane when external staging removes the working entry", function()
        local buf = view.cur_layout.a.file.bufnr
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "my edit" })
        run({ "git", "add", "init.txt" }, repo)
        local done = false
        view:update_files(function()
          done = true
        end)
        assert.is_true(vim.wait(3000, function() return done end))
        eq(true, vim.api.nvim_buf_is_valid(buf))
        eq(true, vim.bo[buf].modified)
        eq({ "my edit" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
        eq("working", view.cur_entry.kind)
        view:update_files({ force = true })
        assert.is_true(vim.wait(3000, function()
          return view.cur_entry and view.cur_entry.kind == "staged" and view.cur_entry.opened
        end))
      end)

      it("rejects a stale stage write and preserves the user's buffer", function()
        local win = view.cur_layout.a
        vim.api.nvim_buf_set_lines(win.file.bufnr, 0, -1, false, { "my stage edit" })
        test_utils.write(repo, "init.txt", { "externally staged" })
        run({ "git", "add", "init.txt" }, repo)
        test_utils.write(repo, "init.txt", { "working" })

        local ok, err = pcall(vim.api.nvim_win_call, win.id, function()
          vim.cmd("write")
        end)
        eq(false, ok)
        assert.is_truthy(tostring(err):find("The Git index changed", 1, true))
        eq("externally staged", run({ "git", "show", ":init.txt" }, repo))
        eq({ "my stage edit" }, vim.api.nvim_buf_get_lines(win.file.bufnr, 0, -1, false))
        eq(true, vim.bo[win.file.bufnr].modified)
        view:update_files({ force = true })
        assert.is_true(vim.wait(3000, function()
          return win:is_file_open()
            and vim.api.nvim_buf_get_lines(win.file.bufnr, 0, 1, false)[1] == "externally staged"
        end))
      end)

      it("checks the displayed blob again inside the Git index write", function()
        local win = view.cur_layout.a
        vim.api.nvim_buf_set_lines(win.file.bufnr, 0, -1, false, { "my edit" })
        local exec = view.adapter.exec_sync
        view.adapter.exec_sync = function(self, args, ...)
          if args[1] == "apply" then
            test_utils.write(repo, "init.txt", { "concurrent change" })
            run({ "git", "add", "init.txt" }, repo)
          end
          return exec(self, args, ...)
        end
        local ok = pcall(vim.api.nvim_win_call, win.id, function()
          vim.cmd("write")
        end)
        eq(false, ok)
        eq("concurrent change", run({ "git", "show", ":init.txt" }, repo))
        eq(true, vim.bo[win.file.bufnr].modified)
        eq({ "my edit" }, vim.api.nvim_buf_get_lines(win.file.bufnr, 0, -1, false))
      end)

      it("refreshes and writes a shared index buffer with the indexed line endings", function()
        local second
        local ok, err = pcall(function()
          local buf = view.cur_layout.a.file.bufnr
          run({ "git", "config", "core.autocrlf", "false" }, repo)
          vim.fn.writefile({ "first\r", "second" }, repo .. "/init.txt", "b")
          run({ "git", "add", "init.txt" }, repo)
          test_utils.write(repo, "init.txt", { "working" })

          require("diffview").open({ "-C" .. repo, "--", repo .. "/init.txt" })
          second = require("diffview.lib").get_current_view()
          assert.is_true(vim.wait(3000, function()
            return second.cur_entry and second.cur_entry.opened
          end))
          assert.are_not.equal(view, second)
          local win = second.cur_layout.a
          eq(buf, win.file.bufnr)
          eq({ "first", "second" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
          eq("dos", vim.bo[buf].fileformat)
          eq(false, vim.bo[buf].endofline)
          vim.api.nvim_win_call(win.id, function()
            vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "edited" })
            vim.cmd("write")
          end)
          local blob = vim.system({ "git", "show", ":init.txt" }, { cwd = repo }):wait()
          eq(0, blob.code)
          eq("edited\r\nsecond", blob.stdout)
          assert.is_true(vim.wait(3000, function() return not second.update_needed end))
        end)
        close_view(second)
        if not ok then
          error(err)
        end
        assert.is_true(vim.wait(3000, function() return not view.update_needed end))
      end)

      it("clears the diff when the only successor is hidden", function()
        view.panel:select_file(view.files.staged[1])
        view.emitter:emit("toggle_hide_selected")
        eq(1, #view.panel:ordered_file_list())
        run({ "git", "add", "init.txt" }, repo)
        view:update_files()
        assert.is_true(vim.wait(3000, function()
          return view.nulled and #view.panel:ordered_file_list() == 0
        end))
        eq(nil, view.cur_entry)
        eq(true, view.cur_layout.a:is_nulled())
        eq(true, view.cur_layout.b:is_nulled())

        view.emitter:emit("toggle_hide_selected")
        assert.is_true(vim.wait(3000, function()
          return view.cur_entry and not view:set_file_in_flight()
        end))
        eq("staged", view.cur_entry.kind)
      end)

      it("discards an older file list when two index refreshes overlap", function()
        local resume_read
        local read = view.adapter.refresh_index_buffer
        view.adapter.refresh_index_buffer = async.wrap(function(_, _, callback)
          resume_read = callback
        end)
        test_utils.write(repo, "init.txt", { "intermediate" })
        run({ "git", "add", "init.txt" }, repo)
        test_utils.write(repo, "init.txt", { "final" })
        local cancelled
        view:update_files(function(err)
          cancelled = err ~= nil
        end)
        assert.is_true(vim.wait(3000, function()
          return resume_read ~= nil
        end))
        view.adapter.refresh_index_buffer = read
        run({ "git", "add", "init.txt" }, repo)
        local done = false
        view:update_files(function()
          done = true
        end)
        assert.is_true(vim.wait(3000, function()
          return done and not view:set_file_in_flight()
        end))
        resume_read()
        assert.is_true(vim.wait(3000, function()
          return cancelled ~= nil
        end))
        eq(true, cancelled)
        eq(0, #view.files.working)
        eq("staged", view.cur_entry.kind)
      end)
    end)

    it("keeps the fold level when a refresh reopens the same file", test_utils.async_test(function()
      local repo = test_utils.init_repo()
      local view
      local ok, err = pcall(function()
        config.get_config().watch_index = false
        local lines = test_utils.body("line", 100)
        for _, path in ipairs({ "a.txt", "b.txt" }) do
          test_utils.write(repo, path, lines)
        end
        test_utils.commit(repo, "base")
        lines[50] = "changed"
        for _, path in ipairs({ "a.txt", "b.txt" }) do
          test_utils.write(repo, path, lines)
        end

        view = assert(require("diffview.lib").diffview_open({ "-C" .. repo }))
        view:open()
        assert.is_true(vim.wait(3000, function()
          return view.initialized and view.cur_entry and not view:set_file_in_flight()
        end))

        -- Exercise both levels against a configured default distinct from either.
        config.get_config().view.foldlevel = 2
        for _, key in ipairs({ "zr", "zm" }) do
          vim.api.nvim_win_call(view.cur_layout:get_main_win().id, function()
            vim.cmd("normal! " .. key)
          end)
          local entry = view.cur_entry
          view:update_files({ force = true })
          assert.is_true(vim.wait(3000, function()
            return view.cur_entry ~= entry and not view:set_file_in_flight()
          end))
          for _, win in ipairs(view.cur_layout.windows) do
            eq(key == "zr" and 1 or 0, vim.wo[win.id].foldlevel)
          end
        end

        require("diffview.async").await(view:set_file(view.files.working[2]))
        for _, win in ipairs(view.cur_layout.windows) do
          eq(2, vim.wo[win.id].foldlevel)
        end
      end)
      close_view(view)
      cleanup_repo(repo)
      if not ok then
        error(err)
      end
    end))

    -- Regression: cached/staged views (right = STAGE) used to skip the
    -- HEAD-tracking refresh, so committing while such a view stayed open
    -- left `self.left` pinned to the stale HEAD and the file diff was
    -- computed against the wrong base.
    it(
      "refreshes left when track_head is set and HEAD moves, even when right is STAGE",
      test_utils.async_test(function()
        local repo = make_repo()
        local view

        local ok, err = pcall(function()
          local initial_head = run({ "git", "rev-parse", "HEAD" }, repo)

          view = CDiffView({
            git_root = repo,
            -- Mirror what `parse_revs(nil, {cached=true})` produces for Git:
            -- left = head_rev() with track_head=true, right = STAGE 0.
            left = Rev(RevType.COMMIT, initial_head, true),
            right = Rev(RevType.STAGE, 0),
            files = make_files(),
            update_files = function()
              return make_files()
            end,
            get_file_data = function()
              return {}
            end,
          })

          view:open()
          vim.wait(2000, function()
            return view.initialized
          end, 10)
          eq(initial_head, view.left.commit)

          -- Advance HEAD by committing a new file outside the view.
          local f = assert(io.open(repo .. "/foo.txt", "w"))
          f:write("foo\n")
          f:close()
          run({ "git", "add", "foo.txt" }, repo)
          run({ "git", "-c", "commit.gpgsign=false", "commit", "-q", "-m", "foo" }, repo)
          local new_head = run({ "git", "rev-parse", "HEAD" }, repo)
          assert.are_not.equal(initial_head, new_head)

          -- Trigger a refresh; the track_head block in update_files must
          -- pick up the new HEAD.
          view:update_files()
          vim.wait(2000, function()
            return view.left.commit == new_head
          end, 10)

          eq(new_head, view.left.commit)
        end)

        close_view(view)
        cleanup_repo(repo)
        if not ok then
          error(err)
        end
      end)
    )

    -- Regression: on adapters whose `force_entry_refresh_on_noop` returns
    -- true (jj on any LOCAL-touching range), the NOOP branch destroys the
    -- old entry and installs a fresh one built by `get_updated_files` with
    -- the config default layout. Without preserving the old entry's layout
    -- class across the swap, any `cycle_layout` / `set_layout` choice was
    -- silently reset by every refresh (tab_enter, FocusGained, poll, R).
    -- Bug: dlyongemallo/diffview-plus.nvim#312.
    it(
      "preserves the entry's layout class when force_entry_refresh_on_noop replaces it",
      test_utils.async_test(function()
        local Diff2Hor = require("diffview.scene.layouts.diff_2_hor").Diff2Hor
        local Diff2Ver = require("diffview.scene.layouts.diff_2_ver").Diff2Ver

        local repo = make_repo()
        local view

        local ok, err = pcall(function()
          local file_spec = {
            working = {
              { path = "init.txt", status = "M", stats = { additions = 0, deletions = 0 } },
            },
            staged = {},
            conflicting = {},
          }

          view = CDiffView({
            git_root = repo,
            left = Rev(RevType.COMMIT, run({ "git", "rev-parse", "HEAD" }, repo), true),
            right = Rev(RevType.LOCAL),
            files = file_spec,
            update_files = function()
              return file_spec
            end,
            get_file_data = function()
              return {}
            end,
          })

          view:open()
          vim.wait(2000, function()
            return view.initialized
          end, 10)

          local original = view.files.working[1]
          assert.is_truthy(original)
          assert.True(original.layout:instanceof(Diff2Hor))

          -- Simulate `cycle_layout`: swap the entry's stored layout to a
          -- non-default class.
          original:convert_layout(Diff2Ver)
          eq(Diff2Ver, original.layout.class)

          -- Force the NOOP replace-entry branch, as jj does whenever the
          -- range touches LOCAL.
          view.adapter.force_entry_refresh_on_noop = function()
            return true
          end

          local refresh_done = false
          view:update_files(function()
            refresh_done = true
          end)
          vim.wait(2000, function()
            return refresh_done
          end, 10)
          assert.is_true(refresh_done)

          local refreshed = view.files.working[1]
          assert.is_truthy(refreshed)
          -- The entry was recreated (that's the whole point of the branch),
          -- but the user's chosen layout class must survive the swap.
          assert.are_not.equal(original, refreshed)
          eq(Diff2Ver, refreshed.layout.class)
        end)

        close_view(view)
        cleanup_repo(repo)
        if not ok then
          error(err)
        end
      end)
    )

    -- The NOOP-keep path routes LOCAL sides through
    -- `adapter:on_local_buffer_reused` so working-copy content is refreshed
    -- in place, without destroying and re-loading the diff buffers. Jj's
    -- adapter relies on this (its LOCAL `object_name()` is always "UNKNOWN",
    -- so `refresh_revs` can't detect a rewritten working copy) and dropped
    -- its `force_entry_refresh_on_noop` override so this path is taken
    -- instead of the entry-swap path that briefly attaches diff windows to
    -- `diffview://null`.
    it(
      "calls on_local_buffer_reused for LOCAL files kept across a NOOP refresh",
      test_utils.async_test(function()
        local repo = make_repo()
        local view

        local ok, err = pcall(function()
          local file_spec = {
            working = {
              { path = "init.txt", status = "M", stats = { additions = 0, deletions = 0 } },
            },
            staged = {},
            conflicting = {},
          }

          view = CDiffView({
            git_root = repo,
            left = Rev(RevType.COMMIT, run({ "git", "rev-parse", "HEAD" }, repo), true),
            right = Rev(RevType.LOCAL),
            files = file_spec,
            update_files = function()
              return file_spec
            end,
            get_file_data = function()
              return {}
            end,
          })

          view:open()
          vim.wait(2000, function()
            return view.initialized
          end, 10)

          local entry = view.files.working[1]
          assert.is_truthy(entry)

          -- Stamp a scratch bufnr on the LOCAL side. The CDiffView test
          -- harness's `get_file_data` is a no-op and the async `set_file`
          -- that would normally load LOCAL buffers is fire-and-forget
          -- from `update_files_impl`, so `bufnr` may still be nil at this
          -- point. Stamping it deterministically makes the
          -- `nvim_buf_is_valid` gate pass and gives us a stable value to
          -- assert on.
          local local_file
          for _, f in ipairs(entry.layout:files()) do
            if f.rev.type == RevType.LOCAL then
              local_file = f
              break
            end
          end
          assert.is_truthy(local_file)
          local scratch = vim.api.nvim_create_buf(false, true)
          local_file.bufnr = scratch

          local reused_bufnrs = {}
          view.adapter.on_local_buffer_reused = function(_, bufnr)
            table.insert(reused_bufnrs, bufnr)
          end

          local refresh_done = false
          view:update_files(function()
            refresh_done = true
          end)
          vim.wait(2000, function()
            return refresh_done
          end, 10)
          assert.is_true(refresh_done)

          -- Kept-entry path: the entry survives (git's default) and the
          -- LOCAL bufnr was handed to `on_local_buffer_reused`. Jj drops
          -- its `force_entry_refresh_on_noop` override so this is the
          -- path it takes too.
          eq(entry, view.files.working[1])
          assert.is_true(#reused_bufnrs >= 1)
          eq(scratch, reused_bufnrs[#reused_bufnrs])
        end)

        close_view(view)
        cleanup_repo(repo)
        if not ok then
          error(err)
        end
      end)
    )

    -- Regression: the wrapped impl signature were changed from
    -- (self, callback) to (self, opts, callback). Legacy callers using
    -- update_files(callback) would otherwise dereference opts.force on a
    -- function and crash; the wrapper normalizes the args.
    it(
      "accepts the legacy update_files(callback) signature",
      test_utils.async_test(function()
        local repo = make_repo()
        local view

        local ok, err = pcall(function()
          view = CDiffView({
            git_root = repo,
            left = Rev(RevType.COMMIT, run({ "git", "rev-parse", "HEAD" }, repo), true),
            right = Rev(RevType.STAGE, 0),
            files = make_files(),
            update_files = function()
              return make_files()
            end,
            get_file_data = function()
              return {}
            end,
          })

          view:open()
          vim.wait(2000, function()
            return view.initialized
          end, 10)

          local cb_called = false
          view:update_files(function()
            cb_called = true
          end)
          vim.wait(2000, function()
            return cb_called
          end, 10)

          assert.is_true(cb_called)
        end)

        close_view(view)
        cleanup_repo(repo)
        if not ok then
          error(err)
        end
      end)
    )
  end)

  -- actions.refresh_files({ force = true }) re-creates the entry for files
  -- whose layout includes a STAGE-rev side, so unsaved edits in the virtual
  -- stage buffer are dropped. Entries without a STAGE side (LOCAL/COMMIT
  -- only) are left untouched, and force is a no-op without the flag. This
  -- block exercises the decision in isolation, mirroring the pattern in
  -- nil_guards_spec.lua.
  describe("force-refresh stage buffers (1ad47af)", function()
    ---Decision lifted from DiffView:update_files: should the entry be
    ---force-replaced because it includes a STAGE-rev side?
    ---@param old_file table
    ---@param opts { force?: boolean }?
    local function should_force_replace(old_file, opts)
      opts = opts or {}
      if not opts.force then
        return false
      end
      for _, f in ipairs(old_file.layout:files()) do
        if f.rev.type == RevType.STAGE then
          return true
        end
      end
      return false
    end

    ---@param rev_types table
    local function mock_entry(rev_types)
      local files = {}
      for _, t in ipairs(rev_types) do
        files[#files + 1] = { rev = { type = t } }
      end
      return {
        layout = {
          files = function()
            return files
          end,
        },
      }
    end

    it("force=true triggers replacement when a STAGE-rev side is present", function()
      local entry = mock_entry({ RevType.LOCAL, RevType.STAGE })
      eq(true, should_force_replace(entry, { force = true }))
    end)

    it("force=true is a no-op when no STAGE-rev side is present", function()
      local entry = mock_entry({ RevType.LOCAL, RevType.COMMIT })
      eq(false, should_force_replace(entry, { force = true }))
    end)

    it("force=false leaves STAGE entries alone", function()
      local entry = mock_entry({ RevType.STAGE })
      eq(false, should_force_replace(entry, { force = false }))
    end)

    it("opts=nil defaults to no replacement (default R behaviour)", function()
      local entry = mock_entry({ RevType.STAGE })
      eq(false, should_force_replace(entry, nil))
    end)
  end)

  -- Regression: EventEmitter calls listeners as `callback(event, ...)`, so
  -- the `refresh_files` listener must accept the leading event arg before
  -- `opts`; otherwise `actions.refresh_files({ force = true })` silently
  -- drops the opts table on the floor.
  describe("refresh_files listener event-arg shape", function()
    it("forwards opts (not the Event object) to view:update_files", function()
      local listeners_factory = require("diffview.scene.views.diff.listeners")

      local captured_opts
      local view_stub = {
        update_files = function(_self, opts)
          captured_opts = opts
        end,
        panel = {},
        adapter = {},
      }

      local listeners = listeners_factory(view_stub)
      local emitter = require("diffview.events").EventEmitter()
      emitter:on("refresh_files", listeners.refresh_files)

      emitter:emit("refresh_files", { force = true })

      assert.is_table(captured_opts)
      eq(true, captured_opts.force)
    end)

    it("passes nil opts through cleanly when none are emitted", function()
      local listeners_factory = require("diffview.scene.views.diff.listeners")

      local update_called = false
      local captured_opts = "untouched"
      local view_stub = {
        update_files = function(_self, opts)
          update_called = true
          captured_opts = opts
        end,
        panel = {},
        adapter = {},
      }

      local listeners = listeners_factory(view_stub)
      local emitter = require("diffview.events").EventEmitter()
      emitter:on("refresh_files", listeners.refresh_files)

      emitter:emit("refresh_files")

      assert.is_true(update_called)
      eq(nil, captured_opts)
    end)
  end)

  -- 87f40c8 wired :DiffviewRefresh!. Symmetric data-loss fix on the close
  -- path: with no bang, DiffView:close aborts when stage buffers are
  -- modified (mirrors :bd / :q); :DiffviewClose! passes force=true.
  describe("close on modified stage buffers", function()
    local DiffView = require("diffview.scene.views.diff.diff_view").DiffView

    local function modified_stage_paths(view)
      return DiffView._modified_stage_paths(view)
    end

    -- Scratch buffers silently reset `modified=false`; use a plain
    -- unlisted buffer so the modification flag actually sticks.
    local function mock_stage_buf(modified)
      local bufnr = vim.api.nvim_create_buf(false, false)
      if modified then
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "dirty" })
      end
      return bufnr
    end

    local function mock_view(layout_files_per_entry)
      local entries = {}
      for _, layout_files in ipairs(layout_files_per_entry) do
        entries[#entries + 1] = {
          path = layout_files.path,
          layout = {
            owned_files = function()
              return layout_files.files
            end,
          },
        }
      end
      return {
        files = {
          iter = function()
            local i = 0
            return function()
              i = i + 1
              if entries[i] then
                return i, entries[i]
              end
            end
          end,
        },
      }
    end

    it("flags entries whose STAGE-rev sub-buffer is modified", function()
      local stage_buf = mock_stage_buf(true)
      local view = mock_view({
        {
          path = "foo.txt",
          files = { { rev = { type = RevType.STAGE }, bufnr = stage_buf } },
        },
      })
      eq({ "foo.txt" }, modified_stage_paths(view))
      vim.api.nvim_buf_delete(stage_buf, { force = true })
    end)

    it("ignores STAGE entries whose buffer is unmodified", function()
      local stage_buf = mock_stage_buf(false)
      local view = mock_view({
        {
          path = "foo.txt",
          files = { { rev = { type = RevType.STAGE }, bufnr = stage_buf } },
        },
      })
      eq({}, modified_stage_paths(view))
      vim.api.nvim_buf_delete(stage_buf, { force = true })
    end)

    it("ignores modified LOCAL buffers (those are caller-managed)", function()
      local local_buf = mock_stage_buf(true)
      local view = mock_view({
        {
          path = "foo.txt",
          files = { { rev = { type = RevType.LOCAL }, bufnr = local_buf } },
        },
      })
      eq({}, modified_stage_paths(view))
      vim.api.nvim_buf_delete(local_buf, { force = true })
    end)

    it("collects each affected entry only once", function()
      local b1 = mock_stage_buf(true)
      local b2 = mock_stage_buf(true)
      local view = mock_view({
        {
          path = "a.txt",
          files = {
            { rev = { type = RevType.STAGE }, bufnr = b1 },
            { rev = { type = RevType.STAGE }, bufnr = b2 },
          },
        },
      })
      eq({ "a.txt" }, modified_stage_paths(view))
      vim.api.nvim_buf_delete(b1, { force = true })
      vim.api.nvim_buf_delete(b2, { force = true })
    end)

    -- The follow-up commit threads `force = false` through every
    -- user-triggered close path (keymap close action, auto-close-on-empty,
    -- :DiffviewToggle, goto_file_edit_close). Verify the gate fires for
    -- those callers via the public method.
    -- Wire the mock view to DiffView so `view:close(...)` resolves the
    -- real method (and the helper) via __index.
    local function as_diffview(view)
      return setmetatable(view, { __index = DiffView })
    end

    it("close({ force = false }) aborts and returns false on dirty STAGE", function()
      local stage_buf = mock_stage_buf(true)
      local view = as_diffview(mock_view({
        {
          path = "foo.txt",
          files = { { rev = { type = RevType.STAGE }, bufnr = stage_buf } },
        },
      }))
      view.closing = {
        check = function()
          return false
        end,
      }

      eq(false, view:close({ force = false }))
      vim.api.nvim_buf_delete(stage_buf, { force = true })
    end)

    it("close({ force = true }) bypasses the gate", function()
      -- Stub everything close() touches past the gate so we can confirm
      -- the gate doesn't trip under force.
      local stage_buf = mock_stage_buf(true)
      local view = as_diffview(mock_view({
        {
          path = "foo.txt",
          files = { { rev = { type = RevType.STAGE }, bufnr = stage_buf } },
        },
      }))
      local closing_sent = false
      view.closing = {
        check = function()
          return closing_sent
        end,
        send = function()
          closing_sent = true
        end,
      }

      -- close() proceeds past the gate; we don't care about the rest of
      -- the teardown for this test, only that the gate didn't return false.
      pcall(view.close, view, { force = true })
      assert.is_true(closing_sent)
      vim.api.nvim_buf_delete(stage_buf, { force = true })
    end)
  end)

  -- An `auto_close_on_empty` close aborts while a stage buffer is dirty. The
  -- buf_write_post listener picks the deferred close up once the user saves,
  -- so the policy closes the view rather than stranding the user in an empty
  -- one.
  describe("auto_close_on_empty deferred-retry", function()
    local lib = require("diffview.lib")
    local listeners_factory = require("diffview.scene.views.diff.listeners")

    ---Mock view exposing only what the listeners under test touch. The first
    ---update_files call empties `working` to simulate the post-stage refresh;
    ---subsequent calls preserve whatever the test has set. `_modified_stage_paths`
    ---is keyed off `close_returns_ref` to mirror the real coupling between the
    ---dirty-stage gate and `close({ force = false })`'s return value.
    local function make_stub_view(close_returns_ref)
      local stub
      local update_count = 0
      local files = {
        working = { { path = "foo.txt" } },
        staged = {},
        conflicting = {},
      }
      ---Mirrors `FileDict:len()`: the total across every bucket.
      function files:len()
        return #self.working + #self.staged + #self.conflicting
      end
      stub = {
        files = files,
        panel = {
          highlight_cur_file = function() end,
        },
        adapter = {
          add_files = function()
            return true
          end,
          has_local = function()
            return true
          end,
          has_staging = function()
            return true
          end,
        },
        left = {},
        right = {},
        tabpage = vim.api.nvim_get_current_tabpage(),
        emitter = { emit = function() end },
        close_calls = 0,
        update_files = function(_self, _opts, callback)
          update_count = update_count + 1
          if update_count == 1 then
            stub.files.working = {}
          end
          if callback then
            callback()
          end
        end,
        close = function(_self, opts)
          stub.close_calls = stub.close_calls + 1
          stub.close_opts = opts
          return close_returns_ref.value
        end,
        _modified_stage_paths = function()
          return close_returns_ref.value and {} or { "stage.txt" }
        end,
      }
      return stub
    end

    it("defers when close aborts; retries on the next buf_write_post", function()
      local original_dispose = lib.dispose_view
      local original_config = vim.deepcopy(config.get_config())
      config.setup({ auto_close_on_empty = true })

      local close_returns = { value = false }
      local view_stub = make_stub_view(close_returns)
      local dispose_calls = 0
      lib.dispose_view = function()
        dispose_calls = dispose_calls + 1
      end

      local listeners = listeners_factory(view_stub)

      -- 1st pass: stage_all triggers maybe_auto_close. close returns false
      -- (dirty stage), so the close attempt counts but no dispose happens.
      listeners.stage_all()
      eq(1, view_stub.close_calls)
      eq(0, dispose_calls)

      -- 2nd pass: simulate the user saving the dirty stage buffer.
      -- buf_write_post should pick up the deferred close and retry.
      close_returns.value = true
      listeners.buf_write_post()
      eq(2, view_stub.close_calls)
      eq(1, dispose_calls)

      -- 3rd pass: the flag is consumed; subsequent saves don't retry.
      listeners.buf_write_post()
      eq(2, view_stub.close_calls)
      eq(1, dispose_calls)

      lib.dispose_view = original_dispose
      config.setup(original_config)
    end)

    -- BufWritePost fires globally (any buffer, any tab) without buffer
    -- context, so an unrelated save reaches the retry while the stage buffer
    -- is still dirty. The retry closes silently, leaving the unsaved-stage
    -- report to the action that deferred the close instead of repeating it
    -- on every save.
    it("retries the close silently while stage buffers are still dirty", function()
      local original_dispose = lib.dispose_view
      local original_config = vim.deepcopy(config.get_config())
      config.setup({ auto_close_on_empty = true })

      local close_returns = { value = false }
      local view_stub = make_stub_view(close_returns)
      local dispose_calls = 0
      lib.dispose_view = function()
        dispose_calls = dispose_calls + 1
      end

      local listeners = listeners_factory(view_stub)

      -- Defer once: the action reports the dirty stage buffer itself, so
      -- its close is not silent.
      listeners.stage_all()
      eq(1, view_stub.close_calls)
      eq(nil, view_stub.close_opts.silent)

      -- Saving an unrelated buffer fires buf_write_post while the stage
      -- buffer is still dirty. The close aborts again, without reporting.
      listeners.buf_write_post()
      eq(2, view_stub.close_calls)
      eq(true, view_stub.close_opts.silent)
      eq(0, dispose_calls)

      -- Once the stage buffer is saved, the gate passes and the retry closes.
      close_returns.value = true
      listeners.buf_write_post()
      eq(3, view_stub.close_calls)
      eq(1, dispose_calls)

      lib.dispose_view = original_dispose
      config.setup(original_config)
    end)

    it("clears the pending flag if working/conflicting become non-empty", function()
      local original_dispose = lib.dispose_view
      local original_config = vim.deepcopy(config.get_config())
      config.setup({ auto_close_on_empty = true })

      local close_returns = { value = false }
      local view_stub = make_stub_view(close_returns)
      local dispose_calls = 0
      lib.dispose_view = function()
        dispose_calls = dispose_calls + 1
      end

      local listeners = listeners_factory(view_stub)

      -- Defer once.
      listeners.stage_all()
      eq(1, view_stub.close_calls)

      -- Re-introduce a working file (e.g. user edited a tracked file). The
      -- next buf_write_post should not attempt another close.
      view_stub.files.working = { { path = "bar.txt" } }
      listeners.buf_write_post()
      eq(1, view_stub.close_calls)
      eq(0, dispose_calls)

      lib.dispose_view = original_dispose
      config.setup(original_config)
    end)

    -- Regression: `buf_write_post` previously kicked off `view:update_files`
    -- and evaluated `maybe_auto_close` in parallel. Because `update_files` is
    -- debounced/async, a save that reintroduced working entries via the
    -- refresh would still see the empty pre-refresh state and close the view
    -- before the file list repopulated. The retry now runs as the
    -- `update_files` callback so it always sees the post-refresh state.
    it("re-evaluates the gate after the post-write refresh", function()
      local original_dispose = lib.dispose_view
      local original_config = vim.deepcopy(config.get_config())
      config.setup({ auto_close_on_empty = true })

      local close_returns = { value = false }
      local view_stub = make_stub_view(close_returns)
      local dispose_calls = 0
      lib.dispose_view = function()
        dispose_calls = dispose_calls + 1
      end

      local listeners = listeners_factory(view_stub)

      -- Defer once: the dirty stage gate trips, auto_close_pending is set.
      listeners.stage_all()
      eq(1, view_stub.close_calls)

      -- Stage buffer is now saved (close would pass the gate), but the next
      -- refresh introduces a fresh working entry. The retry must see the
      -- post-refresh `working`; if it ran before update_files, it would
      -- close even though the view is no longer empty.
      close_returns.value = true
      view_stub.update_files = function(_self, _opts, callback)
        view_stub.files.working = { { path = "fresh.txt" } }
        if callback then
          callback()
        end
      end

      listeners.buf_write_post()
      eq(1, view_stub.close_calls)
      eq(0, dispose_calls)

      lib.dispose_view = original_dispose
      config.setup(original_config)
    end)
  end)

  -- `files_updated` runs the `auto_close_on_empty` policy once a view that
  -- previously held files transitions to empty, so the view closes however it
  -- emptied while comparisons opened empty keep their panel.
  describe("auto_close_on_empty on file updates", function()
    local lib = require("diffview.lib")
    local utils = require("diffview.utils")
    local listeners_factory = require("diffview.scene.views.diff.listeners")

    local original_dispose, original_info, saved_config
    local dispose_calls, infos

    before_each(function()
      saved_config = vim.deepcopy(config.get_config())
      config.setup({ auto_close_on_empty = true })

      dispose_calls = 0
      original_dispose = lib.dispose_view
      lib.dispose_view = function()
        dispose_calls = dispose_calls + 1
      end

      infos = {}
      original_info = utils.info
      utils.info = function(msg)
        infos[#infos + 1] = msg
      end
    end)

    after_each(function()
      -- The policy runs off `vim.schedule`, so let anything still pending
      -- land on this test's stubs rather than the next one's.
      vim.wait(50)
      lib.dispose_view = original_dispose
      utils.info = original_info
      config.setup(saved_config)
    end)

    ---Mock view exposing only what the listeners under test touch. `in_flight`
    ---stands in for a running `set_file`; the close waits on it.
    ---@param opts { has_staging: boolean, working?: table[], staged?: table[], conflicting?: table[], in_flight?: table }
    local function make_stub_view(opts)
      local files = {
        working = opts.working or {},
        staged = opts.staged or {},
        conflicting = opts.conflicting or {},
      }
      ---Mirrors `FileDict:len()`: the total across every bucket.
      function files:len()
        return #self.working + #self.staged + #self.conflicting
      end

      local stub
      stub = {
        files = files,
        close_calls = 0,
        initialized = false,
        tabpage = vim.api.nvim_get_current_tabpage(),
        emitter = { emit = function() end },
        panel = {
          prune_selections = function() end,
          highlight_cur_file = function() end,
          is_focused = function()
            return false
          end,
        },
        adapter = {
          has_staging = function()
            return opts.has_staging
          end,
        },
        set_file_in_flight = function()
          return opts.in_flight
        end,
        _modified_stage_paths = function()
          return {}
        end,
        set_file = function() end,
        update_files = function(_self, _opts, callback)
          if callback then
            callback()
          end
        end,
        close = function()
          stub.close_calls = stub.close_calls + 1
          return true
        end,
      }
      return stub
    end

    ---Drive the main loop until `cond` holds. The policy runs on `vim.schedule`
    ---and retries an in-flight `set_file` on a 20ms timer.
    ---@param cond fun(): boolean
    ---@param timeout? integer
    ---@return boolean
    local function wait_for(cond, timeout)
      return vim.wait(timeout or 500, cond, 10)
    end

    ---@param stub table
    local function closed(stub)
      return function()
        return stub.close_calls > 0
      end
    end

    it("leaves an empty-at-open view open across repeated refreshes", function()
      local view_stub = make_stub_view({ has_staging = true })
      local listeners = listeners_factory(view_stub)

      listeners.files_updated()
      eq(false, wait_for(closed(view_stub), 100))

      -- A subsequent refresh on a view that never held files must also keep
      -- it open (e.g., `FocusGained` or `TabEnter`).
      listeners.files_updated()
      eq(false, wait_for(closed(view_stub), 100))
      eq(0, dispose_calls)
      eq({}, infos)
    end)

    it("keeps a view open while staged entries remain", function()
      local view_stub = make_stub_view({
        has_staging = true,
        staged = { { path = "foo.txt" } },
      })
      local listeners = listeners_factory(view_stub)

      listeners.files_updated()
      eq(false, wait_for(closed(view_stub), 100))

      -- Once those staged entries are committed, the view closes.
      view_stub.files.staged = {}
      listeners.files_updated()

      eq(true, wait_for(closed(view_stub)))
      eq(1, dispose_calls)
      eq({}, infos)
    end)

    it("closes once a later refresh empties an open view", function()
      local view_stub = make_stub_view({
        has_staging = true,
        working = { { path = "foo.txt" } },
      })
      local listeners = listeners_factory(view_stub)

      listeners.files_updated()
      eq(false, wait_for(closed(view_stub), 100))

      -- A commit lands while the view is open: the refresh finds no files.
      view_stub.files.working = {}
      listeners.files_updated()

      eq(true, wait_for(closed(view_stub)))
      eq(1, dispose_calls)
      eq({}, infos)
    end)

    it("waits for an in-flight set_file before closing", function()
      local done = false
      local view_stub = make_stub_view({
        has_staging = true,
        working = { { path = "foo.txt" } },
        in_flight = {
          is_done = function()
            return done
          end,
        },
      })
      local listeners = listeners_factory(view_stub)

      -- First update latches `had_files`.
      listeners.files_updated()
      eq(false, wait_for(closed(view_stub), 100))

      -- Second update empties the view while `set_file` is still in flight.
      view_stub.files.working = {}
      listeners.files_updated()
      eq(false, wait_for(closed(view_stub), 100))

      done = true
      eq(true, wait_for(closed(view_stub)))
      eq(1, dispose_calls)
    end)

    -- Index-less adapters (jj) keep a resolved file in `working` as the
    -- resolution artifact, so the conflict-resolution action closes on the
    -- `had_conflicts` latch rather than on emptiness. The latch stays set for
    -- the life of the view, so every other trigger gates on emptiness.
    describe("on an index-less adapter", function()
      it("leaves an empty-at-open comparison open across refreshes", function()
        local view_stub = make_stub_view({ has_staging = false })
        local listeners = listeners_factory(view_stub)

        listeners.files_updated()
        listeners.files_updated()

        eq(false, wait_for(closed(view_stub), 100))
        eq(0, dispose_calls)
        eq({}, infos)
      end)

      it("closes when a later refresh empties a view that held files", function()
        local view_stub = make_stub_view({
          has_staging = false,
          working = { { path = "foo.txt" } },
        })
        local listeners = listeners_factory(view_stub)

        listeners.files_updated()
        eq(false, wait_for(closed(view_stub), 100))

        view_stub.files.working = {}
        listeners.files_updated()

        eq(true, wait_for(closed(view_stub)))
        eq(1, dispose_calls)
        eq({}, infos)
      end)

      it("stays open on a refresh once the conflicts are resolved", function()
        local view_stub = make_stub_view({
          has_staging = false,
          working = { { path = "foo.txt" } },
          conflicting = { { path = "foo.txt", kind = "conflicting" } },
        })
        local listeners = listeners_factory(view_stub)

        -- Latch `had_conflicts`.
        listeners.files_updated()
        eq(false, wait_for(closed(view_stub), 100))

        -- An unrelated refresh after the resolution: the resolved file is
        -- still listed, so the view holds files and stays open.
        view_stub.files.conflicting = {}
        listeners.files_updated()

        eq(false, wait_for(closed(view_stub), 100))
        eq(0, dispose_calls)
      end)

      it("closes when the resolution action drains the last conflict", function()
        local entry = { path = "foo.txt", kind = "conflicting" }
        local view_stub = make_stub_view({
          has_staging = false,
          working = { { path = "foo.txt" } },
          conflicting = { entry },
        })
        view_stub.right = { type = RevType.LOCAL }
        view_stub.merge_ctx = {}
        view_stub.cur_entry = entry
        view_stub.update_files = function(_self, _opts, callback)
          view_stub.files.conflicting = {}
          if callback then
            callback()
          end
        end

        local listeners = listeners_factory(view_stub)

        -- Latch `had_conflicts`.
        listeners.files_updated()
        eq(false, wait_for(closed(view_stub), 100))

        -- Resolving the last conflict closes the view even though the
        -- resolved file remains in `working`.
        listeners.toggle_stage_entry()

        eq(true, wait_for(closed(view_stub)))
        eq(1, dispose_calls)
        eq(1, #view_stub.files.working)
      end)
    end)
  end)

  -- `_set_file` rapid-navigation coalescing is exercised against
  -- `StandardView` (the shared owner of the worker) in
  -- `standard_view_spec.lua`; DiffView inherits the behavior unchanged.
end)
