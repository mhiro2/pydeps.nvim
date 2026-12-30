local MiniTest = require("mini.test")
local helpers = require("tests.test_helpers")
local source = require("pydeps.core.source")

local T = helpers.create_test_set()

local INDEXES = {
  "[[tool.uv.index]]",
  'name = "company"',
  'url = "https://user:secret@pkgs.company.example/simple/"',
  "explicit = true",
}

---@param name string
---@param version string
---@param location string Inline table body of the lock source
---@return string[]
local function package(name, version, location)
  return {
    "[[package]]",
    ('name = "%s"'):format(name),
    ('version = "%s"'):format(version),
    ("source = { %s }"):format(location),
    "",
  }
end

---Write a project to disk and open its pyproject.toml.
---@param lines string[]
---@param lock string[]?
---@return integer bufnr, string root
local function open_project(lines, lock)
  helpers.stub_module("pydeps.core.env", {
    get = function()
      return { sys_platform = "linux" }
    end,
  })
  local dir = vim.fn.resolve(vim.fn.tempname())
  vim.fn.mkdir(dir, "p")
  helpers.defer(function()
    vim.fn.delete(dir, "rf")
  end)
  vim.fn.writefile(lines, dir .. "/pyproject.toml")
  if lock then
    vim.fn.writefile(lock, dir .. "/uv.lock")
  end
  vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/pyproject.toml"))
  return vim.api.nvim_get_current_buf(), dir
end

---@param lines string[]
---@param lock string[]?
---@return PyDepsSourceResolver
local function resolver(lines, lock)
  local bufnr, root = open_project(lines, lock)
  return source.resolver(bufnr, root, { sync = true })
end

---@param ... string[]
---@return string[]
local function concat(...)
  local result = {}
  for _, lines in ipairs({ ... }) do
    vim.list_extend(result, lines)
  end
  return result
end

T["origin reads declared sources before the lock exists"] = function()
  local origins = resolver(concat({
    "[project]",
    'name = "App_Project"',
    "[tool.uv.sources]",
    'Internal_SDK = { index = "company" }',
    'my-library = { path = "../my-library", editable = true }',
    'tool-kit = { git = "https://user:secret@example.com/kit", tag = "v2" }',
    "api.workspace = true",
    'other = { index = "elsewhere" }',
  }, INDEXES))

  local cases = {
    { { name = "internal-sdk" }, "index", "company", "company (https://pkgs.company.example/simple)" },
    { { name = "my-library" }, "path", "../my-library", "path ../my-library" },
    { { name = "tool-kit" }, "git", "git v2", "git https://example.com/kit @ v2" },
    { { name = "api" }, "workspace", "workspace", "workspace member api" },
    { { name = "app-project" }, "workspace", "workspace", "workspace member app-project" },
    { { name = "other" }, "index", "elsewhere", "elsewhere" },
    { { name = "a", spec = "a[x] @ git+https://example.com/a@v1" }, "git", "git", "git https://example.com/a@v1" },
    { { name = "b", spec = "b @ https://example.com/b.whl" }, "url", "url", "https://example.com/b.whl" },
    { { name = "c", spec = "c @ file:///srv/c" }, "path", "/srv/c", "path /srv/c" },
  }
  for _, case in ipairs(cases) do
    MiniTest.expect.equality(
      origins.origin(case[1]),
      { kind = case[2], public = false, label = case[3], detail = case[4] }
    )
  end
end

T["origin reads where uv.lock took each package from"] = function()
  local lock = concat(
    { "version = 1", "", "[manifest]", 'members = [ "api", "app" ]', "" },
    package("requests", "2.32.0", 'registry = "https://pypi.org/simple"'),
    package("internal-sdk", "1.2.0", 'registry = "https://pkgs.company.example/simple"'),
    package("kit", "2.0.0", 'git = "https://example.com/kit?tag=v2#93f5930e668c0d1d"'),
    package("api", "0.1.0", 'editable = "packages/api"'),
    package("vendored", "0.3.0", 'directory = "libs/vendored"'),
    package("app", "0.1.0", 'virtual = "."')
  )
  local origins = resolver(concat({ "[project]", 'name = "app"' }, INDEXES), lock)

  MiniTest.expect.equality(origins.origin({ name = "requests" }), source.PYPI)
  MiniTest.expect.equality(origins.origin({ name = "internal-sdk" }).label, "company")
  MiniTest.expect.equality(origins.origin({ name = "kit" }).label, "git 93f5930e")
  MiniTest.expect.equality(origins.origin({ name = "api" }).detail, "workspace member api (packages/api)")
  MiniTest.expect.equality(origins.origin({ name = "vendored" }).label, "libs/vendored")
end

T["origin keeps a newly declared source private until the next lock"] = function()
  local lock = concat({ "version = 1", "" }, package("sdk", "1.0", 'registry = "https://pypi.org/simple"'))
  local origins = resolver(concat({ "[tool.uv.sources]", 'sdk = { index = "company" }' }, INDEXES), lock)
  MiniTest.expect.equality(origins.origin({ name = "sdk" }).label, "company")
end

T["origin selects among sources by marker, extra and group"] = function()
  local lines = concat({
    "[tool.uv.sources]",
    "torch = [",
    [[  { index = "company", marker = "sys_platform == 'win32'" },]],
    '  { index = "company", extra = "GPU_all" },',
    "]",
    [[numpy = [{ index = "company", marker = "sys_platform == 'linux'" }] ]],
  }, INDEXES)
  local lock = concat(
    package("torch", "2.0", 'registry = "https://pypi.org/simple"'),
    package("numpy", "2.0", 'registry = "https://pypi.org/simple"')
  )
  local locked = resolver(lines, lock)
  MiniTest.expect.equality(locked.origin({ name = "torch", group = "optional:cpu" }), source.PYPI)
  MiniTest.expect.equality(locked.origin({ name = "torch", group = "optional:gpu-all" }).label, "company")
  MiniTest.expect.equality(locked.origin({ name = "numpy", group = "project" }).label, "company")

  -- Without a lock nothing tells whether the other platforms use PyPI.
  local unlocked = resolver(lines)
  MiniTest.expect.equality(unlocked.origin({ name = "torch", group = "optional:cpu" }).label, "company")
end

T["origin resolves an index name in the project before the user's settings"] = function()
  local bufnr, root = open_project(concat({ "[tool.uv.sources]", 'sdk = { index = "company" }' }, INDEXES))
  vim.fn.mkdir(root .. "/config/uv", "p")
  vim.fn.writefile({ "[[index]]", 'name = "company"', 'url = "https://pypi.org/simple"' }, root .. "/config/uv/uv.toml")
  helpers.stub(vim.env, "UV_NO_CONFIG", nil)
  helpers.stub(vim.env, "XDG_CONFIG_HOME", root .. "/config")
  MiniTest.expect.equality(source.resolver(bufnr, root).origin({ name = "sdk" }).public, false)
end

T["origin assumes PyPI for unlocked names only in PyPI-only projects"] = function()
  MiniTest.expect.equality(resolver({ "[project]" }).origin({ name = "new" }), source.PYPI)
  MiniTest.expect.equality(resolver(concat({ "[project]" }, INDEXES)).origin({ name = "new" }).kind, "unknown")
  -- An index from the user's own uv settings only shows up in the lock.
  local lock = package("idna", "3.0", 'registry = "https://mirror.example/simple"')
  MiniTest.expect.equality(resolver({ "[project]" }, lock).origin({ name = "new" }).kind, "unknown")
  -- uv.toml and the environment configure indexes as well.
  local bufnr, root = open_project({ "[project]" })
  vim.fn.writefile({ "[[index]]", 'url = "https://mirror.example/simple"' }, root .. "/uv.toml")
  helpers.stub(vim.env, "UV_NO_CONFIG", nil)
  helpers.stub(vim.env, "XDG_CONFIG_HOME", root)
  helpers.stub(vim.env, "XDG_CONFIG_DIRS", root .. "/etc")
  MiniTest.expect.equality(source.resolver(bufnr, root).origin({ name = "new" }).kind, "unknown")
  vim.fn.mkdir(root .. "/etc/uv", "p")
  vim.fn.rename(root .. "/uv.toml", root .. "/etc/uv/uv.toml")
  MiniTest.expect.equality(source.resolver(bufnr, root).origin({ name = "new" }).kind, "unknown")
  vim.fn.delete(root .. "/etc", "rf")
  helpers.stub(vim.env, "UV_INDEX", "corp=https://mirror.example/simple")
  MiniTest.expect.equality(source.resolver(bufnr, root).origin({ name = "new" }).kind, "unknown")
end

T["origin withholds unlocked names while uv.lock is being read"] = function()
  local bufnr, root = open_project({ "[project]" }, package("idna", "3.0", 'registry = "https://pypi.org/simple"'))
  local loading = source.resolver(bufnr, root)
  MiniTest.expect.equality(loading.origin({ name = "idna" }).kind, "unknown")
  MiniTest.expect.equality(loading.searchable("idna"), false)
  helpers.wait_for(function()
    return source.resolver(bufnr, root).origin({ name = "idna" }).public
  end, "the lock to be read")
end

T["pypi_mirrors makes an index count as public PyPI"] = function()
  local lock = package("idna", "3.0", 'registry = "https://mirror.example/simple/"')
  MiniTest.expect.equality(resolver({ "[project]" }, lock).origin({ name = "idna" }).label, "mirror.example")
  require("pydeps.config").setup({ pypi_mirrors = { "https://Mirror.example/simple" } })
  local origins = resolver({ "[project]" }, lock)
  MiniTest.expect.equality(origins.origin({ name = "idna" }), source.PYPI)
  MiniTest.expect.equality(origins.origin({ name = "new" }), source.PYPI)
end

T["searchable withholds prefixes of private names"] = function()
  local origins = resolver({
    "[tool.uv.sources]",
    'my-library = { path = "../lib" }',
    "[dependency-groups]",
    'dev = ["corp_tools @ git+https://git.example/tools", { include-group = "x" }]',
  })
  MiniTest.expect.equality(origins.searchable("corp"), false)
  MiniTest.expect.equality(origins.searchable("My_Lib"), false)
  MiniTest.expect.equality(origins.searchable("requ"), true)
  MiniTest.expect.equality(resolver(concat({ "[project]" }, INDEXES)).searchable("requ"), false)
end

-- Views -----------------------------------------------------------------------

---@return string[] requested Names sent to PyPI
local function spy_pypi()
  local requested = {}
  helpers.stub_module("pydeps.providers.pypi", {
    get_cached = function()
      return nil
    end,
    get = function(name, cb)
      table.insert(requested, name)
      cb({ info = { version = "9.0" }, releases = { ["9.0"] = {} } })
    end,
    search = function(prefix, cb)
      table.insert(requested, prefix)
      cb({})
    end,
    sorted_versions = function()
      return { "9.0" }
    end,
    is_yanked = function()
      return false
    end,
  })
  for _, name in ipairs({ "ui.virtual_text", "ui.diagnostics", "ui.info", "ui.info.hover_lifecycle", "completion.core" }) do
    helpers.stub_module("pydeps." .. name, nil)
  end
  return requested
end

local MIXED = concat({
  "[project]",
  'name = "app"',
  "dependencies = [",
  '  "requests>=2",',
  '  "internal-sdk==1.0",',
  '  "my-library",',
  '  "missing-sdk",',
  "]",
  "[tool.uv.sources]",
  'internal-sdk = { index = "company" }',
  'my-library = { path = "../my-library" }',
}, INDEXES)
local MIXED_LOCK = concat(
  { "version = 1", "" },
  package("requests", "2.32.0", 'registry = "https://pypi.org/simple"'),
  package("internal-sdk", "1.0", 'registry = "https://pkgs.company.example/simple"'),
  package("my-library", "0.3.0", 'directory = "../my-library"')
)

T["badges and diagnostics ask PyPI only about public packages"] = function()
  local requested = spy_pypi()
  require("pydeps.config").setup({ ui = { icons = { enabled = false } } })
  local bufnr, root = open_project(MIXED, MIXED_LOCK)
  local cache = require("pydeps.core.cache")
  local lock_data = cache.get_lockfile(root, { sync = true })
  local deps = cache.get_pyproject(bufnr)
  local virtual_text = require("pydeps.ui.virtual_text")
  virtual_text.render(bufnr, deps, lock_data.resolved)
  require("pydeps.ui.diagnostics").render(bufnr, deps, lock_data.resolved)

  MiniTest.expect.equality(vim.list.unique(requested), { "requests" })
  local badges = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(bufnr, virtual_text.ns, 0, -1, { details = true })) do
    local text = vim.iter(mark[4].virt_text):fold("", function(acc, chunk)
      return acc .. chunk[1]
    end)
    badges[mark[2]] = text
  end
  MiniTest.expect.equality(badges[4], "1.0  company")
  MiniTest.expect.equality(badges[5], "0.3.0  ../my-library")
  MiniTest.expect.equality(badges[6], "? unresolved")
  virtual_text.clear(bufnr)
  require("pydeps.ui.diagnostics").clear(bufnr)
end

T["info names a private source without asking PyPI"] = function()
  local requested = spy_pypi()
  require("pydeps.config").setup({ ui = { icons = { enabled = false } } })
  local bufnr, root = open_project(MIXED, MIXED_LOCK)
  require("pydeps.core.cache").get_lockfile(root, { sync = true })
  vim.api.nvim_win_set_cursor(0, { 5, 4 })
  local info = require("pydeps.ui.info")
  info.show_at_cursor()
  helpers.defer(info.close_hover)

  local lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(info.get_hover_win()), 0, -1, false)
  MiniTest.expect.equality(requested, {})
  MiniTest.expect.equality(vim.tbl_contains(lines, "source      company (https://pkgs.company.example/simple)"), true)
  MiniTest.expect.equality(vim.tbl_contains(lines, "latest      (not checked)"), true)
  MiniTest.expect.equality(
    vim.iter(lines):any(function(line)
      return line:find("PyPI") ~= nil
    end),
    false
  )
  MiniTest.expect.equality(vim.api.nvim_buf_is_valid(bufnr), true)
end

T["completion does not search PyPI for the name of a direct reference"] = function()
  local requested = spy_pypi()
  local bufnr = open_project({ "[project]", "dependencies = [", '  "sdk @ git+https://git.example/sdk",', "]" })
  require("pydeps.completion.core").complete(bufnr, { 3, #'  "sdk' }, function() end)
  MiniTest.expect.equality(requested, {})
end

T["completion offers locked versions for a private package"] = function()
  local requested = spy_pypi()
  local bufnr = open_project(MIXED, MIXED_LOCK)
  local completion = require("pydeps.completion.core")
  local labels
  local function complete(row, col)
    completion.complete(bufnr, { row, col }, function(result)
      labels = vim.tbl_map(function(item)
        return item.label
      end, result.items)
    end)
    return labels
  end

  MiniTest.expect.equality(complete(5, #'  "internal-sdk=='), { "1.0" })
  MiniTest.expect.equality(vim.tbl_contains(complete(5, #'  "inter'), "internal-sdk"), true)
  MiniTest.expect.equality(requested, {})
  MiniTest.expect.equality(complete(4, #'  "requests>='), { "9.0" })
  MiniTest.expect.equality(requested, { "requests" })
end

T["overrides and constraints keep directly referenced names private"] = function()
  local origins = resolver({
    "[project]",
    'dependencies = ["internal-sdk>=1", "internal-lib", "requests"]',
    "[tool.uv]",
    'override-dependencies = ["internal-sdk @ https://packages.example/internal_sdk-1.0-py3-none-any.whl"]',
    'constraint-dependencies = ["internal-lib @ git+https://git.example/lib", "requests<3"]',
  })
  MiniTest.expect.equality(origins.origin({ name = "internal-sdk", spec = "internal-sdk>=1" }).public, false)
  MiniTest.expect.equality(origins.origin({ name = "internal-lib", spec = "internal-lib" }).public, false)
  MiniTest.expect.equality(origins.origin({ name = "requests", spec = "requests" }).public, true)
end

T["a lock being replaced does not vouch for public packages"] = function()
  local pypi = 'registry = "https://pypi.org/simple"'
  local bufnr, root = open_project({ "[project]", 'dependencies = ["sdk"]' }, package("sdk", "1.0", pypi))
  MiniTest.expect.equality(source.resolver(bufnr, root, { sync = true }).origin({ name = "sdk" }).public, true)

  vim.fn.writefile(package("sdk", "1.0.1", 'registry = "https://pkgs.example/simple"'), root .. "/uv.lock")
  MiniTest.expect.equality(source.resolver(bufnr, root).origin({ name = "sdk" }).public, false)
  MiniTest.expect.equality(source.resolver(bufnr, root, { sync = true }).origin({ name = "sdk" }).kind, "index")
end

return T
