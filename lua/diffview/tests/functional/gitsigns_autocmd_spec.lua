local config = require("diffview.config")
local helpers = require("diffview.tests.helpers")
local api = vim.api

describe("GitSignsChanged", function()
  it("refreshes the affected worktree on return with index polling disabled", function()
    local repo = helpers.make_repo()
    local original = vim.deepcopy(config.get_config())
    local other_tab = api.nvim_get_current_tabpage()
    local view
    local ok, err = pcall(function()
      config.setup({ watch_index = false, use_icons = false })
      helpers.write(repo, "init.txt", { "working" })
      require("diffview").open({ "-C" .. repo })
      view = require("diffview.lib").get_current_view()
      assert.is_true(vim.wait(3000, function()
        return view.cur_entry and view.cur_entry.opened
      end))
      api.nvim_set_current_tabpage(other_tab)
      local function changed(path)
        api.nvim_exec_autocmds("User", { pattern = "GitSignsChanged", data = { file = path } })
      end
      changed(repo .. "-other/init.txt")
      assert.is_false(view.update_needed)
      helpers.run({ "git", "add", "init.txt" }, repo)
      changed(repo .. "/init.txt")
      assert.is_true(view.update_needed)
      helpers.eq(0, #view.files.staged)
      api.nvim_set_current_tabpage(view.tabpage)
      assert.is_true(vim.wait(3000, function()
        return view.cur_entry and view.cur_entry.kind == "staged" and view.cur_entry.opened
      end))
    end)
    helpers.close_view(view)
    helpers.cleanup_repo(repo)
    config.setup(original)
    if not ok then
      error(err)
    end
  end)
end)
