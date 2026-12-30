local util = require("pydeps.util")
local value = require("pydeps.sources.lock_value")
local markers = require("pydeps.core.markers")

local M = {}

---@alias PyDepsResolved table<string, string>
---@class PyDepsLockPackage
---@field id string
---@field name string
---@field version? string
---@field source table<string, string>
---@field dependencies table[]
---@field resolution_markers string[]
---@class PyDepsLockfileData
---@field resolved PyDepsResolved Only unambiguous universal versions
---@field packages table<string, PyDepsLockPackage> Universal package identities
---@field by_name table<string, string[]>
---@field graph table<string, string[]>
---@field members table<string, boolean> Workspace members; empty for a project on its own
---@field requires_python? string Python range the lock covers; for a workspace, shared by all members
---@field conflicts PyDepsLockConflict[][] Sets of extras and groups that cannot be active together

---@class PyDepsLockConflict
---@field package string
---@field extra? string
---@field group? string

local function source_key(source)
  local entries = {}
  for _, key in ipairs(vim.tbl_keys(source or {})) do
    entries[#entries + 1] = vim.json.encode({ key, source[key] })
  end
  table.sort(entries)
  return table.concat(entries, ",")
end

local function identity(pkg)
  return vim.json.encode({ pkg.name, pkg.version or "", source_key(pkg.source) })
end

local function matches(pkg, edge)
  return pkg.name == edge.name
    and (not edge.version or pkg.version == edge.version)
    and (not edge.source or source_key(pkg.source) == source_key(edge.source))
end

local function marker_active(expressions, env)
  if #expressions == 0 then
    return true
  end
  local unknown = false
  for _, expression in ipairs(expressions) do
    local active = markers.evaluate(expression, env)
    if active == true then
      return true
    end
    unknown = unknown or active == nil
  end
  if unknown then
    return nil
  end
  return false
end

-- The project the environment belongs to: the workspace member it names, or the
-- one at the lock's root. Its extras and groups are what a context selects.
local function is_project_package(pkg, env)
  local path = env.member or "."
  local source = pkg.source or {}
  -- `directory` is a member that another one depends on with `editable = false`.
  return source.editable == path or source.virtual == path or (env.member ~= nil and source.directory == path)
end

-- An unset selection leaves every extra or group of the project enabled.
local function selects(selection, name)
  return selection == nil or vim.tbl_contains(selection, util.normalize_package_name(name))
end

-- Name uv encodes for a conflict member in markers, e.g. `extra-3-app-cpu`.
local function conflict_key(item)
  local kind = item.extra and "extra" or item.group and "group" or "project"
  local name = item.extra or item.group
  return string.format("%s-%d-%s", kind, #item.package, item.package) .. (name and ("-" .. name) or "")
end

-- Whether each conflicting extra and group is active, keyed by its marker name.
-- Members of an unset selection are left out: they cannot all be active, and
-- which one is stays unknown unless the selection activates a rival.
local function conflict_states(data, env, project_name)
  local states = {}
  for _, set in ipairs(data.conflicts) do
    for _, item in ipairs(set) do
      if item.package == project_name then
        if item.extra and env.extras then
          states[conflict_key(item)] = selects(env.extras, item.extra)
        elseif item.group and env.dependency_groups then
          states[conflict_key(item)] = selects(env.dependency_groups, item.group)
        elseif not item.extra and not item.group then
          states[conflict_key(item)] = true
        end
      end
    end
  end
  local excluded = {}
  for _, set in ipairs(data.conflicts) do
    local active = vim.iter(set):any(function(item)
      return states[conflict_key(item)] == true
    end)
    for _, item in ipairs(active and set or {}) do
      if states[conflict_key(item)] == nil then
        excluded[conflict_key(item)] = false
      end
    end
  end
  return vim.tbl_extend("keep", states, excluded)
end

-- Whether an extra or group belongs to a conflict set of the project.
local function conflicting(data, project_name, kind, name)
  for _, set in ipairs(data.conflicts or {}) do
    for _, item in ipairs(set) do
      if item.package == project_name and item[kind] == name then
        return true
      end
    end
  end
  return false
end

-- Identities the project certainly installs, found by following edges whose
-- section and marker are known to be active. An environment holds one version
-- of a package, so the only identity reached here settles a fork.
local function certain_identities(data, env, project_id, usable)
  local project_name = data.packages[project_id].name
  local reached, extras, queue = { [project_id] = true }, {}, { project_id }

  local function enabled(id, edge)
    if edge.kind == "runtime" or (extras[id] and extras[id][edge.group] and edge.kind == "optional") then
      return true
    elseif id ~= project_id then
      return false
    end
    local kind = edge.kind == "optional" and "extra" or "group"
    local selection = env[kind == "extra" and "extras" or "dependency_groups"]
    if selection == nil and conflicting(data, project_name, kind, edge.group) then
      return false
    end
    return selects(selection, edge.group)
  end

  -- An edge names its version and source whenever the lock holds several.
  local function target(edge)
    local found
    for _, id in ipairs(data.by_name[edge.name] or {}) do
      if usable[id] and matches(data.packages[id], edge) then
        if found then
          return nil
        end
        found = id
      end
    end
    return found
  end

  while #queue > 0 do
    local id = table.remove(queue)
    for _, edge in ipairs(data.packages[id].dependencies or {}) do
      local child = enabled(id, edge)
        and (not edge.marker or markers.evaluate(edge.marker, env) == true)
        and target(edge)
      if child then
        local grew = not reached[child]
        reached[child] = true
        for _, extra in ipairs(edge.extra or {}) do
          extras[child] = extras[child] or {}
          grew = grew or not extras[child][extra]
          extras[child][extra] = true
        end
        if grew then
          queue[#queue + 1] = child
        end
      end
    end
  end
  return reached
end

-- Settle forked packages that the project reaches in exactly one version.
local function settle_forks(data, env, project_id, candidates, selected, resolved, ambiguous)
  local usable = {}
  for _, entries in pairs(candidates) do
    for _, entry in ipairs(entries) do
      usable[entry.id] = true
    end
  end
  local reached = certain_identities(data, env, project_id, usable)
  for name in pairs(ambiguous) do
    local ids = vim.tbl_filter(function(entry)
      return reached[entry.id]
    end, candidates[name])
    if #ids == 1 then
      selected[name] = ids[1].id
      resolved[name] = data.packages[ids[1].id].version
      ambiguous[name] = nil
    end
  end
end

local function compute_projection(data, env)
  local project_id
  for id, pkg in pairs(data.packages or {}) do
    if is_project_package(pkg, env) then
      project_id = id
    end
  end
  if project_id and #(data.conflicts or {}) > 0 then
    env = vim.tbl_extend("force", {}, env, {
      conflicts = conflict_states(data, env, data.packages[project_id].name),
    })
  end

  local selected, resolved, ambiguous = {}, {}, {}
  local candidates = {}
  for id, pkg in pairs(data.packages or {}) do
    local active = marker_active(pkg.resolution_markers or {}, env)
    if active ~= false then
      candidates[pkg.name] = candidates[pkg.name] or {}
      table.insert(candidates[pkg.name], { id = id, active = active })
    end
  end
  for name, entries in pairs(candidates) do
    if #entries == 1 and entries[1].active == true then
      selected[name] = entries[1].id
      resolved[name] = data.packages[entries[1].id].version
    else
      ambiguous[name] = true
    end
  end
  if project_id and next(ambiguous) then
    settle_forks(data, env, project_id, candidates, selected, resolved, ambiguous)
  end
  -- Only packages the project reaches may request extras, so an extra or group
  -- left out of the context cannot enable edges further down. Without a
  -- project package in the lock, every package counts as reached.
  local reached, has_project = {}, false
  for name, id in pairs(selected) do
    if is_project_package(data.packages[id], env) then
      reached[name], has_project = true, true
    end
  end
  local graph, extras = {}, {}
  local function enabled(edge, name, is_project)
    if edge.kind == "runtime" then
      return true
    elseif edge.kind == "optional" then
      return edge.group == env.extra
        or (extras[name] and extras[name][edge.group])
        or (is_project and selects(env.extras, edge.group))
    elseif edge.kind == "dev" then
      return edge.group == (env.dependency_group or env.group)
        or (is_project and selects(env.dependency_groups, edge.group))
    end
    return false
  end
  local changed = true
  while changed do
    changed = false
    for name, id in pairs(selected) do
      graph[name] = graph[name] or {}
      local seen = {}
      for _, child in ipairs(graph[name]) do
        seen[child] = true
      end
      local pkg = data.packages[id]
      local is_project = is_project_package(pkg, env)
      local propagates = not has_project or reached[name]
      for _, edge in ipairs(pkg.dependencies or {}) do
        local child = selected[edge.name] and data.packages[selected[edge.name]]
        if
          enabled(edge, name, is_project)
          and child
          and matches(child, edge)
          and (not edge.marker or markers.evaluate(edge.marker, env) == true)
        then
          if not seen[edge.name] then
            graph[name][#graph[name] + 1] = edge.name
            seen[edge.name] = true
          end
          if propagates then
            if has_project and not reached[edge.name] then
              reached[edge.name] = true
              changed = true
            end
            for _, extra in ipairs(edge.extra or {}) do
              extras[edge.name] = extras[edge.name] or {}
              if not extras[edge.name][extra] then
                extras[edge.name][extra] = true
                changed = true
              end
            end
          end
        end
      end
      table.sort(graph[name])
    end
  end
  return { resolved = resolved, selected = selected, ambiguous = ambiguous, graph = graph }
end

-- Projections keyed by lock data identity, then by environment contents.
-- Parsed lock data is immutable, so a projection stays valid until the lock is re-parsed.
local projections = setmetatable({}, { __mode = "k" })

---Project a universal lock without guessing when markers or identities are ambiguous.
---Extras and groups select optional edges; the universal package table is never filtered.
---Results are memoized per lock data and environment; callers must not mutate them.
function M.project(data, env)
  env = env or {}
  local env_key = vim.json.encode(env)
  local by_env = projections[data]
  if not by_env then
    by_env = {}
    projections[data] = by_env
  end
  local cached = by_env[env_key]
  if not cached then
    cached = compute_projection(data, env)
    by_env[env_key] = cached
  end
  return cached
end

---Advance bracket depth across `text`, ignoring brackets inside strings, so a
---multi-line value is decoded once when it closes instead of on every line.
---@param text string
---@param scan { depth: integer, quote?: string }
local function scan_collection(text, scan)
  local pos = 1
  while true do
    pos = text:find(scan.quote and "[\\\"']" or "[\"'%[%]{}]", pos)
    if not pos then
      return
    end
    local char = text:sub(pos, pos)
    if scan.quote then
      if char == "\\" and scan.quote == '"' then
        pos = pos + 1
      elseif char == scan.quote then
        scan.quote = nil
      end
    elseif char == '"' or char == "'" then
      scan.quote = char
    elseif char == "[" or char == "{" then
      scan.depth = scan.depth + 1
    elseif char == "]" or char == "}" then
      scan.depth = scan.depth - 1
    end
    pos = pos + 1
  end
end

local function parse_lines(lines)
  local packages, conflicts, members, current, section = {}, {}, {}, nil, nil
  local requires_python
  local pending_key, pending_parts, pending_scan
  local function finish()
    if current and current.name then
      current.id = identity(current)
      packages[current.id] = current
    end
  end
  local function assign(key, parsed)
    if not section and key == "conflicts" then
      conflicts = parsed
    elseif not section and key == "requires-python" then
      requires_python = parsed
    elseif section == "manifest" and key == "members" then
      for _, name in ipairs(parsed) do
        members[util.normalize_package_name(name)] = true
      end
    end
    if not current then
      return
    end
    if section == "package" then
      if key == "name" then
        current.name = util.parse_requirement_name(parsed)
      elseif key == "version" or key == "source" then
        current[key] = parsed
      elseif key == "resolution-markers" then
        current.resolution_markers = parsed
      end
    end
    local kind = section == "package" and key == "dependencies" and "runtime"
      or section == "package.optional-dependencies" and "optional"
      or section == "package.dev-dependencies" and "dev"
    if kind then
      for _, edge in ipairs(parsed) do
        if type(edge) == "table" and type(edge.name) == "string" then
          edge.name = util.parse_requirement_name(edge.name)
          edge.kind = kind
          edge.group = kind ~= "runtime" and key or nil
          current.dependencies[#current.dependencies + 1] = edge
        end
      end
    end
  end
  for _, raw in ipairs(lines or {}) do
    local line = util.strip_toml_comment(raw)
    local header = line:match("^%s*%[%[([^%]]+)%]%]%s*$")
    local table_header = line:match("^%s*%[([^%]]+)%]%s*$")
    if header or table_header then
      pending_key, pending_parts, pending_scan = nil, nil, nil
      section = header or table_header
      if header == "package" then
        finish()
        current = { source = {}, dependencies = {}, resolution_markers = {} }
      end
    elseif pending_key then
      pending_parts[#pending_parts + 1] = line
      scan_collection(line, pending_scan)
      if pending_scan.depth <= 0 then
        local parsed = value.parse(table.concat(pending_parts, "\n"))
        if parsed ~= nil then
          assign(pending_key, parsed)
        end
        pending_key, pending_parts, pending_scan = nil, nil, nil
      end
    elseif
      not section
      or section == "manifest"
      or section == "package"
      or section == "package.optional-dependencies"
      or section == "package.dev-dependencies"
    then
      local key, text = line:match("^%s*([%w_-]+)%s*=%s*(.+)$")
      if not key then
        local quoted
        quoted, text = line:match('^%s*(".-")%s*=%s*(.+)$')
        key = quoted and value.parse(quoted)
      end
      if
        key
        and (
          key == "name"
          or key == "version"
          or key == "source"
          or key == "resolution-markers"
          or key == "dependencies"
          or key == "conflicts"
          or key == "requires-python"
          or (section and section ~= "package")
        )
      then
        local scan = { depth = 0 }
        scan_collection(text, scan)
        if scan.depth > 0 then
          pending_key, pending_parts, pending_scan = key, { text }, scan
        else
          local parsed = value.parse(text)
          if parsed ~= nil then
            assign(key, parsed)
          end
        end
      end
    end
  end
  finish()
  local data = {
    packages = packages,
    by_name = {},
    conflicts = conflicts,
    members = members,
    requires_python = requires_python,
  }
  for id, pkg in pairs(packages) do
    data.by_name[pkg.name] = data.by_name[pkg.name] or {}
    table.insert(data.by_name[pkg.name], id)
  end
  for _, ids in pairs(data.by_name) do
    table.sort(ids)
  end
  local projection = compute_projection(data, {})
  data.resolved, data.graph = projection.resolved, projection.graph
  return data
end

-- A lockfile that exists but cannot be opened (e.g. permissions) is reported
-- once per path and error; a missing lockfile is reported by the caller.
---@param path string
---@param err? string
local function report_read_failure(path, err)
  vim.schedule(function()
    vim.notify_once(
      string.format("pydeps: Failed to read lockfile '%s'. Error: %s", path, err or "unknown error"),
      vim.log.levels.ERROR
    )
  end)
end

---@class PyDepsLockSnapshot
---@field packages table<string, PyDepsLockSnapshotPackage>
---@field groups table<string, string> Group of the packages a workspace consists of or declares
---@field digest? string Hash of the lock text; nil when there is no lock

---@class PyDepsLockSnapshotPackage
---@field versions string[]
---@field sources string[]
---@field version_sources table<string, string> Sources of each version, to tell forks apart

-- Source as text, e.g. `https://pypi.org/simple` or `git https://host/repo#commit`.
---@param source table<string, string>
---@return string
local function describe_source(source)
  if source.registry then
    return source.registry
  end
  local parts = {}
  for key, location in pairs(source) do
    parts[#parts + 1] = key .. " " .. tostring(location)
  end
  table.sort(parts)
  return #parts > 0 and table.concat(parts, " ") or "unknown"
end

---@param set table<string, boolean>
---@return string[]
local function sorted_keys(set)
  local keys = vim.tbl_keys(set)
  table.sort(keys)
  return keys
end

-- Label the workspace's own packages and what its members declare, so a change
-- another member asked for is not mistaken for a transitive one.
---@param data PyDepsLockfileData
---@return table<string, string>
local function workspace_groups(data)
  local declared_by, groups = {}, {}
  for _, pkg in pairs(data.packages) do
    if data.members[pkg.name] then
      groups[pkg.name] = "workspace"
      for _, edge in ipairs(pkg.dependencies) do
        declared_by[edge.name] = declared_by[edge.name] or {}
        declared_by[edge.name][pkg.name] = true
      end
    end
  end
  for name, members in pairs(declared_by) do
    groups[name] = groups[name] or "member:" .. table.concat(sorted_keys(members), ", ")
  end
  return groups
end

---Collect the versions and sources locked per name for environment-independent lock diffs.
---@param text? string The lock as written; nil when there is none
---@return PyDepsLockSnapshot
function M.snapshot(text)
  if not text then
    return { packages = {}, groups = {} }
  end
  local data = parse_lines(vim.split(text, "\n", { plain = true }))
  local seen = {}
  for _, pkg in pairs(data.packages) do
    local entry = seen[pkg.name] or { versions = {}, sources = {}, version_sources = {} }
    seen[pkg.name] = entry
    local version, source = pkg.version or "(dynamic)", describe_source(pkg.source)
    entry.versions[version] = true
    entry.sources[source] = true
    entry.version_sources[version] = entry.version_sources[version] or {}
    entry.version_sources[version][source] = true
  end
  local packages = {}
  for name, entry in pairs(seen) do
    packages[name] = {
      versions = sorted_keys(entry.versions),
      sources = sorted_keys(entry.sources),
      version_sources = vim.tbl_map(function(sources)
        return table.concat(sorted_keys(sources), ", ")
      end, entry.version_sources),
    }
  end
  return {
    packages = packages,
    groups = workspace_groups(data),
    digest = vim.fn.sha256((text:gsub("\r\n", "\n"))),
  }
end

---@param path? string
---@return PyDepsLockfileData
function M.parse_full(path)
  if not path then
    return { resolved = {}, packages = {} }
  end

  local lines = {}
  local file, err = io.open(path, "r")
  if not file then
    -- Only a missing file is expected; a permission error on the file or a
    -- parent directory must still be reported.
    local stat, _, stat_err = vim.uv.fs_stat(path)
    if stat or stat_err ~= "ENOENT" then
      report_read_failure(path, err)
    end
    return { resolved = {}, packages = {} }
  end
  for line in file:lines() do
    table.insert(lines, line)
  end
  file:close()
  return parse_lines(lines)
end

---@param path? string
---@param cb fun(data: PyDepsLockfileData? , err?: string)
---@return nil
function M.parse_async(path, cb)
  if not path then
    cb(nil, "path is nil")
    return
  end

  local uv = vim.uv
  uv.fs_open(path, "r", 438, function(open_err, fd)
    if open_err or not fd then
      if not vim.startswith(open_err or "", "ENOENT") then
        report_read_failure(path, open_err)
      end
      cb(nil, open_err or "open failed")
      return
    end

    uv.fs_fstat(fd, function(stat_err, stat)
      if stat_err or not stat then
        uv.fs_close(fd)
        cb(nil, stat_err or "fstat failed")
        return
      end
      local size = stat.size or 0
      if size == 0 then
        uv.fs_close(fd)
        cb(parse_lines({}))
        return
      end
      uv.fs_read(fd, size, 0, function(read_err, data)
        uv.fs_close(fd)
        if read_err then
          cb(nil, read_err)
          return
        end
        local lines = vim.split(data or "", "\n", { plain = true })
        cb(parse_lines(lines))
      end)
    end)
  end)
end

return M
