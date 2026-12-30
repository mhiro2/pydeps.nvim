local MiniTest = require("mini.test")
local helpers = require("tests.test_helpers")
local lock_diff = require("pydeps.ui.lock_diff")

local T = helpers.create_test_set()

local PYPI = "https://pypi.org/simple"

---@param packages table<string, string|{ [1]: string, [2]: string }> version, or version and source
---@return PyDepsLockSnapshot
local function snapshot(packages)
  local result = {}
  for name, entry in pairs(packages) do
    local version, source = entry, PYPI
    if type(entry) == "table" then
      version, source = entry[1], entry[2]
    end
    result[name] = { versions = { version }, sources = { source }, version_sources = { [version] = source } }
  end
  return { packages = result, groups = {}, digest = vim.json.encode(result) }
end

---@param before table
---@param after table
---@param deps_list PyDepsDependency[]
---@return string[] lines, table<integer, { name: string, removed: boolean }> packages
local function build(before, after, deps_list)
  return lock_diff.build_lines(snapshot(before), snapshot(after), deps_list)
end

T["build_lines returns no-change message for identical locks"] = function()
  MiniTest.expect.equality(build({ a = "1.0" }, { a = "1.0" }, {}), { "No changes detected in uv.lock." })
end

T["build_lines does not claim equality when other fields changed"] = function()
  local before, after = snapshot({ a = "1.0" }), snapshot({ a = "1.0" })
  after.digest = "other"
  MiniTest.expect.equality(lock_diff.build_lines(before, after, {}), {
    "No version or source changes.",
    "uv.lock differs in fields not compared here: markers, dependency edges, hashes or metadata.",
  })
end

T["build_lines reports a source change at the same version"] = function()
  local lines, packages = build({ sdk = { "1.2.0", "https://pkgs.example/simple" } }, { sdk = "1.2.0" }, {})
  MiniTest.expect.equality(vim.list_slice(lines, 1, 6), {
    "Summary: 1 source changed",
    "",
    "Source changed",
    "  ! sdk 1.2.0",
    "      https://pkgs.example/simple",
    "      -> https://pypi.org/simple",
  })
  MiniTest.expect.equality(packages[5], { name = "sdk", removed = false })
end

T["build_lines notices forks that trade sources"] = function()
  local function fork(first, second, other)
    other = other or "2"
    return {
      digest = first,
      groups = {},
      packages = {
        sdk = {
          versions = { "1", other },
          sources = { "a", "b" },
          version_sources = { ["1"] = first, [other] = second },
        },
      },
    }
  end
  local lines = lock_diff.build_lines(fork("a", "b"), fork("b", "a"), {})
  MiniTest.expect.equality(vim.list_slice(lines, 4, 6), { "  ! sdk 1, 2", "      1 a, 2 b", "      -> 1 b, 2 a" })

  -- Also when another fork changes its version at the same time.
  lines = lock_diff.build_lines(fork("a", "b"), fork("b", "a", "3"), {})
  MiniTest.expect.equality(vim.tbl_contains(lines, "      -> 1 b, 3 a"), true)
end

T["build_lines classifies direct and transitive"] = function()
  local deps_list = {
    { name = "requests", spec = "requests>=2.0", group = "project" },
  }
  local before = {}
  local after = { requests = "2.31.0", urllib3 = "2.0.0" }
  local lines = build(before, after, deps_list)

  MiniTest.expect.equality(lines[1], "Summary: 2 added")
  -- project group first
  MiniTest.expect.equality(lines[3], "[project]")
  MiniTest.expect.equality(lines[4], "  + requests 2.31.0")
  -- transitive group last
  MiniTest.expect.equality(lines[6], "[transitive]")
  MiniTest.expect.equality(lines[7], "  + urllib3 2.0.0")
end

T["build_lines handles optional groups"] = function()
  local deps_list = {
    { name = "requests", spec = "requests>=2.0", group = "project" },
    { name = "pytest", spec = "pytest>=7.0", group = "optional:dev" },
  }
  local before = { requests = "2.0.0", pytest = "7.0.0" }
  local after = { requests = "2.1.0", pytest = "8.0.0" }
  local lines = build(before, after, deps_list)

  MiniTest.expect.equality(lines[1], "Summary: 2 updated")
  -- project first
  MiniTest.expect.equality(lines[3], "[project]")
  MiniTest.expect.equality(lines[4], "  ~ requests 2.0.0 -> 2.1.0")
  -- optional:dev second
  MiniTest.expect.equality(lines[6], "[dev]  (optional)")
  MiniTest.expect.equality(lines[7], "  ~ pytest 7.0.0 -> 8.0.0")
end

T["build_lines handles dependency-groups"] = function()
  local deps_list = {
    { name = "ruff", spec = "ruff>=0.1", group = "group:lint" },
  }
  local before = {}
  local after = { ruff = "0.3.0" }
  local lines = build(before, after, deps_list)

  MiniTest.expect.equality(lines[3], "[lint]  (group)")
  MiniTest.expect.equality(lines[4], "  + ruff 0.3.0")
end

T["build_lines all transitive"] = function()
  local deps_list = {}
  local before = { foo = "1.0" }
  local after = { bar = "2.0" }
  local lines = build(before, after, deps_list)

  MiniTest.expect.equality(lines[1], "Summary: 1 added, 1 removed")
  MiniTest.expect.equality(lines[3], "[transitive]")
  MiniTest.expect.equality(lines[4], "  + bar 2.0")
  MiniTest.expect.equality(lines[5], "  - foo 1.0")
end

-- show() integration ---------------------------------------------------------

T["show uses grouped lines when root has pyproject.toml"] = function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({
    "[project]",
    'name = "test"',
    'dependencies = ["requests>=2.0"]',
  }, dir .. "/pyproject.toml")

  local captured_lines
  local output = require("pydeps.ui.output")
  local orig_show = output.show
  output.show = function(_, lines)
    captured_lines = lines
  end

  lock_diff.show(snapshot({}), snapshot({ requests = "2.31.0", urllib3 = "2.0.0" }), { root = dir })

  output.show = orig_show
  vim.fn.delete(dir, "rf")

  MiniTest.expect.no_equality(captured_lines, nil)
  MiniTest.expect.equality(captured_lines[3], "[project]")
  MiniTest.expect.equality(captured_lines[4], "  + requests 2.31.0")
  MiniTest.expect.equality(captured_lines[6], "[transitive]")
  MiniTest.expect.equality(captured_lines[7], "  + urllib3 2.0.0")
end

T["show uses grouped lines with empty deps_list"] = function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({
    "[project]",
    'name = "test"',
  }, dir .. "/pyproject.toml")

  local captured_lines
  local output = require("pydeps.ui.output")
  local orig_show = output.show
  output.show = function(_, lines)
    captured_lines = lines
  end

  lock_diff.show(snapshot({}), snapshot({ foo = "1.0" }), { root = dir })

  output.show = orig_show
  vim.fn.delete(dir, "rf")

  MiniTest.expect.no_equality(captured_lines, nil)
  MiniTest.expect.equality(captured_lines[3], "[transitive]")
  MiniTest.expect.equality(captured_lines[4], "  + foo 1.0")
end

T["build_lines orders updated before added before removed within group"] = function()
  local deps_list = {
    { name = "a", spec = "a", group = "project" },
    { name = "b", spec = "b", group = "project" },
    { name = "c", spec = "c", group = "project" },
  }
  local before = { a = "1.0", c = "1.0" }
  local after = { a = "2.0", b = "1.0" }
  local lines = build(before, after, deps_list)

  MiniTest.expect.equality(lines[3], "[project]")
  MiniTest.expect.equality(lines[4], "  ~ a 1.0 -> 2.0") -- updated
  MiniTest.expect.equality(lines[5], "  + b 1.0") -- added
  MiniTest.expect.equality(lines[6], "  - c 1.0") -- removed
end

T["show opens Why for the package on a row"] = function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  helpers.defer(function()
    vim.fn.delete(dir, "rf")
  end)
  vim.fn.writefile({ "[project]", 'dependencies = ["requests"]' }, dir .. "/pyproject.toml")
  local why, messages = {}, {}
  helpers.stub_module("pydeps.commands", {
    provenance = function(name)
      table.insert(why, { name, require("pydeps.core.project").find_root(0) })
    end,
  })
  helpers.stub(vim, "notify", function(message)
    table.insert(messages, message)
  end)

  local function show()
    lock_diff.show(snapshot({ old = "1.0" }), snapshot({ requests = "2.0" }), {
      root = dir,
      header = { "HEAD -> Working tree", "" },
      previous_deps = { { name = "old", group = "group:dev" } },
    })
  end
  show()
  -- Showing the diff again replaces the window that is still open.
  show()
  MiniTest.expect.equality(#vim.api.nvim_list_wins(), 2)

  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  MiniTest.expect.equality(vim.list_slice(lines, 1, 9), {
    "HEAD -> Working tree",
    "",
    "Summary: 1 added, 1 removed",
    "",
    "[project]",
    "  + requests 2.0",
    "",
    "[dev]  (group)",
    "  - old 1.0",
  })
  local open_why = vim.fn.maparg("<CR>", "n", false, true).callback
  vim.api.nvim_win_set_cursor(0, { 6, 0 })
  open_why()
  vim.api.nvim_win_set_cursor(0, { 9, 0 })
  open_why()
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  open_why()

  MiniTest.expect.equality(why, { { "requests", dir } })
  MiniTest.expect.equality(messages, { "pydeps: old is no longer in uv.lock", "pydeps: no package on this line" })
end

return T
