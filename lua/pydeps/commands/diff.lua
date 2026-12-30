local buffer_context = require("pydeps.core.buffer_context")
local cache = require("pydeps.core.cache")
local lock_diff = require("pydeps.ui.lock_diff")
local lockfile = require("pydeps.sources.lockfile")
local project = require("pydeps.core.project")
local pyproject = require("pydeps.sources.pyproject")
local util = require("pydeps.util")

local M = {}

---@param dir string
---@param args string[]
---@param cb fun(result: vim.SystemCompleted)
local function git(dir, args, cb)
  local cmd = vim.list_extend({ "git", "-C", dir }, args)
  local ok, err = pcall(vim.system, cmd, { text = true }, vim.schedule_wrap(cb))
  if not ok then
    cb({ code = -1, signal = 0, stdout = "", stderr = tostring(err) })
  end
end

---@param message string
---@param result vim.SystemCompleted
local function report_failure(message, result)
  local detail = util.trim(result.stderr or "")
  vim.notify("pydeps: " .. message .. (detail ~= "" and "\n" .. detail or ""), vim.log.levels.ERROR)
end

---Read a file of `dir` as it is in a commit.
---@param dir string
---@param commit string
---@param name string
---@param cb fun(text?: string) nil when the commit does not have the file
local function read_at(dir, commit, name, cb)
  git(dir, { "ls-tree", "--name-only", commit, "--", name }, function(listing)
    if listing.code ~= 0 then
      report_failure(("failed to look up %s in Git"):format(name), listing)
    elseif util.trim(listing.stdout or "") == "" then
      cb(nil)
    else
      git(dir, { "cat-file", "blob", ("%s:./%s"):format(commit, name) }, function(blob)
        if blob.code ~= 0 then
          report_failure(("failed to read %s from Git"):format(name), blob)
          return
        end
        cb(blob.stdout or "")
      end)
    end
  end)
end

---Compare uv.lock on disk with the one in a commit.
---@param ref? string Revision to compare with, `HEAD` by default
---@return nil
function M.run(ref)
  ref = ref or "HEAD"
  local root = buffer_context.find_root(buffer_context.current_buf())
  if not root then
    vim.notify("pydeps: project root not found", vim.log.levels.WARN)
    return
  end

  local lock_root = project.lock_root(root)
  local member = project.member_path(root)
  local declarations = member and vim.fs.joinpath(member, "pyproject.toml") or "pyproject.toml"

  git(lock_root, { "rev-parse", "--verify", "--quiet", "--end-of-options", ref }, function(revision)
    if revision.code ~= 0 then
      report_failure(("cannot find Git revision '%s'"):format(ref), revision)
      return
    end
    local commit = util.trim(revision.stdout)
    read_at(lock_root, commit, "uv.lock", function(old_lock)
      read_at(lock_root, commit, declarations, function(old_pyproject)
        local after, missing, err = cache.read_lock_snapshot(root)
        if err then
          vim.notify("pydeps: cannot read uv.lock: " .. err, vim.log.levels.ERROR)
          return
        end
        if missing and not old_lock then
          vim.notify(("pydeps: uv.lock not found on disk or in %s"):format(ref), vim.log.levels.WARN)
          return
        end
        local before = lockfile.snapshot(old_lock)
        local function side(label, absent)
          return absent and label .. " (no uv.lock)" or label
        end
        lock_diff.show(before, after, {
          root = root,
          title = "PyDeps Diff",
          header = {
            ("%s -> %s"):format(
              side(("%s (%s)"):format(ref, commit:sub(1, 8)), not old_lock),
              side("Working tree", missing)
            ),
            "",
          },
          previous_deps = old_pyproject and pyproject.parse_text(old_pyproject) or nil,
        })
      end)
    end)
  end)
end

return M
