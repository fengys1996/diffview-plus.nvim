local config = require("diffview.config")
local utils = require("diffview.utils")

local M = {}
local uv = vim.uv

local function git(ctx, args)
  local result = vim
    .system(utils.vec_join(config.get_config().git_cmd, ctx.override, args), { cwd = ctx.root })
    :wait()
  if result.code ~= 0 then
    error(result.stderr)
  end
  return result.stdout
end

local function worktree(ctx, save)
  local path = utils.path:join(ctx.root, ctx.path)
  local stat, err, code = uv.fs_lstat(path)
  if not stat then
    if code == "ENOENT" then
      return false
    end
    error(err)
  end
  if stat.type == "link" then
    return { link = assert(uv.fs_readlink(path)) }
  end
  assert(stat.type == "file", "Expected a regular file or symbolic link")
  local hash =
    git(ctx, utils.vec_join("hash-object", "--no-filters", save and "-w" or nil, "--", ctx.path))
  return { blob = vim.trim(hash), mode = bit.band(stat.mode, 511) }
end

local function index_entry(ctx)
  local raw = git(ctx, { "--literal-pathspecs", "ls-files", "--stage", "-z", "--", ctx.path })
  if raw == "" then
    return false
  end
  local mode, hash, name = raw:match("^(%d+) (%x+) 0\t([^%z]+)%z$")
  assert(name == ctx.path and mode:match("^1[02]"), "Expected a single stage-0 file")
  return { mode = mode, blob = hash }
end

---Capture both versions before checkout changes either one. A nil index
---means the operation only touches the worktree; false means no index entry.
function M.capture(adapter, path, changes_index)
  local ctx = { root = adapter.ctx.toplevel, override = adapter.ctx.git_override, path = path }
  ctx.work = worktree(ctx, true)
  if changes_index then
    ctx.index = index_entry(ctx)
  end
  return ctx
end

function M.undo_command(ctx)
  ctx.after_work = worktree(ctx, false)
  if vim.deep_equal(ctx.work, ctx.after_work) then
    ctx.work, ctx.after_work = nil, nil
  end
  if ctx.index ~= nil then
    ctx.after_index = index_entry(ctx)
    if vim.deep_equal(ctx.index, ctx.after_index) then
      ctx.index, ctx.after_index = nil, nil
    end
  end
  return ":lua require('diffview.vcs.adapters.git.restore').undo("
    .. vim.inspect(ctx, { newline = " ", indent = "" })
    .. ")"
end

local function set_index(ctx, entry)
  if entry then
    git(ctx, { "update-index", "--add", "--cacheinfo", entry.mode, entry.blob, ctx.path })
  else
    git(ctx, { "--literal-pathspecs", "update-index", "--force-remove", "--", ctx.path })
  end
end

-- Prepare the replacement beside its destination. Renaming over a symlink
-- replaces the link itself and never opens its target for writing.
local function prepare_file(ctx, path)
  if ctx.work.link then
    assert(uv.fs_symlink(ctx.work.link, path))
    return
  end
  local bytes = git(ctx, { "cat-file", "blob", ctx.work.blob })
  local fd = assert(uv.fs_open(path, "wx", 384))
  local written, err = uv.fs_write(fd, bytes, 0)
  assert(uv.fs_close(fd))
  assert(written == #bytes, err or "Incomplete write")
  assert(uv.fs_chmod(path, ctx.work.mode))
end

function M.undo(ctx)
  local path = utils.path:join(ctx.root, ctx.path)
  local buf = utils.find_file_buffer(path)
  local change_work = false
  if ctx.work ~= nil then
    assert(not buf or not vim.bo[buf].modified, "The file has unsaved changes")
    local current = worktree(ctx, false)
    change_work = not vim.deep_equal(current, ctx.work)
    assert(
      not change_work or vim.deep_equal(current, ctx.after_work),
      "The working file changed after restore"
    )
  end
  local change_index = false
  if ctx.index ~= nil then
    local current_index = index_entry(ctx)
    change_index = not vim.deep_equal(current_index, ctx.index)
    assert(
      not change_index or vim.deep_equal(current_index, ctx.after_index),
      "The index changed after restore"
    )
  end

  local dir, tmp
  local index_written = false
  local ok, err = pcall(function()
    if change_work and ctx.work then
      local parent = utils.path:parent(path)
      -- git rm also prunes empty parent directories.
      if not uv.fs_stat(parent) then
        assert(vim.fn.mkdir(parent, "p") == 1, "Could not recreate " .. parent)
      end
      dir = assert(uv.fs_mkdtemp(utils.path:join(parent, ".diffview-XXXXXX")))
      tmp = utils.path:join(dir, "file")
      prepare_file(ctx, tmp)
    end
    if change_index then
      set_index(ctx, ctx.index)
      index_written = true
    end
    if change_work then
      if tmp then
        assert(uv.fs_rename(tmp, path))
      else
        assert(uv.fs_unlink(path))
      end
    end
  end)
  if tmp then
    uv.fs_unlink(tmp)
    uv.fs_rmdir(dir)
  end
  if not ok then
    if index_written then
      set_index(ctx, ctx.after_index)
    end
    error(err)
  end
  if change_work and buf then
    vim.cmd("checktime " .. buf)
  end
end

return M
