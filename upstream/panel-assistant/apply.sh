#!/usr/bin/env bash
# apply.sh — put the ZX-SMT156 relay patch onto Panel Assistant (github.com/panel-assistant/android),
# run the tests it touches and, if you want, prepare a pull request from your fork.
#
#   ./apply.sh [checkout folder]            default: ~/src/panel-assistant-android
#   ./apply.sh [folder] --apk               also build a debug APK (see the warning it prints)
#
# Needs: git, JDK 17+, Android SDK (ANDROID_HOME or ANDROID_SDK_ROOT). The build downloads Gradle and its
# dependencies on the first run. For a pull request: gh (github-cli) logged in.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
patch="$here/zx-smt156-gpio-control-relays.diff"
dir="$HOME/src/panel-assistant-android"; apk=0
for a in "$@"; do case "$a" in --apk) apk=1 ;; *) dir="$a" ;; esac; done

[[ -n "${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}" ]] || { echo "Set ANDROID_HOME to your Android SDK (Arch: android-sdk from AUR, or Android Studio)."; exit 1; }
java -version >/dev/null 2>&1 || { echo "JDK 17+ is needed (Arch: sudo pacman -S jdk17-openjdk)."; exit 1; }

if [[ ! -d "$dir/.git" ]]; then
  mkdir -p "$(dirname "$dir")"
  git clone https://github.com/panel-assistant/android "$dir"
fi
cd "$dir"
git fetch origin
git checkout -B zx-smt156-gpio-relays origin/main

if ! git apply --check "$patch" 2>/dev/null; then
  echo "The patch no longer applies cleanly to the current main (the files changed upstream)."
  echo "Try a 3-way apply:  git apply -3 \"$patch\"  and resolve the conflicts, or ask for an updated patch."
  exit 1
fi
git apply "$patch"

# BundledProfileParityTest pins the profile bytes: keep the pin in step with the file actually in the tree.
sha=$(sha256sum app/src/main/assets/device-profiles/zx-smt156.yaml | cut -d' ' -f1)
sed -i -E "s/(\"zx-smt156.yaml\" to \")[0-9a-f]{64}\"/\1$sha\"/" \
  app/src/test/kotlin/io/panelassistant/android/device/profile/BundledProfileParityTest.kt

echo "== unit tests"
./gradlew :app:testDebugUnitTest \
  --tests '*ZxSmt156RelayTest' --tests '*ElectronSmt97RelayTest' --tests '*BundledProfileParityTest' \
  --tests '*ProfileYamlSecurityTest' --tests '*DeviceProfileCapabilityTest'
echo "== tests passed"

if (( apk )); then
  echo
  echo "WARNING: a debug build is signed with your debug key. It cannot be installed over the released"
  echo "Panel Assistant: Android refuses a different signature, and uninstalling the app deletes its settings."
  echo "Make a full panel backup first (smt156.sh, menu 9 → 8) and use it only on a panel you can set up again."
  ./gradlew :app:assembleDebug
  ls -l app/build/outputs/apk/debug/*.apk
fi

cat <<EOF

The branch zx-smt156-gpio-relays is ready in $dir (not committed yet). Next:
  git -C "$dir" diff --stat                         # look at the change
  git -C "$dir" add -A && git -C "$dir" commit -m "ZX-SMT156: drive the two relays through /dev/gpio_control"
  gh repo fork panel-assistant/android --remote     # once: your fork as the remote «origin», upstream kept
  git -C "$dir" push -u origin zx-smt156-gpio-relays
  gh pr create --repo panel-assistant/android --title "ZX-SMT156: drive the two relays through /dev/gpio_control" \\
     --body-file "$here/PR.md"                        # fill in the <…> places in PR.md first
Open the issue (ISSUE.md) first and wait for the maintainers' answer on the approach.
EOF
