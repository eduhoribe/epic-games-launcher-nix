#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "$0")/.."
pin=bootstrap.json

url=$(jq --exit-status --raw-output '.url' "$pin")
download=$(nix store prefetch-file --refresh --json "$url")
appimage=$(jq --exit-status --raw-output '.storePath' <<< "$download")
hash=$(jq --exit-status --raw-output '.hash' <<< "$download")

# Use the locked nixpkgs extractor, without executing the downloaded launcher.
contents=$(nix build --no-link --print-out-paths --impure \
    --argstr image "$appimage" --argstr repo "$PWD" --expr '
    { image, repo }:
    let
      flake = builtins.getFlake repo;
      pkgs = import flake.inputs.nixpkgs { system = builtins.currentSystem; };
    in pkgs.appimageTools.extract {
      pname = "epic-games-launcher";
      version = "bootstrap";
      src = builtins.storePath image;
    }')

# Upstream does not include version metadata in its desktop file. Read the
# embedded startup banner instead; fail if its format changes.
version=$(python3 - "$contents/usr/bin/EpicGamesLauncher" <<'PY'
from pathlib import Path
import re
import sys

binary = Path(sys.argv[1]).read_bytes()
if binary[:7] != b"\x7fELF\x02\x01\x01" or binary[18:20] != b"\x3e\x00":
    sys.exit("Expected an x86_64 Epic Games Launcher executable")
versions = set(re.findall(rb" INFO Epic Games Launcher ([0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.+-]+)?) ", binary))
if len(versions) != 1:
    sys.exit("Could not identify a unique Epic Games Launcher version")
print(versions.pop().decode("ascii"))
PY
)

updated_pin=$(mktemp "${pin}.XXXXXX")
trap 'rm -f -- "$updated_pin"' EXIT
jq --arg version "$version" --arg hash "$hash" \
    '.version = $version | .hash = $hash' "$pin" > "$updated_pin"
if ! cmp -s -- "$pin" "$updated_pin"; then
    mv -- "$updated_pin" "$pin"
fi
