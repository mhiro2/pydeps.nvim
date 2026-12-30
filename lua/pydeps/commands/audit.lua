local buffer_context = require("pydeps.core.buffer_context")
local cache = require("pydeps.core.cache")
local source = require("pydeps.core.source")
local util = require("pydeps.util")

local M = {}

---Split the locked packages into those OSV may be asked about and those it
---has no data for. Workspace members are the project's own code, not findings.
---@param lock_data PyDepsLockfileData
---@param root string
---@return PyDepsAuditPackage[] public
---@return PyDepsOSVPackageResult[] skipped
local function collect_lock_packages(lock_data, root)
  local resolver = source.resolver(nil, root)
  local public, skipped, seen = {}, {}, {}
  for _, package in pairs(lock_data.packages or {}) do
    local origin = resolver.package_origin(package)
    if origin.kind == "unknown" then
      origin = resolver.origin(package)
    end
    local key = table.concat({ package.name, package.version or "", origin.public and "" or origin.detail }, "@")
    if package.version and origin.kind ~= "workspace" and not seen[key] then
      seen[key] = true
      local entry = { name = package.name, version = package.version }
      if not origin.public then
        entry.status = "not_scanned"
        entry.error = "source is " .. origin.detail
        entry.vulnerabilities = {}
      end
      table.insert(origin.public and public or skipped, entry)
    end
  end
  local function by_identity(a, b)
    return a.name == b.name and a.version < b.version or a.name < b.name
  end
  table.sort(public, by_identity)
  table.sort(skipped, by_identity)
  return public, skipped
end

---@return nil
function M.run()
  local bufnr = buffer_context.current_buf()
  local root = buffer_context.find_root(bufnr)
  if not root then
    vim.notify("pydeps: project root not found", vim.log.levels.WARN)
    return
  end

  local lock_data, missing = cache.get_lockfile(root, { sync = true })
  if missing then
    vim.notify("pydeps: uv.lock not found", vim.log.levels.WARN)
    return
  end

  local packages, skipped = collect_lock_packages(lock_data, root)
  if #packages + #skipped == 0 then
    vim.notify("pydeps: no lockfile packages found", vim.log.levels.WARN)
    return
  end

  vim.notify("pydeps: running OSV audit", vim.log.levels.INFO)
  local osv = require("pydeps.providers.osv")
  local security_audit = require("pydeps.ui.security_audit")
  osv.audit(packages, function(results, err)
    local summary = security_audit.show(vim.list_extend(vim.list_extend({}, results), skipped), {
      root = root,
      error = err,
    })

    util.emit_user_autocmd("PyDepsAuditCompleted", {
      root = root,
      scanned = summary.scanned_packages,
      vulnerable_packages = summary.vulnerable_packages,
      vulnerabilities = summary.total_vulnerabilities,
      error = err,
    })

    if err then
      vim.notify("pydeps: OSV audit completed with errors: " .. err, vim.log.levels.WARN)
    end
  end)
end

return M
