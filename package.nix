{ lib, fetchurl, runCommand, writeShellScript, python3, coreutils, buildFHSEnv
, appimageTools, glib-networking, xvfb-run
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

  # Use Nix's WebKit/GTK stack: the Ubuntu AppImage WebKit omits AVIF,
  # which the store CDN serves for most artwork. Keep the original executable
  # and APPDIR/APPIMAGE so resources and the signed updater still work.
  appimageStart = writeShellScript "epic-games-launcher-appdir" ''
    export LD_LIBRARY_PATH="${launcher.fhsenv}/usr/lib64:${launcher.fhsenv}/usr/lib"
    # Epic filters GIO_EXTRA_MODULES against APPDIR. Set the primary module
    # directory so GIO loads the TLS backend built for Nix's GLib.
    unset GIO_EXTRA_MODULES
    export GIO_MODULE_DIR="${glib-networking}/lib/gio/modules"
    unset GTK_PATH GTK_EXE_PREFIX GTK_DATA_PREFIX GTK_IM_MODULE_FILE
    unset GDK_PIXBUF_MODULE_FILE GI_TYPELIB_PATH GSETTINGS_SCHEMA_DIR
    if [ -n "''${APPIMAGE_DEBUG_EXEC:-}" ]; then
      exec "$APPIMAGE_DEBUG_EXEC" "$@"
    fi
    exec "$APPDIR/usr/bin/EpicGamesLauncher" "$@"
  '';

  appimageExec = runCommand "${pname}-appimage-exec" { } ''
    mkdir -p "$out/bin"
    cp ${appimageTools.appimage-exec}/bin/appimage-exec.sh "$out/bin/appimage-exec"
    chmod u+w "$out/bin/appimage-exec"
    substituteInPlace "$out/bin/appimage-exec" \
      --replace-fail 'exec "$APPDIR/AppRun" "$@"' 'exec ${appimageStart} "$@"' \
      --replace-fail 'exec "$APPIMAGE_DEBUG_EXEC"' 'exec ${appimageStart} "$@"'
  '';

  updater = runCommand "${pname}-user-updater" { } ''
    mkdir -p "$out/libexec"
    substitute ${./scripts/launcher.py} "$out/libexec/launcher.py" \
      --subst-var-by python ${python3}/bin/python3 \
      --subst-var-by seed ${src} \
      --subst-var-by appimageExec ${appimageExec}/bin/appimage-exec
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
            --ro-bind ${appimageExec}/bin/appimage-exec "$interpreter"
          )
        fi
      done
    '';
    extraBwrapArgs = [ ''"''${appimageBinfmtArgs[@]}"'' ];
    extraInstallCommands = ''
      mkdir -p "$out/share"
      cp -r ${contents}/usr/share/applications ${contents}/usr/share/icons "$out/share/"
      substituteInPlace "$out/share/applications/epic-games-launcher.desktop" \
        --replace-fail 'Exec=EpicGamesLauncher' "Exec=$out/bin/${pname}" \
        --replace-fail 'Icon=EpicGamesLauncher' \
          "Icon=$out/share/icons/hicolor/256x256/apps/EpicGamesLauncher.png"

      # Wayland matches the window's app_id to a desktop filename. Epic uses
      # EpicGamesLauncher, while its upstream desktop file uses the package
      # name. Keep the existing menu/pinned entry and add a hidden identity
      # alias so Plasma can resolve the window's icon without a duplicate menu
      # entry or URL handler.
      chmod u+w "$out/share/applications"
      sed '/^MimeType=/d' "$out/share/applications/epic-games-launcher.desktop" \
        > "$out/share/applications/EpicGamesLauncher.desktop"
      printf '\nNoDisplay=true\n' >> "$out/share/applications/EpicGamesLauncher.desktop"
    '';

    passthru = {
      inherit updater;
      tests.image-formats = runCommand "${pname}-image-format-tests" {
        nativeBuildInputs = [ xvfb-run ];
      } ''
        substitute ${./tests/test_images.py} "$TMPDIR/image-probe" \
          --subst-var-by python ${python3}/bin/python3
        chmod +x "$TMPDIR/image-probe"
        export HOME="$TMPDIR/home"
        mkdir -p "$HOME"
        export APPDIR=${contents}
        export APPIMAGE_DEBUG_EXEC="$TMPDIR/image-probe"
        export LIBGL_ALWAYS_SOFTWARE=1
        # This check uses generated artwork and an isolated local WebView.
        # It has no account data, network requests, or sandbox privileges.
        export WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS=1
        xvfb-run -a ${appimageStart}
        touch "$out"
      '';
      tests.desktop = runCommand "${pname}-desktop-tests" { } ''
        desktop="${launcher}/share/applications/epic-games-launcher.desktop"
        icon=$(sed -n 's/^Icon=//p' "$desktop")
        test -s "$icon"
        grep -Fx "Exec=${launcher}/bin/${pname} %u" "$desktop"
        export XDG_DATA_HOME="$TMPDIR/data"
        export XDG_DATA_DIRS="${launcher}/share"
        ${python3}/bin/python3 - <<'PYTHON'
        import ctypes
        from pathlib import Path

        gio = ctypes.CDLL("${launcher.fhsenv}/usr/lib64/libgio-2.0.so.0")
        gio.g_desktop_app_info_new.argtypes = [ctypes.c_char_p]
        gio.g_desktop_app_info_new.restype = ctypes.c_void_p
        gio.g_app_info_get_icon.argtypes = [ctypes.c_void_p]
        gio.g_app_info_get_icon.restype = ctypes.c_void_p
        gio.g_icon_to_string.argtypes = [ctypes.c_void_p]
        gio.g_icon_to_string.restype = ctypes.c_char_p
        gio.g_app_info_should_show.argtypes = [ctypes.c_void_p]
        gio.g_app_info_should_show.restype = ctypes.c_int
        for desktop_id, visible in ((b"epic-games-launcher.desktop", True),
                                    (b"EpicGamesLauncher.desktop", False)):
            app = gio.g_desktop_app_info_new(desktop_id)
            assert app, f"Desktop identity not found: {desktop_id!r}"
            icon = gio.g_icon_to_string(gio.g_app_info_get_icon(app))
            assert icon and Path(icon.decode()).is_file(), "Window icon cannot be resolved"
            assert bool(gio.g_app_info_should_show(app)) == visible
        PYTHON
        touch "$out"
      '';
      tests.tls-library = runCommand "${pname}-tls-library-tests" { } ''
        cat > "$TMPDIR/tls-probe" <<'PYTHON'
        #!${python3}/bin/python3
        import ctypes

        # Validate the library and transitive dependencies exposed to Proton.
        tls = ctypes.CDLL("libgnutls.so.30")
        tls.gnutls_check_version.restype = ctypes.c_char_p
        assert tls.gnutls_check_version(None)

        # WebKit uses GIO to find a TLS backend for HTTPS.
        gio = ctypes.CDLL("libgio-2.0.so.0")
        gio.g_tls_backend_get_default.restype = ctypes.c_void_p
        gio.g_tls_backend_supports_tls.argtypes = [ctypes.c_void_p]
        gio.g_tls_backend_supports_tls.restype = ctypes.c_int
        assert gio.g_tls_backend_supports_tls(gio.g_tls_backend_get_default()), "GIO TLS backend unavailable"
        PYTHON
        chmod +x "$TMPDIR/tls-probe"
        APPIMAGE_DEBUG_EXEC="$TMPDIR/tls-probe" ${appimageStart}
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
