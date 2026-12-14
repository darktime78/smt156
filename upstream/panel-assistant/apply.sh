#!/usr/bin/env bash
# apply.sh — the ZX-SMT156 relay change for Panel Assistant (panel-assistant/android, issue #236):
# clone, branch from the current main, apply the patch, run the tests, build a debug APK,
# and — when you are ready — commit, push to your fork and open the pull request.
#
#   ./apply.sh [options]
#     --dir FOLDER   checkout folder (default ~/src/panel-assistant-android)
#     --local        build with your own JDK 17 + Android SDK (setup-sdk.sh) instead of Docker
#                    (the project's toolchain image tools/build/Dockerfile — only Docker is needed)
#     --full         the whole unit-test suite and lint, as CI runs them (default: the relay/profile tests)
#     --apk          also build the debug APK for a test on the panel (read README first)
#     --commit       commit with your own git identity
#     --pr           fork with gh, push the branch and open the pull request with PR.md
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
patch="$here/zx-smt156-gpio-control-relays.diff"
dir="$HOME/src/panel-assistant-android"
branch=zx-smt156-gpio-relays
upstream_url=https://github.com/panel-assistant/android
local_build=0 full=0 apk=0 commit=0 pr=0
while (($#)); do
  case "$1" in
    --dir) dir="$2"; shift ;;
    --local) local_build=1 ;;
    --full) full=1 ;;
    --apk) apk=1 ;;
    --commit) commit=1 ;;
    --pr) pr=1; commit=1 ;;
    -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option $1"; exit 2 ;;
  esac
  shift
done
say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
die() { printf '\033[31m%s\033[0m\n' "$*" >&2; exit 1; }

# ------------------------------------------------------------------ tools
command -v git >/dev/null || die "git is needed: sudo pacman -S git"
if ((local_build)); then
  sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
  [[ -n "$sdk" ]] || die "ANDROID_HOME is not set — run ./setup-sdk.sh first, or drop --local to build in Docker."
  for p in "platforms/android-37.0" "build-tools/36.0.0" "ndk/27.0.12077973" "cmake/3.22.1"; do
    [[ -f "$sdk/$p/source.properties" ]] || die "Android SDK package missing: $p — run ./setup-sdk.sh"
  done
  jv=$("${JAVA_HOME:+$JAVA_HOME/bin/}java" -version 2>&1 | sed -n 's/.*version "\([0-9]*\).*/\1/p' | head -1)
  [[ "$jv" == 17 ]] || echo "warning: Java $jv; the project builds with JDK 17 — export JAVA_HOME=/usr/lib/jvm/java-17-openjdk"
else
  command -v docker >/dev/null || die "Docker is needed (sudo pacman -S docker && sudo systemctl enable --now docker), or use --local."
  docker info >/dev/null 2>&1 || die "Docker is not usable by $(id -un): sudo systemctl start docker; sudo usermod -aG docker $(id -un) (then log in again)."
fi

# ------------------------------------------------------------------ checkout
if [[ ! -d "$dir/.git" ]]; then
  say "Cloning $upstream_url → $dir"
  mkdir -p "$(dirname "$dir")"
  git clone "$upstream_url" "$dir"
fi
cd "$dir"
up=$(git remote -v | awk '/panel-assistant\/android(\.git)? \(fetch\)/ {print $1; exit}')
[[ -n "$up" ]] || { git remote add upstream "$upstream_url"; up=upstream; }
say "Fetching $up/main"
git fetch "$up" main

if git rev-parse --verify -q "$branch" >/dev/null; then
  git checkout -q "$branch"
else
  git checkout -q -b "$branch" "$up/main"
fi

if git apply --reverse --check "$patch" 2>/dev/null; then
  say "The patch is already applied"
elif grep -q "relay_gpio_control" app/src/main/assets/device-profiles/zx-smt156.yaml && git log --oneline "$up/main..HEAD" | grep -q .; then
  say "The branch already holds your commit — not applying again"
else
  say "Applying the patch onto $(git rev-parse --short "$up/main")"
  git apply --3way "$patch" || die "The patch does not apply cleanly to the current main. Resolve the conflicts
(git status shows them), or ask for an updated patch."
fi

# BundledProfileParityTest pins the profile bytes: keep the pin equal to the file in the tree.
sha=$(sha256sum app/src/main/assets/device-profiles/zx-smt156.yaml | cut -d' ' -f1)
sed -i -E "s/(\"zx-smt156.yaml\" to \")[0-9a-f]{64}\"/\1$sha\"/" \
  app/src/test/kotlin/io/panelassistant/android/device/profile/BundledProfileParityTest.kt
git add -A

# ------------------------------------------------------------------ build and tests
# Docker: the project's own toolchain image (tools/build/Dockerfile) plus the SDK packages the
# current build asks for (compileSdk 37), so they are not downloaded again on every run.
image=ha-paneld-build-smt156:latest
docker_image() {
  [[ -n "${image_ready:-}" ]] && return
  say "Toolchain image (first time: several GB, takes a while)"
  docker build -q -t ha-paneld-build:latest tools/build >/dev/null
  printf '%s\n' 'FROM ha-paneld-build:latest' \
    'RUN yes | sdkmanager --licenses >/dev/null && sdkmanager "platforms;android-37.0" "build-tools;36.0.0" "ndk;27.0.12077973" "cmake;3.22.1" >/dev/null' \
    | docker build -q -t "$image" - >/dev/null
  image_ready=1
}
gradle() {
  if ((local_build)); then ./gradlew "$@" --stacktrace; return; fi
  docker_image
  docker run --rm -v "$PWD":/work -v ha-paneld-gradle:/root/.gradle -w /work \
    -e OWNER="$(id -u):$(id -g)" "$image" \
    sh -c './gradlew "$@" --no-daemon --stacktrace; rc=$?; chown -R "$OWNER" /work/app/build /work/build /work/.gradle 2>/dev/null; exit $rc' \
    gradle "$@"
}
if ((full)); then
  say "Unit tests (all) and lint"
  gradle :app:testDebugUnitTest :app:lintDebug
else
  say "Unit tests: relays and profiles"
  gradle :app:testDebugUnitTest \
    --tests '*ZxSmt156RelayTest' --tests '*ElectronSmt97RelayTest' --tests '*RelayControllerTest' \
    --tests '*BundledProfileParityTest' --tests '*DeviceProfileCapabilityTest'
fi
say "Tests passed"

if ((apk)); then
  say "Debug APK"
  gradle :app:assembleDebug
  ls -l app/build/outputs/apk/debug/*.apk
  echo "Signed with a debug key: it cannot replace the released app without uninstalling it — see README."
fi

# ------------------------------------------------------------------ commit / pull request
if ((commit)); then
  git config user.name >/dev/null && git config user.email >/dev/null || die "Set your git identity first:
  git config --global user.name \"Your Name\"; git config --global user.email you@example.com"
  if git diff --cached --quiet; then
    say "Nothing new to commit"
  else
    say "Commit"
    git commit -q -F - <<'MSG'
ZX-SMT156: drive the two relays through /dev/gpio_control

The ZX-SMT156 uses the same vendor gpio_control ioctl as the Electron SMT97T,
with relay 1 (IN1) on GPIO 3 and relay 2 (IN2) on GPIO 2.

- GpioControlRelays keeps a list of reviewed boards; each mapping is honoured
  only on its own board (rk3566_t plus the zx-smt97- / zx-smt156- build string)
- ProfileValidator accepts the two reviewed mappings, still in shipped
  profiles only
- zx-smt156 profile 3.2.0 declares the two relays
- ZxSmt156RelayTest; ElectronSmt97RelayTest keeps its checks

Refs #236
MSG
    git log -1 --stat | head -20
  fi
fi
if ((pr)); then
  command -v gh >/dev/null || die "gh is needed: sudo pacman -S github-cli && gh auth login"
  gh auth status >/dev/null 2>&1 || die "Log in first: gh auth login"
  grep -q 'FILL:' "$here/PR.md" && die "Fill in the FILL: places in $here/PR.md (test results, build string) first."
  me=$(gh api user --jq .login)
  say "Fork and push as $me"
  gh repo fork panel-assistant/android --clone=false >/dev/null 2>&1 || true
  git remote get-url fork >/dev/null 2>&1 || git remote add fork "https://github.com/$me/android.git"
  git push -u fork "$branch"
  say "Pull request"
  gh pr create --repo panel-assistant/android --base main --head "$me:$branch" \
    --title "ZX-SMT156: drive the two relays through /dev/gpio_control" --body-file "$here/PR.md"
else
  cat <<EOF

Branch $branch is ready in $dir.
Look at the change:   git -C "$dir" diff --cached --stat   (or git show after --commit)
When the tests pass and you tested on the panel, fill in PR.md and run:
  $0 --dir "$dir" --pr
EOF
fi
