local M = {}

local uv = vim.uv

--- Per-buffer cache for find_root results.
--- `false` is the sentinel for "looked up but not found" (distinguishes from
--- "never looked up" which is `nil`).
---@type table<integer, string|false>
local buf_root_cache = {}

--- Normalize a filesystem path into a canonical, stable cache key.
--- Resolves symlinks via `fs_realpath` when the path exists (e.g. macOS
--- /tmp -> /private/tmp), falling back to lexical normalization otherwise.
--- This keeps cache keys consistent regardless of how a caller spelled the
--- path (raw `tempname()` vs the symlink-resolved buffer name).
---@param path string?
---@return string?
function M.normalize_path(path)
  if not path or path == "" then
    return path
  end
  return vim.fs.normalize(uv.fs_realpath(path) or path)
end

---Closest project directory; for a workspace member, the member's own.
---@param bufnr integer
---@return string?
function M.find_root(bufnr)
  -- A pydeps view belongs to the project it describes, not to the cwd its
  -- scratch buffer is named under.
  local described = vim.b[bufnr].pydeps_root
  if described then
    return described
  end

  local cached = buf_root_cache[bufnr]
  if cached ~= nil then
    -- false means "previously looked up, not found"
    return cached or nil
  end

  local bufname = vim.api.nvim_buf_get_name(bufnr)
  local start = bufname ~= "" and vim.fs.dirname(bufname) or uv.cwd()
  local match = vim.fs.find({ "pyproject.toml", "uv.lock" }, { upward = true, path = start })[1]
  if not match then
    buf_root_cache[bufnr] = false
    return nil
  end

  local root = M.normalize_path(vim.fs.dirname(match))
  buf_root_cache[bufnr] = root
  return root
end

---@param dir string
---@return table uv The `tool.uv` table of the directory's pyproject.toml
local function uv_settings(dir)
  local document = require("pydeps.core.cache").get_toml(vim.fs.joinpath(dir, "pyproject.toml"))
  local settings = type(document.tool) == "table" and document.tool.uv
  return type(settings) == "table" and settings or {}
end

---Match a path against a glob the way uv does: braces are literal, `**` spans
---directories, and `*`, `?` do so only when `crosses` is set.
---@param glob string
---@param path string
---@param crosses boolean
---@return boolean
local function glob_match(glob, path, crosses)
  if glob == "" then
    return path == ""
  elseif glob == "**" then
    return true
  elseif vim.startswith(glob, "**/") then
    local rest = path
    repeat
      if glob_match(glob:sub(4), rest, crosses) then
        return true
      end
      rest = rest:match("^[^/]*/(.*)$")
    until not rest
    return false
  end

  local head = glob:sub(1, 1)
  if head == "*" then
    for i = 1, #path + 1 do
      if glob_match(glob:sub(2), path:sub(i), crosses) then
        return true
      elseif path:sub(i, i) == "/" and not crosses then
        return false
      end
    end
    return false
  elseif path == "" then
    return false
  end

  local char, rest = path:sub(1, 1), glob:sub(2)
  local negation, class, after = glob:match("^%[(!?)(%]?[^%]]*)%](.*)$")
  local matched = char == head
  if head == "?" then
    matched = crosses or char ~= "/"
  elseif class then
    rest = after
    local set = "[" .. (negation ~= "" and "^" or "") .. class:gsub("[%%%]%^]", "%%%0") .. "]"
    matched = char:match(set) ~= nil and (crosses or char ~= "/")
  end
  return matched and glob_match(rest, path:sub(2), crosses)
end

---Drop the `.`, `..` and empty components of a glob.
---@param glob string
---@return string
local function normalize_glob(glob)
  local parts = {}
  for part in glob:gmatch("[^/]+") do
    if part == ".." and #parts > 0 and parts[#parts] ~= ".." then
      parts[#parts] = nil
    elseif part ~= "." then
      parts[#parts + 1] = part
    end
  end
  return table.concat(parts, "/")
end

---@param globs any
---@param path string Path relative to the workspace root
---@param crosses boolean
---@return boolean
local function matches_any(globs, path, crosses)
  return vim.iter(type(globs) == "table" and globs or {}):any(function(glob)
    return type(glob) == "string" and glob_match(normalize_glob(glob), path, crosses)
  end)
end

---Directory whose uv.lock covers a project: the root of the uv workspace it is
---a member of, or the project itself. Like uv, only the closest pyproject.toml
---above the project is asked whether it is a workspace with this member.
---@param root string
---@return string
function M.lock_root(root)
  root = M.normalize_path(root)
  local settings = uv_settings(root)
  if settings.workspace or settings.managed == false or not M.find_file(root, "pyproject.toml") then
    return root
  end
  for dir in vim.fs.parents(root) do
    if M.find_file(dir, "pyproject.toml") then
      local workspace = uv_settings(dir).workspace
      local path = vim.fs.relpath(dir, root)
      if
        type(workspace) == "table"
        and path
        -- uv finds members by listing directories but tests excludes as text,
        -- where a wildcard also covers what lies below the directory.
        and matches_any(workspace.members, path, false)
        and not matches_any(workspace.exclude, path, true)
      then
        return dir
      end
      return root
    end
  end
  return root
end

---Path of a workspace member below the workspace root, as uv.lock writes it.
---@param root string
---@return string? path nil for a project that has uv.lock next to it
function M.member_path(root)
  root = M.normalize_path(root)
  local lock_root = M.lock_root(root)
  return lock_root ~= root and vim.fs.relpath(lock_root, root) or nil
end

---Clear the cached root for a single buffer.
---@param bufnr integer
function M.clear_cache(bufnr)
  buf_root_cache[bufnr] = nil
end

---Clear the entire root cache (all buffers).
function M.clear_all_caches()
  buf_root_cache = {}
end

---@param root? string
---@param filename string
---@return string?
function M.find_file(root, filename)
  if not root then
    return nil
  end
  local candidate = vim.fs.joinpath(root, filename)
  if vim.fn.filereadable(candidate) == 1 then
    return candidate
  end
  return nil
end

return M
