local lockfile = require("pydeps.sources.lockfile")
local buffer_context = require("pydeps.core.buffer_context")
local cache = require("pydeps.core.cache")
local config = require("pydeps.config")
local jobs = require("pydeps.core.jobs")
local project = require("pydeps.core.project")
local diagnostics = require("pydeps.ui.diagnostics")
local info = require("pydeps.ui.info")
local ui_shared = require("pydeps.ui.shared")
local util = require("pydeps.util")
local virtual_text = require("pydeps.ui.virtual_text")
local uv = vim.uv

local M = {}

---@type integer?
local augroup_id = nil

---@type boolean
local enabled = true

---@type table<string, boolean>
local missing_lockfile_notified = {}

---@type table<integer, uv_timer_t>
local refresh_timers = {}

---@type table<integer, integer>
local refresh_ticks = {}

-- PyPI responses arrive one package at a time; coalesce them into one refresh per buffer.
local pypi_refresh = ui_shared.new_buffer_debouncer(50)

---@param name string
local function refresh_buffers_with_dep(name)
  if not name or name == "" then
    M.refresh_all()
    return
  end
  local target = util.normalize_package_name(name)
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) and buffer_context.is_pyproject_buf(bufnr) then
      for _, dep in ipairs(buffer_context.get_deps(bufnr) or {}) do
        if dep.name == target then
          pypi_refresh.schedule(bufnr, function()
            M.refresh(bufnr)
          end)
          break
        end
      end
    end
  end
end

local function clear_autocmds()
  if augroup_id then
    pcall(vim.api.nvim_del_augroup_by_id, augroup_id)
    augroup_id = nil
  end
end

---@param bufnr integer
local function clear_refresh_timer(bufnr)
  local timer = refresh_timers[bufnr]
  if timer then
    timer:stop()
    if not timer:is_closing() then
      timer:close()
    end
    refresh_timers[bufnr] = nil
  end
  refresh_ticks[bufnr] = nil
  pypi_refresh.clear(bufnr)
end

local function clear_all_timers()
  for bufnr in pairs(refresh_timers) do
    clear_refresh_timer(bufnr)
  end
  pypi_refresh.clear_all()
end

---@param bufnr integer
local function schedule_refresh(bufnr)
  if not buffer_context.is_pyproject_buf(bufnr) or not enabled then
    return
  end

  local debounce_ms = config.options.refresh_debounce_ms or 0
  if debounce_ms <= 0 then
    M.refresh(bufnr)
    return
  end

  -- Record current tick to detect if buffer changes during debounce
  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  refresh_ticks[bufnr] = tick

  -- Get or create timer
  local timer = refresh_timers[bufnr]
  if not timer or timer:is_closing() then
    timer = uv.new_timer()
    refresh_timers[bufnr] = timer
  end

  -- Restart timer with debounce delay
  timer:stop()
  timer:start(debounce_ms, 0, function()
    vim.schedule(function()
      if not vim.api.nvim_buf_is_valid(bufnr) then
        return
      end
      if refresh_ticks[bufnr] ~= tick then
        return
      end
      M.refresh(bufnr)
    end)
  end)
end

local function ensure_autocmds()
  if augroup_id then
    return
  end
  augroup_id = vim.api.nvim_create_augroup("PyDeps", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = augroup_id,
    pattern = "PyDepsPyPIUpdated",
    callback = function(args)
      local name = args and args.data and args.data.name or nil
      refresh_buffers_with_dep(name)
    end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = augroup_id,
    pattern = "PyDepsEnvUpdated",
    callback = function()
      M.refresh_all()
    end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = augroup_id,
    pattern = "PyDepsLockfileUpdated",
    callback = function()
      M.refresh_all()
    end,
  })
  vim.api.nvim_create_autocmd("BufReadPost", {
    group = augroup_id,
    pattern = "pyproject.toml",
    callback = function(args)
      cache.invalidate_pyproject(args.buf)
      M.refresh(args.buf)
    end,
  })
  -- On save: re-render from cached PyPI/env data only. Spawning new curl jobs
  -- here makes :wq wait for them to finish, hanging Neovim on exit.
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = augroup_id,
    pattern = "pyproject.toml",
    callback = function(args)
      cache.invalidate_pyproject(args.buf)
      M.refresh(args.buf, { skip_fetch = true })
    end,
  })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = augroup_id,
    pattern = "pyproject.toml",
    callback = function(args)
      schedule_refresh(args.buf)
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = augroup_id,
    pattern = "pyproject.toml",
    callback = function(args)
      cache.invalidate_pyproject(args.buf)
      clear_refresh_timer(args.buf)
      virtual_text.clear_debounce_state(args.buf)
    end,
  })
  vim.api.nvim_create_autocmd({ "BufWipeout", "BufFilePost" }, {
    group = augroup_id,
    callback = function(args)
      project.clear_cache(args.buf)
    end,
  })
  vim.api.nvim_create_autocmd("BufReadPost", {
    group = augroup_id,
    callback = function(args)
      project.clear_cache(args.buf)
    end,
  })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = augroup_id,
    pattern = "uv.lock",
    callback = function(args)
      local root = project.find_root(args.buf)
      if root then
        cache.invalidate_lockfile(root)
      end
      M.refresh_all()
    end,
  })
  -- CursorHold for hover info
  vim.api.nvim_create_autocmd("CursorHold", {
    group = augroup_id,
    pattern = "pyproject.toml",
    callback = function()
      if not enabled then
        return
      end
      info.show_at_cursor()
    end,
  })
  -- Close hover on CursorMoved or InsertEnter
  vim.api.nvim_create_autocmd({ "CursorMoved", "InsertEnter" }, {
    group = augroup_id,
    pattern = "pyproject.toml",
    callback = function()
      info.close_hover()
    end,
  })
  -- Close hover on BufLeave (unless suppressed)
  vim.api.nvim_create_autocmd("BufLeave", {
    group = augroup_id,
    pattern = "pyproject.toml",
    callback = function()
      if info.should_close_hover() then
        info.close_hover()
      end
    end,
  })
  -- Stop in-flight curl/python/uv jobs so :q doesn't wait for them
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = augroup_id,
    callback = function()
      clear_all_timers()
      jobs.stop_all()
    end,
  })
end

---@param bufnr integer
function M.clear(bufnr)
  virtual_text.clear(bufnr)
  diagnostics.clear(bufnr)
end

function M.clear_all()
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) and buffer_context.is_pyproject_buf(bufnr) then
      M.clear(bufnr)
    end
  end
end

---@param root string
---@param missing boolean
local function handle_missing_lockfile(root, missing)
  if missing and config.options.notify_on_missing_lockfile then
    if not missing_lockfile_notified[root] then
      missing_lockfile_notified[root] = true
      vim.notify("pydeps: uv.lock not found", vim.log.levels.WARN)
    end
  elseif not missing then
    missing_lockfile_notified[root] = nil
  end
end

---@param bufnr? integer
---@param opts? { skip_fetch?: boolean }
function M.refresh(bufnr, opts)
  bufnr = buffer_context.current_buf(bufnr)
  if not buffer_context.is_pyproject_buf(bufnr) then
    return
  end
  if not enabled then
    M.clear(bufnr)
    return
  end

  local root = buffer_context.find_root(bufnr)
  if not root then
    return
  end

  -- Get dependency data
  local deps = buffer_context.get_deps(bufnr)
  local lock_data, missing_lockfile, lockfile_loading = cache.get_lockfile(root)
  local projection = lockfile.project(lock_data, require("pydeps.core.context").env(root))
  local resolved = projection.resolved

  -- Notify about missing lockfile (once per root)
  handle_missing_lockfile(project.lock_root(root), missing_lockfile)

  local skip_fetch = opts and opts.skip_fetch or false

  -- Render UI
  virtual_text.render(bufnr, deps, resolved, {
    lockfile_missing = missing_lockfile,
    lockfile_loading = lockfile_loading,
    lockfile_ambiguous = projection.ambiguous,
    skip_fetch = skip_fetch,
  })
  diagnostics.render(bufnr, deps, resolved, {
    lockfile_missing = missing_lockfile,
    lockfile_loading = lockfile_loading,
    lockfile_ambiguous = projection.ambiguous,
    skip_fetch = skip_fetch,
  })
end

function M.refresh_all()
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(bufnr) then
      M.refresh(bufnr)
    end
  end
end

function M.enable()
  if enabled then
    return
  end
  enabled = true
  if config.options.auto_refresh then
    ensure_autocmds()
  end
  M.refresh_all()
end

function M.disable()
  if not enabled then
    return
  end
  enabled = false
  clear_autocmds()
  clear_all_timers()
  missing_lockfile_notified = {}
  M.clear_all()
end

function M.toggle()
  if enabled then
    M.disable()
  else
    M.enable()
  end
end

function M.is_enabled()
  return enabled
end

function M.setup()
  enabled = true
  if config.options.auto_refresh then
    ensure_autocmds()
  end
  M.refresh_all()
end

return M
