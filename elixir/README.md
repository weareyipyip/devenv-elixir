# Elixir

Nix helpers that build Elixir releases, images and SBOMs from a stock devenv setup.

## Use

```yaml
# devenv.yaml
inputs:
  devenv-kit:
    url: github:weareyipyip/devenv-kit/<commit>
    flake: false
```

Pin a commit. To update, change it and run `devenv update devenv-kit`.

```nix
# devenv.nix
{ pkgs, lib, config, inputs, ... }:
let
  elixir = import "${inputs.devenv-kit}/elixir" { inherit pkgs lib; otp = "28"; elixir = "1.19"; };
  version = lib.trim (builtins.readFile ./VERSION);
  app = elixir.mixRelease { pname = "my_app"; inherit version; root = ./.; };
in
{
  outputs.deps = app.deps;
  outputs.release = app.release;
  outputs.image = elixir.image { name = "my-app"; inherit app; };
  outputs.sbom = elixir.sbom { name = "my-app"; inherit version; image = config.outputs.image; mixLock = ./mix.lock; };

  languages.elixir = {
    enable = true;
    package = elixir.dev.elixir;
    lsp.package = elixir.dev.elixir-ls;
  };
}
```

| Helper | Returns |
|---|---|
| `beam` | minimal BEAM set for releases |
| `dev` | BEAM set for the shell: the full set with wx on macOS, the same versions as `beam` |
| `assetEnv root` | `ERL_ZFLAGS` that point the esbuild and tailwind packages at the binaries in the project's `node_modules` |
| `mixRelease { pname, version, root, mixEnv ? "prod", release ? null, extraConfig ? [ ], extraSources ? [ ], postBuild ? null, nodejs ? pkgs.nodejs, nativeBuildInputs ? [ ], buildInputs ? [ ] }` | `{ deps, release, name, bin }` |
| `image { name, app, entrypoint ? null, tag ? "latest", contents ? [ ], env ? [ ] }` | layered OCI image running as 65534 |
| `sbom { name, version, image, mixLock }` | CycloneDX JSON |

`mixRelease` details:

- **Config:** `config.exs` and `config/<mixEnv>.exs` go into the compiled deps layer; `runtime.exs` and `releases.exs` only into the release. Config files imported outside that convention go in `extraConfig`.
- **Sources:** `lib`, `priv`, `src`, `rel`, `apps` and `assets` under `root`, those that exist, plus `extraSources`.
- **Dependencies:** Hex and git dependencies come from `mix.lock`.
- **Version:** `version` replaces `0.0.0+development` in every `mix.exs`.
- **Assets:** with an `assets.deploy` alias the release runs it with esbuild and tailwind from `node_modules/.bin` of the first `package-lock.json` that has them. Add them with an exact version: `npm install --save-dev --save-exact esbuild@<v> tailwindcss@<v>` (tailwind 4: `@tailwindcss/cli@<v>`). Other Phoenix apps get `mix phx.digest`.
- **npm:** every `package-lock.json` at the root, in `assets/` or in `apps/*/assets/` gets its `node_modules` from the lockfile through nixpkgs `importNpmLock`.
- **Prebuilt NIFs:** mdex_native and vix download a prebuilt NIF at compile time, which the Linux sandbox blocks. The helper fetches the files for the build platform by the checksums each package ships and points `ELIXIR_MAKE_CACHE_DIR` and `RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH` at them. Another package that does this fails the build with its download URL; add its GitHub repo in `lib/precompiled-nifs.nix`.
- **AppSignal:** the agent is fetched by the checksum in the package's `agent.exs` and unpacked into its `c_src`, which the package treats as a local agent release instead of downloading.
- **tzdata:** the release turns tzdata's autoupdate off unless the project's config sets it, because the Nix store is read-only; time zone data then comes with tzdata updates.
- **Release name:** umbrellas pass `release`.

## CI

`modules/ci.nix` adds scripts to the `ci` profile, so their tools stay out of the dev shell:

```nix
imports = [ "${inputs.devenv-kit}/elixir/modules/ci.nix" ];
elixir.ci.dependencyTrack = {
  url = "https://dtrack.example.com";
  project = "my-app";
};
# optional, run against outputs.image before the push
scripts.smoke-test.exec = "...";
```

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
| `scan-deps` | osv-scanner on `mix.lock`, writes `osv.json`, report only; says so when the scan itself failed | vulnerability count |
| `upload-sbom <version>` | posts the SBOM to Dependency-Track; env `DTRACK_API_KEY`, optional `DTRACK_HEADERS`; skips without either the project or the key | HTTP status |

Run them as `devenv --profile ci shell -- <script>`. They know nothing about the CI system: values come in as arguments, secrets as env vars, and the one result line on stdout is for a summary.

### Reusable workflows

Three workflows hold the CI policy, so a project only passes what is its own: the image repository and the registry login. They need the ci module and `outputs.deps`, pass secrets with `secrets: inherit`, and need `id-token: write` only for the gcp inputs.

```yaml
# ci: on pull_request and push to main
jobs:
  ci:
    uses: weareyipyip/devenv-kit/.github/workflows/elixir-ci.yml@<commit>
    secrets: inherit
```

```yaml
# preview, its own workflow file: on pull_request: types: [labeled, synchronize]
jobs:
  preview:
    uses: weareyipyip/devenv-kit/.github/workflows/elixir-preview.yml@<commit>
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
    uses: weareyipyip/devenv-kit/.github/workflows/elixir-release.yml@<commit>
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

`elixir-ci.yml`:

- **Tests:** `devenv test`, with `deps` and `_build` cached from the default branch.
- **Image and SBOM:** from the PR head, without a push. Pushes upload the SBOM under the branch name.

`elixir-preview.yml` is a separate workflow so that a label event never adds a run of `elixir-ci.yml`: a skipped required check counts as passed, and only the latest run of a workflow counts. With the `preview` label it pushes `<image>:pr-<number>-<8 character sha>`; the output `image` is what was pushed.

`elixir-release.yml`:

- **Version:** the tag without a leading `v` and a pre-release suffix: `v1.2.3-rc.1` gives `1.2.3`. Other tags fail.
- **Pre-release:** on `published` with the pre-release flag, also from a draft. Writes the version to `VERSION`, builds, uploads the SBOM under the tag name and pushes `<image>:<commit sha>`.
- **Release:** on `released`, builds nothing. It resolves `<image>:<commit sha>` to a digest and fails when no pre-release of that commit passed, so the deploy gets the exact image that was verified.

All build through `elixir-build.yml`, which they share: it restores and on the default branch saves the compiled Hex deps (an import failure falls back to compiling them), runs `build-sbom`, `smoke-test`, `scan-deps` (not on a release or preview), keeps `sbom.cdx.json` and `osv.json` as the `sbom` artifact, uploads the SBOM, and pushes as its very last step, so an image in the registry always comes from a run that passed. It pushes with a Google access token from the gcp inputs, otherwise with the secrets `REGISTRY_TOKEN` and `REGISTRY_USER`. The SBOM upload uses the secrets `DTRACK_API_KEY` and optionally `DTRACK_HEADERS`.

## Test

```sh
devenv build outputs.root-deploy outputs.umbrella-subdir outputs.prod-runtime outputs.git-deps outputs.mix-assets outputs.mix-assets-tw3 outputs.npm-assets outputs.precompiled-nifs outputs.appsignal outputs.tzdata outputs.image outputs.sbom
```

Each fixture in `fixtures/` builds a release and runs its `check/0` inside it. CI builds them on x86_64 and aarch64 Linux.
