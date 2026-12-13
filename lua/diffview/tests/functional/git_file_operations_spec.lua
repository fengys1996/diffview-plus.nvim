local async = require("diffview.async")
local GitAdapter = require("diffview.vcs.adapters.git").GitAdapter
local GitRev = require("diffview.vcs.adapters.git.rev").GitRev
local RevType = require("diffview.vcs.rev").RevType
local Diff2 = require("diffview.scene.layouts.diff_2_hor").Diff2Hor
local helpers = require("diffview.tests.helpers")
local lib = require("diffview.lib")
local session = require("diffview.session")
local vcs_utils = require("diffview.vcs.utils")

describe("Git file operations", function()
  local repo, adapter
  local index = GitRev(RevType.STAGE, 0)
  local working = GitRev(RevType.LOCAL)

  before_each(function()
    repo = helpers.make_repo()
    adapter = GitAdapter({ toplevel = repo, cpath = repo, path_args = {} })
  end)

  after_each(function()
    vim.fn.delete(repo, "rf")
  end)

  local function restore(path, kind)
    local ok, undo = async.await(adapter:file_restore(path, kind))
    assert.True(ok)
    return function()
      vim.cmd(undo:sub(2))
    end
  end

  it("undoes a retargeted symlink without writing to either target", function()
    if vim.fn.has("win32") == 1 then
      return
    end
    helpers.write(repo, "a", { "first" })
    helpers.write(repo, "b", { "second" })
    local link = repo .. "/link"
    assert(vim.uv.fs_symlink("a", link))
    helpers.commit(repo, "link to a")
    assert(vim.uv.fs_unlink(link))
    assert(vim.uv.fs_symlink("b", link))
    local undo = restore("link", "working")
    assert.equals("a", vim.uv.fs_readlink(link))
    undo()
    assert.equals("b", vim.uv.fs_readlink(link))
    assert.same({ "first" }, vim.fn.readfile(repo .. "/a"))
    assert.same({ "second" }, vim.fn.readfile(repo .. "/b"))
  end)

  it("undoes a partial stage and protects intervening index and worktree edits", function()
    helpers.write(repo, "init.txt", { "staged" })
    assert.True(adapter:add_files({ "init.txt" }))
    local binary = "local\0bytes\r\nno final newline"
    local function write_bytes(bytes)
      local fd = assert(io.open(repo .. "/init.txt", "wb"))
      assert(fd:write(bytes))
      fd:close()
    end
    write_bytes(binary)
    local undo = restore("init.txt", "staged")
    local head = helpers.run({ "git", "show", "HEAD:init.txt" }, repo)
    helpers.write(repo, "init.txt", { "later" })
    assert.has_error(undo)
    assert.equals(head, helpers.run({ "git", "show", ":init.txt" }, repo))
    assert.True(adapter:add_files({ "init.txt" }))
    helpers.write(repo, "init.txt", { head })
    assert.has_error(undo)
    assert.same({ head }, vim.fn.readfile(repo .. "/init.txt"))
    assert.True(adapter:reset_files({ "init.txt" }))
    vim.fn.writefile({}, repo .. "/.git/index.lock")
    assert.has_error(undo)
    vim.fn.delete(repo .. "/.git/index.lock")
    undo()
    undo()
    assert.equals("staged", helpers.run({ "git", "show", ":init.txt" }, repo))
    local fd = assert(io.open(repo .. "/init.txt", "rb"))
    assert.equals(binary, fd:read("*a"))
    fd:close()
  end)

  it("can undo an index-only restore after further working tree edits", function()
    helpers.write(repo, "init.txt", { "staged" })
    assert.True(adapter:add_files({ "init.txt" }))
    helpers.run({ "git", "restore", "--source=HEAD", "--worktree", "--", "init.txt" }, repo)
    local undo = restore("init.txt", "staged")
    helpers.write(repo, "init.txt", { "later" })
    undo()
    assert.equals("staged", helpers.run({ "git", "show", ":init.txt" }, repo))
    assert.same({ "later" }, vim.fn.readfile(repo .. "/init.txt"))
  end)

  it("recreates a pruned directory and an independently staged new file", function()
    vim.fn.mkdir(repo .. "/new")
    helpers.write(repo, "new/file", { "staged" })
    assert.True(adapter:add_files({ "new/file" }))
    helpers.write(repo, "new/file", { "unstaged" })
    local undo = restore("new/file", "staged")
    assert.is_nil(vim.uv.fs_stat(repo .. "/new/file"))
    undo()
    assert.equals("staged", helpers.run({ "git", "show", ":new/file" }, repo))
    assert.same({ "unstaged" }, vim.fn.readfile(repo .. "/new/file"))
  end)

  it("honours root magic from a subdirectory alongside ordinary pathspecs", function()
    vim.fn.mkdir(repo .. "/sub")
    helpers.write(repo, "sub/init.txt", { "nested" })
    assert.True(adapter:add_files({ "sub/init.txt" }))
    for _, spec in ipairs({ ":(top)init.txt", ":/init.txt", ":(glob,top)init.*" }) do
      local paths = GitAdapter.get_repo_paths({ spec }, repo .. "/sub")
      local arg = GitAdapter.pathspec_expand(repo, repo .. "/sub", paths[1])
      assert.equals("init.txt", helpers.run({ "git", "ls-files", "--", arg }, repo))
    end
    assert.equals("sub/init.txt", GitAdapter.pathspec_expand(repo, repo .. "/sub", "init.txt"))
  end)

  it("unstages both rename paths through single and multi-selection actions", function()
    helpers.run({ "git", "mv", "init.txt", "new.txt" }, repo)
    helpers.write(repo, "unrelated", { "keep staged" })
    assert.True(adapter:add_files({ "unrelated" }))
    local file = { kind = "staged", status = "R", path = "new.txt", oldpath = "init.txt" }
    for _, selected in ipairs({ {}, { file } }) do
      assert.True(adapter:add_files({ "." }))
      local view = {
        left = index,
        right = working,
        adapter = adapter,
        infer_cur_file = function()
          return file
        end,
        update_files = function() end,
        next_file = function() end,
        panel = {
          get_selected_files = function()
            return selected
          end,
          clear_selections = function() end,
          set_cur_file = function() end,
        },
        emitter = { emit = function() end },
      }
      require("diffview.scene.views.diff.listeners")(view).toggle_stage_entry()
      assert.equals(
        "A\tunrelated",
        helpers.run({ "git", "diff", "--cached", "--name-status" }, repo)
      )
    end
  end)

  it("stages, unstages and restores only the literal file", function()
    local target, sibling = "file[1]", "file1"
    for _, path in ipairs({ target, sibling }) do
      helpers.write(repo, path, { "original" })
    end
    helpers.commit(repo, "add both")
    for _, path in ipairs({ target, sibling }) do
      helpers.write(repo, path, { "edit" })
    end
    assert.True(adapter:add_files({ target }))
    assert.equals(target, helpers.run({ "git", "diff", "--cached", "--name-only" }, repo))
    assert.True(adapter:add_files({ sibling }))
    assert.True(adapter:reset_files({ target }))
    assert.equals(sibling, helpers.run({ "git", "diff", "--cached", "--name-only" }, repo))
    helpers.write(repo, sibling, { "newer" })
    assert.True(async.await(adapter:file_restore(target, "working")))
    assert.same({ "original" }, vim.fn.readfile(repo .. "/" .. target))
    assert.same({ "newer" }, vim.fn.readfile(repo .. "/" .. sibling))
  end)

  it("preserves edits when the index is locked or the restore revision is missing", function()
    helpers.write(repo, "init.txt", { "edit" })
    vim.fn.writefile({}, repo .. "/.git/index.lock")
    assert.False(async.await(vcs_utils.restore_file(adapter, "init.txt", "working")))
    vim.fn.delete(repo .. "/.git/index.lock")
    assert.False(async.await(adapter:file_restore("init.txt", "working", "absent-revision")))
    assert.same({ "edit" }, vim.fn.readfile(repo .. "/init.txt"))
    assert.True(async.await(vcs_utils.restore_file(adapter, "init.txt", "working")))
  end)

  it("protects a modified buffer when cwd is outside the repo", function()
    helpers.write(repo, "init.txt", { "disk edit" })
    local buf = vim.fn.bufadd(repo .. "/init.txt")
    vim.fn.bufload(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "unsaved edit" })
    local restored = async.await(vcs_utils.restore_file(adapter, "init.txt", "working"))
    vim.api.nvim_buf_delete(buf, { force = true })
    assert.False(restored)
    assert.same({ "disk edit" }, vim.fn.readfile(repo .. "/init.txt"))
  end)

  it("uses the same path filter and exact file names before and after staging", function()
    local name = "src/name\twith-spaces.txt"
    vim.fn.mkdir(repo .. "/src")
    helpers.write(repo, name, { "inside" })
    helpers.write(repo, "outside.txt", { "outside" })
    adapter.ctx.path_args = { "src/" }
    helpers.run({ "git", "config", "status.showUntrackedFiles", "no" }, repo)
    local opts = { show_untracked = true }
    local layout = { default_layout = Diff2, merge_layout = Diff2 }
    local err, files = async.await(
      vcs_utils.diff_file_list(adapter, index, working, adapter.ctx.path_args, opts, layout)
    )
    async.await(async.scheduler())
    assert.is_nil(err)
    assert.equals(1, #files.working)
    assert.equals(name, files.working[1].path)
    assert.True(adapter:add_files({ name }))
    err, files = async.await(
      vcs_utils.diff_file_list(adapter, index, working, adapter.ctx.path_args, opts, layout)
    )
    async.await(async.scheduler())
    assert.is_nil(err)
    assert.equals(0, #files.working)
    assert.equals(name, files.staged[1].path)
    assert.equals(name, adapter:history_scope({ name }, {}).path)
    assert.False(adapter:history_scope({ "src" }, {}).single_file)
  end)

  it("does not check out a whole directory onto a replacement file", function()
    vim.fn.mkdir(repo .. "/entry")
    helpers.write(repo, "entry/child", { "original" })
    helpers.commit(repo, "directory")
    vim.fn.delete(repo .. "/entry", "rf")
    helpers.write(repo, "entry", { "replacement" })
    assert.False(async.await(adapter:file_restore("entry", "working")))
    assert.False(async.await(adapter:file_restore("entry", "working", "HEAD")))
    assert.same({ "replacement" }, vim.fn.readfile(repo .. "/entry"))
  end)

  it("keeps literal POSIX filenames distinct from directory paths during restore", function()
    if vim.fn.has("win32") == 1 then
      return
    end
    local name = [[dir\file]]
    vim.fn.mkdir(repo .. "/dir")
    helpers.write(repo, "dir/file", { "keep" })
    helpers.write(repo, name, { "remove" })
    assert.True(async.await(adapter:file_restore(name, "working")))
    assert.equals(0, vim.fn.filereadable(repo .. "/" .. name))
    assert.same({ "keep" }, vim.fn.readfile(repo .. "/dir/file"))
  end)

  it("distinguishes blank text, zero bytes, binary and absent files on all three sides", function()
    vim.fn.writefile({}, repo .. "/empty")
    helpers.write(repo, "blank", { "", "" })
    helpers.write(repo, "binary", { "a\0b" })
    helpers.commit(repo, "file contents")
    for _, rev in ipairs({ working, index, GitRev(RevType.COMMIT, "HEAD") }) do
      assert.False(adapter:is_binary("empty", rev))
      assert.False(adapter:is_binary("blank", rev))
      assert.True(adapter:is_binary("binary", rev))
      assert.True(adapter:is_binary("absent", rev))
    end
  end)
end)

describe("Git session restore", function()
  local roots, previous_session, cwd
  before_each(function()
    roots = { helpers.make_repo(), helpers.make_repo() }
    cwd = vim.fn.getcwd()
    previous_session = vim.v.this_session
    vim.v.this_session = vim.fn.tempname()
  end)
  after_each(function()
    for _, view in ipairs(vim.list_slice(lib.views)) do
      helpers.close_view(view)
    end
    vim.cmd.cd(vim.fn.fnameescape(cwd))
    vim.fn.delete(vim.v.this_session .. ".diffview.json")
    vim.v.this_session = previous_session
    for _, root in ipairs(roots) do
      vim.fn.delete(root, "rf")
    end
  end)

  it("restores line history using the original file from another buffer", function()
    local root = roots[1]
    vim.cmd.edit(vim.fn.fnameescape(root .. "/init.txt"))
    local view = assert(lib.file_history({ 1, 1 }, {}))
    view:open()
    assert.True(vim.wait(5000, function()
      return view.ready
    end))
    session.save()
    helpers.close_view(view)
    vim.cmd.edit(vim.fn.fnameescape(roots[2] .. "/init.txt"))
    session.restore()
    assert.equals(1, #lib.views)
    local restored = lib.views[1]
    assert.equals(root, restored.adapter.ctx.toplevel)
    assert.same({ "1,1:init.txt" }, restored.panel.log_options.single_file.L)
    assert.True(vim.wait(5000, function()
      return restored.ready
    end))
  end)

  it("reopens implicit repositories and a subdirectory pathspec from another cwd", function()
    for i, root in ipairs(roots) do
      vim.fn.mkdir(root .. "/src")
      helpers.write(root, "src/file", { "new" })
      vim.cmd.cd(vim.fn.fnameescape(root .. "/src"))
      local view = assert(lib.diffview_open(i == 1 and {} or { "--", "file" }))
      view:open()
      assert.True(vim.wait(5000, function()
        return view.ready
      end))
    end
    session.save()
    for _, view in ipairs(vim.list_slice(lib.views)) do
      helpers.close_view(view)
    end
    vim.cmd.cd(vim.fn.fnameescape(cwd))
    session.restore()
    assert.equals(2, #lib.views)
    for i, view in ipairs(lib.views) do
      assert.equals(roots[i], view.adapter.ctx.toplevel)
      assert.same(i == 1 and {} or { "src/file" }, view.adapter.ctx.path_args)
      assert.True(vim.wait(5000, function()
        return view.ready
      end))
    end
  end)
end)
