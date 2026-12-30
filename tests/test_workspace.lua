local MiniTest = require("mini.test")
local helpers = require("tests.test_helpers")
local project = require("pydeps.core.project")

local T = helpers.create_test_set()

---@param files table<string, string[]> Relative path -> lines
---@return string root
local function create_tree(files)
  helpers.stub_module("pydeps.core.env", {
    get = function(root)
      return { sys_platform = "linux", venv = root }
    end,
  })
  local root = vim.fn.resolve(vim.fn.tempname())
  for path, lines in pairs(files) do
    vim.fn.mkdir(vim.fs.dirname(root .. "/" .. path), "p")
    vim.fn.writefile(lines, root .. "/" .. path)
  end
  helpers.defer(function()
    vim.fn.delete(root, "rf")
  end)
  return root
end

-- Shaped like the lock uv 0.14 writes for this layout.
local WORKSPACE = {
  ["pyproject.toml"] = {
    "[project]",
    'name = "mono"',
    'dependencies = ["requests"]',
    "[tool.uv.workspace]",
    'members = ["packages/*"]',
    "[tool.uv.sources]",
    'internal-sdk = { git = "https://git.example/sdk" }',
    'idna = { path = "vendor/idna" }',
    "[tool.uv]",
    'override-dependencies = ["corp-lib @ https://packages.example/corp_lib-1.0-py3-none-any.whl"]',
  },
  ["packages/api/pyproject.toml"] = {
    "[project]",
    'name = "api"',
    "dependencies = [",
    '  "idna>=3",',
    '  "worker",',
    '  "internal-sdk",',
    "]",
    "[project.optional-dependencies]",
    'fast = ["packaging"]',
    "[tool.uv.sources]",
    "worker = { workspace = true }",
    'idna = { index = "pypi" }',
    "[[tool.uv.index]]",
    'name = "pypi"',
    'url = "https://pypi.org/simple"',
  },
  ["packages/worker/pyproject.toml"] = { "[project]", 'name = "worker"', 'dependencies = ["certifi"]' },
  ["uv.lock"] = {
    "version = 1",
    "[manifest]",
    "members = [",
    '    "api",',
    '    "mono",',
    '    "worker",',
    "]",
    "[[package]]",
    'name = "mono"',
    'version = "0.1.0"',
    'source = { virtual = "." }',
    'dependencies = [{ name = "requests" }]',
    "[package.optional-dependencies]",
    'fast = [{ name = "colorama" }]',
    "[[package]]",
    'name = "api"',
    'version = "0.1.0"',
    'source = { editable = "packages/api" }',
    'dependencies = [{ name = "idna" }, { name = "worker" }]',
    "[package.optional-dependencies]",
    'fast = [{ name = "packaging" }]',
    "[[package]]",
    'name = "worker"',
    'version = "0.2.0"',
    'source = { editable = "packages/worker" }',
    'dependencies = [{ name = "certifi" }]',
    "[[package]]",
    'name = "certifi"',
    'version = "2026.1"',
    'source = { registry = "https://pypi.org/simple" }',
    "[[package]]",
    'name = "colorama"',
    'version = "0.4"',
    'source = { registry = "https://pypi.org/simple" }',
    "[[package]]",
    'name = "idna"',
    'version = "3.7"',
    'source = { registry = "https://pypi.org/simple" }',
    "[[package]]",
    'name = "packaging"',
    'version = "26.0"',
    'source = { registry = "https://pypi.org/simple" }',
    "[[package]]",
    'name = "requests"',
    'version = "2.32.0"',
    'source = { registry = "https://pypi.org/simple" }',
    'dependencies = [{ name = "certifi" }]',
  },
}

---@return string root, string member
local function open_member()
  local root = create_tree(WORKSPACE)
  local member = root .. "/packages/api"
  vim.cmd("edit " .. vim.fn.fnameescape(member .. "/pyproject.toml"))
  return root, member
end

-- Expected roots follow `uv workspace dir`.
T["lock_root finds the workspace a project is a member of"] = function()
  local metadata = { "[project]", 'name = "x"' }
  local root = create_tree({
    ["pyproject.toml"] = {
      "[tool.uv.workspace]",
      'members = ["./libs/**", "apps/[vw]*/", "one", "q?z/{a,b}", "x/.//../dotted/./a"]',
      'exclude = ["libs/x*", "libs/[!a-w]y"]',
    },
    ["libs/a/pyproject.toml"] = metadata,
    ["libs/group/deep/pyproject.toml"] = metadata,
    ["libs/xa/pyproject.toml"] = metadata,
    ["libs/xgroup/inner/pyproject.toml"] = metadata,
    ["libs/zy/pyproject.toml"] = metadata,
    ["libs/unmanaged/pyproject.toml"] = { "[tool.uv]", "managed = false" },
    ["libs/nested/pyproject.toml"] = { "[tool.uv.workspace]" },
    ["apps/web/pyproject.toml"] = metadata,
    ["apps/web/examples/demo/pyproject.toml"] = metadata,
    ["apps/other/pyproject.toml"] = metadata,
    ["one/pyproject.toml"] = metadata,
    ["dotted/a/pyproject.toml"] = metadata,
    ["qaz/a/pyproject.toml"] = metadata,
    ["bare/uv.lock"] = {},
  })
  for _, member in ipairs({ "libs/a", "libs/group/deep", "apps/web", "one", "dotted/a" }) do
    MiniTest.expect.equality({ member, project.lock_root(root .. "/" .. member) }, { member, root })
    MiniTest.expect.equality(project.member_path(root .. "/" .. member), member)
  end
  for _, standalone in ipairs({
    "libs/xa",
    "libs/xgroup/inner",
    "libs/zy",
    "libs/unmanaged",
    "libs/nested",
    "apps/web/examples/demo",
    "apps/other",
    "qaz/a",
    "bare",
  }) do
    local dir = root .. "/" .. standalone
    MiniTest.expect.equality(project.lock_root(dir), dir)
  end
  MiniTest.expect.equality(project.lock_root(root), root)
  MiniTest.expect.equality(project.member_path(root), nil)
end

T["a member reads the shared lock and environment as its own project"] = function()
  local root, member = open_member()
  local cache = require("pydeps.core.cache")
  local context = require("pydeps.core.context")
  local lockfile = require("pydeps.sources.lockfile")

  MiniTest.expect.equality(project.find_root(vim.api.nvim_get_current_buf()), member)
  local data, missing = cache.get_lockfile(member, { sync = true })
  MiniTest.expect.equality(missing, false)
  MiniTest.expect.equality(context.env(member).venv, root)

  -- Extras of the member are on; an extra of the same name elsewhere is not.
  local graph = lockfile.project(data, context.env(member)).graph
  MiniTest.expect.equality(graph.api, { "idna", "packaging", "worker" })
  MiniTest.expect.equality(graph.mono, { "requests" })
  MiniTest.expect.equality(lockfile.project(data, context.env(root)).graph.mono, { "colorama", "requests" })

  context.set(member, "extras", {})
  helpers.defer(context._clear)
  MiniTest.expect.equality(lockfile.project(data, context.env(member)).graph.api, { "idna", "worker" })
end

T["a member locked as a plain directory keeps its extras"] = function()
  local root = create_tree({
    ["uv.lock"] = vim.tbl_map(function(line)
      return (line:gsub("editable", "directory"))
    end, WORKSPACE["uv.lock"]),
  })
  local data = require("pydeps.sources.lockfile").parse_full(root .. "/uv.lock")
  local graph = require("pydeps.sources.lockfile").project(data, { member = "packages/api" }).graph
  MiniTest.expect.equality(graph.api, { "idna", "packaging", "worker" })
end

T["a member inherits the workspace's sources and overrides them by name"] = function()
  local _, member = open_member()
  local origins = require("pydeps.core.source").resolver(0, member, { sync = true })
  MiniTest.expect.equality(origins.origin({ name = "internal-sdk" }).detail, "git https://git.example/sdk")
  MiniTest.expect.equality(origins.origin({ name = "corp-lib" }).public, false)
  MiniTest.expect.equality(origins.origin({ name = "idna" }).public, true)
  MiniTest.expect.equality(origins.origin({ name = "worker" }).detail, "workspace member worker (packages/worker)")
end

T["Why starts from the member's declarations"] = function()
  open_member()
  local shown
  helpers.stub(require("pydeps.ui.output"), "show", function(_, lines)
    shown = lines
  end)
  require("pydeps.commands").provenance("certifi")
  MiniTest.expect.equality(vim.list_slice(shown, 1, 5), {
    "Target: certifi",
    "Direct: no",
    "Roots with path: 1 (project(1))",
    "Paths (showing 1/1):",
    "  - worker -> certifi",
  })
end

T["the tree of a member starts from the member"] = function()
  local root, member = open_member()
  local commands = {}
  helpers.stub_module("pydeps.providers.uv", {
    tree_features_ready = function()
      return true
    end,
    supports_tree_flag = function()
      return true
    end,
    tree_command = function(opts)
      table.insert(commands, opts)
    end,
  })
  local function run(path, args)
    vim.cmd("edit " .. vim.fn.fnameescape(path .. "/pyproject.toml"))
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    require("pydeps.commands").tree(args or "", false)
    return commands[#commands]
  end

  MiniTest.expect.equality(run(member).args, { "tree", "--frozen", "--package", "api", "--all-groups" })
  MiniTest.expect.equality(run(member, "--package idna").args[4], "idna")
  MiniTest.expect.equality(run(root).args, { "tree", "--frozen", "--all-groups" })
end

T["resolving from a member compares the shared lock"] = function()
  local root, member = open_member()
  local finish, shown
  helpers.stub_module("pydeps.providers.uv", {
    resolve = function(opts)
      finish = opts.on_finish
    end,
  })
  helpers.stub(vim, "notify", function() end)
  helpers.stub(require("pydeps.ui.output"), "show", function(_, lines)
    shown = lines
  end)
  helpers.stub_module("pydeps.commands.resolve", nil)
  require("pydeps.commands.resolve").run()

  local lock = table.concat(WORKSPACE["uv.lock"], "\n")
  for from, to in pairs({
    ["2026%.1"] = "2026.2",
    ['"3%.7"'] = '"3.8"',
    ["2%.32%.0"] = "2.33.0",
    ['"0%.2%.0"'] = '"0.3.0"',
  }) do
    lock = lock:gsub(from, to)
  end
  vim.fn.writefile(vim.split(lock, "\n"), root .. "/uv.lock")
  finish({ ok = true, code = 0 })

  -- Only the member's own declarations count as the project's.
  MiniTest.expect.equality(vim.list_slice(shown, 1, 11), {
    "Summary: 4 updated",
    "",
    "[project]",
    "  ~ idna 3.7 -> 3.8",
    "  ~ worker 0.2.0 -> 0.3.0",
    "",
    "[mono]  (member)",
    "  ~ requests 2.32.0 -> 2.33.0",
    "",
    "[worker]  (member)",
    "  ~ certifi 2026.1 -> 2026.2",
  })
  -- The snapshot belongs to the lock, so another member can show the diff again.
  local cache = require("pydeps.core.cache")
  MiniTest.expect.equality(cache.get_lock_snapshot(root .. "/packages/worker"), cache.get_lock_snapshot(member))
end

return T
