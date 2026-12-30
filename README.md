# pydeps.nvim

[![GitHub Release](https://img.shields.io/github/release/mhiro2/pydeps.nvim?style=flat)](https://github.com/mhiro2/pydeps.nvim/releases/latest)
[![CI](https://github.com/mhiro2/pydeps.nvim/actions/workflows/ci.yaml/badge.svg)](https://github.com/mhiro2/pydeps.nvim/actions/workflows/ci.yaml)

Lockfile-first dependency explorer for Python — focused on **resolved versions**, **real environments**, and **uv-powered workflows**.

pydeps.nvim treats **lockfiles as first-class citizens** and integrates directly with modern Python tooling such as `uv`.

## 🎬 Demo

### Inline Badges

![Inline Badges](./assets/inline-badges.png)

### `:PyDepsInfo`

![PyDepsInfo](./assets/pydeps-info.png)

### `:PyDepsTree`

![PyDepsTree](./assets/pydeps-tree.png)

### Completion

![Completion](./assets/completion.png)

## 💡 Why pydeps.nvim?

Most Python dependency plugins answer:
> "What is the latest version?"

pydeps.nvim answers:
> "What version will actually be installed, and why?"

Key differences:
- **Lockfile-first**: Shows locked versions selected by known environment markers
- **Environment-aware**: PEP 508 marker evaluation with PEP 440 version comparisons (Python version, platform, extras, groups)
- **Modern tooling**: Deep integration with `uv` instead of generic pip/requirements
- **Editor-native workflow**: Review lockfile changes before committing

pydeps.nvim brings the **crates.nvim workflow to Python** with a focus on what will actually run in your environment.

## ✨ Features

- 🧩 **Inline badges**: resolved and latest versions next to each dependency
- 🧭 **Why-installed tracing**: see which declared dependencies pull a package in
- 🎛️ **Shared environment context**: pick the Python, platform, extras, and groups every view evaluates
- 📦 **Planned updates**: compare candidates, including the one `uv` resolves, before anything is locked
- ⚡ **Review-first resolve**: `uv lock` + lockfile diff before committing
- 🔍 **Lockfile review**: compare `uv.lock` with any Git revision, including changed package sources
- 🧰 **Mismatch detection**: pin vs resolved version + yanked checks on PyPI
- 🏢 **Source-aware lookups**: private index, Git, path, and workspace packages are labeled and never sent to PyPI or OSV
- 🔐 **Security audit**: lockfile-wide vulnerability scan via OSV
- 🗂️ **uv workspaces**: members use the shared `uv.lock`, with Why and Tree starting from the member you edit
- 🌳 **Dependency tree**: inspect with `uv tree`
- ⌨️ **Smart completion**: packages / versions / extras / markers (nvim-cmp, blink.cmp)

> [!NOTE]
> pydeps.nvim shows what `uv.lock` selects for your environment, not which packages are currently installed.

## 📁 Supported Files

- `pyproject.toml`
- `uv.lock`

## 📦 Requirements

- Neovim ≥ 0.12
- `uv`
- Tree-sitter `toml` parser available on `runtimepath` (required for accurate inline badge alignment and comment-aware positioning)

## 🚀 Installation

```lua
{
  "mhiro2/pydeps.nvim",
  config = function()
    require("pydeps").setup()
  end,
}
```

`pydeps.nvim` does not require `nvim-treesitter`, but it does require a Tree-sitter TOML parser that Neovim 0.12 can discover as `parser/toml.*` on `runtimepath`.

## 💻 Commands

| Command | Description |
| --- | --- |
| `:PyDepsToggle` | Toggle inline badges and diagnostics |
| `:PyDepsInfo` | Inspect the dependency under the cursor, with PyPI metadata |
| `:PyDepsWhy [package]` | Show why a package is installed |
| `:PyDepsTree [options]` | Show the dependency tree |
| `:PyDepsContext [field] [value...]` | Show or change the environment context |
| `:PyDepsUpdate [package]` | Pick an update for a dependency and lock it |
| `:PyDepsResolve` | Run `uv lock` and show the lockfile diff (`!` shows the diff only) |
| `:PyDepsDiff [ref]` | Compare `uv.lock` with a Git revision (default `HEAD`) |
| `:PyDepsAudit` | Scan every locked version for known vulnerabilities |

See `:help pydeps-commands` for options and details, and run `:checkhealth pydeps` to verify your setup.

### Environment context

Badges, diagnostics, Info, Why, and Tree follow your detected Python environment. Use `:PyDepsContext` to see what they would show elsewhere, such as on CI:

```vim
:PyDepsContext python 3.11
:PyDepsContext platform linux
:PyDepsContext extras postgres
:PyDepsContext groups dev,test
:PyDepsContext reset
```

Run it without arguments to open a menu. See `:help :PyDepsContext` for the accepted values.

### Package sources

Only packages that come from public PyPI are looked up on PyPI and OSV. If `uv` installs through a proxy of PyPI, list its index URL so that those packages count as public:

```lua
require("pydeps").setup({
  pypi_mirrors = { "https://pypi.mirror.example/simple" },
})
```

See `:help pydeps-sources` for how sources are determined.

## ⚙️ Configuration

pydeps.nvim is configurable via `require("pydeps").setup({ ... })`.

<details><summary>Default Settings</summary>

```lua
{
  show_virtual_text = true,
  show_missing_virtual_text = true,
  show_missing_lockfile_virtual_text = true,
  missing_lockfile_virtual_text = "missing uv.lock",
  ui = {
    enabled = true,
    section_padding = 4,
    icons = {
      enabled = true,
      searching = "",
      loading = "",
      update = "",
      ok = "",
      inactive = "󰍶",
      yanked = "󰀪",
      lock_mismatch = "",
      pin_not_found = "",
      unknown = "󰋼",
      package = "",
      spec = "",
      lock = "",
      source = "",
      latest = "",
      extras = "",
      markers = "󰍶",
      context = "",
      status = "",
      deps = "",
      pypi = "󰌠",
      fallback = {
        searching = "?",
        loading = "~",
        update = "^",
        ok = "=",
        inactive = "-",
        yanked = "!",
        lock_mismatch = "!",
        pin_not_found = "x",
        unknown = "?",
      },
    },
    show = {
      resolved = true,
      latest = true,
    },
    status_text = {
      searching = "Searching",
      loading = "Loading",
    },
  },
  auto_refresh = true,
  refresh_debounce_ms = 200,
  info_window_border = "rounded",
  select_menu_border = "rounded",
  select_menu_relative = "cursor",
  audit_window_border = "rounded",
  notify_on_missing_lockfile = true,
  enable_diagnostics = true,
  diagnostic_severity = {
    yanked = vim.diagnostic.severity.WARN,
    marker = vim.diagnostic.severity.WARN,
    lock = vim.diagnostic.severity.WARN,
  },
  pypi_url = "https://pypi.org/pypi",
  pypi_mirrors = {}, -- index URLs that proxy public PyPI
  pypi_cache_ttl = 3600,
  osv_url = "https://api.osv.dev/v1/querybatch",
  osv_cache_ttl = 3600,
  enable_completion = true,
  completion = {
    pypi_search = true,
    pypi_search_min = 2,
    max_results = 30,
  },
}
```

</details>

## 🎨 Customizing Highlights

Every highlight group can be overridden after setup:

```lua
vim.api.nvim_set_hl(0, "PyDepsOk", { link = "DiagnosticOk" })
vim.api.nvim_set_hl(0, "PyDepsInfoPackage", { link = "Title", bold = true })
```

See `:help pydeps-highlights` for all groups and their default links.

## ⌨️ Completion

Inside the dependency arrays of `pyproject.toml`, pydeps completes:

- **Package names** from PyPI search
- **Versions** after a constraint (`==`, `>=`, `~=`, etc.)
- **Extras** after `[`
- **Markers** after `;`, including values such as `sys_platform == "linux"`

Package search is best-effort because PyPI has no official search API; set `completion.pypi_search = false` to disable it. See `:help pydeps-completion` for details.

### nvim-cmp

```lua
require("cmp").setup({
  sources = {
    { name = "pydeps" },
    -- other sources...
  },
})
```

### blink.cmp

```lua
require("blink.cmp").setup({
  sources = {
    default = { "pydeps" },
    providers = {
      pydeps = {
        name = "pydeps",
        module = "pydeps.completion.blink",
      },
    },
  },
})
```

## 📚 Documentation

See `:help pydeps` for complete documentation.

## 🔀 Alternatives

If you primarily manage dependencies via `requirements.txt`-style workflows, [py-requirements.nvim](https://github.com/MeanderingProgrammer/py-requirements.nvim/tree/main) is a solid choice.
pydeps.nvim is optimized for **lockfiles** and **`uv`-based** environments, so the best fit depends on how your project is managed.

Quick differences:
- **pydeps.nvim**: lockfile-first, resolved dependency view, `uv.lock` integration
- **py-requirements.nvim**: requirements-first, declared dependency view

## 📄 License

MIT License. See [LICENSE](./LICENSE).
