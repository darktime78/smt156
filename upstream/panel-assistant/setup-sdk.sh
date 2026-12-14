#!/usr/bin/env bash
# setup-sdk.sh — JDK 17 and the Android SDK for building Panel Assistant without Docker (Arch Linux).
# Only needed for `apply.sh --local`; the default Docker build needs none of this.
#
#   ./setup-sdk.sh [--sdk FOLDER]      (default ~/Android/Sdk)
#
# Installs with pacman: jdk17-openjdk, unzip, git, github-cli, android-tools (adb).
# Downloads Google's command-line tools into FOLDER/cmdline-tools/latest and, with sdkmanager,
# the packages the project's CI installs: platforms;android-37.0, build-tools;36.0.0,
# ndk;27.0.12077973, cmake;3.22.1, platform-tools. About 3 GB. You accept the SDK licences.
set -euo pipefail

sdk="$HOME/Android/Sdk"
[[ "${1:-}" == --sdk ]] && sdk="$2"
clt_build=${clt_build:-14742923}   # commandlinetools-linux-<build>_latest.zip; any recent build works
packages=("platform-tools" "platforms;android-37.0" "build-tools;36.0.0" "ndk;27.0.12077973" "cmake;3.22.1")
say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }

say "System packages"
sudo pacman -S --needed jdk17-openjdk unzip git github-cli android-tools
java17=/usr/lib/jvm/java-17-openjdk
current=$(archlinux-java get 2>/dev/null || true)
if [[ "$current" != java-17-openjdk ]]; then
  echo "Default Java is '${current:-none}'. Gradle is run with JAVA_HOME=$java17 (set below),"
  echo "so the default can stay; to switch it anyway: sudo archlinux-java set java-17-openjdk"
fi

if [[ ! -x "$sdk/cmdline-tools/latest/bin/sdkmanager" ]]; then
  say "Android command-line tools → $sdk/cmdline-tools/latest"
  tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
  url="https://dl.google.com/android/repository/commandlinetools-linux-${clt_build}_latest.zip"
  curl -fL --retry 3 -o "$tmp/clt.zip" "$url" || {
    echo "Download failed. Take the current 'Command line tools only' Linux zip from"
    echo "https://developer.android.com/studio#command-tools and run: clt_build=<number> $0"
    echo "(or install the AUR package android-sdk-cmdline-tools-latest and pass --sdk /opt/android-sdk)"
    exit 1; }
  unzip -q "$tmp/clt.zip" -d "$tmp"
  mkdir -p "$sdk/cmdline-tools"
  rm -rf "$sdk/cmdline-tools/latest"
  mv "$tmp/cmdline-tools" "$sdk/cmdline-tools/latest"
fi

export JAVA_HOME=$java17 ANDROID_HOME=$sdk
sdkm="$sdk/cmdline-tools/latest/bin/sdkmanager"
say "SDK licences (read them; answer y)"
"$sdkm" --sdk_root="$sdk" --licenses
say "SDK packages"
"$sdkm" --sdk_root="$sdk" "${packages[@]}"
for p in "${packages[@]}"; do
  [[ -f "$sdk/${p//;//}/source.properties" ]] || { echo "missing after install: $p"; exit 1; }
done

say "Done"
cat <<EOF
Add to ~/.bashrc (or ~/.zshrc), then open a new terminal:
  export JAVA_HOME=$java17
  export ANDROID_HOME=$sdk
  export PATH="\$ANDROID_HOME/cmdline-tools/latest/bin:\$PATH"
Then: ./apply.sh --local
EOF
