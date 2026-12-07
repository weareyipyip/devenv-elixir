# CI scripts for the `ci` profile: `devenv --profile ci shell -- <script> …`.
# They rely on the output names in the README (outputs.deps, outputs.image, outputs.sbom)
# and know nothing about the CI system: values come in as arguments, secrets as env vars,
# and each prints at most one result line to stdout, the rest goes to stderr.
{ lib, config, ... }:
let
  cfg = config.elixir.ci;
in
{
  options.elixir.ci.dependencyTrack = {
    url = lib.mkOption {
      type = lib.types.str;
      example = "https://dtrack.example.com";
      description = "Dependency-Track base URL; required with project.";
    };
    project = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Dependency-Track project name; without it there is no upload-sbom.";
    };
    headers = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        "CF-Access-Client-Id" = "CF_ACCESS_CLIENT_ID";
      };
      description = "Extra request headers for upload-sbom: header name to the env var that holds its value, so secrets stay out of the Nix store.";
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
      # The scripts below get what they need through this, so nix tracks the order
      # and a second call returns the store path without building it again.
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

      # usage: export-deps <dir>; the compiled Hex deps closure, for a CI cache to import
      scripts.export-deps.exec = ''
        set -euo pipefail
        dir=$1
        mkdir -p "$dir"
        deps=$(build-output deps)
        # without its self-reference, which only the import itself can provide
        nix-store -q --references "$deps" | grep -vxF "$deps" > "$dir/refs"
        nix-store --export "$deps" > "$dir/closure"
      '';

      # usage: push-image <image:tag>, with REGISTRY_TOKEN set; REGISTRY_USER defaults to
      # oauth2accesstoken, the user for a Google access token
      scripts.push-image.exec = ''
        set -euo pipefail
        image=$(build-output image)
        skopeo copy --dest-creds "''${REGISTRY_USER:-oauth2accesstoken}:$REGISTRY_TOKEN" "docker-archive:$image" "docker://$1" >&2
        echo "pushed $1"
      '';

      # report only: writes osv.json, never fails on findings
      scripts.scan-deps.exec = ''
        set -euo pipefail
        osv-scanner scan source -L mix.lock --format json --output osv.json >&2 || true
        jq -r '[.results[].packages[]] as $p | "osv-scanner: \([$p[].vulnerabilities[]] | length) vulnerabilities in \($p | length) packages"' osv.json
      '';

      # usage: upload-sbom <project version>, with DTRACK_API_KEY and the env vars named in headers set
      scripts.upload-sbom = lib.mkIf (cfg.dependencyTrack.project != null) {
        exec = ''
          set -euo pipefail
          sbom=$(build-output sbom)
          headers=(-H "X-Api-Key: $DTRACK_API_KEY")
          ${lib.concatMapAttrsStringSep "\n" (
            name: var: ''headers+=(-H ${lib.escapeShellArg "${name}: "}"''${${var}:?}")''
          ) cfg.dependencyTrack.headers}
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
    };
}
