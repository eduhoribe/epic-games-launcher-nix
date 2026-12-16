# Epic Games Launcher for NixOS

Bootstraps the upstream x86_64 Linux AppImage and runs it in a Nix-provided FHS environment.

## Usage

Add this repository as an input:

```nix
inputs.epic-games-launcher = {
  url = "github:eduhoribe/epic-games-launcher-nix";
  inputs.nixpkgs.follows = "nixpkgs";
};
```

### Home Manager

```nix
imports = [ inputs.epic-games-launcher.homeManagerModules.default ];

...

programs.epic-games-launcher = {
  enable = true;
};
```

### NixOS

```nix
imports = [ inputs.epic-games-launcher.nixosModules.default ];

...

programs.epic-games-launcher = {
  enable = true;
};
```

### Package only

```nix
{ inputs, pkgs, ... }:

{
  nixpkgs.overlays = [ inputs.epic-games-launcher.overlays.default ];
  home.packages = with pkgs; [ epic-games-launcher ];
}
```

## How auto-updates work

On first launch, the pinned AppImage is copied to
`${XDG_DATA_HOME:-$HOME/.local/share}/epic-games-launcher/EpicGamesLauncher-x86_64.AppImage`
and made writable and executable. Subsequent launches reuse that copy. Nix
rebuilds and rollbacks do not replace or downgrade it.

Epic's built-in updater checks and verifies its downloads, replaces the writable
AppImage, and relaunches it in the Nix FHS environment. The wrapper extracts the
AppImage into the per-user cache and runs its launcher without FUSE. The
`APPIMAGE` environment variable points to the writable image used by the updater.
No root access or Debian package manager adapter is needed. On NixOS systems with AppImage binfmt
handlers, the wrapper uses the extractor directly inside its own FHS namespace.
This also keeps game dependencies such as GnuTLS available after a relaunch.
The extracted launcher uses Nix's WebKit/GTK libraries rather than the bundled
Ubuntu stack, which lacks support for the AVIF images used by the store.
Game downloads and updates remain managed by the launcher.

Existing installations migrate automatically on the next launch. The previous
`installation/` Debian payload is retained but no longer used; launcher settings,
sign-in state, and games stay in their existing locations. Home Manager repairs
existing Epic autostart entries during activation. For other installs, fully
quit Epic from the tray and run `epic-games-launcher` once to repair a direct
AppImage login entry. A direct launch bypasses the AVIF-capable WebKit.

Epic's per-user application updates remain independent of system rebuilds.
Future upstream library requirements may still require a Nix runtime update.

### Repository updates

The **Update pins** GitHub Actions workflow checks for updates daily at
06:23 UTC. It refreshes the locked nixpkgs revision and reads the AppImage
version and SHA-256 hash from Epic's current download. It runs the launcher
checks before committing any changes to the default branch. You can also run
the workflow manually from the Actions tab.

Epic's download URL rolls forward with each release. The SHA-256 hash pins the
downloaded bytes. Older pins may require a cached copy of the matching package.

You can refresh both pins locally with Nix, `jq`, and Python 3 installed.

```sh
nix flake update nixpkgs
bash scripts/update-bootstrap.sh
```

## Limitations

Uninstalling the package leaves the following files/directories untouched, since they are managed directly by the launcher.

- `~/.local/share/epic-games-launcher/`
- `~/.local/share/com.epicgames.eglv2/`
- `~/.cache/com.epicgames.eglv2/`
- `~/.config/autostart/epic-games-launcher.desktop`
