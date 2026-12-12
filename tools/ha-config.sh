#!/usr/bin/env bash
# ha-config.sh - download and restore a Home Assistant OS configuration over SSH,
#                including add-on configs (Asterisk etc.), WITHOUT passwords.
#
# On HAOS you need: the "Terminal & SSH" add-on with your public key in authorized_keys.
# Locally you need: bash, ssh, tar, base64 (Linux, macOS, WSL or Git Bash on Windows).
#
#   ./ha-config.sh --setup                          one-time: create an SSH key
#   ./ha-config.sh 192.168.1.50                     download config + add-ons
#   ./ha-config.sh -a asterisk 192.168.1.50         download config + only Asterisk
#   ./ha-config.sh --restore ha-config-XXXX 192.168.1.50    upload changes back
#   ./ha-config.sh --undo 192.168.1.50              undo the last restore
#
# Passwords, tokens and keys are replaced with REDACTED on the server, before anything
# is sent. On restore, the server puts the real values back in place of REDACTED, so
# secrets never travel in either direction.

set -euo pipefail

KEY="${HOME}/.ssh/haos_ed25519"
USER_NAME="root"
PORT=22
OUT=""
REMOTE_DIR="auto"
HOST=""
MODE="pull"
RESTORE_SRC=""
WITH_ADDONS=1
FILTER=""
DRY=0
DO_OPTS=0
RESTART=0
ASSUME_YES=0

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo ">> $*"; }

usage() {
  cat <<EOF
Download:   $0 [options] <ip>
Restore:    $0 --restore <folder|archive.tar.gz> [restore options] [options] <ip>
Undo:       $0 --undo <ip>          (puts back the files from before the last restore)
Setup:      $0 --setup

Options:
  -a REGEX  only add-ons whose name or slug matches, e.g.  -a asterisk  or  -a 'asterisk|mosquitto'
  -A        no add-ons, only the Home Assistant config
  -u USER   SSH username        (default: root)
  -p PORT   SSH port            (default: 22)
  -k FILE   private key         (default: ~/.ssh/haos_ed25519)
  -o DIR    download folder     (default: ./ha-config-<date>)
  -d DIR    config folder on HAOS (default: auto-detect)

Restore options:
  -n        dry run: only show what would change
  -O        also restore add-on settings (the add-on "Configuration" tab)
  -R        restart Home Assistant and/or the changed add-ons afterwards
  -y        do not ask for confirmation
EOF
}

setup() {
  mkdir -p "$(dirname "$KEY")"
  if [[ ! -f "$KEY" ]]; then
    info "Creating SSH key $KEY (no passphrase)"
    ssh-keygen -t ed25519 -N "" -C "ha-config" -f "$KEY" >/dev/null
  else
    info "SSH key already exists: $KEY"
  fi
  cat <<EOF

Add this key to Home Assistant:
  1. Settings -> Add-ons -> Terminal & SSH -> Configuration
  2. Under "authorized_keys", add this line:

$(cat "$KEY.pub")

  3. Under "Network", set the port to 22 (or another port, then use -p).
  4. Save, and restart the add-on.

Then run:  $0 <ip-address-of-home-assistant>
EOF
}

# =====================================================================================
# The part below runs ON THE HOME ASSISTANT SERVER (inside the SSH add-on, POSIX sh).
# =====================================================================================
remote_script() {
cat <<'REMOTE'
MODE="$1"; CFG="$2"; WITH_ADDONS="$3"; FILTER="$4"; DRY="$5"; DO_OPTS="$6"; RESTART="$7"
[ "$FILTER" = "-" ] && FILTER=""
set -f                                   # no globbing: patterns are passed to tar as-is
TAB=$(printf '\t')
log()  { echo "   $*" >&2; }
fail() { echo "ERROR: $*" >&2; exit 1; }

# Never downloaded, never overwritten
EXCL="--exclude=secrets.yaml --exclude=.storage --exclude=.cloud --exclude=.ssh
 --exclude=*.pem --exclude=*.key --exclude=*.p12 --exclude=*.pfx --exclude=ip_bans.yaml
 --exclude=*.db --exclude=*.db-shm --exclude=*.db-wal --exclude=*.sqlite* --exclude=*.log --exclude=*.log.*
 --exclude=backups --exclude=*.tar --exclude=*.tar.gz --exclude=deps --exclude=tts --exclude=__pycache__
 --exclude=.git --exclude=node_modules --exclude=.cache --exclude=.ha-config-restore
 --exclude=*.wav --exclude=*.gsm --exclude=*.ulaw --exclude=*.alaw --exclude=*.mp3 --exclude=*.mp4 --exclude=*.mkv"

protected() {
  _ifs=$IFS; IFS=/
  for part in $1; do
    case "$part" in
      secrets.yaml|.storage|.cloud|.ssh|*.pem|*.key|*.p12|*.pfx|ip_bans.yaml|*.db|*.db-shm|*.db-wal|\
      *.sqlite*|*.log|*.log.*|backups|*.tar|*.tar.gz|deps|tts|__pycache__|.git|node_modules|.cache|\
      .ha-config-restore) IFS=$_ifs; return 0 ;;
    esac
  done
  IFS=$_ifs; return 1
}

is_text() {
  case "$1" in
    *.conf|*.ini|*.cfg|*.yaml|*.yml|*.json|*.env|*/.env|*.toml|*.properties|*.xml|*.txt|*.sh) return 0 ;;
  esac
  return 1
}

# Line-for-line redaction: every input line gives exactly one output line.
# Count of redacted values goes to stderr.
AWK_REDACT='
function ind(s) { match(s, /^[ \t]*/); return RLENGTH }
function sens(k) {
  return k ~ /pass(word|wd|phrase)?$|_pass(word|wd)?(_|$)|secret|token|api_?key|apikey|network_key|private_?key|credential|md5_cred|psk$|^pin$|_pin$/
}
BEGIN { blk = -1; n = 0 }
{
  line = $0
  if (blk >= 0) {
    if (line ~ /^[ \t]*$/) { print; next }
    if (ind(line) > blk) { match(line, /^[ \t]*(-[ \t]+)?/); print substr(line, 1, RLENGTH) "REDACTED"; n++; next }
    blk = -1
  }
  if (line ~ /!secret/) { print; next }
  if (vm == 1 && match(line, /^[ \t]*[0-9]+[ \t]*=>[ \t]*/)) {
    pre = substr(line, 1, RLENGTH); rest = substr(line, RLENGTH + 1)
    sub(/^[^,]*/, "REDACTED", rest); print pre rest; n++; next
  }
  if (match(line, /^[ \t]*(-[ \t]+)?"?[-A-Za-z0-9_.]+"?[ \t]*(=>|[:=])[ \t]*/)) {
    pre = substr(line, 1, RLENGTH); rest = substr(line, RLENGTH + 1)
    key = tolower(pre); gsub(/[^-a-z0-9_.]/, "", key); sub(/^-+/, "", key)
    if (sens(key)) {
      if (rest ~ /^[ \t]*$/ || rest ~ /^[|>]/) { print; blk = ind(line); next }
      if (rest ~ /^[\[{]/ && rest !~ /[\]}][ \t]*,?[ \t]*$/) { print; blk = ind(line); next }
      tail = ""; if (rest ~ /,[ \t]*$/) tail = ","
      if (rest ~ /^"/) print pre "\"REDACTED\"" tail; else print pre "REDACTED" tail
      n++; next
    }
  }
  print
}
END { print n > "/dev/stderr" }'

redact() {   # $1 = file -> redacted text on stdout, count on stderr
  case "$1" in *voicemail.conf) _vm=1 ;; *) _vm=0 ;; esac
  awk -v vm="$_vm" "$AWK_REDACT" "$1"
}

# Apply a "diff -U0 redacted edited" to the real file. Because redaction is
# line-for-line, line numbers match, so untouched REDACTED lines keep their real value.
AWK_APPLY='
FNR == NR {
  if ($0 ~ /^@@ /) {
    h++; split($2, m, ","); start[h] = substr(m[1], 2) + 0
    cnt[h] = (m[2] == "") ? 1 : m[2] + 0; nadd[h] = 0; next
  }
  if (h == 0) next
  if (substr($0, 1, 1) == "+") { nadd[h]++; addl[h, nadd[h]] = substr($0, 2) }
  next
}
{ lines[FNR] = $0; total = FNR }
END {
  cur = 1
  for (i = 1; i <= h; i++) {
    upto = (cnt[i] == 0) ? start[i] : start[i] - 1
    while (cur <= upto) { print lines[cur]; cur++ }
    for (k = 1; k <= nadd[i]; k++) print addl[i, k]
    cur += cnt[i]
  }
  while (cur <= total) { print lines[cur]; cur++ }
}'

JQ_REDACT='
def sensitive: test("pass(word|wd|phrase)?$|_pass(word|wd)?(_|$)|secret|token|api_?key|apikey|network_key|private_?key|credential|md5_cred|authorized_keys|psk$|^pin$|_pin$"; "i");
def red: if type == "object" then
           with_entries(if (.key | sensitive) and (.value | type) != "boolean" and .value != null and .value != ""
                        then .value = "REDACTED" else .value |= red end)
         elif type == "array" then map(red) else . end;
(.data.options // {}) | red'

JQ_MERGE='
def m($c; $n):
  if $n == "REDACTED" then $c
  elif ($n | type) == "object" and ($c | type) == "object" then
    reduce ($n | keys_unsorted[]) as $k ({}; .[$k] = m($c[$k]; $n[$k]))
  elif ($n | type) == "array" and ($c | type) == "array" and ($n | length) == ($c | length) then
    [range(0; $n | length) as $i | m($c[$i]; $n[$i])]
  else $n end;
m($c; $n[0])'

# ---------- environment ----------
if [ -z "${SUPERVISOR_TOKEN:-}" ] && [ -r /run/s6/container_environment/SUPERVISOR_TOKEN ]; then
  SUPERVISOR_TOKEN=$(cat /run/s6/container_environment/SUPERVISOR_TOKEN); export SUPERVISOR_TOKEN
fi
if [ "$CFG" = auto ]; then
  CFG=""
  for d in /homeassistant /config; do
    if [ -f "$d/configuration.yaml" ]; then CFG=$d; break; fi
  done
  [ -n "$CFG" ] || fail "configuration.yaml not found on the server (use -d)"
fi
AC=""
for d in /addon_configs /app_configs; do
  if [ -d "$d" ]; then AC=$d; break; fi
done
if [ -d /share ]; then BK_ROOT=/share/ha-config-restore; else BK_ROOT="$CFG/.ha-config-restore"; fi

want() { [ -z "$FILTER" ] || printf '%s\n' "$1" | grep -Eiq -- "$FILTER"; }

addon_cmd() {   # finds the working add-on CLI command; sets BASE and LIST
  BASE=""; LIST=""
  command -v ha >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || return 1
  for c in "apps" "apps list" "addons" "addons list"; do
    out=$(ha $c --raw-json 2>/dev/null) || continue
    if printf '%s' "$out" | jq -e '.result == "ok" and ((.data.addons // .data.apps) != null)' >/dev/null 2>&1; then
      BASE=${c%% *}; LIST=$out; return 0
    fi
  done
  return 1
}

addon_options() { ha $BASE info "$1" --raw-json 2>/dev/null | jq -c '.data.options // empty' 2>/dev/null; }

set_addon_options() {   # $1 slug, $2 json
  printf '{"options":%s}' "$2" | curl -sSf -X POST -H "Authorization: Bearer $SUPERVISOR_TOKEN" \
    -H "Content-Type: application/json" --data @- "http://supervisor/addons/$1/options" >/dev/null
}

# =====================================================================================
pull() {
  ST=$(mktemp -d /tmp/hapull.XXXXXX) || fail "mktemp failed"
  trap 'rm -rf "$ST"' EXIT

  log "Home Assistant config: $CFG"
  mkdir -p "$ST/homeassistant"
  tar -cf - -C "$CFG" $EXCL . | tar -xf - -C "$ST/homeassistant" || fail "copying $CFG failed"
  if [ -f "$CFG/secrets.yaml" ]; then
    sed -e '/^[[:space:]]/d' -e '/^#/d' -e '/^$/d' -e 's/^\([^:]*\):.*/\1: REDACTED/' \
      "$CFG/secrets.yaml" > "$ST/secrets.example.yaml"
  fi

  if [ "$WITH_ADDONS" = 1 ]; then
    if [ -n "$AC" ]; then
      for slug in $(ls "$AC"); do
        [ -d "$AC/$slug" ] || continue
        want "$slug" || continue
        log "Add-on files:    $slug"
        mkdir -p "$ST/addon_configs/$slug"
        tar -cf - -C "$AC/$slug" $EXCL . | tar -xf - -C "$ST/addon_configs/$slug"
      done
    else
      log "No add-on config folder on the server - skipping add-on files"
    fi
    if addon_cmd; then
      mkdir -p "$ST/addon_options"
      printf '%s' "$LIST" | jq -r '(.data.addons // .data.apps)[] | [.slug, .name, (.version // ""), (.state // "")] | @tsv' \
        > "$ST/addons.tsv"
      while IFS="$TAB" read -r slug name ver state; do
        [ -n "$slug" ] || continue
        want "$slug" || want "$name" || continue
        ha $BASE info "$slug" --raw-json 2>/dev/null | jq "$JQ_REDACT" > "$ST/addon_options/$slug.json" 2>/dev/null
        if [ -s "$ST/addon_options/$slug.json" ]; then log "Add-on settings: $name ($slug)"
        else rm -f "$ST/addon_options/$slug.json"; fi
      done < "$ST/addons.tsv"
    else
      log "Could not read add-on settings (ha CLI not available) - add-on files only"
    fi
  fi

  log "Removing passwords, tokens and keys ..."
  : > "$ST/REDACTED.txt"
  find "$ST/homeassistant" "$ST/addon_configs" -type f 2>/dev/null > "$ST/.files"
  while IFS= read -r f; do
    is_text "$f" || continue
    if n=$(redact "$f" 2>&1 >"$f.tmp"); then
      cat "$f.tmp" > "$f" && rm -f "$f.tmp"          # keeps the file mode (e.g. +x on scripts)
      if [ "${n:-0}" -gt 0 ] 2>/dev/null; then echo "${f#$ST/}: $n value(s) redacted" >> "$ST/REDACTED.txt"; fi
    else
      rm -f "$f" "$f.tmp"; log "Left out ${f#$ST/} (could not redact it safely)"
    fi
  done < "$ST/.files"
  rm -f "$ST/.files"
  [ -s "$ST/REDACTED.txt" ] || rm -f "$ST/REDACTED.txt"

  tar -czf - -C "$ST" .
}

# =====================================================================================
push() {
  IN=$(mktemp -d /tmp/hapush.XXXXXX) || fail "mktemp failed"
  WK=$(mktemp -d /tmp/hawork.XXXXXX) || fail "mktemp failed"
  trap 'rm -rf "$IN" "$WK"' EXIT
  tar -xzf - -C "$IN" || fail "could not unpack the upload"

  PLAN="$WK/plan"; SKIP="$WK/skipped"; : > "$PLAN"; : > "$SKIP"; mkdir -p "$WK/files"
  find "$IN/homeassistant" "$IN/addon_configs" -type f 2>/dev/null | sort > "$WK/list"

  while IFS= read -r src; do
    rel=${src#$IN/}
    case "$rel" in
      homeassistant/*)
        sub=${rel#homeassistant/}; dst="$CFG/$sub"; scope=core ;;
      addon_configs/*)
        sub=${rel#addon_configs/}; slug=${sub%%/*}
        want "$slug" || continue
        if [ -z "$AC" ]; then echo "$rel: no add-on config folder on the server" >> "$SKIP"; continue; fi
        dst="$AC/$sub"; scope="addon:$slug" ;;
      *) continue ;;
    esac
    if protected "$sub"; then echo "$rel: protected file, never uploaded" >> "$SKIP"; continue; fi
    case "$sub" in
      */asterisk/default/*|asterisk/default/*)
        echo "$rel: Asterisk rewrites default/ on every restart - put changes in custom/" >> "$SKIP"; continue ;;
    esac

    cand="$WK/files/$rel"; mkdir -p "$(dirname "$cand")"
    if [ ! -f "$dst" ]; then
      if grep -q REDACTED "$src" 2>/dev/null; then
        echo "$rel: new file contains REDACTED - write the real value (or use !secret)" >> "$SKIP"; continue
      fi
      cp "$src" "$cand"; act=new
    elif cmp -s "$src" "$dst"; then
      continue
    elif is_text "$dst"; then
      if ! redact "$dst" > "$WK/r" 2>/dev/null; then echo "$rel: could not read server file" >> "$SKIP"; continue; fi
      cmp -s "$src" "$WK/r" && continue                # only difference is the redaction
      diff -U0 "$WK/r" "$src" > "$WK/p"
      if grep '^+' "$WK/p" | grep -v '^+++' | grep -q REDACTED; then
        echo "$rel: a changed or added line contains REDACTED - write the real value there" >> "$SKIP"; continue
      fi
      awk "$AWK_APPLY" "$WK/p" "$dst" > "$cand" || { echo "$rel: merge failed" >> "$SKIP"; continue; }
      if [ "$(grep -c REDACTED "$cand")" -gt "$(grep -c REDACTED "$dst")" ]; then
        echo "$rel: merge check failed (REDACTED would be written)" >> "$SKIP"; continue
      fi
      cmp -s "$cand" "$dst" && continue
      act=update
    else
      cp "$src" "$cand"; act=update
    fi
    printf '%s\t%s\t%s\t%s\n' "$act" "$dst" "$cand" "$scope" >> "$PLAN"
    if [ "$DRY" = 1 ]; then
      log ""
      log "[$act] $dst"
      if [ "$act" = update ] && is_text "$dst"; then
        diff -U1 "$WK/r" "$src" | tail -n +3 | sed 's/^/        /' >&2
      fi
    fi
  done < "$WK/list"

  # ----- add-on settings -----
  OPTPLAN="$WK/optplan"; : > "$OPTPLAN"
  if [ "$DO_OPTS" = 1 ] && [ -d "$IN/addon_options" ]; then
    if addon_cmd; then
      for f in $(ls "$IN/addon_options"); do
        slug=${f%.json}; want "$slug" || continue
        cur=$(addon_options "$slug")
        if [ -z "$cur" ]; then echo "addon_options/$f: add-on not installed or not readable" >> "$SKIP"; continue; fi
        if ! merged=$(jq -nc --argjson c "$cur" --slurpfile n "$IN/addon_options/$f" "$JQ_MERGE" 2>/dev/null); then
          echo "addon_options/$f: not valid JSON" >> "$SKIP"; continue
        fi
        if ! printf '%s' "$merged" | jq -e '[.. | select(. == "REDACTED")] | length == 0' >/dev/null; then
          echo "addon_options/$f: REDACTED in a new or reordered list item - write the real value" >> "$SKIP"; continue
        fi
        jq -ne --argjson a "$cur" --argjson b "$merged" '$a == $b' >/dev/null && continue
        printf '%s\n' "$slug" >> "$OPTPLAN"
        printf '%s' "$cur"    > "$WK/opt.cur.$slug"
        printf '%s' "$merged" > "$WK/opt.new.$slug"
        if [ "$DRY" = 1 ]; then
          log ""; log "[settings] add-on $slug"
          jq -rn --argjson a "$cur" --argjson b "$merged" --argjson red "$(printf '%s' "$cur" | jq -c '{data:{options:.}}' | jq -c "$JQ_REDACT")" \
            '$b | keys_unsorted[] as $k | select($a[$k] != $b[$k]) | "        \($k): \(if $red[$k] == "REDACTED" then "(changed secret)" else ($b[$k] | tojson) end)"' >&2 || true
        fi
      done
    else
      echo "add-on settings: ha CLI not available - skipped" >> "$SKIP"
    fi
  fi

  if [ -s "$SKIP" ]; then
    log ""; log "Skipped (not changed on the server):"
    sed 's/^/     - /' "$SKIP" >&2
  fi
  if [ ! -s "$PLAN" ] && [ ! -s "$OPTPLAN" ]; then
    log ""; log "Nothing to restore - the server already matches."; return 3
  fi
  NF=$(wc -l < "$PLAN" | tr -d ' '); NO=$(wc -l < "$OPTPLAN" | tr -d ' ')
  log ""; log "Changes: $NF file(s), $NO add-on setting(s)"
  [ "$DRY" = 1 ] && return 0

  # ----- backup -----
  BKD="$BK_ROOT/before-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$BKD" || fail "could not create backup folder $BKD - nothing changed"
  : > "$BKD/.new-files"
  while IFS="$TAB" read -r act dst cand scope; do
    if [ "$act" = new ]; then echo "$dst" >> "$BKD/.new-files"
    else mkdir -p "$BKD$(dirname "$dst")" && cp -p "$dst" "$BKD$dst" || fail "backup of $dst failed - nothing changed"; fi
  done < "$PLAN"
  if [ -s "$OPTPLAN" ]; then
    mkdir -p "$BKD/.options"
    while read -r slug; do cp "$WK/opt.cur.$slug" "$BKD/.options/$slug.json"; done < "$OPTPLAN"
  fi
  log "Backup of current files: $BKD"

  # ----- write files -----
  while IFS="$TAB" read -r act dst cand scope; do
    mkdir -p "$(dirname "$dst")"
    if [ "$act" = new ]; then cp "$cand" "$dst"; else cat "$cand" > "$dst"; fi
    log "$act: $dst"
  done < "$PLAN"

  # ----- check Home Assistant config, roll back on failure -----
  if grep -q "${TAB}core\$" "$PLAN"; then
    if command -v ha >/dev/null 2>&1; then
      log "Checking Home Assistant configuration ..."
      if ! ha core check > "$WK/check" 2>&1; then
        sed 's/^/     /' "$WK/check" >&2
        log "Configuration check FAILED - putting the old files back"
        restore_backup "$BKD" files
        mv "$BKD" "$BKD.rolled-back"
        fail "restore rolled back, nothing changed"
      fi
      log "Configuration check OK"
    else
      log "WARNING: ha CLI not available - configuration not checked"
    fi
  fi

  # ----- add-on settings -----
  : > "$WK/optdone"
  while read -r slug; do
    if set_addon_options "$slug" "$(cat "$WK/opt.new.$slug")"; then
      log "settings: $slug updated"; echo "$slug" >> "$WK/optdone"
    else
      log "settings: $slug REJECTED by the Supervisor (old settings kept)"
    fi
  done < "$OPTPLAN"

  # ----- restarts -----
  { grep "${TAB}addon:" "$PLAN" | sed "s/.*${TAB}addon://"; cat "$WK/optdone"; } | sort -u > "$WK/addons_changed"
  CORE=0; grep -q "${TAB}core\$" "$PLAN" && CORE=1
  if [ "$RESTART" = 1 ]; then
    while read -r slug; do
      [ -n "$slug" ] || continue
      if [ -z "$BASE" ]; then addon_cmd || true; fi
      log "Restarting add-on $slug ..."; ha ${BASE:-addons} restart "$slug" >/dev/null 2>&1 || log "  restart of $slug failed"
    done < "$WK/addons_changed"
    if [ "$CORE" = 1 ]; then log "Restarting Home Assistant ..."; ha core restart >/dev/null 2>&1 || log "  restart failed"; fi
  else
    if [ "$CORE" = 1 ] || [ -s "$WK/addons_changed" ]; then
      log ""; log "Restart needed for the changes to take effect:"
      [ "$CORE" = 1 ] && log "   - Home Assistant (or reload the changed parts in Developer tools -> YAML)"
      while read -r slug; do [ -n "$slug" ] && log "   - add-on $slug"; done < "$WK/addons_changed"
      log "   (or run again with -R)"
    fi
  fi
  log ""; log "Restore done. To undo:  ha-config.sh --undo <ip>"
}

restore_backup() {   # $1 backup folder, $2 = files|all
  B="$1"
  find "$B" -type f ! -name .new-files ! -path "$B/.options/*" | while IFS= read -r f; do
    dst=${f#$B}; cat "$f" > "$dst" && log "restored: $dst"
  done
  while IFS= read -r dst; do [ -n "$dst" ] && rm -f "$dst" && log "removed new file: $dst"; done < "$B/.new-files"
  if [ "$2" = all ] && [ -d "$B/.options" ] && addon_cmd; then
    for f in $(ls "$B/.options"); do
      slug=${f%.json}
      set_addon_options "$slug" "$(cat "$B/.options/$f")" && log "restored settings: $slug"
    done
  fi
}

undo() {
  [ -d "$BK_ROOT" ] || fail "no restore backups found in $BK_ROOT"
  LAST=$(ls "$BK_ROOT" 2>/dev/null | grep '^before-[0-9-]*$' | sort | tail -n 1)
  [ -n "$LAST" ] || fail "no restore to undo"
  LAST="$BK_ROOT/$LAST"
  log "Undoing restore: $LAST"
  if [ "$DRY" = 1 ]; then
    find "$LAST" -type f ! -name .new-files ! -path "$LAST/.options/*" | sed "s#^$LAST#   would restore: #" >&2
    sed 's/^/   would remove: /' "$LAST/.new-files" >&2
    return 0
  fi
  SLUGS=$( { [ -n "$AC" ] && find "$LAST" -type f | sed -n "s#^$LAST$AC/\([^/]*\)/.*#\1#p"
             [ -n "$AC" ] && sed -n "s#^$AC/\([^/]*\)/.*#\1#p" "$LAST/.new-files"
             [ -d "$LAST/.options" ] && ls "$LAST/.options" | sed 's/\.json$//'; } | sort -u)
  restore_backup "$LAST" all
  mv "$LAST" "$LAST.undone"
  if [ "$RESTART" = 1 ] && command -v ha >/dev/null 2>&1; then
    [ -n "$BASE" ] || addon_cmd || true
    for slug in $SLUGS; do log "Restarting add-on $slug ..."; ha ${BASE:-addons} restart "$slug" >/dev/null 2>&1 || true; done
    log "Restarting Home Assistant ..."; ha core restart >/dev/null 2>&1 || true
    log "Undo done."
  else
    log "Undo done. Restart Home Assistant${SLUGS:+ and add-on(s): $SLUGS} to apply (or run again with -R)."
  fi
}

case "$MODE" in
  pull) pull ;;
  push) push ;;
  undo) undo ;;
  *) fail "unknown mode $MODE" ;;
esac
REMOTE
}

# =====================================================================================
# Local side
# =====================================================================================
while [[ $# -gt 0 ]]; do
  case "$1" in
    --setup)   setup; exit 0 ;;
    --restore) MODE=push; RESTORE_SRC="${2:-}"; [[ -n "$RESTORE_SRC" ]] || die "--restore needs a folder"; shift ;;
    --undo)    MODE=undo ;;
    -h|--help) usage; exit 0 ;;
    -a) FILTER="${2:-}"; shift ;;
    -A) WITH_ADDONS=0 ;;
    -u) USER_NAME="${2:-}"; shift ;;
    -p) PORT="${2:-}"; shift ;;
    -k) KEY="${2:-}"; shift ;;
    -o) OUT="${2:-}"; shift ;;
    -d) REMOTE_DIR="${2:-}"; shift ;;
    -n|--dry-run) DRY=1 ;;
    -O) DO_OPTS=1 ;;
    -R) RESTART=1 ;;
    -y) ASSUME_YES=1 ;;
    -*) usage; die "unknown option $1" ;;
    *)  HOST="$1" ;;
  esac
  shift
done

[[ "$FILTER" =~ ^[A-Za-z0-9_|.-]*$ ]]   || die "-a only allows letters, digits and _ | . -"
[[ "$REMOTE_DIR" =~ ^[A-Za-z0-9_/.-]+$ ]] || die "-d must be a plain path"
[[ "$PORT" =~ ^[0-9]+$ ]]               || die "-p must be a number"
if [[ -z "$HOST" ]]; then
  read -rp "Home Assistant IP address or hostname: " HOST
  [[ -n "$HOST" ]] || die "No address given."
fi
[[ -f "$KEY" ]] || die "No SSH key at $KEY. Run:  $0 --setup"

SSH_OPTS=(-i "$KEY" -p "$PORT" -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10)
TARGET="${USER_NAME}@${HOST}"
B64=$(remote_script | base64 | tr -d '\n')
[[ $WITH_ADDONS == 1 ]] || FILTER=""

run_remote() {   # $1 mode, $2 dry ; stdin is passed to the server
  ssh "${SSH_OPTS[@]}" "$TARGET" \
    "f=\$(mktemp /tmp/hacfg.XXXXXX) && printf %s '$B64' | base64 -d > \"\$f\" && sh \"\$f\" $1 '$REMOTE_DIR' $WITH_ADDONS '${FILTER:--}' $2 $DO_OPTS $RESTART; rc=\$?; rm -f \"\$f\"; exit \$rc"
}

info "Connecting to $TARGET:$PORT ..."
ssh "${SSH_OPTS[@]}" "$TARGET" true 2>/dev/null || die "Cannot log in to $TARGET on port $PORT.
  Check: the IP address, that the SSH add-on is running, that its port is $PORT,
  and that your key ($KEY.pub) is in its authorized_keys. Run '$0 --setup' for help."

confirm() {
  [[ $ASSUME_YES == 1 ]] && return 0
  read -rp "$1 [y/N] " a
  [[ "$a" == [yYjJ]* ]]
}

# ------------------------------- download ----------------------------------------
if [[ $MODE == pull ]]; then
  [[ -n "$OUT" ]] || OUT="./ha-config-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$OUT"
  info "Downloading to $OUT ..."
  run_remote pull 0 < /dev/null | tar -xzf - -C "$OUT"

  [[ -f "$OUT/REDACTED.txt" ]] && info "Redacted on the server: $(awk -F': ' '{s+=$2} END {print s+0}' "$OUT/REDACTED.txt") value(s) in $(wc -l < "$OUT/REDACTED.txt" | tr -d ' ') file(s) (list: REDACTED.txt)"
  [[ -f "$OUT/addons.tsv" ]] && info "Add-ons installed: $(cut -f2 "$OUT/addons.tsv" | paste -sd, - | sed 's/,/, /g')"

  LEFT=$(grep -rniE '(password|passwd|token|api_?key|secret)[^:=]*[:=][[:space:]]*[^[:space:]]' \
           --include='*.yaml' --include='*.yml' --include='*.conf' --include='*.json' "$OUT" 2>/dev/null \
         | grep -v -e '!secret' -e 'REDACTED' -e 'secrets.example.yaml' || true)
  if [[ -n "$LEFT" ]]; then
    echo; echo "CHECK: these lines might still contain secrets - look before sharing:"
    echo "$LEFT" | head -n 30 | sed 's/^/   /'; echo
  fi

  ARCHIVE="${OUT%/}.tar.gz"
  COPYFILE_DISABLE=1 tar -czf "$ARCHIVE" -C "$(dirname "$OUT")" "$(basename "$OUT")"
  info "Done: $(find "$OUT" -type f | wc -l | tr -d ' ') files in $OUT"
  info "Archive to share: $ARCHIVE"
  info "After editing, upload changes with:  $0 --restore $OUT $HOST"
  exit 0
fi

# ------------------------------- undo ---------------------------------------------
if [[ $MODE == undo ]]; then
  run_remote undo 1 < /dev/null
  [[ $DRY == 1 ]] && exit 0
  confirm "Undo the last restore on $HOST?" || { info "Cancelled."; exit 0; }
  run_remote undo 0 < /dev/null
  exit 0
fi

# ------------------------------- restore ------------------------------------------
SRC="$RESTORE_SRC"
TMPX=""
if [[ -f "$SRC" ]]; then                       # an archive: unpack it first
  TMPX=$(mktemp -d); trap 'rm -rf "$TMPX"' EXIT
  tar -xzf "$SRC" -C "$TMPX"
  SRC=$(dirname "$(find "$TMPX" -maxdepth 3 -type d \( -name homeassistant -o -name addon_configs \) | head -n 1)")
fi
[[ -d "$SRC" ]] || die "$RESTORE_SRC is not a folder or archive"
PARTS=()
for p in homeassistant addon_configs addon_options; do [[ -d "$SRC/$p" ]] && PARTS+=("$p"); done
[[ ${#PARTS[@]} -gt 0 ]] || die "$SRC has no homeassistant/ or addon_configs/ folder (use a folder made by this script)"
[[ $DO_OPTS == 1 || ! -d "$SRC/addon_options" ]] || info "Add-on settings are not restored unless you add -O"

upload() { COPYFILE_DISABLE=1 tar -czf - -C "$SRC" --exclude=.DS_Store --exclude='._*' "${PARTS[@]}" | run_remote push "$1"; }

info "Comparing $SRC with $HOST ..."
rc=0; upload 1 || rc=$?
[[ $rc == 3 ]] && exit 0
[[ $rc == 0 ]] || die "comparison failed on the server"
[[ $DRY == 1 ]] && exit 0
echo
confirm "Apply these changes to $HOST? (current files are backed up on the server first)" || { info "Cancelled."; exit 0; }
rc=0; upload 0 || rc=$?
[[ $rc == 0 || $rc == 3 ]] || exit "$rc"
