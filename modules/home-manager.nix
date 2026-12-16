{ config, lib, ... }:

let
  cfg = config.programs.epic-games-launcher;
in
{
  imports = [ ./options.nix ];

  config = lib.mkIf cfg.enable {
    home.packages = [ cfg.package ];

    # A direct AppImage login bypasses the wrapper and its autostart monitor.
    home.activation.epicGamesLauncherAutostart = lib.mkIf (cfg.package ? updater)
      (lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        run env XDG_CONFIG_HOME=${lib.escapeShellArg config.xdg.configHome} \
          XDG_DATA_HOME=${lib.escapeShellArg config.xdg.dataHome} \
          ${cfg.package.updater}/libexec/launcher.py repair-autostart \
          ${cfg.package}/bin/epic-games-launcher
      '');
  };
}
