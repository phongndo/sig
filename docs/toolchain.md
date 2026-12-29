# Source checks and language servers

Run these commands from the checkout. Each starts the pinned quality shell,
which adds formatters, linters and language servers to the build environment.
These tools stay out of shipped Sig packages.

| Command | Purpose |
| --- | --- |
| `just quality` | Check lint and formatting together |
| `just lint` | Run only the linters and static checks |
| `just fmt-check` | Report files the formatters would change |
| `just fmt` | Format sources and sort Python imports |
| `just lsp` | Test language server communication |

Each command accepts one or more language IDs from the tool map. Omit the
IDs for all nine languages. Only `just fmt` writes to the checkout.
Review the diff and run `just quality` after formatting. Run `just check`
for application builds, tests and integration coverage.

```sh
just quality bash
just lsp lua
just quality yaml
just lsp yaml
just fmt-check lua odin
```

For repeated checks, enter the shell once and run the drivers directly.

```sh
nix develop .#quality
python3 tools/quality.py lint
python3 tools/quality.py fmt-check
python3 tools/quality.py fix
python3 tools/quality.py check
python3 tools/lsp.py
```

The drivers accept the same language IDs. The `fix` subcommand is the
equivalent of `just fmt`.

## Tool map

| ID | Validation | Formatter | Editor server command |
| --- | --- | --- | --- |
| `odin` | Package checks with `odin check -vet` and repository boundaries | `odinfmt` | `ols` |
| `lua` | Luacheck with the Sig globals | StyLua in Lua 5.4 mode | `lua-language-server` |
| `python` | Ruff syntax, imports and bug checks | Ruff | `ruff server` |
| `nix` | Statix and deadnix | nixfmt with verification | `nil` |
| `bash` | ShellCheck | shfmt | `bash-language-server start` |
| `markdown` | markdownlint-cli2 | markdownlint-cli2 fixes | `marksman server` |
| `json` | Strict parsing, including duplicate names and nonfinite numbers | Prettier | `vscode-json-language-server --stdio` |
| `yaml` | actionlint for workflow files | Prettier | `yaml-language-server --stdio` |
| `just` | Parse recipes and ShellCheck literal Bash scripts | `just --unstable --fmt` | `just-lsp` |

- Odin checks include test and fixture packages. Windows-only file tests
  use the Windows target. Audio Unit packages use a Darwin target.
  These are compiler checks. Run device and platform tests separately.
- Lua lint checks global names. Validate returned panel definitions,
  settings, keys and layouts with `sig config check examples/config.lua`.
- ShellCheck treats `.envrc` as Bash. The justfile check extracts scripts
  from the recipe tree without executing them. Format recipe structure
  with just and standalone shell files with shfmt.
- Markdown retains manual line wrapping and fenced examples. Prose has
  a 120-column limit. Tables and code blocks can be wider.
- The JSON check reads `flake.lock` but leaves its formatting to Nix.
  Formatted JSON must parse to the same values as the input.
- Workflow checks cover `.yml` and `.yaml` files directly in `.github/workflows`.
  They run locally without executing the jobs. The YAML server probe disables
  SchemaStore and the Kubernetes CRD catalog to avoid network requests.

## File scope

The driver stages repository sources from `apps`, `benchmarks`, `docs`,
`examples`, `nix`, `src`, `tests` and `tools` along with selected root files
and tool settings. It includes workflow YAML and skips other hidden
directories, build output, links, project bundles and template bundles.
Recursive tools work on the temporary copy. Formatting compares bytes
there, including for odinfmt,
which has no native check mode. The fixer checks for intervening edits
before replacing changed files. Avoid editing those files while it runs.

## Editor setup

Start your editor in the quality shell so its language clients can find the
commands above on `PATH`. Use the checkout as the workspace root. Associate
`.envrc` with Bash and `justfile` with just. Ruff supplies linting and
formatting for Python.

`tools/lsp.py` opens an isolated source copy for each language with a
temporary home and cache. It checks initialization, document synchronization,
one advertised document request and orderly shutdown. A protocol failure,
timeout, error diagnostic or failed exit makes the probe fail. Reported
warnings are informational. Servers can publish diagnostics asynchronously,
so this quick handshake complements the repository lint pass.
