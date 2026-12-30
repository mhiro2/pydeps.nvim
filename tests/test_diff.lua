local MiniTest = require("mini.test")
local helpers = require("tests.test_helpers")

local T = helpers.create_test_set()

---@param dir string
---@param ... string
local function git(dir, ...)
  local result = vim
    .system({
      "git",
      "-C",
      dir,
      "-c",
      "user.name=test",
      "-c",
      "user.email=test@example.com",
      "-c",
      "commit.gpgsign=false",
      "-c",
      "core.hooksPath=/dev/null",
      ...,
    }, { text = true })
    :wait()
  assert(result.code == 0, result.stderr)
end

---@param dir string
---@param source string
---@param requests? string
local function write_lock(dir, source, requests)
  local lines = {
    "version = 1",
    "[[package]]",
    'name = "sdk"',
    'version = "1.2.0"',
    ('source = { registry = "%s" }'):format(source),
  }
  if requests then
    vim.list_extend(lines, {
      "[[package]]",
      'name = "requests"',
      ('version = "%s"'):format(requests),
      'source = { registry = "https://pypi.org/simple" }',
    })
  end
  vim.fn.writefile(lines, dir .. "/uv.lock")
end

---Commit a project in a subdirectory of a repository and open it.
---@return string dir
local function open_repository()
  local repository = vim.fn.resolve(vim.fn.tempname())
  local dir = repository .. "/service"
  vim.fn.mkdir(dir, "p")
  helpers.defer(function()
    vim.fn.delete(repository, "rf")
  end)
  git(repository, "init", "-q", "-b", "main")
  vim.fn.writefile({ "[project]", 'dependencies = ["requests", "sdk"]' }, dir .. "/pyproject.toml")
  git(repository, "add", ".")
  git(repository, "commit", "-qm", "without lock")
  write_lock(dir, "https://pkgs.example/simple", "2.32.0")
  git(repository, "add", ".")
  git(repository, "commit", "-qm", "with lock")
  vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/pyproject.toml"))
  return dir
end

---Run the command and return the lines it shows, or the message it reports.
---@param command string
---@return string[]? lines, string? message
local function run(command)
  local shown, message
  helpers.stub(require("pydeps.ui.output"), "show", function(_, lines)
    shown = lines
  end)
  helpers.stub(vim, "notify", function(text)
    message = text
  end)
  vim.cmd(command)
  helpers.wait_for(function()
    return shown ~= nil or message ~= nil
  end, command)
  if shown then
    shown[1] = shown[1]:gsub("%(%x+%)", "(commit)")
  end
  return shown, message
end

T["diff compares the working tree with HEAD, including dropped dependencies"] = function()
  local dir = open_repository()
  write_lock(dir, "https://pypi.org/simple")
  vim.fn.writefile({ "[project]", 'dependencies = ["sdk"]' }, dir .. "/pyproject.toml")

  local lines = run("PyDepsDiff")
  MiniTest.expect.equality(vim.list_slice(lines or {}, 1, 11), {
    "HEAD (commit) -> Working tree",
    "",
    "Summary: 1 removed, 1 source changed",
    "",
    "[project]",
    "  - requests 2.32.0",
    "",
    "Source changed",
    "  ! sdk 1.2.0",
    "      https://pkgs.example/simple",
    "      -> https://pypi.org/simple",
  })
end

T["diff reports an unchanged lock"] = function()
  local dir = open_repository()
  git(dir, "tag", "-a", "v1", "-m", "release")
  for _, ref in ipairs({ "v1", ":/with lock" }) do
    MiniTest.expect.equality((run("PyDepsDiff " .. ref) or {})[3], "No changes detected in uv.lock.")
  end
  MiniTest.expect.equality(run("PyDepsDiff main"), {
    "main (commit) -> Working tree",
    "",
    "No changes detected in uv.lock.",
  })
end

T["diff accepts a side without uv.lock"] = function()
  local dir = open_repository()
  local lines = run("PyDepsDiff HEAD~1")
  MiniTest.expect.equality(vim.list_slice(lines or {}, 1, 3), {
    "HEAD~1 (commit) (no uv.lock) -> Working tree",
    "",
    "Summary: 2 added",
  })

  vim.fn.delete(dir .. "/uv.lock")
  lines = run("PyDepsDiff")
  MiniTest.expect.equality(vim.list_slice(lines or {}, 1, 3), {
    "HEAD (commit) -> Working tree (no uv.lock)",
    "",
    "Summary: 2 removed",
  })
  local _, message = run("PyDepsDiff HEAD~1")
  MiniTest.expect.equality(message, "pydeps: uv.lock not found on disk or in HEAD~1")
end

T["diff rejects revisions Git does not know"] = function()
  open_repository()
  for _, ref in ipairs({ "missing", "--all", "HEAD..main" }) do
    local lines, message = run("PyDepsDiff " .. ref)
    MiniTest.expect.equality(lines, nil)
    MiniTest.expect.equality(vim.startswith(message or "", ("pydeps: cannot find Git revision '%s'"):format(ref)), true)
  end
end

T["diff does not report an unreadable lock as removed"] = function()
  local dir = open_repository()
  vim.fn.delete(dir .. "/uv.lock")
  vim.fn.mkdir(dir .. "/uv.lock")
  local message
  helpers.stub(vim, "notify", function(text)
    message = text
  end)
  vim.cmd("PyDepsDiff")
  helpers.wait_for(function()
    return message ~= nil
  end, "the read error")
  MiniTest.expect.equality(vim.startswith(message, "pydeps: cannot read uv.lock: "), true)
end

return T
