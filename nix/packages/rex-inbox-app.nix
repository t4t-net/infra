{
  lib,
  stdenv,
  rex-inbox,
  swift,
  swiftpm,
  apple-sdk_15,
  darwinMinVersionHook,
  rcodesign,
}:
stdenv.mkDerivation (finalAttrs: {
  pname = "rex-inbox-app";
  inherit (rex-inbox) version src patches;

  __structuredAttrs = true;

  nativeBuildInputs = [
    swift
    swiftpm
    rcodesign
  ];

  buildInputs = [
    apple-sdk_15
    (darwinMinVersionHook "15.0")
  ];

  # swiftpm builds mac/Package.swift directly; no external SwiftPM deps to fetch
  swiftpmFlags = [
    "--package-path"
    "mac"
  ];

  # sign the full .app bundle in postFixup with rcodesign so Info.plist is sealed
  # (required for UNUserNotificationCenter) without autoSignDarwinBinariesHook
  # overwriting the Mach-O signature afterward
  darwinDontCodeSign = true;

  postPatch = ''
    substituteInPlace mac/Sources/RexInbox/Store.swift \
      --replace-fail ${lib.escapeShellArg ''NSHomeDirectory() + "/.cargo/bin/rex-inbox",''} \
                     ${lib.escapeShellArg ''"${lib.getExe rex-inbox}", NSHomeDirectory() + "/.cargo/bin/rex-inbox",''}
  '';

  installPhase = ''
    runHook preInstall

    app="$out/Applications/Rex Inbox.app"
    mkdir -p "$app/Contents/MacOS"
    install -Dm755 "$(swiftpmBinPath)/RexInbox" "$app/Contents/MacOS/RexInbox"

    cat > "$app/Contents/Info.plist" <<EOF
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
      <key>CFBundleIdentifier</key>
      <string>io.github.captjt.rex-inbox.app</string>
      <key>CFBundleName</key>
      <string>Rex Inbox</string>
      <key>CFBundleDisplayName</key>
      <string>Rex Inbox</string>
      <key>CFBundleExecutable</key>
      <string>RexInbox</string>
      <key>CFBundlePackageType</key>
      <string>APPL</string>
      <key>CFBundleShortVersionString</key>
      <string>${finalAttrs.version}</string>
      <key>CFBundleVersion</key>
      <string>${finalAttrs.version}</string>
      <key>LSMinimumSystemVersion</key>
      <string>15.0</string>
      <key>LSUIElement</key>
      <true/>
      <key>NSHighResolutionCapable</key>
      <true/>
    </dict>
    </plist>
    EOF

    runHook postInstall
  '';

  postFixup = ''
    ${lib.getExe rcodesign} sign "$out/Applications/Rex Inbox.app"
  '';

  meta = {
    description = "Native macOS menu bar app for rex-inbox";
    homepage = "https://github.com/captjt/rex-inbox";
    license = lib.licenses.mit;
    platforms = lib.platforms.darwin;
  };
})
