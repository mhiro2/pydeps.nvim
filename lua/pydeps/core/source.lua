---Where a dependency comes from, and whether its name may be looked up on
---public services such as PyPI and OSV.

---@class PyDepsOrigin
---@field kind "pypi"|"index"|"git"|"url"|"path"|"workspace"|"unknown"
---@field public boolean Whether the package is the one public PyPI serves
---@field label? string Short text for badges
---@field detail? string Full text for the info window and messages

---@class PyDepsIndex
---@field name? string
---@field url string

---@class PyDepsSourceResolver
---@field origin fun(dep: { name: string, spec?: string, group?: string }): PyDepsOrigin
---@field package_origin fun(pkg: PyDepsLockPackage): PyDepsOrigin
---@field searchable fun(prefix: string): boolean Whether a typed name may be sent to PyPI search

local cache = require("pydeps.core.cache")
local config = require("pydeps.config")
local context = require("pydeps.core.context")
local lockfile = require("pydeps.sources.lockfile")
local markers = require("pydeps.core.markers")
local project = require("pydeps.core.project")
local ui_shared = require("pydeps.ui.shared")
local util = require("pydeps.util")

local M = {}

---@type PyDepsOrigin
M.PYPI = { kind = "pypi", public = true }

local PYPI_INDEXES = { "https://pypi.org/simple", "https://pypi.python.org/simple" }

-- Index URLs without credentials, host case and trailing slashes, so the
-- spelling in a config file matches the one uv writes to the lock.
---@param url string
---@return string
local function normalize_url(url)
  local scheme, authority, path = url:match("^(%a[%w+.-]*://)([^/]*)(.*)$")
  if scheme then
    url = scheme:lower() .. authority:gsub("^.*@", ""):lower() .. path
  end
  return (url:gsub("/+$", ""))
end

---@param url string
---@return boolean
local function is_pypi(url)
  local normalized = normalize_url(url)
  for _, candidate in ipairs(vim.list_extend(vim.list_extend({}, PYPI_INDEXES), config.options.pypi_mirrors or {})) do
    if normalize_url(candidate) == normalized then
      return true
    end
  end
  return false
end

---@param url string
---@param name? string
---@return PyDepsOrigin
local function index_origin(url, name)
  if is_pypi(url) then
    return M.PYPI
  end
  local location = normalize_url(url)
  local label = name or location:match("^%a[%w+.-]*://([^/]+)") or location
  return {
    kind = "index",
    public = false,
    label = label,
    detail = label == location and location or ("%s (%s)"):format(label, location),
  }
end

---@param url string Git URL as declared or locked, e.g. `https://host/repo?tag=v1#commit`
---@param ref? string
---@return PyDepsOrigin
local function git_origin(url, ref)
  local location, commit = url:match("^(.-)#(%x+)$")
  location = normalize_url((location or url):gsub("^git%+", ""):gsub("%?.*$", ""))
  ref = ref or commit and commit:sub(1, 8)
  return {
    kind = "git",
    public = false,
    label = ref and "git " .. ref or "git",
    detail = "git " .. location .. (ref and " @ " .. ref or ""),
  }
end

---@param url string
---@return PyDepsOrigin
local function url_origin(url)
  return { kind = "url", public = false, label = "url", detail = normalize_url(url) }
end

---@param path string
---@return PyDepsOrigin
local function path_origin(path)
  return { kind = "path", public = false, label = path, detail = "path " .. path }
end

---@param name string
---@param path? string
---@return PyDepsOrigin
local function workspace_origin(name, path)
  return {
    kind = "workspace",
    public = false,
    label = "workspace",
    detail = "workspace member " .. name .. (path and path ~= "." and (" (%s)"):format(path) or ""),
  }
end

---@param uv table `tool.uv` table, or the root of a uv.toml
---@param result PyDepsIndex[]
local function collect_indexes(uv, result)
  local function add(url, name)
    if type(url) == "string" and url ~= "" then
      result[#result + 1] = { url = url, name = type(name) == "string" and name or nil }
    end
  end
  for _, index in ipairs(type(uv.index) == "table" and uv.index or {}) do
    if type(index) == "table" then
      add(index.url, index.name)
    end
  end
  add(uv["index-url"])
  for _, key in ipairs({ "extra-index-url", "find-links" }) do
    for _, url in ipairs(type(uv[key]) == "table" and uv[key] or { uv[key] }) do
      add(url)
    end
  end
end

---@param result PyDepsIndex[]
local function collect_env_indexes(result)
  for variable, separator in pairs({
    UV_DEFAULT_INDEX = "%s",
    UV_INDEX = "%s",
    UV_INDEX_URL = "%s",
    UV_EXTRA_INDEX_URL = "%s",
    UV_FIND_LINKS = ",",
  }) do
    for item in (vim.env[variable] or ""):gmatch("[^" .. separator .. "]+") do
      local name, url = item:match("^([%w._-]+)=(.+)$")
      result[#result + 1] = { url = url or item, name = name }
    end
  end
end

-- uv.toml files uv reads for a project: its own, then the user's and the system's.
---@param root? string
---@return string[]
local function uv_config_paths(root)
  if vim.env.UV_CONFIG_FILE and vim.env.UV_CONFIG_FILE ~= "" then
    return { vim.env.UV_CONFIG_FILE }
  elseif vim.env.UV_NO_CONFIG and vim.env.UV_NO_CONFIG ~= "" then
    return {}
  end
  local paths = root and { vim.fs.joinpath(root, "uv.toml") } or {}
  if vim.fn.has("win32") == 1 then
    for _, base in ipairs({ vim.env.APPDATA or "", vim.env.PROGRAMDATA or "" }) do
      if base ~= "" then
        paths[#paths + 1] = vim.fs.joinpath(base, "uv", "uv.toml")
      end
    end
    return paths
  end
  local xdg = vim.env.XDG_CONFIG_HOME
  paths[#paths + 1] = vim.fs.joinpath(xdg and xdg ~= "" and xdg or vim.fs.normalize("~/.config"), "uv", "uv.toml")
  local system = vim.env.XDG_CONFIG_DIRS
  for dir in (system and system ~= "" and system or "/etc/xdg"):gmatch("[^:]+") do
    paths[#paths + 1] = vim.fs.joinpath(dir, "uv", "uv.toml")
  end
  paths[#paths + 1] = "/etc/uv/uv.toml"
  return paths
end

---@param document table
---@return table
local function tool_uv(document)
  local uv = type(document.tool) == "table" and document.tool.uv
  return type(uv) == "table" and uv or {}
end

---Origin a requirement states itself, as in `name @ git+https://host/repo`.
---@param spec? string
---@return PyDepsOrigin?
local function direct_reference(spec)
  local target = spec and spec:match("^%s*[%w%._-]+%s*@%s*(%S+)") or spec and spec:match("^%s*[^;]-%]%s*@%s*(%S+)")
  if not target then
    return nil
  elseif vim.startswith(target, "git+") then
    return git_origin(target)
  elseif vim.startswith(target, "file:") then
    return path_origin((target:gsub("^file:", ""):gsub("^//", "")))
  elseif target:find("^[./]") then
    return path_origin(target)
  end
  return url_origin(target)
end

---Requirement strings of a decoded pyproject.toml: every dependency section,
---and the overrides and constraints that can point uv at another source.
---@param document table
---@return string[]
local function requirements(document)
  local metadata = type(document.project) == "table" and document.project or {}
  local settings = tool_uv(document)
  local arrays = vim.tbl_values({
    metadata.dependencies,
    settings["override-dependencies"],
    settings["constraint-dependencies"],
    settings["dev-dependencies"],
  })
  for _, section in ipairs({ metadata["optional-dependencies"] or {}, document["dependency-groups"] or {} }) do
    vim.list_extend(arrays, type(section) == "table" and vim.tbl_values(section) or {})
  end
  local result = {}
  for _, array in pairs(arrays) do
    for _, spec in ipairs(type(array) == "table" and array or {}) do
      result[#result + 1] = type(spec) == "string" and spec or nil
    end
  end
  return result
end

---Build the lookups for one project from its declarations, uv settings and lock.
---@param bufnr? integer Open pyproject.toml, read instead of the file on disk
---@param root? string
---@param opts? { sync?: boolean } `sync` reads a changed lock at once instead of reporting it as loading
---@return PyDepsSourceResolver
function M.resolver(bufnr, root, opts)
  local lock_data, _, loading = { packages = {} }, true, false
  if root then
    lock_data, _, loading = cache.get_lockfile(root, opts)
  end
  local env = context.env(root)
  local selected = lockfile.project(lock_data, env).selected
  local document = cache.get_toml(root and vim.fs.joinpath(root, "pyproject.toml"), bufnr)
  local project_name = type(document.project) == "table" and document.project.name
  project_name = type(project_name) == "string" and util.normalize_package_name(project_name) or nil

  -- A workspace member inherits the root's settings and overrides its sources by name.
  local lock_root = root and project.lock_root(root)
  local shared = lock_root ~= root and cache.get_toml(vim.fs.joinpath(lock_root, "pyproject.toml")) or {}
  local sources = {}
  for _, settings in ipairs({ tool_uv(shared), tool_uv(document) }) do
    for name, entry in pairs(type(settings.sources) == "table" and settings.sources or {}) do
      if type(entry) == "table" then
        sources[util.normalize_package_name(name)] = vim.islist(entry) and entry or { entry }
      end
    end
  end

  ---@type table<string, PyDepsOrigin>
  local direct_references = {}
  for _, spec in ipairs(vim.list_extend(requirements(shared), requirements(document))) do
    local name = util.parse_requirement_name(spec)
    if name then
      direct_references[name] = direct_reference(spec) or direct_references[name]
    end
  end

  ---@type PyDepsIndex[]?
  local indexes
  local function configured_indexes()
    if not indexes then
      -- The first index of a name is the one a source refers to, so the
      -- project's own come before those of the user and the environment.
      indexes = {}
      collect_indexes(tool_uv(document), indexes)
      collect_indexes(tool_uv(shared), indexes)
      for _, path in ipairs(uv_config_paths(lock_root)) do
        collect_indexes(cache.get_toml(path), indexes)
      end
      collect_env_indexes(indexes)
    end
    return indexes
  end

  local resolver = {}

  function resolver.package_origin(pkg)
    local source = pkg.source or {}
    local path = source.editable or source.virtual or source.directory or source.path
    if source.registry then
      for _, index in ipairs(configured_indexes()) do
        if index.name and normalize_url(index.url) == normalize_url(source.registry) then
          return index_origin(source.registry, index.name)
        end
      end
      return index_origin(source.registry)
    elseif source.git then
      return git_origin(source.git)
    elseif source.url then
      return url_origin(source.url)
    elseif path == "." or (path and lock_data.members and lock_data.members[pkg.name]) then
      return workspace_origin(pkg.name, path)
    elseif path then
      return path_origin(path)
    end
    return { kind = "unknown", public = false, detail = "unknown" }
  end

  ---@param name string
  ---@param entry table One `tool.uv.sources` entry
  ---@return PyDepsOrigin?
  local function entry_origin(name, entry)
    if type(entry.index) == "string" then
      for _, index in ipairs(configured_indexes()) do
        if index.name == entry.index then
          return index_origin(index.url, index.name)
        end
      end
      return { kind = "index", public = false, label = entry.index, detail = entry.index }
    elseif type(entry.git) == "string" then
      return git_origin(entry.git, entry.rev or entry.tag or entry.branch)
    elseif type(entry.url) == "string" then
      return url_origin(entry.url)
    elseif type(entry.path) == "string" then
      return path_origin(entry.path)
    elseif entry.workspace == true then
      return workspace_origin(name)
    end
    return nil
  end

  ---@param dep { name: string, spec?: string, group?: string }
  ---@param entry table One `tool.uv.sources` entry
  ---@return boolean
  local function applies(dep, entry)
    local kind, section = (dep.group or ""):match("^(%a+):(.+)$")
    section = section and util.normalize_package_name(section)
    local function in_section(name, expected)
      return not name or not dep.group or (kind == expected and util.normalize_package_name(name) == section)
    end
    return in_section(entry.extra, "optional")
      and in_section(entry.group, "group")
      and (not entry.marker or markers.evaluate(entry.marker, ui_shared.with_extra_env(env, dep)) ~= false)
  end

  -- Origin pyproject.toml declares. A package may list one source per marker,
  -- extra or group. The lock tells what the others resolve to; without it,
  -- any private source keeps the name private.
  ---@param dep { name: string, spec?: string, group?: string }
  ---@param is_locked boolean
  ---@return PyDepsOrigin?
  local function declared_origin(dep, is_locked)
    local direct = direct_reference(dep.spec) or not is_locked and direct_references[dep.name]
    if direct then
      return direct
    elseif dep.name == project_name then
      return workspace_origin(dep.name)
    end
    local result
    for _, entry in ipairs(sources[dep.name] or {}) do
      local relevant = type(entry) == "table" and (not is_locked or applies(dep, entry))
      local origin = relevant and entry_origin(dep.name, entry)
      if origin and (not result or (result.public and not origin.public)) then
        result = origin
      end
    end
    return result
  end

  -- Origin the lock records: the selected version's, or for an unsettled fork
  -- the first one that is not public.
  ---@param name string
  ---@return PyDepsOrigin?
  local function locked_origin(name)
    local ids = selected[name] and { selected[name] } or (lock_data.by_name or {})[name] or {}
    local result
    for _, id in ipairs(ids) do
      local origin = resolver.package_origin(lock_data.packages[id])
      if origin.kind ~= "unknown" and (not result or (result.public and not origin.public)) then
        result = origin
      end
    end
    return result
  end

  -- Whether nothing in the project resolves from anywhere but public PyPI, so
  -- a name without a recorded source can only come from there.
  ---@type boolean?
  local pypi_only
  local function only_pypi()
    if pypi_only == nil then
      pypi_only = vim.iter(configured_indexes()):all(function(index)
        return is_pypi(index.url)
      end) and vim.iter(pairs(lock_data.packages or {})):all(function(_, pkg)
        return not (pkg.source and pkg.source.registry) or is_pypi(pkg.source.registry)
      end)
    end
    return pypi_only
  end

  function resolver.origin(dep)
    local locked = locked_origin(dep.name)
    local declared = declared_origin(dep, locked ~= nil)
    -- The lock describes the version on display, so it wins while both apply;
    -- a source declared since the last lock still keeps the name private.
    for _, origin in ipairs({ locked or false, declared or false }) do
      if origin and not origin.public then
        return origin
      end
    end
    if loading then
      -- The lock at hand may be the one being replaced, so what it calls
      -- public is not acted on before the new one is read.
      return { kind = "unknown", public = false, detail = "unknown until uv.lock is read" }
    elseif locked or declared or only_pypi() then
      return M.PYPI
    end
    return { kind = "unknown", public = false, detail = "unknown until locked" }
  end

  function resolver.searchable(prefix)
    if loading or not only_pypi() then
      return false
    end
    prefix = util.normalize_package_name(prefix)
    local names = vim.list_extend(vim.tbl_keys(sources), vim.tbl_keys(lock_data.by_name or {}))
    vim.list_extend(names, vim.tbl_keys(direct_references))
    names[#names + 1] = project_name
    return not vim.iter(names):any(function(name)
      return vim.startswith(name, prefix) and not resolver.origin({ name = name }).public
    end)
  end

  return resolver
end

return M
