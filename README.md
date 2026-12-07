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

### Reusable workflow

`.github/workflows/ci.yml` runs the generic jobs, so a project's CI only adds what is its own. It needs the ci module and `outputs.deps`:

```yaml
jobs:
  ci:
    uses: weareyipyip/devenv-elixir/.github/workflows/ci.yml@<commit>
    secrets: inherit
    permissions:
      contents: read
      id-token: write # only for the gcp inputs
    with:
      smoke-test: true
```

- **Tests** (`test`, default on): `devenv test`, with `deps` and `_build` cached.
- **Image and SBOM** (`image`, default on): checks out `ref` (default: the triggering commit), restores and on the default branch saves the compiled deps, runs `build-sbom`, then optionally `smoke-test` (the project's own script in the ci profile), `push-image` and `scan-deps` (default on). It uploads `sbom.cdx.json` and `osv.json` as the `sbom` artifact.
- **Push:** `push-image` is an `<image:tag>`, in which `$SHORT_SHA` is the commit's first 8 characters; the output `image` is what was pushed. With `gcp-workload-identity-provider` and `gcp-service-account` it pushes with a Google access token, otherwise with the secrets `REGISTRY_TOKEN` and `REGISTRY_USER`.
- **SBOM upload:** on branch and tag runs, not pull requests, when `dependencyTrack.project` is set and the `DTRACK_API_KEY` secret exists. The env vars in `dependencyTrack.headers` come from secrets of the same name.

GitHub Actions in `.github/actions`, used as `weareyipyip/devenv-elixir/.github/actions/<name>@<commit>`:

- `setup-devenv`: Determinate Nix and the devenv from the project's `devenv.lock`.
- `restore-deps`: imports the compiled Hex deps that `save-deps` saved, keyed on the `outputs.deps` derivation. Outputs `cache-hit` and `key`.
- `save-deps` with `key`: exports and saves them; needs the ci module. Save from the default branch only, so every branch can restore it.

## Test

```sh
devenv build outputs.root-deploy outputs.umbrella-subdir outputs.prod-runtime outputs.git-deps outputs.mix-assets outputs.mix-assets-tw3 outputs.npm-assets outputs.precompiled-nifs outputs.appsignal outputs.tzdata outputs.image outputs.sbom
```

Each fixture in `fixtures/` builds a release and runs its `check/0` inside it. CI builds them on x86_64 and aarch64 Linux.
