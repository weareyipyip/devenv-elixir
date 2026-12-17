# devenv-kit

Nix helpers, devenv modules and reusable GitHub workflows that build, scan and ship apps from a stock devenv setup, with a folder per language:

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

- `<flavour>/default.nix`: the helpers.
- `<flavour>/modules/ci.nix`: the shared ci module with that flavour's lockfiles.
- `<flavour>/fixtures/` and `<flavour>/fixtures.nix`: test apps and their outputs.
- `modules/ci.nix` and `.github/workflows/{build,preview,release,mark-verified}.yml`: the CI that every flavour shares, below.
- `.github/workflows/<flavour>-*.yml`: that flavour's workflows.

## CI

`modules/ci.nix` adds scripts to the `ci` profile. Projects import their flavour's ci module, which sets `kit.ci.lockfiles`:

```nix
imports = [ "${inputs.devenv-kit}/elixir/modules/ci.nix" ];
kit.ci.dependencyTrack = {
  url = "https://dtrack.example.com";
  project = "my-app";
};
# optional, run against outputs.image before the push
scripts.smoke-test.exec = "...";
```

The scripts rely on three outputs of the project: `outputs.deps` (the compiled dependencies), `outputs.image` and `outputs.sbom`.

Without `dependencyTrack.project`, `upload-sbom` skips; with it, `url` is required. Extra request headers, such as those for an auth proxy, come from the env var `DTRACK_HEADERS` as a JSON object: `{"CF-Access-Client-Id": "...", "CF-Access-Client-Secret": "..."}`.

| Script | Does | stdout |
|---|---|---|
| `build-output <name>` | builds `outputs.<name>` | store path |
| `build-sbom` | writes `sbom.cdx.json` | component count |
| `export-deps <dir>` | copies the `outputs.deps` closure to a file binary cache in `<dir>` | |
| `import-deps <dir>` | copies it back into the store | |
| `smoke-test` | the project's check; by default does nothing | |
| `push-image <image:tag>` | skopeo push; env `REGISTRY_TOKEN`, optional `REGISTRY_USER` (default `oauth2accesstoken`, for a Google access token) | the pushed image as a digest reference |
| `tag-image <digest reference> <tag>` | adds a tag to that image in the same repository, keeping the digest; same env as `push-image` | `<image>:<tag>` |
| `resolve-image <image:tag>` | the tag's digest, same env as `push-image`; fails when the tag is missing | the image as a digest reference |
| `scan-deps` | osv-scanner on `kit.ci.lockfiles`, writes `osv.json`, report only; says so when the scan itself failed; skips without lockfiles | vulnerability count |
| `upload-sbom <version>` | posts the SBOM to Dependency-Track; env `DTRACK_API_KEY`, optional `DTRACK_HEADERS`; skips without either the project or the key | HTTP status |

A **digest reference** is `<repository>@sha256:<hash>`. The scripts and workflows pass images on that way.

Run them as `devenv --profile ci shell -- <script>`.

### Reusable workflows

A project passes the image repository and the registry login, and its secrets with `secrets: inherit`. The workflows need the ci module and `outputs.deps`, and `id-token: write` only for the gcp inputs. For pull requests and the default branch each flavour has its own, such as [`elixir-ci.yml`](elixir/README.md#ci).

```yaml
# preview, its own workflow file: on pull_request: types: [labeled, synchronize]
jobs:
  preview:
    uses: weareyipyip/devenv-kit/.github/workflows/preview.yml@<commit>
    secrets: inherit
    permissions:
      contents: read
      id-token: write
      pull-requests: write # for the ready-label and the url comment
    with:
      image: europe-docker.pkg.dev/my-project/my-app/backend
      gcp-workload-identity-provider: projects/<number>/locations/global/workloadIdentityPools/<pool>/providers/<provider>
      gcp-service-account: ci@my-project.iam.gserviceaccount.com
      url-prefix: my-app-pr # optional: comments https://my-app-pr-<number>.preview.yipyip.nl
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
      require-verified: true # optional
  deploy:
    needs: release
    if: needs.release.outputs.image != ''
    # needs.release.outputs.version and needs.release.outputs.image (a digest reference):
    # on a pre-release the image it built, for staging; on a release the image to promote
  # with require-verified: after the staging deploy and its checks passed
  verify:
    needs: [release, deploy]
    if: github.event.action == 'published'
    uses: weareyipyip/devenv-kit/.github/workflows/mark-verified.yml@<commit>
    secrets: inherit
    with:
      image: ${{ needs.release.outputs.image }}
      gcp-workload-identity-provider: ...
      gcp-service-account: ...
```

With the `preview` label, `preview.yml` pushes `<image>:pr-<number>-<8 character sha>`; the output `image` is what was pushed. It then adds the input `ready-label` (default `preview-image-ready`) to the pull request, so a deployer that watches that label starts only after the image exists; set it to `""` to add none. With `url-prefix`, it comments `https://<url-prefix>-<number>.<url-domain>` (default domain `preview.yipyip.nl`) on the pull request when it adds the label, so once per preview rather than on every push.

`release.yml`:

- **Version:** the tag without a leading `v` and a pre-release suffix: `v1.2.3-rc.1` gives `1.2.3`. Other tags fail.
- **Pre-release:** on `published` with the pre-release flag, also from a draft. Writes the version to `VERSION`, builds, uploads the SBOM under the tag name and pushes `<image>:<commit sha>`. The output `image` is that push as a digest reference.
- **Release:** on `released`, builds nothing. It resolves `<image>:<commit sha>` to a digest and fails when no pre-release of that commit passed.
- **Verified:** with `require-verified`, the release resolves `verified-<commit sha>` instead, the tag `mark-verified.yml` adds to the digest reference it is given once the project's own checks passed, typically a staging deploy.
- **Directly published release:** GitHub sends both `published` and `released`. The `published` run builds nothing and outputs no image, so a deploy job with `if: needs.release.outputs.image != ''` only runs once.

All build through `build.yml`, which they share: it restores and on the default branch saves the compiled deps (an import failure falls back to compiling them), runs `build-sbom`, `smoke-test`, `scan-deps` (not on a release or preview), keeps `sbom.cdx.json` and `osv.json` as the `sbom` artifact, uploads the SBOM, and pushes as its very last step. It pushes with a Google access token from the gcp inputs, otherwise with the secrets `REGISTRY_TOKEN` and `REGISTRY_USER`. The SBOM upload uses the secrets `DTRACK_API_KEY` and optionally `DTRACK_HEADERS`.
