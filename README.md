# devenv-kit

Nix helpers, devenv modules and reusable GitHub workflows that build, scan and ship apps from a stock devenv setup. One repository with a folder per language:

| Flavour | Folder | Workflows |
|---|---|---|
| Elixir | [`elixir/`](elixir/README.md) | `.github/workflows/elixir-*.yml` |

Add it as one input and pin a commit:

```yaml
# devenv.yaml
inputs:
  devenv-kit:
    url: github:weareyipyip/devenv-kit/<commit>
    flake: false
```

To update, change the commit and run `devenv update devenv-kit`. Pin the same commit in the workflows' `uses:` lines.

## Layout

- `<flavour>/default.nix`: the helpers, imported as `import "${inputs.devenv-kit}/<flavour>" { ... }`.
- `<flavour>/modules/`: devenv modules, such as the `ci` profile scripts.
- `<flavour>/fixtures/` and `<flavour>/fixtures.nix`: test apps and their outputs. The root `devenv.nix` imports every flavour's `fixtures.nix`.
- `.github/workflows/<flavour>-*.yml`: GitHub only runs reusable workflows from `.github/workflows` itself, not from subfolders, so these take the flavour as a prefix. `<flavour>-fixtures.yml` only runs for changes that can affect that flavour.

Code that a second flavour also needs moves into a shared folder once that flavour exists.
