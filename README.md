# devenv-kit

Nix helpers, devenv modules and reusable GitHub workflows that build, scan and ship apps from a stock devenv setup. One repository with a folder per language:

| Flavour | Folder | CI workflow |
|---|---|---|
| Elixir | [`elixir/`](elixir/README.md) | `elixir-ci.yml` |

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
- `<flavour>/modules/`: devenv modules; `<flavour>/modules/ci.nix` is the shared ci module with that flavour's lockfiles.
- `<flavour>/fixtures/` and `<flavour>/fixtures.nix`: test apps and their outputs. The root `devenv.nix` imports every flavour's `fixtures.nix`.
- `modules/ci.nix` and `.github/workflows/{build,preview,release}.yml`: the CI that every flavour shares, below.
- `.github/workflows/<flavour>-*.yml`: GitHub only runs reusable workflows from `.github/workflows` itself, not from subfolders, so these take the flavour as a prefix. `<flavour>-ci.yml` runs the flavour's tests; `<flavour>-fixtures.yml` only runs for changes that can affect that flavour.

A flavour folder holds only what is specific to its language; the rest is shared at the root.

## CI

`modules/ci.nix` adds scripts to the `ci` profile, so their tools stay out of the dev shell. Projects import their flavour's ci module, which sets `kit.ci.lockfiles`:

```nix
imports = [ "${inputs.devenv-kit}/elixir/modules/ci.nix" ];
kit.ci.dependencyTrack = {
  url = "https://dtrack.example.com";
  project = "my-app";
};
# optional, run against outputs.image before the push
scripts.smoke-test.exec = "...";
```

The scripts rely on three outputs of the project: `outputs.deps` (the compiled dependencies, worth caching), `outputs.image` and `outputs.sbom`.

Without `dependencyTrack.project`, `upload-sbom` skips; with it, `url` is required. Extra request headers, such as those for an auth proxy, come from the env var `DTRACK_HEADERS` as a JSON object, so they stay out of the Nix store: `{"CF-Access-Client-Id": "...", "CF-Access-Client-Secret": "..."}`.

| Script | Does | stdout |
|---|---|---|
| `build-output <name>` | builds `outputs.<name>` | store path |
| `build-sbom` | writes `sbom.cdx.json` | component count |
| `export-deps <dir>` | copies the `outputs.deps` closure to a file binary cache in `<dir>` | |
| `import-deps <dir>` | copies it back into the store | |
| `smoke-test` | the project's check; by default does nothing | |
| `push-image <image:tag>` | skopeo push; env `REGISTRY_TOKEN`, optional `REGISTRY_USER` (default `oauth2accesstoken`, for a Google access token) | pushed image |
| `resolve-image <image:tag>` | the tag's digest, same env as `push-image`; fails when the tag is missing | `<image>@<digest>` |
| `scan-deps` | osv-scanner on `kit.ci.lockfiles`, writes `osv.json`, report only; says so when the scan itself failed; skips without lockfiles | vulnerability count |
| `upload-sbom <version>` | posts the SBOM to Dependency-Track; env `DTRACK_API_KEY`, optional `DTRACK_HEADERS`; skips without either the project or the key | HTTP status |

Run them as `devenv --profile ci shell -- <script>`. They know nothing about the CI system: values come in as arguments, secrets as env vars, and the one result line on stdout is for a summary.

### Reusable workflows

The workflows hold the CI policy, so a project only passes what is its own: the image repository and the registry login. They need the ci module and `outputs.deps`, pass secrets with `secrets: inherit`, and need `id-token: write` only for the gcp inputs. For pull requests and the default branch each flavour has its own, such as [`elixir-ci.yml`](elixir/README.md#ci), because tests and their caches differ per language.

```yaml
# preview, its own workflow file: on pull_request: types: [labeled, synchronize]
jobs:
  preview:
    uses: weareyipyip/devenv-kit/.github/workflows/preview.yml@<commit>
    secrets: inherit
    permissions:
      contents: read
      id-token: write
    with:
      image: europe-docker.pkg.dev/my-project/my-app/backend
      gcp-workload-identity-provider: projects/<number>/locations/global/workloadIdentityPools/<pool>/providers/<provider>
      gcp-service-account: ci@my-project.iam.gserviceaccount.com
```

```yaml
# release: on release: types: [published, released]
jobs:
  release:
    uses: weareyipyip/devenv-kit/.github/workflows/release.yml@<commit>
    secrets: inherit
    permissions:
      contents: read
      id-token: write
    with:
      image: europe-docker.pkg.dev/my-project/my-app/backend
      gcp-workload-identity-provider: ...
      gcp-service-account: ...
  deploy:
    needs: release
    if: needs.release.outputs.image != ''
    # needs.release.outputs.version and needs.release.outputs.image (<image>@<digest>)
```

`preview.yml` is a separate workflow so that a label event never adds a run of the ci workflow: a skipped required check counts as passed, and only the latest run of a workflow counts. With the `preview` label it pushes `<image>:pr-<number>-<8 character sha>`; the output `image` is what was pushed.

`release.yml`:

- **Version:** the tag without a leading `v` and a pre-release suffix: `v1.2.3-rc.1` gives `1.2.3`. Other tags fail.
- **Pre-release:** on `published` with the pre-release flag, also from a draft. Writes the version to `VERSION`, builds, uploads the SBOM under the tag name and pushes `<image>:<commit sha>`.
- **Release:** on `released`, builds nothing. It resolves `<image>:<commit sha>` to a digest and fails when no pre-release of that commit passed, so the deploy gets the exact image that was verified.

All build through `build.yml`, which they share: it restores and on the default branch saves the compiled deps (an import failure falls back to compiling them), runs `build-sbom`, `smoke-test`, `scan-deps` (not on a release or preview), keeps `sbom.cdx.json` and `osv.json` as the `sbom` artifact, uploads the SBOM, and pushes as its very last step, so an image in the registry always comes from a run that passed. It pushes with a Google access token from the gcp inputs, otherwise with the secrets `REGISTRY_TOKEN` and `REGISTRY_USER`. The SBOM upload uses the secrets `DTRACK_API_KEY` and optionally `DTRACK_HEADERS`.
