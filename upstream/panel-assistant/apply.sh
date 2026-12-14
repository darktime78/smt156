#!/usr/bin/env bash
# apply.sh — ZX-SMT156 changes for Panel Assistant, one pull request per step:
#
#   relays     01-relays   relays IN1/IN2 on /dev/gpio_control            (panel-assistant/android, #236)
#   inputs     02-inputs   IO-1/IO-2 dry-contact inputs as binary sensors  (panel-assistant/android)
#   ha-inputs  02-inputs   the "input" family in the HA catalogue          (panel-assistant/ha-integration)
#   ir         03-ir       IR remote keys, read from your panel over adb   (panel-assistant/android)
#   (RS485: 04-rs485/ISSUE.md is a proposal to discuss first; there is no code yet.)
#
# Each step is a branch on top of the previous one until that one is merged, then on top of main.
#
#   ./apply.sh [--step relays|inputs|ha-inputs|ir] [options]
#     --dir FOLDER     Android checkout (default ~/src/panel-assistant-android)
#     --ha-dir FOLDER  ha-integration checkout (default ~/src/panel-assistant-ha-integration)
#     --local          build with your own JDK 17 + Android SDK (setup-sdk.sh) instead of Docker
#     --full           all tests and lint, as CI runs them (default: the tests of this step)
#     --apk            also build the debug APK for a test on the panel (read README first)
#     --pressed N      ir: only the remote keys you press within N seconds (see 03-ir/ir-profile.sh)
#     --commit         commit with your own git identity
#     --pr             fork with gh, push the branch and open the pull request with the step's PR text
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
dir="$HOME/src/panel-assistant-android"
ha_dir="$HOME/src/panel-assistant-ha-integration"
step=relays
local_build=0 full=0 apk=0 commit=0 pr=0 pressed=""
while (($#)); do
  case "$1" in
    --step) step="$2"; shift ;;
    --dir) dir="$2"; shift ;;
    --ha-dir) ha_dir="$2"; shift ;;
    --local) local_build=1 ;;
    --full) full=1 ;;
    --apk) apk=1 ;;
    --pressed) pressed="$2"; shift ;;
    --commit) commit=1 ;;
    --pr) pr=1; commit=1 ;;
    -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option $1"; exit 2 ;;
  esac
  shift
done
say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
die() { printf '\033[31m%s\033[0m\n' "$*" >&2; exit 1; }

profile_path=app/src/main/assets/device-profiles/zx-smt156.yaml
pin_path=app/src/test/kotlin/io/panelassistant/android/device/profile/BundledProfileParityTest.kt
fixture_path=app/src/test/resources/panel-assistant-contract/android_producer_v1.json

# ------------------------------------------------------------------ steps
# Per step: branch, previous step's branch, a text that marks the step in zx-smt156.yaml, PR text,
# title, tests, commit message.
case "$step" in
  relays)
    repo=android branch=zx-smt156-gpio-relays prev="" prev_marker=""
    marker="relay_gpio_control:" patch="$here/01-relays/zx-smt156-gpio-control-relays.diff"
    pr_file="$here/01-relays/PR.md"
    title="ZX-SMT156: drive the two relays through /dev/gpio_control"
    tests=(ZxSmt156RelayTest ElectronSmt97RelayTest RelayControllerTest BundledProfileParityTest DeviceProfileCapabilityTest)
    message="$title

The ZX-SMT156 uses the same vendor gpio_control ioctl as the Electron SMT97T,
with relay 1 (IN1) on GPIO 3 and relay 2 (IN2) on GPIO 2.

- GpioControlRelays keeps a list of reviewed boards; each mapping is honoured
  only on its own board (rk3566_t plus the zx-smt97- / zx-smt156- build string)
- ProfileValidator accepts the two reviewed mappings, still in shipped
  profiles only
- zx-smt156 profile 3.2.0 declares the two relays
- ZxSmt156RelayTest; ElectronSmt97RelayTest keeps its checks

Refs #236" ;;
  inputs)
    repo=android branch=zx-smt156-io-inputs prev=zx-smt156-gpio-relays prev_marker="relay_gpio_control:"
    marker="input_gpio_control:" patch="$here/02-inputs/zx-smt156-io-inputs.diff"
    pr_file="$here/02-inputs/PR.md"
    title="ZX-SMT156: report the IO-1/IO-2 dry-contact inputs as binary sensors"
    tests=(ZxSmt156InputTest ZxSmt156RelayTest PanelAssistantChannelCatalogTest PanelAssistantTransportContractFixtureTest
      BundledProfileParityTest CapabilitySnapshotTest DeviceProfileCapabilityTest)
    message="$title

IO-1 and IO-2 are GPIO 0 and 1 on the same vendor gpio_control ioctl as the
relays. They are read, never driven.

- hardware.input_gpio_control: reviewed mappings in shipped profiles only,
  honoured only on the board whose build string names it
- RelayController reads the inputs, fail closed until both lines read
- PanelStateCore registers input<N> and samples the lines every 200 ms,
  reconciling a channel when its level changes
- channel family input: binary_sensor, not commandable
- zx-smt156 profile 3.3.0 declares the inputs
- ZxSmt156InputTest; catalogue and producer fixture cover the family

Refs #236" ;;
  ir)
    repo=android branch=zx-smt156-ir-keys prev=zx-smt156-io-inputs prev_marker="input_gpio_control:"
    marker="device_name: fdd70030.pwm" patch=""
    pr_file="$here/03-ir/PR.md"
    title="ZX-SMT156: IR remote keys as named Android inputs"
    tests=(ZxSmt156IrTest BundledProfileParityTest ShellyXlInputTest)
    message="$title

The IR receiver (fdd70030.pwm) delivers its keys as Android key events. The
profile now names them, so they reach the button event through the
accessibility key capture with no helper and no root.

- zx-smt156 profile: named fdd70030.pwm keys, driver input.android-keys
- ZxSmt156IrTest

Refs #236" ;;
  ha-inputs)
    repo=ha branch=zx-smt156-input-family prev="" prev_marker=""
    marker="" patch="$here/02-inputs/ha-integration-input-family.diff"
    pr_file="$here/02-inputs/PR-ha-integration.md"
    title="Catalogue: the input family (dry-contact inputs, binary sensors)"
    tests=()
    message="$title

Panel Assistant for Android describes dry-contact inputs as the numbered
family input<N> on the binary_sensor platform. Add the family to the
transport catalogue, name it in every language, and vendor the producer
fixture that describes it." ;;
  *) die "unknown step $step (relays, inputs, ha-inputs, ir)" ;;
esac

# ------------------------------------------------------------------ tools
command -v git >/dev/null || die "git is needed: sudo pacman -S git"
if [[ $repo == android ]]; then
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
fi

# ------------------------------------------------------------------ checkout
checkout() { # checkout <folder> <url> → cd there, sets $up
  local folder=$1 url=$2
  if [[ ! -d "$folder/.git" ]]; then
    say "Cloning $url → $folder"
    mkdir -p "$(dirname "$folder")"
    git clone "$url" "$folder"
  fi
  cd "$folder"
  up=$(git remote -v | awk -v u="${url#https://github.com/}" 'index($2, u) && /\(fetch\)/ {print $1; exit}')
  [[ -n "$up" ]] || { git remote add upstream "$url"; up=upstream; }
  say "Fetching $up/main"
  git fetch -q "$up" main
}
in_tree() { git show "$1:$profile_path" 2>/dev/null | grep -qF "$2"; }   # in_tree <rev> <text>

if [[ $repo == android ]]; then
  checkout "$dir" https://github.com/panel-assistant/android
  base="$up/main"
  if [[ -n "$prev" ]] && ! in_tree "$up/main" "$prev_marker"; then
    # The previous step is not merged yet: build on your branch of it, which must hold its commit.
    git rev-parse --verify -q "$prev" >/dev/null && in_tree "$prev" "$prev_marker" ||
      die "Step '$step' builds on '$prev', which is neither merged nor committed here.
Run the previous step with --commit first."
    base="$prev"
  fi
  if git rev-parse --verify -q "$branch" >/dev/null; then
    git checkout -q "$branch"
    if [[ -n "$prev" && "$base" == "$up/main" ]] && git rev-parse --verify -q "$prev" >/dev/null &&
       git merge-base --is-ancestor "$prev" "$branch" && ! git merge-base --is-ancestor "$up/main" "$branch"; then
      say "'$prev' is merged upstream: moving $branch onto $up/main"
      git rebase --onto "$up/main" "$prev" "$branch" || die "Rebase stopped on a conflict: resolve, git rebase --continue, run again."
    fi
  else
    git checkout -q -b "$branch" "$base"
  fi
  say "Branch $branch on $(git rev-parse --short "$base") ($base)"

  if grep -qF "$marker" "$profile_path"; then
    say "This step is already in the tree — not applying again"
  elif [[ -n "$patch" ]]; then
    say "Applying $(basename "$patch")"
    git apply --3way "$patch" || die "The patch does not apply cleanly here. Resolve the conflicts
(git status shows them), or ask for an updated patch."
  else
    say "Reading the IR keys from the panel"
    "$here/03-ir/ir-profile.sh" --dir "$dir" ${pressed:+--pressed "$pressed"}
  fi
  # BundledProfileParityTest pins the profile bytes: keep the pin equal to the file in the tree.
  sha=$(sha256sum "$profile_path" | cut -d' ' -f1)
  sed -i -E "s/(\"zx-smt156.yaml\" to \")[0-9a-f]{64}\"/\1$sha\"/" "$pin_path"
  git add -A
else
  command -v python3 >/dev/null || die "python3 is needed"
  android_main=$(mktemp); trap 'rm -f "$android_main"' EXIT
  # The producer fixture must come from merged Android code that describes input1.
  if [[ -d "$dir/.git" ]]; then
    (cd "$dir" && up_a=$(git remote -v | awk '/panel-assistant\/android(\.git)? \(fetch\)/ {print $1; exit}') &&
      git fetch -q "${up_a:-origin}" main && git show "${up_a:-origin}/main:$fixture_path") > "$android_main" 2>/dev/null || true
  fi
  checkout "$ha_dir" https://github.com/panel-assistant/ha-integration
  if git rev-parse --verify -q "$branch" >/dev/null; then git checkout -q "$branch"; else git checkout -q -b "$branch" "$up/main"; fi
  if grep -q '"family": "input"' custom_components/panel_assistant/panel_assistant_transport_v1.json; then
    say "The input family is already in the catalogue"
  else
    say "Applying $(basename "$patch")"
    git apply --3way "$patch" || die "The patch does not apply cleanly here; resolve (git status) or ask for an update."
  fi
  if grep -q '"channel": "input1"' "$android_main" 2>/dev/null; then
    say "Vendoring the Android producer fixture"
    cp "$android_main" tests/fixtures/android_producer_v1.json
    rev=$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["sourceRevision"])' tests/fixtures/android_producer_v1.json)
    sha=$(sha256sum tests/fixtures/android_producer_v1.json | cut -d' ' -f1)
    sed -i -E "s/^(_ANDROID_PRODUCER_REVISION = \")[0-9a-f]{40}\"/\1$rev\"/" tests/test_transport_contract.py
    python3 -I - tests/test_transport_contract.py "$sha" <<'PY'
import re, sys
path, sha = sys.argv[1], sys.argv[2]
s = open(path).read()
s2 = re.sub(r'(android_producer_v1\.json"\s*\)\.read_bytes\(\)\s*\)\.hexdigest\(\)\s*==\s*")[0-9a-f]{64}"', r"\g<1>" + sha + '"', s, count=1)
if s2 == s: sys.exit("could not find the producer fixture hash pin in " + path)
open(path, "w").write(s2)
PY
  else
    echo "note: Panel Assistant main does not describe input1 yet (the inputs pull request is not merged),"
    echo "      so the producer fixture stays as it is and test_the_catalogue_preserves_old_panel_channels…"
    echo "      fails until it is. Open this pull request after that merge and run this step again."
  fi
  git add -A
fi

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
if [[ $repo == android ]]; then
  if ((full)); then
    say "Unit tests (all) and lint"
    gradle :app:testDebugUnitTest :app:lintDebug
  else
    say "Unit tests of this step"
    args=(); for t in "${tests[@]}"; do args+=(--tests "*$t"); done
    gradle :app:testDebugUnitTest "${args[@]}"
  fi
  say "Tests passed"
  if ((apk)); then
    say "Debug APK"
    gradle :app:assembleDebug
    ls -l app/build/outputs/apk/debug/*.apk
    echo "Signed with a debug key: it cannot replace the released app without uninstalling it — see README."
  fi
else
  py=$(command -v python3.14 || command -v python3)
  "$py" -c 'import sys; sys.exit(sys.version_info < (3, 14, 2))' || die "ha-integration needs Python 3.14.2 or later ($("$py" -V))."
  if [[ ! -x .venv/bin/python ]]; then
    say "Test environment (.venv; first time takes a while)"
    "$py" -m venv .venv && .venv/bin/python -m pip install -q -e ".[test]"
  fi
  if ((full)); then
    say "ruff, mypy and all tests"
    .venv/bin/ruff check . && .venv/bin/ruff format --check . && .venv/bin/mypy custom_components/panel_assistant
    .venv/bin/python -m pytest -q -n auto --timeout=300
  else
    say "Contract tests"
    .venv/bin/python -m pytest -q tests/test_transport_contract.py
  fi
  say "Tests passed"
fi

# ------------------------------------------------------------------ commit / pull request
if ((commit)); then
  git config user.name >/dev/null && git config user.email >/dev/null || die "Set your git identity first:
  git config --global user.name \"Your Name\"; git config --global user.email you@example.com"
  if git diff --cached --quiet; then
    say "Nothing new to commit"
  else
    say "Commit"
    git commit -q -F - <<<"$message"
    git log -1 --stat | head -30
  fi
fi
if ((pr)); then
  [[ $repo == android && "$base" != "$up/main" ]] &&
    die "'$prev' is not merged upstream yet. Open this pull request after it is; run this step again then
(the branch moves onto main by itself)."
  [[ $repo == ha ]] && ! grep -q '"channel": "input1"' tests/fixtures/android_producer_v1.json &&
    die "The producer fixture does not describe input1 yet: open this pull request after the Android one is merged."
  grep -q 'FILL' "$pr_file" && die "Fill in the FILL places in $pr_file (test results, build string, links) first."
  command -v gh >/dev/null || die "gh is needed: sudo pacman -S github-cli && gh auth login"
  gh auth status >/dev/null 2>&1 || die "Log in first: gh auth login"
  name=$([[ $repo == ha ]] && echo ha-integration || echo android)
  me=$(gh api user --jq .login)
  say "Fork and push as $me"
  gh repo fork "panel-assistant/$name" --clone=false >/dev/null 2>&1 || true
  git remote get-url fork >/dev/null 2>&1 || git remote add fork "https://github.com/$me/$name.git"
  git push -u fork "$branch"
  say "Pull request"
  gh pr create --repo "panel-assistant/$name" --base main --head "$me:$branch" --title "$title" --body-file "$pr_file"
else
  cat <<EOF

Branch $branch is ready in $PWD.
Look at the change:   git -C "$PWD" diff --cached --stat   (git show after --commit)
When the tests pass and you tested on the panel, fill in $(basename "$(dirname "$pr_file")")/$(basename "$pr_file") and run:
  $0 --step $step --pr
EOF
fi
