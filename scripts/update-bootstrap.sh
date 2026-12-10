#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "$0")/.."
pin=bootstrap.json

url=$(jq --exit-status --raw-output '.url' "$pin")
# Epic's installer redirects to a release-specific AppImage URL. Use that
# same URL for the version and the download so they come from one release.
release_url=$(curl --fail --silent --show-error --head --location \
    --proto '=https' --proto-redir '=https' --retry 3 \
    --output /dev/null --write-out '%{url_effective}' "$url")
version=$(python3 - "$release_url" <<'PY'
import re
import sys
from urllib.parse import unquote, urlsplit

path = unquote(urlsplit(sys.argv[1]).path)
release = re.fullmatch(
    r"/Builds/EGLv2/([0-9]+\.[0-9]+\.[0-9]+"
    r"(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?)/Linux/EpicGamesLauncher-x86_64\.AppImage",
    path,
)
if release is None:
    sys.exit("Could not identify the Epic Games Launcher version in the download URL")
print(release[1])
PY
)

download=$(nix store prefetch-file --refresh --json \
    --name EpicGamesLauncher-x86_64.AppImage "$release_url")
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

# Validate the executable before updating the pin.
python3 - "$contents/usr/bin/EpicGamesLauncher" <<'PY'
from pathlib import Path
import sys

with Path(sys.argv[1]).open("rb") as executable:
    header = executable.read(20)
if header[:7] != b"\x7fELF\x02\x01\x01" or header[18:20] != b"\x3e\x00":
    sys.exit("Expected an x86_64 Epic Games Launcher executable")
PY

updated_pin=$(mktemp "${pin}.XXXXXX")
trap 'rm -f -- "$updated_pin"' EXIT
jq --arg version "$version" --arg hash "$hash" \
    '.version = $version | .hash = $hash' "$pin" > "$updated_pin"
if ! cmp -s -- "$pin" "$updated_pin"; then
    mv -- "$updated_pin" "$pin"
fi
