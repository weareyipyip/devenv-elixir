# devenv-elixir

Nix helpers that build Elixir releases, images and SBOMs from a stock devenv setup.

## Use

```yaml
# devenv.yaml
inputs:
  devenv-elixir:
    url: github:weareyipyip/devenv-elixir/9fadd88cb6709b014164881052b34a48d9e83aa2
    flake: false
```

Pin a commit. To update, change it and run `devenv update devenv-elixir`.

```nix
# devenv.nix
{ pkgs, lib, config, inputs, ... }:
let
  elixir = import inputs.devenv-elixir { inherit pkgs lib; otp = "28"; elixir = "1.19"; };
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
imports = [ "${inputs.devenv-elixir}/modules/ci.nix" ];
elixir.ci.dependencyTrack = {
  url = "https://dtrack.example.com";
  project = "my-app";
};
```

Without `dependencyTrack.project` there is no `upload-sbom`; with it, `url` is required. Extra request headers, such as those for an auth proxy, map a header name to the env var that holds its value, so the secret stays out of the Nix store; the script fails if that var is unset:

```nix
elixir.ci.dependencyTrack.headers = {
  "CF-Access-Client-Id" = "CF_ACCESS_CLIENT_ID";
  "CF-Access-Client-Secret" = "CF_ACCESS_CLIENT_SECRET";
};
```

| Script | Does | stdout |
|---|---|---|
| `build-output <name>` | builds `outputs.<name>` | store path |
| `build-sbom` | writes `sbom.cdx.json` | component count |
| `export-deps <dir>` | exports the `outputs.deps` closure | |
| `push-image <image:tag>` | skopeo push; env `REGISTRY_TOKEN`, optional `REGISTRY_USER` (default `oauth2accesstoken`, for a Google access token) | pushed image |
| `scan-deps` | osv-scanner on `mix.lock`, writes `osv.json`, report only | vulnerability count |
| `upload-sbom <version>` | posts the SBOM to Dependency-Track; env `DTRACK_API_KEY` and the vars named in `headers` | HTTP status |

Run them as `devenv --profile ci shell -- <script>`. They know nothing about the CI system: values come in as arguments, secrets as env vars, and the one result line on stdout is for a summary.

### Reusable workflows

Two workflows hold the CI policy, so a project only passes what is its own: the image repository, the registry login and whether it wants previews. Both need the ci module and `outputs.deps`, pass secrets with `secrets: inherit`, and need `id-token: write` only for the gcp inputs.

```yaml
# on pull_request (with the labeled type for previews) and push to main
jobs:
  ci:
    uses: weareyipyip/devenv-elixir/.github/workflows/ci.yml@<commit>
    secrets: inherit
    permissions:
      contents: read
      id-token: write
    with:
      image: europe-docker.pkg.dev/my-project/my-app/backend
      preview: true
      gcp-workload-identity-provider: projects/<number>/locations/global/workloadIdentityPools/<pool>/providers/<provider>
      gcp-service-account: ci@my-project.iam.gserviceaccount.com
```

```yaml
# on release: [prereleased, released]
jobs:
  release:
    uses: weareyipyip/devenv-elixir/.github/workflows/release.yml@<commit>
    secrets: inherit
    with:
      image: europe-docker.pkg.dev/my-project/my-app/backend
      gcp-workload-identity-provider: ...
      gcp-service-account: ...
  deploy:
    needs: release
    # needs.release.outputs.version and needs.release.outputs.image
```

`ci.yml`:

- **Tests:** `devenv test`, with `deps` and `_build` cached from the default branch; not on a labeled run.
- **Image and SBOM:** from the PR head, on every run and on a run labeled `preview`. With `preview`, a pull request with the `preview` label pushes `<image>:pr-<number>-<8 character sha>`; the output `image` is what was pushed. Branch runs upload the SBOM under the branch name.

`release.yml`:

- **Version:** the tag without a leading `v` and a pre-release suffix: `v1.2.3-rc.1` gives `1.2.3`.
- **Pre-release:** writes the version to `VERSION`, builds, pushes `<image>:<commit sha>` and uploads the SBOM under the tag name.
- **Release:** builds nothing, so the deploy can reuse the image the pre-release pushed and verified.

Both build through `build.yml`, which they share: it restores and on the default branch saves the compiled Hex deps, runs `build-sbom`, `smoke-test` if the project's ci profile defines it, the push, and `scan-deps` (not on a release), and keeps `sbom.cdx.json` and `osv.json` as the `sbom` artifact. It pushes with a Google access token from the gcp inputs, otherwise with the secrets `REGISTRY_TOKEN` and `REGISTRY_USER`. The SBOM upload needs `dependencyTrack.project` and the `DTRACK_API_KEY` secret; the env vars in `dependencyTrack.headers` come from secrets of the same name.

## Test

```sh
devenv build outputs.root-deploy outputs.umbrella-subdir outputs.prod-runtime outputs.git-deps outputs.mix-assets outputs.mix-assets-tw3 outputs.npm-assets outputs.precompiled-nifs outputs.appsignal outputs.tzdata outputs.image outputs.sbom
```

Each fixture in `fixtures/` builds a release and runs its `check/0` inside it. CI builds them on x86_64 and aarch64 Linux.
