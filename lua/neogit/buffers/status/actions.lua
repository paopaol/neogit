-- NOTE: `v_` prefix stands for visual mode actions, `n_` for normal mode.
--
local a = require("neogit.lib.async")
local git = require("neogit.lib.git")
local popups = require("neogit.popups")
local logger = require("neogit.logger")
local input = require("neogit.lib.input")
local notification = require("neogit.lib.notification")
local util = require("neogit.lib.util")
local config = require("neogit.config")
local jump = require("neogit.lib.jump")

local FuzzyFinderBuffer = require("neogit.buffers.fuzzy_finder")

local fn = vim.fn
local api = vim.api

local function absolute_path(path)
  if vim.startswith(path, "/") or path:match("^%a:[/\\]") or vim.startswith(path, "\\\\") then
    return vim.fs.normalize(path)
  end

  return vim.fs.normalize(git.repo.worktree_root .. "/" .. path)
end

local function path_contains(parent, child)
  parent = vim.fs.normalize(parent)
  child = vim.fs.normalize(child)

  return child == parent or vim.startswith(child .. "/", parent .. "/")
end

local function move_cwds_out_of_dir(dir)
  local root = vim.fs.normalize(git.repo.worktree_root)

  if path_contains(dir, vim.uv.cwd()) then
    api.nvim_set_current_dir(root)
  end

  for _, tabpage in ipairs(api.nvim_list_tabpages()) do
    for _, win in ipairs(api.nvim_tabpage_list_wins(tabpage)) do
      api.nvim_win_call(win, function()
        if path_contains(dir, fn.getcwd()) then
          vim.cmd.lcd(fn.fnameescape(root))
        end
      end)
    end
  end
end

local function cleanup_dir(dir)
  if vim.in_fast_event() then
    a.util.scheduler()
  end

  dir = absolute_path(dir)
  move_cwds_out_of_dir(dir)

  for name, type in vim.fs.dir(dir, { depth = math.huge }) do
    if type == "file" then
      local bufnr = fn.bufnr(vim.fs.joinpath(dir, name))
      if bufnr > 0 then
        api.nvim_buf_delete(bufnr, { force = false })
      end
    end
  end

  fn.delete(dir, "rf")
end

local function empty_dir(dir)
  local ok, iter = pcall(vim.fs.dir, dir)
  return ok and iter and iter() == nil
end

local function cleanup_empty_parent_dirs(path)
  local root = vim.fs.normalize(git.repo.worktree_root)
  local dir = vim.fs.dirname(absolute_path(path))

  while dir and dir ~= "." do
    dir = vim.fs.normalize(dir)

    if dir == root or not path_contains(root, dir) then
      break
    end

    if fn.isdirectory(dir) == 0 or not empty_dir(dir) then
      break
    end

    fn.delete(dir, "d")
    dir = vim.fs.dirname(dir)
  end
end

---@param items StatusItem[]
local function cleanup_items(items)
  if vim.in_fast_event() then
    a.util.scheduler()
  end

  for _, item in ipairs(items) do
    local path = item.absolute_path or item.name
    logger.debug("[cleanup_items()] Cleaning " .. vim.inspect(path))
    assert(path, "cleanup_items() - item must have a name")
    local resolved_path = absolute_path(path)

    local bufnr = fn.bufnr(resolved_path)
    if bufnr > 0 then
      pcall(api.nvim_buf_delete, bufnr, { force = false })
    end

    if fn.isdirectory(resolved_path) == 1 then
      cleanup_dir(resolved_path)
      cleanup_empty_parent_dirs(resolved_path)
    elseif fn.delete(resolved_path) == 0 then
      cleanup_empty_parent_dirs(resolved_path)
    end
  end
end

---@param self StatusBuffer
---@param item StatusItem
---@return integer[]|nil
local function translate_cursor_location(self, item)
  if rawget(item, "diff") then
    local line = self.buffer:cursor_line()

    for _, hunk in ipairs(item.diff.hunks) do
      if line >= hunk.first and line <= hunk.last then
        local offset = line - hunk.first
        local row = jump.adjust_row(hunk.disk_from, offset, hunk.lines, "-")
        return { row, 0 }
      end
    end
  end
end

local function open(type, path, cursor)
  jump.open(type, path, cursor, "[Status - Open]")
end

local M = {}

---@param self StatusBuffer
---@return fun(): nil
M.v_discard = function(self)
  return a.void(function()
    local selection = self.buffer.ui:get_selection()

    local discard_message = "Discard selection?"
    local hunk_count = 0
    local file_count = 0

    local patches = {}
    local invalidated_diffs = {}
    local untracked_files = {}
    local unstaged_files = {}
    local new_files = {}
    local staged_files_modified = {}
    local stashes = {}

    for _, section in ipairs(selection.sections) do
      if section.name == "untracked" or section.name == "unstaged" or section.name == "staged" then
        file_count = file_count + #section.items

        for _, item in ipairs(section.items) do
          local hunks = self.buffer.ui:item_hunks(item, selection.first_line, selection.last_line, true)

          if #hunks > 0 then
            logger.debug(("Discarding %d hunks from %q"):format(#hunks, item.name))

            hunk_count = hunk_count + #hunks
            if hunk_count > 1 then
              discard_message = ("Discard %s hunks?"):format(hunk_count)
            end

            for _, hunk in ipairs(hunks) do
              table.insert(invalidated_diffs, "*:" .. item.name)
              table.insert(patches, function()
                local patch =
                  git.index.generate_patch(hunk, { from = hunk.from, to = hunk.to, reverse = true })

                logger.debug(("Discarding Patch: %s"):format(patch))

                if section.name == "staged" then
                  git.index.discard_staged_patch(patch, item.name)
                else
                  git.index.apply(patch, { reverse = true })
                end
              end)
            end
          else
            discard_message = ("Discard %s files?"):format(file_count)
            logger.debug(("Discarding in section %s %s"):format(section.name, item.name))
            table.insert(invalidated_diffs, "*:" .. item.name)

            if section.name == "untracked" then
              table.insert(untracked_files, item)
            elseif section.name == "unstaged" then
              if item.mode == "A" then
                table.insert(new_files, item)
              else
                table.insert(unstaged_files, item)
              end
            elseif section.name == "staged" then
              if item.mode == "N" then
                table.insert(new_files, item)
              else
                table.insert(staged_files_modified, item)
              end
            end
          end
        end
      elseif section.name == "stashes" then
        discard_message = ("Discard %s stashes?"):format(#selection.items)

        for _, stash in ipairs(selection.items) do
          table.insert(stashes, stash.name:match("(stash@{%d+})"))
        end

        table.sort(stashes)
        stashes = util.reverse(stashes)
      end
    end

    if input.get_permission(discard_message) then
      if #patches > 0 then
        for _, patch in ipairs(patches) do
          patch()
        end
      end

      if #untracked_files > 0 then
        cleanup_items(untracked_files)
      end

      if #unstaged_files > 0 then
        git.index.checkout(util.map(unstaged_files, function(item)
          return item.escaped_path
        end))
      end

      if #new_files > 0 then
        git.index.reset(util.map(new_files, function(item)
          return item.escaped_path
        end))
        cleanup_items(new_files)
      end

      if #staged_files_modified > 0 then
        local modified, others = {}, {}
        for _, item in ipairs(staged_files_modified) do
          if item.mode == "M" then
            table.insert(modified, item)
          else
            table.insert(others, item.escaped_path)
          end
        end

        if #modified > 0 then
          git.index.discard_staged(modified)
        end

        if #others > 0 then
          git.index.reset(others)
          git.index.checkout(others)
        end
      end

      -- TODO: Investigate why, when dropping multiple stashes, the UI doesn't get updated at the end
      if #stashes > 0 then
        for _, stash in ipairs(stashes) do
          git.stash.drop(stash)
        end
      end

      self:dispatch_refresh({ update_diffs = invalidated_diffs }, "v_discard")
    end
  end)
end

local function find_status_item(items, name)
  for index, item in ipairs(items) do
    if item.name == name then
      return index
    end
  end
end

local function by_item_name(a, b)
  return a.name < b.name
end

local stage_modes = { ["?"] = "N", M = "M", D = "D" }
local tracked_stage_modes = { M = "M", D = "D" }
local unstage_targets = {
  N = { "untracked", "?" },
  M = { "unstaged", "M" },
  D = { "unstaged", "D" },
}

--- 只改内存状态，不重绘；批量操作最后统一 optimistic_redraw。
local function optimistic_move(item, source, target, mode)
  if not item or not mode then
    return false
  end

  local state = git.repo.state
  local changed = false

  local index = find_status_item(state[source].items, item.name)
  if index then
    table.remove(state[source].items, index)
    changed = true
  end

  if not find_status_item(state[target].items, item.name) then
    item.mode = mode
    table.insert(state[target].items, item)
    changed = true
  end

  return changed
end

--- 排序被移动到的 section、重绘一次，并让下一次 refresh 按行保持光标。
local function optimistic_redraw(self, targets)
  if not self.buffer then
    return
  end

  local state = git.repo.state
  for target in pairs(targets) do
    table.sort(state[target].items, by_item_name)
  end

  -- 可视模式下先退出，否则 redraw 期间的光标行号不稳定。
  if vim.fn.mode():match("^[vV]") then
    pcall(vim.cmd, "normal! <Esc>")
  end

  self:redraw()
  self._preserve_cursor_line = true
end

local function optimistic_stage(self, item, source)
  if optimistic_move(item, source, "staged", item and stage_modes[item.mode]) then
    optimistic_redraw(self, { staged = true })
  end
end

local function optimistic_unstage(self, item)
  local target = item and unstage_targets[item.mode]
  if optimistic_move(item, "staged", target and target[1], target and target[2]) then
    optimistic_redraw(self, { [target[1]] = true })
  end
end

-- 用已加载的 status 判断冲突，避免在乐观更新前再等一次 git 调用。
local function any_unmerged_in_state()
  for _, item in ipairs(git.repo.state.unstaged.items) do
    if git.status.is_unmerged(item.mode) then
      return true
    end
  end
  return false
end

local function optimistic_stage_items(self, unstaged_items, untracked_items, modes)
  modes = modes or stage_modes
  local changed = false

  for _, item in ipairs(unstaged_items) do
    changed = optimistic_move(item, "unstaged", "staged", modes[item.mode]) or changed
  end
  for _, item in ipairs(untracked_items) do
    changed = optimistic_move(item, "untracked", "staged", modes[item.mode]) or changed
  end

  if changed then
    optimistic_redraw(self, { staged = true })
  end
end

local function snapshot_items(section)
  return vim.list_slice(git.repo.state[section].items)
end

local function optimistic_stage_all(self)
  optimistic_stage_items(self, snapshot_items("unstaged"), snapshot_items("untracked"))
end

local function optimistic_unstage_items(self, items)
  local targets = {}
  local changed = false

  for _, item in ipairs(items) do
    local target = unstage_targets[item.mode]
    if target then
      changed = optimistic_move(item, "staged", target[1], target[2]) or changed
      targets[target[1]] = true
    end
  end

  if changed then
    optimistic_redraw(self, targets)
  end
end

local function optimistic_unstage_all(self)
  optimistic_unstage_items(self, snapshot_items("staged"))
end

--- 文件级 stage/unstage 的公共命令 + 刷新。
local function stage_path(self, item, source, path)
  optimistic_stage(self, item, source)
  git.cli.add.files(path).call({ hidden = true })
  self:dispatch_refresh({ update_diffs = { "*:" .. path } }, "n_stage")
end

local function unstage_path(self, item, path)
  optimistic_unstage(self, item)
  git.cli.reset.files(path).call({ hidden = true })
  self:dispatch_refresh({ update_diffs = { "*:" .. path } }, "n_unstage")
end


---@param self StatusBuffer
---@return fun(): nil
M.v_stage = function(self)
  return a.void(function()
    local selection = self.buffer.ui:get_selection()

    local files = {}
    local untracked_items = {}
    local unstaged_items = {}
    local patches = {}
    local invalidated_diffs = {}

    for _, section in ipairs(selection.sections) do
      if section.name == "unstaged" or section.name == "untracked" then
        for _, item in ipairs(section.items) do
          if git.status.is_unmerged(item.mode) then
            notification.info("Conflicts must be resolved before staging lines")
            return
          end

          local hunks = self.buffer.ui:item_hunks(item, selection.first_line, selection.last_line, true)
          table.insert(invalidated_diffs, "*:" .. item.name)

          if #hunks > 0 then
            for _, hunk in ipairs(hunks) do
              table.insert(patches, git.index.generate_patch(hunk.hunk, { from = hunk.from, to = hunk.to }))
            end
          else
            table.insert(files, item.escaped_path)
            if section.name == "unstaged" then
              table.insert(unstaged_items, item)
            else
              table.insert(untracked_items, item)
            end
          end
        end
      end
    end

    optimistic_stage_items(self, unstaged_items, untracked_items)

    if #files > 0 then
      git.cli.add.files(unpack(files)).call({ hidden = true })
    end

    if #patches > 0 then
      for _, patch in ipairs(patches) do
        git.index.apply(patch, { cached = true })
      end
    end

    if #files > 0 or #patches > 0 then
      self:dispatch_refresh({ update_diffs = invalidated_diffs }, "n_stage")
    end
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.v_unstage = function(self)
  return a.void(function()
    local selection = self.buffer.ui:get_selection()

    local files = {}
    local whole_items = {}
    local patches = {}
    local invalidated_diffs = {}

    for _, section in ipairs(selection.sections) do
      if section.name == "staged" then
        for _, item in ipairs(section.items) do
          local hunks = self.buffer.ui:item_hunks(item, selection.first_line, selection.last_line, true)
          table.insert(invalidated_diffs, "*:" .. item.name)

          if #hunks > 0 then
            for _, hunk in ipairs(hunks) do
              table.insert(
                patches,
                git.index.generate_patch(hunk, { from = hunk.from, to = hunk.to, reverse = true })
              )
            end
          else
            table.insert(whole_items, item)
            table.insert(files, item.escaped_path)
          end
        end
      end
    end

    optimistic_unstage_items(self, whole_items)

    if #files > 0 then
      git.cli.reset.files(unpack(files)).call({ hidden = true })
    end

    if #patches > 0 then
      for _, patch in ipairs(patches) do
        git.index.apply(patch, { cached = true, reverse = true })
      end
    end

    if #files > 0 or #patches > 0 then
      self:dispatch_refresh({ update_diffs = invalidated_diffs }, "v_unstage")
    end
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.v_branch_popup = function(self)
  return popups.open("branch", function(p)
    p { commits = self.buffer.ui:get_commits_in_selection() }
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.v_cherry_pick_popup = function(self)
  return popups.open("cherry_pick", function(p)
    p { commits = self.buffer.ui:get_commits_in_selection() }
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.v_commit_popup = function(self)
  return popups.open("commit", function(p)
    local commits = self.buffer.ui:get_commits_in_selection()
    if #commits == 1 then
      p { commit = commits[1] }
    end
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.v_merge_popup = function(self)
  return popups.open("merge", function(p)
    local commits = self.buffer.ui:get_commits_in_selection()
    if #commits == 1 then
      p { commit = commits[1] }
    end
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.v_push_popup = function(self)
  return popups.open("push", function(p)
    local commits = self.buffer.ui:get_commits_in_selection()
    if #commits == 1 then
      p { commit = commits[1] }
    end
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.v_rebase_popup = function(self)
  return popups.open("rebase", function(p)
    local commits = self.buffer.ui:get_commits_in_selection()
    if #commits == 1 then
      p { commit = commits[1] }
    end
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.v_revert_popup = function(self)
  return popups.open("revert", function(p)
    p { commits = self.buffer.ui:get_commits_in_selection() }
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.v_reset_popup = function(self)
  return popups.open("reset", function(p)
    local commits = self.buffer.ui:get_commits_in_selection()
    if #commits == 1 then
      p { commit = commits[1] }
    end
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.v_tag_popup = function(self)
  return popups.open("tag", function(p)
    local commits = self.buffer.ui:get_commits_in_selection()
    if #commits == 1 then
      p { commit = commits[1] }
    end
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.v_stash_popup = function(self)
  return popups.open("stash", function(p)
    local stash = self.buffer.ui:get_yankable_under_cursor()
    p { name = stash and stash:match("^stash@{%d+}") }
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.v_diff_popup = function(self)
  return popups.open("diff", function(p)
    local section = self.buffer.ui:get_selection().section
    local commits = self.buffer.ui:get_commits_in_selection()
    ---@type string|string[]|nil
    local item
    if #commits > 0 then
      table.insert(commits, 1, commits[1] .. "~1")
      item = commits
    else
      item = self.buffer.ui:get_yankable_under_cursor()
    end
    p { section = { name = section and section.name }, item = { name = item } }
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.v_ignore_popup = function(self)
  return popups.open("ignore", function(p)
    p { paths = self.buffer.ui:get_filepaths_in_selection(), worktree_root = git.repo.worktree_root }
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.v_bisect_popup = function(self)
  return popups.open("bisect", function(p)
    p { commits = self.buffer.ui:get_commits_in_selection() }
  end)
end

---@param _self StatusBuffer
---@return fun(): nil
M.v_remote_popup = function(_self)
  return popups.open("remote")
end

---@param _self StatusBuffer
---@return fun(): nil
M.v_fetch_popup = function(_self)
  return popups.open("fetch")
end

---@param _self StatusBuffer
---@return fun(): nil
M.v_pull_popup = function(_self)
  return popups.open("pull")
end

---@param _self StatusBuffer
---@return fun(): nil
M.v_help_popup = function(_self)
  return popups.open("help")
end

---@param _self StatusBuffer
---@return fun(): nil
M.v_log_popup = function(_self)
  return popups.open("log")
end

---@param self StatusBuffer
---@return fun(): nil
M.v_margin_popup = function(self)
  return popups.open("margin", function(p)
    p { buffer = self }
  end)
end

---@param _self StatusBuffer
---@return fun(): nil
M.v_worktree_popup = function(_self)
  return popups.open("worktree")
end

---@param self StatusBuffer
---@return fun(): nil
M.n_down = function(self)
  return function()
    if vim.v.count > 0 then
      vim.cmd("norm! " .. vim.v.count .. "j")
    else
      vim.cmd("norm! j")
    end

    if self.buffer:get_current_line()[1] == "" then
      vim.cmd("norm! j")
    end
  end
end

---@param self StatusBuffer
---@return fun(): nil
M.n_up = function(self)
  return function()
    if vim.v.count > 0 then
      vim.cmd("norm! " .. vim.v.count .. "k")
    else
      vim.cmd("norm! k")
    end

    if self.buffer:get_current_line()[1] == "" then
      vim.cmd("norm! k")
    end
  end
end

---@param self StatusBuffer
---@return fun(): nil
M.n_toggle = function(self)
  return function()
    local fold = self.buffer.ui:get_fold_under_cursor()
    if fold then
      if fold.options.on_open then
        fold.options.on_open(fold, self.buffer.ui)
      else
        local start, _ = fold:row_range_abs()
        local ok, _ = pcall(vim.cmd, "normal! za")
        if ok then
          self.buffer:move_cursor(start)
          fold.options.folded = not fold.options.folded
        end
      end
    end
  end
end

---@param self StatusBuffer
---@return fun(): nil
M.n_open_fold = function(self)
  return function()
    local fold = self.buffer.ui:get_fold_under_cursor()
    if fold then
      if fold.options.on_open then
        fold.options.on_open(fold, self.buffer.ui)
      else
        local start, _ = fold:row_range_abs()
        local ok, _ = pcall(vim.cmd, "normal! zo")
        if ok then
          self.buffer:move_cursor(start)
          fold.options.folded = false
        end
      end
    end
  end
end

---@param self StatusBuffer
---@return fun(): nil
M.n_close_fold = function(self)
  return function()
    local fold = self.buffer.ui:get_fold_under_cursor()
    if fold then
      local start, _ = fold:row_range_abs()
      local ok, _ = pcall(vim.cmd, "normal! zc")
      if ok then
        self.buffer:move_cursor(start)
        fold.options.folded = true
      end
    end
  end
end

---@param self StatusBuffer
---@return fun(): nil
M.n_close = function(self)
  return require("neogit.lib.ui.helpers").close_topmost(self)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_open_or_scroll_down = function(self)
  return function()
    local commit = self.buffer.ui:get_commit_under_cursor()
    if commit then
      require("neogit.buffers.commit_view").open_or_scroll_down(commit)
    end
  end
end

---@param self StatusBuffer
---@return fun(): nil
M.n_open_or_scroll_up = function(self)
  return function()
    local commit = self.buffer.ui:get_commit_under_cursor()
    if commit then
      require("neogit.buffers.commit_view").open_or_scroll_up(commit)
    end
  end
end

---@param self StatusBuffer
---@return fun(): nil
M.n_refresh_buffer = function(self)
  return a.void(function()
    self:dispatch_refresh({ update_diffs = { "*:*" } }, "n_refresh_buffer")
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_depth1 = function(self)
  return function()
    local section = self.buffer.ui:get_current_section()
    if section then
      local start, last = section:row_range_abs()
      if self.buffer:cursor_line() < start or self.buffer:cursor_line() >= last then
        return
      end

      self.buffer:move_cursor(start)
      section:close_all_folds(self.buffer.ui)

      self.buffer.ui:update()
    end
  end
end

---@param self StatusBuffer
---@return fun(): nil
M.n_depth2 = function(self)
  return function()
    local section = self.buffer.ui:get_current_section()
    local row = self.buffer.ui:get_component_under_cursor()

    if section then
      local start, last = section:row_range_abs()
      if self.buffer:cursor_line() < start or self.buffer:cursor_line() >= last then
        return
      end

      self.buffer:move_cursor(start)

      section:close_all_folds(self.buffer.ui)
      section:open_all_folds(self.buffer.ui, 1)

      self.buffer.ui:update()

      if row then
        local start, _ = row:row_range_abs()
        self.buffer:move_cursor(start)
      end
    end
  end
end

---@param self StatusBuffer
---@return fun(): nil
M.n_depth3 = function(self)
  return function()
    local section = self.buffer.ui:get_current_section()
    local context = self.buffer.ui:get_cursor_context()

    if section then
      local start, last = section:row_range_abs()
      if self.buffer:cursor_line() < start or self.buffer:cursor_line() >= last then
        return
      end

      self.buffer:move_cursor(start)

      section:close_all_folds(self.buffer.ui)
      section:open_all_folds(self.buffer.ui, 2)
      section:close_all_folds(self.buffer.ui)
      section:open_all_folds(self.buffer.ui, 2)

      self.buffer.ui:update()

      if context then
        local start, _ = context:row_range_abs()
        self.buffer:move_cursor(start)
      end
    end
  end
end

---@param self StatusBuffer
---@return fun(): nil
M.n_depth4 = function(self)
  return function()
    local section = self.buffer.ui:get_current_section()
    local context = self.buffer.ui:get_cursor_context()

    if section then
      local start, last = section:row_range_abs()
      if self.buffer:cursor_line() < start or self.buffer:cursor_line() >= last then
        return
      end

      self.buffer:move_cursor(start)
      section:close_all_folds(self.buffer.ui)
      section:open_all_folds(self.buffer.ui, 3)

      self.buffer.ui:update()

      if context then
        local start, _ = context:row_range_abs()
        self.buffer:move_cursor(start)
      end
    end
  end
end

---@param _self StatusBuffer
---@return fun(): nil
M.n_command_history = function(_self)
  return a.void(function()
    require("neogit.buffers.git_command_history"):new():show()
  end)
end

---@param _self StatusBuffer
---@return fun(): nil
M.n_show_refs = function(_self)
  return a.void(function()
    require("neogit.buffers.refs_view").new(git.refs.list_parsed(), git.repo.worktree_root):open()
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_yank_selected = function(self)
  return function()
    local yank = self.buffer.ui:get_yankable_under_cursor()
    if yank then
      if yank:match("^stash@{%d+}") then
        yank = git.rev_parse.oid(yank:match("^(stash@{%d+})"))
      end

      vim.fn.setreg("+", yank)
      vim.cmd.echo(string.format("%q", yank))
    else
      vim.cmd("echo ''")
    end
  end
end

---@param self StatusBuffer
---@return fun(): nil
M.n_discard = function(self)
  return a.void(function()
    git.index.update()

    local selection = self.buffer.ui:get_selection()
    if not selection.section then
      return
    end

    local section = selection.section.name
    local action, message, choices
    local refresh = {}

    if selection.item and selection.item.first == fn.line(".") then -- Discard File
      if section == "untracked" then
        local mode = git.config.get("status.showUntrackedFiles"):read()

        refresh = { update_diffs = { "untracked:" .. selection.item.name } }
        if mode == "all" then
          message = ("Discard %q?"):format(selection.item.name)
          action = function()
            cleanup_items { selection.item }
          end
        else
          message = ("Recursively discard %q?"):format(selection.item.name)
          action = function()
            cleanup_dir(selection.item.name)
          end
        end
      elseif section == "unstaged" then
        if git.status.is_unmerged(selection.item.mode) then
          choices = { "&ours", "&theirs", "&conflict", "&abort" }
          action = function()
            local choice =
              input.get_choice("Discard conflict by taking...", { values = choices, default = #choices })

            if choice == "o" then
              if selection.item.mode:sub(1, 1) == "D" then
                git.cli.rm.files(selection.item.absolute_path).call { await = true }
              else
                git.cli.checkout.ours.files(selection.item.absolute_path).call { await = true }
                git.status.stage { selection.item.name }
              end
            elseif choice == "t" then
              if selection.item.mode:sub(2, 2) == "D" then
                git.cli.rm.files(selection.item.absolute_path).call { await = true }
              else
                git.cli.checkout.theirs.files(selection.item.absolute_path).call { await = true }
                git.status.stage { selection.item.name }
              end
            elseif choice == "c" then
              git.cli.checkout.merge.files(selection.item.absolute_path).call { await = true }
              git.status.stage { selection.item.name }
            end
          end
          refresh = { update_diffs = { "unstaged:" .. selection.item.name } }
        else
          message = ("Discard %q?"):format(selection.item.name)
          action = function()
            if selection.item.mode == "A" then
              git.index.reset { selection.item.escaped_path }
              cleanup_items { selection.item }
            else
              git.index.checkout { selection.item.name }
            end
          end
        end
        refresh = { update_diffs = { "unstaged:" .. selection.item.name } }
      elseif section == "staged" then
        if git.status.is_unmerged(selection.item.mode) then
          choices = { "&ours", "&theirs", "&conflict", "&abort" }
          action = function()
            local choice =
              input.get_choice("Discard conflict by taking...", { values = choices, default = #choices })

            if choice == "o" then
              if selection.item.mode:sub(1, 1) == "D" then
                git.cli.rm.files(selection.item.absolute_path).call { await = true }
              else
                git.cli.checkout.ours.files(selection.item.absolute_path).call { await = true }
                git.status.stage { selection.item.name }
              end
            elseif choice == "t" then
              if selection.item.mode:sub(2, 2) == "D" then
                git.cli.rm.files(selection.item.absolute_path).call { await = true }
              else
                git.cli.checkout.theirs.files(selection.item.absolute_path).call { await = true }
                git.status.stage { selection.item.name }
              end
            elseif choice == "c" then
              git.cli.checkout.merge.files(selection.item.absolute_path).call { await = true }
              git.status.stage { selection.item.name }
            end
          end
          refresh = { update_diffs = { "unstaged:" .. selection.item.name } }
        else
          message = ("Discard %q?"):format(selection.item.name)
          action = function()
            if selection.item.mode == "N" then
              git.index.reset { selection.item.escaped_path }
              cleanup_items { selection.item }
            elseif selection.item.mode == "M" then
              git.index.discard_staged { selection.item }
            elseif selection.item.mode == "R" then
              git.index.reset_HEAD(selection.item.name, selection.item.original_name)
              git.index.checkout { selection.item.original_name }
              cleanup_items { selection.item }
            elseif selection.item.mode == "D" then
              git.index.reset_HEAD(selection.item.escaped_path)
              git.index.checkout { selection.item.escaped_path }
            else
              error(
                ("Unhandled file mode %q for %q"):format(selection.item.mode, selection.item.escaped_path)
              )
            end
          end
          refresh = { update_diffs = { "*:" .. selection.item.name } }
        end
      elseif section == "stashes" then
        message = ("Discard %q?"):format(selection.item.name)
        action = function()
          git.stash.drop(selection.item.name:match("(stash@{%d+})"))
        end
        refresh = {}
      end
    elseif selection.item then -- Discard Hunk
      if git.status.is_unmerged(selection.item.mode) then
        notification.warn("Resolve conflicts in file before discarding hunks.")
        return
      end

      local hunk =
        self.buffer.ui:item_hunks(selection.item, selection.first_line, selection.last_line, false)[1]

      local patch = git.index.generate_patch(hunk, { reverse = true })

      if section == "untracked" then
        message = "Discard hunk?"
        action = function()
          git.index.apply(patch, { reverse = true })
        end
        refresh = { update_diffs = { "untracked:" .. selection.item.name } }
      elseif section == "unstaged" then
        message = "Discard hunk?"
        action = function()
          git.index.apply(patch, { reverse = true })
        end
        refresh = { update_diffs = { "unstaged:" .. selection.item.name } }
      elseif section == "staged" then
        message = "Discard hunk?"
        action = function()
          git.index.discard_staged_patch(patch, selection.item.name)
        end
        refresh = { update_diffs = { "*:" .. selection.item.name } }
      end
    else -- Discard Section
      if section == "untracked" then
        message = ("Discard %s files?"):format(#selection.section.items)
        action = function()
          cleanup_items(selection.section.items)
        end
        refresh = { update_diffs = { "untracked:*" } }
      elseif section == "unstaged" then
        local conflict = false
        for _, item in ipairs(selection.section.items) do
          if git.status.is_unmerged(item.mode) then
            conflict = true
            break
          end
        end

        if conflict then
          -- TODO: https://github.com/magit/magit/blob/28bcd29db547ab73002fb81b05579e4a2e90f048/lisp/magit-apply.el#L515
          notification.warn("Resolve conflicts before discarding section.")
          return
        else
          message = ("Discard %s files?"):format(#selection.section.items)
          action = function()
            git.index.checkout_unstaged()
          end
          refresh = { update_diffs = { "unstaged:*" } }
        end
      elseif section == "staged" then
        message = ("Discard %s files?"):format(#selection.section.items)
        action = function()
          local new_files = {}
          local staged_files_modified = {}
          local staged_files_renamed = {}
          local staged_files_deleted = {}

          for _, item in ipairs(selection.section.items) do
            if item.mode == "N" or item.mode == "A" then
              table.insert(new_files, item)
            elseif item.mode == "M" then
              table.insert(staged_files_modified, item)
            elseif item.mode == "R" then
              table.insert(staged_files_renamed, item)
            elseif item.mode == "D" then
              table.insert(staged_files_deleted, item.escaped_path)
            else
              error(("Unknown file mode %q for %q"):format(item.mode, item.escaped_path))
            end
          end

          if #new_files > 0 then
            git.index.reset(util.map(new_files, function(item)
              return item.escaped_path
            end))
            cleanup_items(new_files)
          end

          if #staged_files_modified > 0 then
            git.index.discard_staged(staged_files_modified)
          end

          if #staged_files_renamed > 0 then
            for _, item in ipairs(staged_files_renamed) do
              git.index.reset_HEAD(item.name, item.original_name)
              git.index.checkout { item.original_name }
              fn.delete(item.escaped_path)
            end
          end

          if #staged_files_deleted > 0 then
            git.index.reset_HEAD(unpack(staged_files_deleted))
            git.index.checkout(staged_files_deleted)
          end
        end
        refresh = { update_diffs = { "staged:*" } }
      elseif section == "stashes" then
        message = ("Discard %s stashes?"):format(#selection.section.items)
        action = function()
          for _, stash in ipairs(selection.section.items) do
            git.stash.drop(stash.name:match("(stash@{%d+})"))
          end
        end
      end
    end

    if action and (choices or input.get_permission(message)) then
      action()
      self:dispatch_refresh(refresh, "n_discard")
    end
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_go_to_next_hunk_header = function(self)
  return function()
    local c = self.buffer.ui:get_component_under_cursor(function(c)
      return c.options.tag == "Diff" or c.options.tag == "Hunk" or c.options.tag == "Item"
    end)
    local section = self.buffer.ui:get_current_section()

    if c and section then
      local _, section_last = section:row_range_abs()
      local next_location

      if c.options.tag == "Diff" then
        next_location = fn.line(".") + 1
      elseif c.options.tag == "Item" then
        vim.cmd("normal! zo")
        next_location = fn.line(".") + 1
      elseif c.options.tag == "Hunk" then
        local _, last = c:row_range_abs()
        next_location = last + 1
      end

      if next_location < section_last then
        self.buffer:move_cursor(next_location)
      end

      vim.cmd("normal! zt")
    end
  end
end

---@param self StatusBuffer
---@return fun(): nil
M.n_go_to_previous_hunk_header = function(self)
  return function()
    local function previous_hunk_header(self, line)
      local c = self.buffer.ui:get_component_on_line(line, function(c)
        return c.options.tag == "Diff" or c.options.tag == "Hunk" or c.options.tag == "Item"
      end)

      if c then
        local first, _ = c:row_range_abs()
        if fn.line(".") == first then
          first = previous_hunk_header(self, line - 1)
        end

        return first
      end
    end

    local previous_header = previous_hunk_header(self, fn.line("."))
    if previous_header then
      self.buffer:move_cursor(previous_header)
      vim.cmd("normal! zt")
    end
  end
end

---@param _self StatusBuffer
---@return fun(): nil
M.n_init_repo = function(_self)
  return a.void(function()
    git.init.init_repo()
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_rename = function(self)
  return a.void(function()
    local selection = self.buffer.ui:get_selection()
    local paths = git.files.all_tree()

    if
      selection.item
      and selection.item.escaped_path
      and git.files.is_tracked(selection.item.escaped_path)
    then
      paths = util.deduplicate(util.merge({ selection.item.escaped_path }, paths))
    end

    local selected = FuzzyFinderBuffer.new(paths):open_async { prompt_prefix = "Rename file" }
    if (selected or "") == "" then
      return
    end

    local destination = input.get_user_input("Move to", { completion = "dir", prepend = selected })
    if (destination or "") == "" then
      return
    end

    assert(destination, "must have a destination")
    local success = git.files.move(selected, destination)

    if not success then
      notification.warn("Renaming failed")
    end

    self:dispatch_refresh({ update_diffs = { "*:*" } }, "n_rename")
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_untrack = function(self)
  return a.void(function()
    local selection = self.buffer.ui:get_selection()
    local paths = git.files.all_tree()

    if
      selection.item
      and selection.item.escaped_path
      and git.files.is_tracked(selection.item.escaped_path)
    then
      paths = util.deduplicate(util.merge({ selection.item.escaped_path }, paths))
    end

    local selected = FuzzyFinderBuffer.new(paths)
      :open_async { prompt_prefix = "Untrack file(s)", allow_multi = true }
    if selected and #selected > 0 and git.files.untrack(selected) then
      local message
      if #selected > 1 then
        message = ("%s files untracked"):format(#selected)
      else
        message = ("%q untracked"):format(selected[1])
      end

      notification.info(message)
      self:dispatch_refresh({ update_diffs = { "*:*" } }, "n_untrack")
    end
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.v_untrack = function(self)
  return a.void(function()
    local selection = self.buffer.ui:get_selection()
    local selected_paths = util.filter_map(selection.items or {}, function(item)
      if git.files.is_tracked(item.escaped_path) then
        return item.escaped_path
      end
    end)

    local paths = util.deduplicate(util.merge(selected_paths, git.files.all_tree()))
    local selected = FuzzyFinderBuffer.new(paths)
      :open_async { prompt_prefix = "Untrack file(s)", allow_multi = true }
    if selected and #selected > 0 and git.files.untrack(selected) then
      local message
      if #selected > 1 then
        message = ("Untracked %s files"):format(#selected)
      else
        message = ("%q untracked"):format(selected[1])
      end

      notification.info(message)
      self:dispatch_refresh({ update_diffs = { "*:*" } }, "v_untrack")
    end
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_stage = function(self)
  return a.void(function()
    local stagable = self.buffer.ui:get_hunk_or_filename_under_cursor()
    local section = self.buffer.ui:get_current_section()
    local selection = self.buffer.ui:get_selection()

    if stagable and section then
      if section.options.section == "staged" then
        return
      end

      if selection.item and git.status.is_unmerged(selection.item.mode) then
        local diff_viewer = config.get_diff_viewer()
        if diff_viewer and git.merge.is_conflicted(selection.item.name) then
          local integration = diff_viewer == "codediff" and require("neogit.integrations.codediff")
            or require("neogit.integrations.diffview")
          integration.open("conflict", selection.item.name, {
            on_close = {
              handle = self.buffer.handle,
              fn = function()
                if not git.merge.is_conflicted(selection.item.name) then
                  git.status.stage { selection.item.name }
                  self:dispatch_refresh({ update_diffs = { "*:" .. selection.item.name } }, "n_stage")
                end
              end,
            },
          })
        else
          if not git.merge.is_conflicted(selection.item.name) then
            git.status.stage { selection.item.name }
            self:dispatch_refresh({ update_diffs = { "*:" .. selection.item.name } }, "n_stage")
          else
            notification.info("Conflicts must be resolved before staging")
          end
          return
        end
      elseif selection.item and section.options.section == "untracked" then
        stage_path(self, selection.item, "untracked", selection.item.name)
      elseif stagable.hunk then
        local item = self.buffer.ui:get_item_under_cursor()
        assert(item, "Item cannot be nil")

        local patch = git.index.generate_patch(stagable.hunk)
        git.index.apply(patch, { cached = true })
        self:dispatch_refresh({ update_diffs = { "*:" .. item.name } }, "n_stage")
      elseif stagable.filename and section.options.section == "unstaged" then
        stage_path(
          self,
          selection.item or self.buffer.ui:get_item_under_cursor(),
          "unstaged",
          stagable.filename
        )
      end
    elseif section then
      if section.options.section == "untracked" then
        local paths = util.map(git.repo.state.untracked.items, function(item)
          return item.escaped_path
        end)
        optimistic_stage_items(self, {}, snapshot_items("untracked"))
        if #paths > 0 then
          git.cli.add.files(unpack(paths)).call({ hidden = true })
        end
        self:dispatch_refresh({ update_diffs = { "untracked:*" } }, "n_stage")
      elseif section.options.section == "unstaged" then
        if any_unmerged_in_state() then
          local diff_viewer = config.get_diff_viewer()
          if diff_viewer then
            local integration = diff_viewer == "codediff" and require("neogit.integrations.codediff")
              or require("neogit.integrations.diffview")
            integration.open("conflict", nil, {
              on_close = {
                handle = self.buffer.handle,
                fn = function()
                  if not git.merge.any_conflicted() then
                    git.status.stage_modified()
                    self:dispatch_refresh({ update_diffs = { "*:*" } }, "n_stage")
                    popups.open("merge")()
                  end
                end,
              },
            })
          else
            notification.info("Conflicts must be resolved before staging")
            return
          end
        else
          optimistic_stage_items(self, snapshot_items("unstaged"), {}, tracked_stage_modes)
          git.cli.add.update.call({ hidden = true })
          self:dispatch_refresh({ update_diffs = { "*:*" } }, "n_stage")
        end
      end
    end
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_stage_all = function(self)
  return a.void(function()
    optimistic_stage_all(self)
    git.cli.add.all.call({ hidden = true })
    self:dispatch_refresh({ update_diffs = { "*:*" } }, "n_stage_all")
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_stage_unstaged = function(self)
  return a.void(function()
    optimistic_stage_items(self, snapshot_items("unstaged"), {}, tracked_stage_modes)
    git.cli.add.update.call({ hidden = true })
    self:dispatch_refresh({ update_diffs = { "*:*" } }, "n_stage_unstaged")
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_unstage = function(self)
  return a.void(function()
    local unstagable = self.buffer.ui:get_hunk_or_filename_under_cursor()
    local selection = self.buffer.ui:get_selection()

    local section = self.buffer.ui:get_current_section()
    if section and section.options.section ~= "staged" then
      return
    end

    if unstagable then
      if selection.item and selection.item.mode == "N" then
        unstage_path(self, selection.item, selection.item.name)
      elseif unstagable.hunk then
        local item = self.buffer.ui:get_item_under_cursor()
        assert(item, "Item cannot be nil")
        local patch = git.index.generate_patch(
          unstagable.hunk,
          { from = unstagable.hunk.from, to = unstagable.hunk.to, reverse = true }
        )

        git.index.apply(patch, { cached = true, reverse = true })
        self:dispatch_refresh({ update_diffs = { "*:" .. item.name } }, "n_unstage")
      elseif unstagable.filename then
        unstage_path(
          self,
          selection.item or self.buffer.ui:get_item_under_cursor(),
          unstagable.filename
        )
      end
    elseif section then
      optimistic_unstage_all(self)
      git.cli.reset.call({ hidden = true })
      self:dispatch_refresh({ update_diffs = { "*:*" } }, "n_unstage")
    end
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_unstage_staged = function(self)
  return a.void(function()
    optimistic_unstage_all(self)
    git.cli.reset.call({ hidden = true })
    self:dispatch_refresh({ update_diffs = { "*:*" } }, "n_unstage_all")
  end)
end

---Opens neogit on the parent repo if if we are in a submodule
---@param self StatusBuffer
M.n_goto_parent_repo = function(self)
  return function()
    local parent = self:parent_repo()
    if parent then
      self:close()
      require("neogit").open { cwd = parent }
    end
  end
end

---@param self StatusBuffer
---@return fun(): nil
M.n_goto_file = function(self)
  return function()
    local item = self.buffer.ui:get_item_under_cursor()

    -- Goto FILE
    if item and item.absolute_path then
      if self:has_submodule(item.absolute_path) then
        self:close()
        require("neogit").open { cwd = item.absolute_path }
        return
      end

      local cursor = translate_cursor_location(self, item)
      self:close()
      vim.schedule_wrap(open)("edit", item.absolute_path, cursor)
      return
    end

    -- Goto COMMIT
    local ref = self.buffer.ui:get_yankable_under_cursor()
    if ref then
      require("neogit.buffers.commit_view").new(ref):open()
    end
  end
end

---@param self StatusBuffer
---@return fun(): nil
M.n_tab_open = function(self)
  return function()
    local item = self.buffer.ui:get_item_under_cursor()

    if item and item.absolute_path then
      open("tabedit", item.absolute_path, translate_cursor_location(self, item))
    end
  end
end

---@param self StatusBuffer
---@return fun(): nil
M.n_split_open = function(self)
  return function()
    local item = self.buffer.ui:get_item_under_cursor()

    if item and item.absolute_path then
      open("split", item.absolute_path, translate_cursor_location(self, item))
    end
  end
end

---@param self StatusBuffer
---@return fun(): nil
M.n_vertical_split_open = function(self)
  return function()
    local item = self.buffer.ui:get_item_under_cursor()

    if item and item.absolute_path then
      open("vsplit", item.absolute_path, translate_cursor_location(self, item))
    end
  end
end

---@param self StatusBuffer
---@return fun(): nil
M.n_branch_popup = function(self)
  return popups.open("branch", function(p)
    p { commits = { self.buffer.ui:get_commit_under_cursor() } }
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_bisect_popup = function(self)
  return popups.open("bisect", function(p)
    p { commits = { self.buffer.ui:get_commit_under_cursor() } }
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_cherry_pick_popup = function(self)
  return popups.open("cherry_pick", function(p)
    p { commits = { self.buffer.ui:get_commit_under_cursor() } }
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_commit_popup = function(self)
  return popups.open("commit", function(p)
    p { commit = self.buffer.ui:get_commit_under_cursor() }
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_merge_popup = function(self)
  return popups.open("merge", function(p)
    p { commit = self.buffer.ui:get_commit_under_cursor() }
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_push_popup = function(self)
  return popups.open("push", function(p)
    p { commit = self.buffer.ui:get_commit_under_cursor() }
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_rebase_popup = function(self)
  return popups.open("rebase", function(p)
    p { commit = self.buffer.ui:get_commit_under_cursor() }
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_revert_popup = function(self)
  return popups.open("revert", function(p)
    p { commits = { self.buffer.ui:get_commit_under_cursor() } }
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_reset_popup = function(self)
  return popups.open("reset", function(p)
    p { commit = self.buffer.ui:get_commit_under_cursor() }
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_tag_popup = function(self)
  return popups.open("tag", function(p)
    p { commit = self.buffer.ui:get_commit_under_cursor() }
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_stash_popup = function(self)
  return popups.open("stash", function(p)
    local stash = self.buffer.ui:get_yankable_under_cursor()
    p { name = stash and stash:match("^stash@{%d+}") }
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_diff_popup = function(self)
  return popups.open("diff", function(p)
    local section = self.buffer.ui:get_selection().section
    local item = self.buffer.ui:get_yankable_under_cursor()
    p {
      section = { name = section and section.name },
      item = { name = item },
    }
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_ignore_popup = function(self)
  return popups.open("ignore", function(p)
    local path = self.buffer.ui:get_hunk_or_filename_under_cursor()
    p {
      paths = { path and path.escaped_path },
      worktree_root = git.repo.worktree_root,
    }
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_help_popup = function(self)
  return popups.open("help", function(p)
    -- Since any other popup can be launched from help, build an ENV for any of them.
    local path = self.buffer.ui:get_hunk_or_filename_under_cursor()
    local section = self.buffer.ui:get_selection().section
    local section_name
    if section then
      section_name = section.name
    end

    local item = self.buffer.ui:get_yankable_under_cursor()
    local stash = self.buffer.ui:get_yankable_under_cursor()
    local commit = self.buffer.ui:get_commit_under_cursor()
    local commits = { commit }

    -- TODO: Pass selection here so we can stage/unstage etc stuff
    p {
      branch = { commits = commits },
      cherry_pick = { commits = commits },
      commit = { commit = commit },
      merge = { commit = commit },
      push = { commit = commit },
      rebase = { commit = commit },
      revert = { commits = commits },
      bisect = { commits = commits },
      reset = { commit = commit },
      tag = { commit = commit },
      margin = { buffer = self },
      stash = { name = stash and stash:match("^stash@{%d+}") },
      diff = {
        section = { name = section_name },
        item = { name = item },
      },
      ignore = {
        paths = { path and path.escaped_path },
        worktree_root = git.repo.worktree_root,
      },
      remote = {},
      fetch = {},
      pull = {},
      log = {},
      worktree = {},
    }
  end)
end

---@param _self StatusBuffer
---@return fun(): nil
M.n_remote_popup = function(_self)
  return popups.open("remote")
end

---@param _self StatusBuffer
---@return fun(): nil
M.n_fetch_popup = function(_self)
  return popups.open("fetch")
end

---@param _self StatusBuffer
---@return fun(): nil
M.n_pull_popup = function(_self)
  return popups.open("pull")
end

---@param _self StatusBuffer
---@return fun(): nil
M.n_log_popup = function(_self)
  return popups.open("log")
end

---@param self StatusBuffer
---@return fun(): nil
M.n_margin_popup = function(self)
  return popups.open("margin", function(p)
    p { buffer = self }
  end)
end

---@param _self StatusBuffer
---@return fun(): nil
M.n_worktree_popup = function(_self)
  return popups.open("worktree")
end

---@param self StatusBuffer
---@return fun(): nil
M.n_open_tree = function(self)
  return a.void(function()
    if not vim.ui.open then
      notification.warn("Requires Neovim >= 0.10")
      return
    end

    local commit = self.buffer.ui:get_commit_under_cursor()
    local branch = git.branch.current()
    local url

    if commit then
      url = git.remote.commit_url(commit)
    elseif branch then
      url = git.remote.tree_url(branch)
    end

    if url then
      notification.info(("Opening %q in your browser."):format(url))
      vim.ui.open(url)
    else
      notification.warn("Couldn't determine commit URL to open")
    end
  end)
end

---@param self StatusBuffer|nil
---@return fun(): nil
M.n_command = function(self)
  local process = require("neogit.process")
  local runner = require("neogit.runner")

  return a.void(function()
    local cmd =
      input.get_user_input(("Run command in %s"):format(git.repo.worktree_root), { prepend = "git " })
    if not cmd then
      return
    end

    local cmd = vim.split(cmd, " ")
    table.insert(cmd, 2, "--no-pager")
    table.insert(cmd, 3, "--no-optional-locks")

    local proc = process.new {
      cmd = cmd,
      cwd = git.repo.worktree_root,
      env = {},
      on_error = function()
        return false
      end,
      git_hook = true,
      suppress_console = false,
      user_command = true,
    }

    proc:show_console()

    runner.call(proc, {
      pty = true,
      callback = function()
        if self then
          self:dispatch_refresh()
        end
      end,
    })
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.n_next_section = function(self)
  return function()
    local section = self.buffer.ui:get_current_section()
    if section then
      local position = section.position.row_end + 2
      self.buffer:move_cursor(position)
    else
      self.buffer:move_cursor(self.buffer.ui:first_section().first + 1)
    end
  end
end

---@param self StatusBuffer
---@return fun(): nil
M.n_prev_section = function(self)
  return function()
    local section = self.buffer.ui:get_current_section()
    if section then
      local prev_section = self.buffer.ui:get_current_section(section.position.row_start - 1)
      if prev_section then
        self.buffer:move_cursor(prev_section.position.row_start + 1)
        return
      end
    end

    self.buffer:win_exec("norm! gg")
  end
end

---@param self StatusBuffer
---@return fun(): nil
M.n_reverse = function(self)
  return a.void(function()
    git.index.update()

    local selection = self.buffer.ui:get_selection()
    if not selection.section then
      return
    end

    local section = selection.section.name

    if section == "untracked" then
      notification.warn("Cannot reverse untracked changes")
      return
    end

    if section == "unstaged" then
      notification.warn("Cannot reverse unstaged changes")
      return
    end

    if section ~= "staged" then
      return
    end

    local message, action
    local refresh = {}

    if selection.item and selection.item.first == fn.line(".") then -- Reverse File
      message = ("Reverse %q?"):format(selection.item.name)
      action = function()
        for _, hunk in ipairs(selection.item.diff and selection.item.diff.hunks or {}) do
          local patch = git.index.generate_patch(hunk, { reverse = true })
          git.index.apply(patch, { reverse = true })
        end
      end
      refresh = { update_diffs = { "staged:" .. selection.item.name } }
    elseif selection.item then -- Reverse Hunk
      local hunk =
        self.buffer.ui:item_hunks(selection.item, selection.first_line, selection.last_line, false)[1]
      message = "Reverse hunk?"
      action = function()
        local patch = git.index.generate_patch(hunk, { reverse = true })
        git.index.apply(patch, { reverse = true })
      end
      refresh = { update_diffs = { "staged:" .. selection.item.name } }
    else -- Reverse Section
      message = ("Reverse %s files?"):format(#selection.section.items)
      action = function()
        for _, item in ipairs(selection.section.items) do
          for _, hunk in ipairs(item.diff and item.diff.hunks or {}) do
            local patch = git.index.generate_patch(hunk, { reverse = true })
            git.index.apply(patch, { reverse = true })
          end
        end
      end
      refresh = { update_diffs = { "staged:*" } }
    end

    if action and input.get_permission(message) then
      action()
      self:dispatch_refresh(refresh, "n_reverse")
    end
  end)
end

---@param self StatusBuffer
---@return fun(): nil
M.v_reverse = function(self)
  return a.void(function()
    local selection = self.buffer.ui:get_selection()

    local patches = {}
    local invalidated_diffs = {}

    for _, section in ipairs(selection.sections) do
      if section.name == "untracked" or section.name == "unstaged" then
        notification.warn("Cannot reverse untracked or unstaged changes")
        return
      end

      if section.name == "staged" then
        for _, item in ipairs(section.items) do
          local hunks = self.buffer.ui:item_hunks(item, selection.first_line, selection.last_line, true)
          table.insert(invalidated_diffs, "*:" .. item.name)

          for _, hunk in ipairs(hunks) do
            table.insert(
              patches,
              git.index.generate_patch(hunk, { from = hunk.from, to = hunk.to, reverse = true })
            )
          end
        end
      end
    end

    if #patches > 0 and input.get_permission("Reverse selection?") then
      for _, patch in ipairs(patches) do
        git.index.apply(patch, { reverse = true })
      end
      self:dispatch_refresh({ update_diffs = invalidated_diffs }, "v_reverse")
    end
  end)
end

return M
