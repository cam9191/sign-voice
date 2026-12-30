#!/bin/zsh
# Starts Sign Voice from this folder: the local helper and the Sign Voice page in Chrome.
#   ./start.sh               start (for development)
#   ./start.sh --make-cert   one time, on the Mac that builds: makes a free home-made signing
#                            certificate ("Sign Voice Local"), so rebuilds keep the same identity
#                            and macOS keeps the app's permissions (Accessibility, camera).
#   ./start.sh --build-dmg   build the app, then dist/Sign Voice.dmg to share it with other people.
#   ./start.sh --build-app   build the "Sign Voice" Mac app into Applications (needs Xcode's command
#                            line tools). One app: opening it starts the helper, quitting stops it.
cd "$(dirname "$0")"
PORT=8766
up() { curl -s -o /dev/null "http://127.0.0.1:$PORT/api/status"; }

if [[ "$1" == "--make-cert" ]]; then
  set -e
  if security find-certificate -c "Sign Voice Local" >/dev/null 2>&1; then echo "Already there: Sign Voice Local"; exit 0; fi
  WORK="$(mktemp -d)"; PASS="$(uuidgen)"   # throwaway passphrase, only for moving the key into the keychain
  cat > "$WORK/cert.cnf" <<'CNF'
[req]
distinguished_name = dn
prompt = no
x509_extensions = ext
[dn]
CN = Sign Voice Local
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CNF
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$WORK/cert.cnf" \
    -keyout "$WORK/key.pem" -out "$WORK/cert.pem" 2>/dev/null
  /usr/bin/openssl pkcs12 -export -inkey "$WORK/key.pem" -in "$WORK/cert.pem" -name "Sign Voice Local" \
    -passout "pass:$PASS" -out "$WORK/cert.p12"
  security import "$WORK/cert.p12" -k "$HOME/Library/Keychains/login.keychain-db" -P "$PASS" -T /usr/bin/codesign
  rm -P "$WORK/key.pem"   # the private key now lives only in the keychain
  echo "Made: Sign Voice Local. The next ./start.sh --build-app uses it."
  exit 0
fi

if [[ "$1" == "--build-dmg" ]]; then
  set -e
  ./start.sh --build-app
  [[ -d "/Applications/Sign Voice.app" ]] && APP="/Applications/Sign Voice.app" || APP="$HOME/Applications/Sign Voice.app"
  WORK="$(mktemp -d)"; STAGE="$WORK/stage"; VOL="Sign Voice"
  mkdir -p "$STAGE/.background" dist
  ditto "$APP" "$STAGE/Sign Voice.app"
  ln -s /Applications "$STAGE/Applications"

  # The window people see when they open the DMG: the app, an arrow, and Applications.
  cat > "$WORK/bg.html" <<'HTML'
<html><body style="margin:0;width:640px;height:400px;background:#F6F5F2;font-family:-apple-system,sans-serif;color:#1C1B19">
<div style="position:absolute;top:34px;width:640px;text-align:center;font-size:20px;font-weight:600">Install Sign Voice</div>
<div style="position:absolute;top:64px;width:640px;text-align:center;font-size:13px;color:#5E5A52">Drag Sign Voice into Applications.</div>
<svg style="position:absolute;left:270px;top:176px" width="100" height="30" viewBox="0 0 100 30"><path d="M4 15h84M76 5l12 10-12 10" fill="none" stroke="#9A958B" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"/></svg>
<div style="position:absolute;top:322px;width:640px;text-align:center;font-size:12px;color:#5E5A52;line-height:1.5">
Then open Sign Voice and click <b>Setup</b>.<br>The first time, macOS may say it can't check the app: open System Settings, then<br>Privacy &amp; Security, and click <b>Open Anyway</b>.</div>
</body></html>
HTML
  "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless --disable-gpu --hide-scrollbars \
    --window-size=640,400 --screenshot="$STAGE/.background/background.png" "file://$WORK/bg.html" 2>/dev/null

  hdiutil create -quiet -srcfolder "$STAGE" -volname "$VOL" -fs HFS+ -format UDRW -ov "$WORK/rw.dmg"
  [[ -d "/Volumes/$VOL" ]] && hdiutil detach -quiet "/Volumes/$VOL"
  hdiutil attach -quiet -readwrite -noverify -noautoopen "$WORK/rw.dmg"
  # Arrange the window with Finder (macOS may ask once to let Terminal control Finder).
  osascript <<APPLESCRIPT || echo "(Couldn't arrange the window; the DMG still works.)"
tell application "Finder"
  tell disk "$VOL"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {200, 120, 840, 548}
    set opts to the icon view options of container window
    set arrangement of opts to not arranged
    set icon size of opts to 112
    set text size of opts to 13
    set background picture of opts to file ".background:background.png"
    set position of item "Sign Voice.app" of container window to {170, 196}
    set position of item "Applications" of container window to {470, 196}
    update without registering applications
    delay 1
    close
  end tell
end tell
APPLESCRIPT
  sync
  hdiutil detach -quiet "/Volumes/$VOL"
  hdiutil convert -quiet "$WORK/rw.dmg" -format UDZO -imagekey zlib-level=9 -ov -o "dist/Sign Voice.dmg"
  echo "Built: $(pwd)/dist/Sign Voice.dmg ($(du -h "dist/Sign Voice.dmg" | cut -f1))"
  exit 0
fi

if [[ "$1" == "--build-app" ]]; then
  set -e
  [[ -w /Applications ]] && APP="/Applications/Sign Voice.app" || APP="$HOME/Applications/Sign Voice.app"
  DATA="$HOME/Library/Application Support/Sign Voice"
  WORK="$(mktemp -d)"
  CODE="$APP/Contents/Resources/sign-voice"
  mkdir -p "$APP/Contents/MacOS" "$CODE" "$DATA"

  # 1. The code (copied over any older copy; your key and settings live in $DATA, not here).
  cp server.py app.html "$CODE/"
  ditto meet-extension "$CODE/meet-extension"

  # 2. The app itself (audio.swift), for Apple silicon and Intel Macs. The helper also runs it
  #    (Contents/MacOS/Sign Voice list | create-mic | full-volume) as its audio tool.
  swiftc -O -target arm64-apple-macos12 audio.swift -o "$WORK/app-arm64"
  # Intel stays at macOS 14: below that it needs libswiftCompatibility56, which the Command Line Tools
  # only ship for Apple silicon, so linking fails. (Intel Macs on macOS 12–13 can't run this build.)
  swiftc -O -target x86_64-apple-macos14 audio.swift -o "$WORK/app-x86_64"
  lipo -create "$WORK/app-arm64" "$WORK/app-x86_64" -output "$APP/Contents/MacOS/Sign Voice"

  # 2b. Python for the helper, inside the app, so other Macs don't need Apple's command line tools.
  #     python-build-standalone (the build uv uses), pinned by checksum, downloaded once into .python/,
  #     and trimmed to what server.py needs (the python3.12 program is self-contained). ~30 MB per chip.
  PBS=20261215; PYV=3.12.16
  typeset -A PYSUM
  PYSUM=(aarch64 608715a9847420a9928bdf8d2fb8138b85fdd688880a5f957c25513160597255
         x86_64  c6383b7e07bfda82bde259e716b1a66b57e794601bc883c4a60a14d5685fa995)
  setopt local_options null_glob
  mkdir -p .python
  for arch in aarch64 x86_64; do
    tgz=".python/cpython-$PYV+$PBS-$arch-apple-darwin-install_only_stripped.tar.gz"
    if [[ ! -f "$tgz" ]]; then
      curl -fsSL -o "$tgz.part" "https://github.com/astral-sh/python-build-standalone/releases/download/$PBS/cpython-$PYV%2B$PBS-$arch-apple-darwin-install_only_stripped.tar.gz"
      mv "$tgz.part" "$tgz"
    fi
    if [[ "$(shasum -a 256 "$tgz" | cut -d' ' -f1)" != "${PYSUM[$arch]}" ]]; then
      echo "The Python download for $arch doesn't match its checksum: $tgz"; exit 1
    fi
    dest="$APP/Contents/Resources/python-$arch"
    rm -rf "$dest" "$WORK/py-$arch"; mkdir -p "$WORK/py-$arch"
    tar -xzf "$tgz" -C "$WORK/py-$arch"; mv "$WORK/py-$arch/python" "$dest"
    L="$dest/lib/python3.12"
    rm -rf "$dest"/include "$dest"/share "$dest"/lib/pkgconfig "$dest"/lib/itcl* "$dest"/lib/tcl* "$dest"/lib/tk* \
      "$dest"/lib/thread* "$dest"/lib/libtcl* "$dest"/lib/libpython* \
      "$dest"/bin/2to3* "$dest"/bin/idle3* "$dest"/bin/pip* "$dest"/bin/pydoc3* "$dest"/bin/python3*-config \
      "$L"/test "$L"/idlelib "$L"/tkinter "$L"/turtledemo "$L"/ensurepip "$L"/lib2to3 "$L"/pydoc_data "$L"/venv \
      "$L"/site-packages "$L"/config-3.12-darwin "$L"/unittest/test "$L"/sqlite3/test "$L"/ctypes/test \
      "$L"/lib-dynload/_tkinter* "$L"/turtle.py
    find "$dest" -name __pycache__ -type d -prune -exec rm -rf {} +
  done

  # 3. The icons: the "Signed speech" logo (a hand in a yellow speech bubble, on near-black), drawn
  #    by Chrome. icon.html = Mac-shaped (rounded square with a margin) for the app; maskable.html =
  #    full square with the logo in the middle, for Chrome if the page is installed.
  LOGO='<path d="M22 20h56a10 10 0 0 1 10 10v34a10 10 0 0 1-10 10H42l-14 11v-11h-6a10 10 0 0 1-10-10V30a10 10 0 0 1 10-10z" fill="#FFD400"/><g transform="translate(32 18) scale(2.3)"><g fill="#111"><rect x="3" y="10.2" width="10" height="11.3" rx="3.6"/><rect x="3.1" y="5.4" width="2.3" height="9" rx="1.15"/><rect x="5.7" y="3.3" width="2.3" height="10" rx="1.15"/><rect x="8.3" y="4.1" width="2.3" height="10" rx="1.15"/><rect x="10.8" y="6.4" width="2.2" height="8" rx="1.1"/><rect x="3.3" y="10" width="2.4" height="8" rx="1.2" transform="rotate(-32 4.5 17.6)"/></g></g>'
  print -r -- "<html><body style='margin:0;background:transparent'><svg width='1024' height='1024' viewBox='0 0 1024 1024' xmlns='http://www.w3.org/2000/svg'><svg x='100' y='100' width='824' height='824' viewBox='0 0 100 100'><rect width='100' height='100' rx='22.5' fill='#1C1B19'/>$LOGO</svg></svg></body></html>" > "$WORK/icon.html"
  print -r -- "<html><body style='margin:0'><svg width='1024' height='1024' viewBox='-15 -15 130 130' xmlns='http://www.w3.org/2000/svg'><rect x='-15' y='-15' width='130' height='130' fill='#1C1B19'/>$LOGO</svg></body></html>" > "$WORK/maskable.html"
  for name in icon maskable; do
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless --disable-gpu --hide-scrollbars \
      --default-background-color=00000000 --window-size=1024,1024 --screenshot="$WORK/$name.png" "file://$WORK/$name.html" 2>/dev/null
  done
  sips -z 512 512 "$WORK/icon.png" --out "$CODE/icon-512.png" >/dev/null
  sips -z 512 512 "$WORK/maskable.png" --out "$CODE/icon-maskable.png" >/dev/null
  mkdir -p "$WORK/AppIcon.iconset"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$WORK/icon.png" --out "$WORK/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$WORK/icon.png" --out "$WORK/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$WORK/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"

  # 4. App details. The camera and microphone notes are what macOS shows when it asks you.
  cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Sign Voice</string>
  <key>CFBundleDisplayName</key><string>Sign Voice</string>
  <key>CFBundleIdentifier</key><string>com.signvoice.app</string>
  <key>CFBundleExecutable</key><string>Sign Voice</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSCameraUsageDescription</key><string>Sign Voice reads your signing from the camera and sends it to Sign-Speak to be translated.</string>
  <key>NSMicrophoneUsageDescription</key><string>Sign Voice only asks so it can find the Sign Voice microphone. It never listens to or records you.</string>
  <key>NSAppleEventsUsageDescription</key><string>Sign Voice checks whether you're muted in Zoom or FaceTime, so it can pause while you're muted.</string>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
PLIST
  chmod +x "$APP/Contents/MacOS/Sign Voice"

  # 5. On the Mac that built it: carry over the key and camera choice from this folder, once.
  if [[ -f .keys && ! -f "$DATA/.keys" ]]; then cp .keys "$DATA/.keys"; chmod 600 "$DATA/.keys"; fi
  if [[ -f settings.json && ! -f "$DATA/settings.json" ]]; then cp settings.json "$DATA/settings.json"; fi

  # Signed with the home-made certificate if this Mac has one (see --make-cert): then macOS keeps
  # the app's permissions across rebuilds. Otherwise ad-hoc, which macOS treats as new each build.
  SIGNER=-
  security find-certificate -c "Sign Voice Local" >/dev/null 2>&1 && SIGNER="Sign Voice Local"
  SIGNED=yes
  # The bundled Python's programs first (they're loose files, so --deep doesn't reach them), then the app.
  PYCODE=()
  for f in "$APP"/Contents/Resources/python-*/**/*(.); do
    [[ "$(file -b "$f")" == Mach-O* ]] && PYCODE+=("$f")
  done
  if ! WHY="$(codesign --force --sign "$SIGNER" "${PYCODE[@]}" 2>&1 && codesign --force --deep --sign "$SIGNER" "$APP" 2>&1)"; then
    SIGNED=no
    codesign --force --sign - "${PYCODE[@]}"
    codesign --force --deep --sign - "$APP"
  fi
  touch "$APP"   # so Finder shows the new icon
  echo "Built: $APP"
  if [[ $SIGNED == no ]]; then
    echo "WARNING: signing with \"$SIGNER\" failed, so macOS will ask for the app's permissions again:"
    echo "$WHY"
  fi
  exit 0
fi

if ! up; then
  nohup python3 server.py > server.log 2>&1 &   # server.log: what the helper did (no keys or words said)
  for i in {1..25}; do up && break; sleep 0.2; done
  if ! up; then
    echo "Sign Voice couldn't start. The reason is in $(pwd)/server.log"
    tail -5 server.log
    exit 1
  fi
fi

open -a "Google Chrome" "http://127.0.0.1:$PORT/"
echo "Ready. In your call app, choose the microphone: Sign Voice."
