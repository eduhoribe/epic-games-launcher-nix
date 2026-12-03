{ lib, fetchurl, runCommand, writeShellScript, python3, coreutils, buildFHSEnv
, appimageTools, glib-networking
}:

let
  pname = "epic-games-launcher";
  bootstrap = builtins.fromJSON (builtins.readFile ./bootstrap.json);
  inherit (bootstrap) version;

  # This is the initial per-user installation, not a pin on subsequent updates.
  src = fetchurl {
    inherit (bootstrap) url hash;
  };

  contents = appimageTools.extract {
    inherit pname version src;
  };

  updater = runCommand "${pname}-user-updater" { } ''
    mkdir -p "$out/libexec"
    substitute ${./scripts/launcher.py} "$out/libexec/launcher.py" \
      --subst-var-by python ${python3}/bin/python3 \
      --subst-var-by seed ${src}
    cp ${./scripts/autostart.py} "$out/libexec/autostart.py"
    chmod +x "$out/libexec/launcher.py"
  '';

  start = writeShellScript "epic-games-launcher-start" ''
    exec ${updater}/libexec/launcher.py run "$@"
  '';

  fhs = appimageTools.defaultFhsEnvArgs;
  launcher = buildFHSEnv (fhs // {
    inherit pname version;
    targetPkgs = pkgs: fhs.targetPkgs pkgs ++ (with pkgs; [
      webkitgtk_4_1
      libsoup_3
      libayatana-appindicator
      glib-networking
      # GE-Proton loads GnuTLS for Wine's Schannel TLS support.
      gnutls
      # The AppImage FHS defaults only supply base/ugly plugins. WebKit aborts
      # when media playback needs autoaudiosink (from good) and it is missing.
      gst_all_1.gst-plugins-good
      gst_all_1.gst-plugins-bad
      gst_all_1.gst-libav
    ]);

    # Updated upstream binaries retain their original interpreter and RUNPATH.
    # They run in this environment without patching each downloaded release.
    runScript = start;
    extraPreBwrapCmds = ''
      export EGL_NIX_WRAPPER="$0"
      EGL_NIX_LAUNCHER_ROOT=$(${updater}/libexec/launcher.py init) || exit "$?"
      export EGL_NIX_LAUNCHER_ROOT

      # NixOS can dispatch AppImages through /run/binfmt to appimage-run.
      # Its generic FHS root would hide this package's libraries (notably
      # GnuTLS needed by Proton). Replace that interpreter only inside our
      # mount namespace, so initial launches and self-update restarts use the
      # extractor directly and retain this FHS root.
      appimageBinfmtArgs=()
      for handler in /run/binfmt/appimage_type_1 /run/binfmt/appimage_type_2; do
        if [ -e "$handler" ]; then
          interpreter=$(${coreutils}/bin/readlink -f "$handler")
          appimageBinfmtArgs+=(
            --ro-bind ${appimageTools.appimage-exec}/bin/appimage-exec.sh "$interpreter"
          )
        fi
      done
    '';
    extraBwrapArgs = [ ''"''${appimageBinfmtArgs[@]}"'' ];
    profile = ''
      export GIO_EXTRA_MODULES="${glib-networking}/lib/gio/modules"
    '';

    extraInstallCommands = ''
      mkdir -p "$out/share"
      cp -r ${contents}/usr/share/applications ${contents}/usr/share/icons "$out/share/"
      substituteInPlace "$out/share/applications/epic-games-launcher.desktop" \
        --replace-fail 'Exec=EpicGamesLauncher' "Exec=$out/bin/${pname}" \
        --replace-fail 'Icon=EpicGamesLauncher' \
          "Icon=$out/share/icons/hicolor/256x256/apps/EpicGamesLauncher.png"
    '';

    passthru = {
      inherit updater;
      tests.desktop = runCommand "${pname}-desktop-tests" { } ''
        desktop="${launcher}/share/applications/epic-games-launcher.desktop"
        icon=$(sed -n 's/^Icon=//p' "$desktop")
        test -s "$icon"
        grep -Fx "Exec=${launcher}/bin/${pname} %u" "$desktop"
        touch "$out"
      '';
      tests.tls-library = runCommand "${pname}-tls-library-tests" { } ''
        # Validate the library and transitive dependencies exposed to Proton.
        ${python3}/bin/python3 - <<'PYTHON'
        import ctypes
        tls = ctypes.CDLL("${launcher.fhsenv}/usr/lib64/libgnutls.so.30")
        tls.gnutls_check_version.restype = ctypes.c_char_p
        assert tls.gnutls_check_version(None)
        PYTHON
        touch "$out"
      '';
      tests.media-plugins = runCommand "${pname}-media-plugin-tests" { } ''
        # Inspect the plugins actually installed in the generated x86_64 FHS
        # root, without needing nested bubblewrap or a running audio server.
        export GST_PLUGIN_SYSTEM_PATH_1_0="${launcher.fhsenv}/usr/lib64/gstreamer-1.0"
        export GST_PLUGIN_PATH_1_0=
        export GST_REGISTRY_1_0="$TMPDIR/gstreamer-registry.bin"
        for element in autoaudiosink pulsesink decodebin h264parse avdec_h264; do
          ${launcher.fhsenv}/usr/bin/gst-inspect-1.0 "$element" > /dev/null
        done
        ${launcher.fhsenv}/usr/bin/gst-launch-1.0 -q \
          audiotestsrc num-buffers=10 ! audioconvert ! audioresample ! fakesink
        touch "$out"
      '';
      tests.user-updates = runCommand "${pname}-user-update-tests" { } ''
        ${python3}/bin/python3 ${./tests/test_launcher.py} ${updater}/libexec/launcher.py
        touch "$out"
      '';
    };
    meta = {
      description = "Epic Games Launcher with per-user self-updates";
      homepage = "https://store.epicgames.com/";
      license = lib.licenses.unfree;
      sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
      platforms = [ "x86_64-linux" ];
      mainProgram = pname;
    };
  });
in
launcher
