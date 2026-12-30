local lockfile = require("pydeps.sources.lockfile")
local project = require("pydeps.core.project")
local pyproject = require("pydeps.sources.pyproject")
local toml = require("pydeps.sources.toml")
local util = require("pydeps.util")
local uv = vim.uv

local M = {}

---@class PyDepsPyprojectCacheEntry
---@field tick integer
---@field deps PyDepsDependency[]

---@class PyDepsLockfileCacheEntry
---@field mtime integer
---@field size integer
---@field data PyDepsLockfileData

---@type table<integer, PyDepsPyprojectCacheEntry>
local buf_cache = {}

---@type table<integer, { tick: integer, data: table }>
local toml_buf_cache = {}

---@type table<string, { mtime: integer, size: integer, data: table }>
local toml_cache = {}

---@type table<string, PyDepsLockfileCacheEntry>
local lock_cache = {}

---@type table<string, PyDepsLockSnapshot>
local lock_snapshots = {}

---@type table<string, boolean>
local lock_pending = {}

---@param stat? table
---@return integer?, integer?
local function stat_key(stat)
  if not stat or not stat.mtime or not stat.mtime.sec then
    return nil, nil
  end
  local nsec = stat.mtime.nsec or 0
  local mtime = (stat.mtime.sec * 1000000000) + nsec
  return mtime, stat.size
end

---@param mtime1? integer
---@param size1? integer
---@param mtime2? integer
---@param size2? integer
---@return boolean
local function stat_matches(mtime1, size1, mtime2, size2)
  return mtime1 and mtime2 and mtime1 == mtime2 and size1 and size2 and size1 == size2
end

---@param root string
---@param path string
local function emit_lockfile_update(root, path)
  if not root or root == "" then
    return
  end
  util.emit_user_autocmd("PyDepsLockfileUpdated", { root = root, path = path })
end

---@param root string
---@param path string
local function schedule_lockfile_parse(root, path)
  if lock_pending[path] then
    return
  end
  lock_pending[path] = true
  -- Stamp the data with the state before the read: if the file is replaced
  -- meanwhile, the next lookup sees a different state and reads it again.
  local mtime, size = stat_key(uv.fs_stat(path))
  lockfile.parse_async(path, function(data)
    lock_pending[path] = nil
    if data then
      lock_cache[path] = { mtime = mtime or 0, size = size or 0, data = data }
    end
    emit_lockfile_update(root, path)
  end)
end

---@param bufnr integer
---@return PyDepsDependency[]
function M.get_pyproject(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return {}
  end

  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  local cached = buf_cache[bufnr]

  -- Return cached data if buffer hasn't changed
  if cached and cached.tick == tick then
    return cached.deps
  end

  -- Parse and cache fresh data
  local path = vim.api.nvim_buf_get_name(bufnr)
  local deps = pyproject.parse(path, bufnr)
  buf_cache[bufnr] = { tick = tick, deps = deps }

  return deps
end

---@param bufnr integer
function M.invalidate_pyproject(bufnr)
  buf_cache[bufnr] = nil
  toml_buf_cache[bufnr] = nil
end

---Decoded TOML document, read from the buffer when it is a pyproject.toml.
---@param path? string
---@param bufnr? integer
---@return table data Empty when there is nothing to read; callers must not mutate it
function M.get_toml(path, bufnr)
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) and util.is_pyproject(vim.api.nvim_buf_get_name(bufnr)) then
    local tick = vim.api.nvim_buf_get_changedtick(bufnr)
    local cached = toml_buf_cache[bufnr]
    if not cached or cached.tick ~= tick then
      local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      cached = { tick = tick, data = toml.decode(table.concat(lines, "\n") .. "\n") }
      toml_buf_cache[bufnr] = cached
    end
    return cached.data
  end

  local mtime, size = stat_key(path and uv.fs_stat(path))
  if not path or not mtime then
    return {}
  end
  local cached = toml_cache[path]
  if not cached or not stat_matches(cached.mtime, cached.size, mtime, size) then
    local file = io.open(path, "r")
    if not file then
      return {}
    end
    cached = { mtime = mtime, size = size, data = toml.decode(file:read("*a") or "") }
    file:close()
    toml_cache[path] = cached
  end
  return cached.data
end

---@param root string
---@return PyDepsLockfileData, boolean
---@param root string
---@param opts? { sync?: boolean }
---@return PyDepsLockfileData, boolean, boolean
function M.get_lockfile(root, opts)
  root = project.normalize_path(root)
  local path = project.find_file(root, "uv.lock")
  if not path then
    return { resolved = {}, packages = {}, graph = {} }, true, false
  end

  local stat = uv.fs_stat(path)
  if not stat then
    return { resolved = {}, packages = {}, graph = {} }, true, false
  end
  local mtime, size = stat_key(stat)
  local cached = lock_cache[path]

  -- Return cached data if file hasn't changed
  if cached and stat_matches(cached.mtime, cached.size, mtime, size) then
    return cached.data, false, false
  end

  if opts and opts.sync then
    local data = lockfile.parse_full(path)
    lock_cache[path] = { mtime = mtime or 0, size = size or 0, data = data }
    return data, false, false
  end

  -- Parse and cache fresh data asynchronously
  schedule_lockfile_parse(root, path)

  if cached then
    return cached.data, false, true
  end

  return { resolved = {}, packages = {}, graph = {} }, false, true
end

---@param root string
function M.invalidate_lockfile(root)
  root = project.normalize_path(root)
  local path = project.find_file(root, "uv.lock")
  if path then
    lock_cache[path] = nil
    lock_pending[path] = nil
  end
end

---Snapshot of uv.lock as it is on disk now, read past the cache.
---@param root string
---@return PyDepsLockSnapshot snapshot
---@return boolean missing
---@return string? err Why a lock that exists could not be read
function M.read_lock_snapshot(root)
  local path = vim.fs.joinpath(project.normalize_path(root), "uv.lock")
  if not uv.fs_stat(path) then
    return lockfile.snapshot(), true
  end
  local file, err = io.open(path, "rb")
  local text
  if file then
    text, err = file:read("*a")
    file:close()
  end
  return lockfile.snapshot(text), false, not text and err or nil
end

---@param root string
---@return PyDepsLockSnapshot?
function M.get_lock_snapshot(root)
  return lock_snapshots[project.normalize_path(root)]
end

---@param root string
---@param snapshot PyDepsLockSnapshot
function M.set_lock_snapshot(root, snapshot)
  lock_snapshots[project.normalize_path(root)] = snapshot
end

return M
