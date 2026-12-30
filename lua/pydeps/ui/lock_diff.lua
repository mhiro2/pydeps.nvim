local output = require("pydeps.ui.output")

local M = {}

---@class PyDepsLockDiffItem
---@field name string
---@field from string Versions before, comma separated for forks; empty when added
---@field to string Versions after; empty when removed

---@class PyDepsLockSourceChange
---@field name string
---@field version string
---@field from string
---@field to string

---@class PyDepsLockDiffChanges
---@field added PyDepsLockDiffItem[]
---@field removed PyDepsLockDiffItem[]
---@field updated PyDepsLockDiffItem[]
---@field sources PyDepsLockSourceChange[]

---@param package PyDepsLockSnapshotPackage
---@return string
local function describe_forks(package)
  return table.concat(
    vim.tbl_map(function(version)
      return version .. " " .. package.version_sources[version]
    end, package.versions),
    ", "
  )
end

---@param before PyDepsLockSnapshot
---@param after PyDepsLockSnapshot
---@return PyDepsLockDiffChanges
local function compute_changes(before, after)
  local changes = { added = {}, removed = {}, updated = {}, sources = {} }
  for name, new in pairs(after.packages) do
    local old = before.packages[name]
    local to = table.concat(new.versions, ", ")
    if not old then
      table.insert(changes.added, { name = name, from = "", to = to })
    else
      local from = table.concat(old.versions, ", ")
      if from ~= to then
        table.insert(changes.updated, { name = name, from = from, to = to })
      end
      local source_from, source_to = table.concat(old.sources, ", "), table.concat(new.sources, ", ")
      local traded = vim.iter(new.versions):any(function(version)
        local previous = old.version_sources[version]
        return previous ~= nil and previous ~= new.version_sources[version]
      end)
      if source_from == source_to and traded then
        -- Forks may trade sources among themselves.
        source_from, source_to = describe_forks(old), describe_forks(new)
      end
      if source_from ~= source_to then
        table.insert(changes.sources, { name = name, version = to, from = source_from, to = source_to })
      end
    end
  end
  for name, old in pairs(before.packages) do
    if not after.packages[name] then
      table.insert(changes.removed, { name = name, from = table.concat(old.versions, ", "), to = "" })
    end
  end
  for _, items in pairs(changes) do
    table.sort(items, function(a, b)
      return a.name < b.name
    end)
  end
  return changes
end

---@param deps_list PyDepsDependency[]
---@return table<string, string> name -> group
local function build_direct_map(deps_list)
  local map = {}
  for _, dep in ipairs(deps_list) do
    map[dep.name] = dep.group or "project"
  end
  return map
end

---@param group string
---@return string label
---@return string sort_key
local function group_display(group)
  if group == "project" then
    return "[project]", "0"
  end
  if group == "transitive" then
    return "[transitive]", "~" -- sorts last
  end
  local prefix, name = group:match("^([^:]+):(.+)$")
  if prefix and name then
    return ("[%s]  (%s)"):format(name, prefix), "1:" .. name
  end
  return "[" .. group .. "]", "1:" .. group
end

---@param changes PyDepsLockDiffChanges
---@return string
local function summary_line(changes)
  local parts = {}
  for _, entry in ipairs({
    { changes.updated, "updated" },
    { changes.added, "added" },
    { changes.removed, "removed" },
    { changes.sources, "source changed" },
  }) do
    if #entry[1] > 0 then
      table.insert(parts, ("%d %s"):format(#entry[1], entry[2]))
    end
  end
  return "Summary: " .. table.concat(parts, ", ")
end

---Describe how two locks differ in package versions and sources.
---@param before PyDepsLockSnapshot
---@param after PyDepsLockSnapshot
---@param deps_list PyDepsDependency[] Declarations that group the changes
---@return string[] lines
---@return table<integer, { name: string, removed: boolean }> packages Package on each line that names one
function M.build_lines(before, after, deps_list)
  if before.digest == after.digest then
    return { "No changes detected in uv.lock." }, {}
  end
  local changes = compute_changes(before, after)
  if #changes.added + #changes.removed + #changes.updated + #changes.sources == 0 then
    return {
      "No version or source changes.",
      "uv.lock differs in fields not compared here: markers, dependency edges, hashes or metadata.",
    }, {}
  end

  local lines, packages = { summary_line(changes) }, {}
  local function add(text, item, removed)
    table.insert(lines, text)
    packages[#lines] = { name = item.name, removed = removed }
  end

  local direct_map = build_direct_map(deps_list)
  ---@type table<string, { updated: PyDepsLockDiffItem[], added: PyDepsLockDiffItem[], removed: PyDepsLockDiffItem[] }>
  local groups = {}
  for _, kind in ipairs({ "updated", "added", "removed" }) do
    for _, item in ipairs(changes[kind]) do
      local group = direct_map[item.name] or after.groups[item.name] or before.groups[item.name] or "transitive"
      groups[group] = groups[group] or { updated = {}, added = {}, removed = {} }
      table.insert(groups[group][kind], item)
    end
  end

  -- Sort groups: project first, then optional/group alphabetically, transitive last
  local group_keys = vim.tbl_keys(groups)
  table.sort(group_keys, function(a, b)
    local _, ka = group_display(a)
    local _, kb = group_display(b)
    return ka < kb
  end)

  for _, key in ipairs(group_keys) do
    vim.list_extend(lines, { "", (group_display(key)) })
    for _, item in ipairs(groups[key].updated) do
      add(("  ~ %s %s -> %s"):format(item.name, item.from, item.to), item, false)
    end
    for _, item in ipairs(groups[key].added) do
      add(("  + %s %s"):format(item.name, item.to), item, false)
    end
    for _, item in ipairs(groups[key].removed) do
      add(("  - %s %s"):format(item.name, item.from), item, true)
    end
  end

  if #changes.sources > 0 then
    vim.list_extend(lines, { "", "Source changed" })
    for _, item in ipairs(changes.sources) do
      add(("  ! %s %s"):format(item.name, item.version), item, false)
      add("      " .. item.from, item, false)
      add("      -> " .. item.to, item, false)
    end
  end

  vim.list_extend(lines, {
    "",
    "Not compared: markers, dependency edges, hashes.",
    "Press <CR> on a package to show why it is needed",
  })
  return lines, packages
end

---@param buf integer
---@param packages table<integer, { name: string, removed: boolean }>
local function setup_keymaps(buf, packages)
  vim.keymap.set("n", "<CR>", function()
    local package = packages[vim.api.nvim_win_get_cursor(0)[1]]
    if not package then
      vim.notify("pydeps: no package on this line", vim.log.levels.WARN)
    elseif package.removed then
      vim.notify(("pydeps: %s is no longer in uv.lock"):format(package.name), vim.log.levels.INFO)
    else
      require("pydeps.commands").provenance(package.name)
    end
  end, { buffer = buf, desc = "PyDeps: Show why this package is needed", nowait = true, silent = true })
end

---@class PyDepsLockDiffOptions
---@field root string Project whose declarations group the changes
---@field title? string
---@field header? string[] Lines naming what is compared
---@field previous_deps? PyDepsDependency[] Declarations before the change, so a dropped one keeps its group

---@param before PyDepsLockSnapshot
---@param after PyDepsLockSnapshot
---@param opts PyDepsLockDiffOptions
---@return nil
function M.show(before, after, opts)
  local current = require("pydeps.sources.pyproject").parse(vim.fs.joinpath(opts.root, "pyproject.toml"))
  local deps_list = vim.list_extend(vim.list_extend({}, opts.previous_deps or {}), current)
  local body, body_packages = M.build_lines(before, after, deps_list)

  local lines = vim.list_extend({}, opts.header or {})
  local offset = #lines
  vim.list_extend(lines, body)
  local packages = {}
  for line, package in pairs(body_packages) do
    packages[line + offset] = package
  end

  output.show(opts.title or "PyDeps Lock Diff", lines, {
    root = opts.root,
    on_show = function(buf)
      setup_keymaps(buf, packages)
    end,
  })
end

return M
