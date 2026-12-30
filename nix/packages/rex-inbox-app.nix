{
  lib,
  stdenv,
  rex-inbox,
  swift,
  swiftpm,
  open-apple-macros,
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
    (darwinMinVersionHook "15.0")
  ];

  # swiftpm builds mac/Package.swift directly; no external SwiftPM deps to fetch.
  # swift 6.4.2 uses apple-sdk 27 where SwiftUI's @State is a macro in Xcode-only
  # libSwiftUIMacros.dylib, so load open-apple-macros's OpenAppleMacrosServer plugin.
  swiftpmFlags = [
    "--package-path"
    "mac"
    "-Xswiftc"
    "-external-plugin-path"
    "-Xswiftc"
    "${open-apple-macros}/lib/swift/host/plugins#${open-apple-macros}/libexec/swift/plugins/OpenAppleMacrosServer"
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
