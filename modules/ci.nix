# CI scripts for the `ci` profile: `devenv --profile ci shell -- <script> …`.
# They rely on the output names in the README (outputs.deps, outputs.image, outputs.sbom)
# and know nothing about the CI system: values come in as arguments, secrets as env vars,
# and each prints at most one result line to stdout, the rest goes to stderr.
{ lib, config, ... }:
let
  cfg = config.kit.ci;
in
{
  options.kit.ci.lockfiles = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
    example = [ "mix.lock" ];
    description = "Lockfiles for scan-deps, relative to the project root; a flavour's ci module sets its own. Without any, scan-deps skips.";
  };

  options.kit.ci.dependencyTrack = {
    url = lib.mkOption {
      type = lib.types.str;
      example = "https://dtrack.example.com";
      description = "Dependency-Track base URL; required with project.";
    };
    project = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Dependency-Track project name; without it upload-sbom skips.";
    };
  };

  # a profile, so skopeo (~160 MiB) and osv-scanner (~55 MiB) stay out of every dev shell
  config.profiles.ci.module =
    { pkgs, ... }:
    {
      packages = [
        pkgs.osv-scanner
        pkgs.skopeo
        pkgs.jq
      ];

      # usage: build-output <name>; builds outputs.<name> and prints its store path.
      # A second call returns the store path without building again.
      scripts.build-output.exec = ''
        set -euo pipefail
        devenv build "outputs.$1" | jq -er --arg key "outputs.$1" '.[$key]'
      '';

      # writes the SBOM, and so the image it describes, to sbom.cdx.json
      scripts.build-sbom.exec = ''
        set -euo pipefail
        # a variable first: set -e ignores a failing $(...) inside an argument
        sbom=$(build-output sbom)
        # -f: the store copy is read-only, so a second local run cannot overwrite it
        cp -f "$sbom" sbom.cdx.json
        jq -r '"SBOM: \(.components | map(select(.type != "file")) | length) components"' sbom.cdx.json
      '';

      # usage: export-deps <dir>; the compiled deps with their whole closure, for a CI
      # cache to import. The whole closure, so the import does not depend on cache.nixos.org
      # having every reference, such as a locally built NIF or anything on macOS.
      scripts.export-deps.exec = ''
        set -euo pipefail
        dir=$1
        deps=$(build-output deps)
        nix copy --to "file://$dir?compression=zstd" "$deps"
        echo "$deps" > "$dir/path"
      '';

      # usage: import-deps <dir>; the counterpart of export-deps
      scripts.import-deps.exec = ''
        set -euo pipefail
        nix copy --from "file://$1" --no-check-sigs "$(cat "$1/path")"
      '';

      # the project overrides this to run a check against outputs.image
      scripts.smoke-test.exec = lib.mkDefault ''echo "no smoke-test, skipped"'';

      # usage: push-image <image:tag>, with REGISTRY_TOKEN set; REGISTRY_USER defaults to
      # oauth2accesstoken, the user for a Google access token. Prints the pushed image as a
      # digest reference (repository@sha256:...), which a later push to the same tag does not change.
      scripts.push-image.exec = ''
        set -euo pipefail
        image=$(build-output image)
        digest=$(mktemp)
        skopeo copy --dest-creds "''${REGISTRY_USER:-oauth2accesstoken}:$REGISTRY_TOKEN" --digestfile "$digest" "docker-archive:$image" "docker://$1" >&2
        echo "''${1%:*}@$(cat "$digest")"
      '';

      # usage: tag-image <digest reference> <tag>, with the push-image env; adds the tag to that
      # image in the same repository and prints <repository>:<tag>. The digest stays the same:
      # skopeo fails rather than convert the manifest.
      scripts.tag-image.exec = ''
        set -euo pipefail
        creds="''${REGISTRY_USER:-oauth2accesstoken}:$REGISTRY_TOKEN"
        target="''${1%@*}:$2"
        skopeo copy --preserve-digests --src-creds "$creds" --dest-creds "$creds" "docker://$1" "docker://$target" >&2
        echo "$target"
      '';

      # usage: resolve-image <image:tag>, with the push-image env; prints the image as a digest reference,
      # fails when the tag does not exist
      scripts.resolve-image.exec = ''
        set -euo pipefail
        digest=$(skopeo inspect --creds "''${REGISTRY_USER:-oauth2accesstoken}:$REGISTRY_TOKEN" --format '{{.Digest}}' "docker://$1")
        echo "''${1%:*}@$digest"
      '';

      # report only: writes osv.json and never fails on findings, but says so when the scan
      # itself failed, as osv-scanner then still writes an empty, clean-looking osv.json
      scripts.scan-deps.exec =
        if cfg.lockfiles == [ ] then
          ''echo "no kit.ci.lockfiles, skipped"''
        else
          ''
            set -uo pipefail
            osv-scanner scan source ${
              lib.concatMapStringsSep " " (file: "-L ${lib.escapeShellArg file}") cfg.lockfiles
            } --format json --output osv.json >&2
            status=$?
            if [ "$status" -gt 1 ]; then
              echo "osv-scanner: scan failed (exit $status), no result"
              exit 0
            fi
            jq -r '[.results[].packages[]] as $p | "osv-scanner: \([$p[] | .vulnerabilities // [] | .[]] | length) vulnerabilities in \($p | length) vulnerable packages"' osv.json
          '';

      # usage: upload-sbom <project version>, with DTRACK_API_KEY set and optionally
      # DTRACK_HEADERS, a JSON object of extra request headers such as an auth proxy's.
      # Skips without dependencyTrack.project or DTRACK_API_KEY.
      scripts.upload-sbom.exec =
        if cfg.dependencyTrack.project == null then
          ''echo "no dependencyTrack.project, skipped"''
        else
          ''
            set -euo pipefail
            if [ -z "''${DTRACK_API_KEY:-}" ]; then
              echo "no DTRACK_API_KEY, skipped"
              exit 0
            fi
            sbom=$(build-output sbom)
            headers=(-H "X-Api-Key: $DTRACK_API_KEY")
            json=''${DTRACK_HEADERS:-}
            if [ -z "$json" ]; then json='{}'; fi
            # a variable first, so invalid JSON fails the script
            extra=$(jq -r 'to_entries[] | "\(.key): \(.value)"' <<< "$json")
            while IFS= read -r header; do
              if [ -n "$header" ]; then headers+=(-H "$header"); fi
            done <<< "$extra"
            # curl --fail does not treat a redirect, such as an auth proxy's login page, as an error
            status=$(curl -sS -o response.json -w '%{http_code}' -X POST ${lib.escapeShellArg cfg.dependencyTrack.url}/api/v1/bom \
              "''${headers[@]}" \
              -F autoCreate=true \
              -F projectName=${lib.escapeShellArg cfg.dependencyTrack.project} \
              -F "projectVersion=$1" \
              -F "bom=@$sbom")
            echo "Dependency-Track upload: HTTP $status"
            [ "$status" = "200" ]
          '';
    };
}
