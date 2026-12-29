# Editor and repository checks live in a named shell so package builds
# don't ship language servers or acquire Node and .NET as dependencies.
{
  mkShell,
  callPackage,
  lua54Packages,
  stylua,
  lua-language-server,
  ruff,
  nixfmt,
  statix,
  deadnix,
  nil,
  shellcheck,
  shfmt,
  bash-language-server,
  just-lsp,
  marksman,
  markdownlint-cli2,
  actionlint,
  yaml-language-server,
  vscode-langservers-extracted,
  prettier,
}:
mkShell {
  inputsFrom = [ (callPackage ./devshell.nix { }) ];
  packages = [
    lua54Packages.luacheck
    stylua
    lua-language-server
    ruff
    nixfmt
    statix
    deadnix
    nil
    shellcheck
    shfmt
    bash-language-server
    just-lsp
    marksman
    markdownlint-cli2
    actionlint
    yaml-language-server
    vscode-langservers-extracted
    prettier
  ];
}
