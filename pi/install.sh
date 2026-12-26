#!/bin/sh
# PingKit Agent for Raspberry Pi and Debian or Ubuntu: install, update or remove (headless
# agent plan, 6.3).
#
#   curl -fsSL https://pingkit.app/agent/install.sh | sudo sh
#   curl -fsSL https://pingkit.app/agent/install.sh | sudo sh -s -- --claim-code ABCD2345
#   sudo sh install.sh --update | --uninstall [--purge] | --help
#   sudo sh install.sh --enable-auto-update | --disable-auto-update
#
# PingKit Agent watches your own network from a machine that stays on and tells PingKit on your
# iPhone when the internet goes down (about three minutes), when a new device joins, and,
# if you turn it on, when a device goes offline (up to 45 minutes at the default sweep).
# It needs 64-bit Raspberry Pi OS on a Raspberry Pi 4 or 5, or Debian 12 or 13 or Ubuntu
# 22.04 or 24.04 on x86_64, with systemd.
#
# What this script does, in order, and nothing else:
#   1. refuses anything but 64-bit Linux on arm64 or x86_64 with systemd, and refuses to run
#      unless root
#   2. downloads the release tarball for this architecture (at most 64 MB) and checks its
#      SHA-256 against the value pinned below BEFORE unpacking or running anything; a
#      mismatch stops with nothing installed
#   3. creates the system user and group pingkit-agent (no shell, no home)
#   4. installs /usr/local/lib/pingkit-agent/ (the binary and its data), the link
#      /usr/local/bin/pingkit-agent, and the systemd unit from the tarball; a version already
#      there is kept beside it as /usr/local/lib/pingkit-agent.prev
#   5. creates /var/lib/pingkit-agent (0700, owned by pingkit-agent): the agent's only writable path
#   6. lets that group, and only that group, open ICMP datagram sockets
#      (/etc/sysctl.d/60-pingkit-agent.conf), unless ping is already allowed for it
#   7. writes /etc/pingkit-agent/env (0640) with the claim code, if you give one
#   8. enables and starts pingkit-agent.service, waits up to 120 seconds for the agent's own
#      /livez to answer on this machine, and prints the status page address. When it does
#      not answer and a previous version was kept, that version is put back and started
#      again, and the new one is not installed again automatically (a local rollback: nothing
#      older is ever downloaded)
#
# Automatic updates are off unless you ask for them. --enable-auto-update adds a daily
# systemd timer that runs as root, because the agent cannot write its own binary. What it runs,
# in order, and nothing else: the install script already on this machine; timedatectl, to ask
# whether the clock is synchronised; curl or wget for latest.json and its signature;
# `pingkit-agent update-verify`, which checks that signature against the keys compiled into the
# installed binary before a byte of the file is read; and, only for a newer version, the
# download, size and SHA-256 checks above, then tar, cp, rm, mv, ln, chmod, chown and systemctl
# for steps 4, 5 and 8. No downloaded script runs. The agent itself stays unprivileged. What the
# check saw is kept in /var/lib/pingkit-agent-update/state.json (root's, readable by the agent
# for its diagnostics page, never writable by it).
#
# The release process pins PINGKIT_VERSION, PINGKIT_SHA256_ARM64 and PINGKIT_SHA256_AMD64 in
# the copy served from pingkit.app and attached to each release; this repository copy holds
# placeholders and refuses to install.
set -eu

PINGKIT_VERSION="1.1.0"
PINGKIT_SHA256_ARM64="7c8c9551303b2ef5ef9d2b2c333da87a58bff47f7f63a3ed0a9a2a76e597c0d3"
PINGKIT_SHA256_AMD64="fc4f4bc768c7d71ce54296d3d2a3bb493113301a2beb5c7dcae325ccfddb41f4"
PINGKIT_RELEASE_BASE="https://github.com/pingkit/agent/releases/download"
PINGKIT_MANIFEST_URL="https://pingkit.app/agent/latest.json"

# Paths; PINGKIT_ROOT is for the script's own tests only (an empty root in production).
ROOT="${PINGKIT_ROOT:-}"
# LIB_DIR is a link to the version in use, one folder of VERSIONS_DIR, and PREV_LINK a link to the
# one before it; each link changes in a single rename, so LIB_DIR always names a whole version.
LIB_DIR="$ROOT/usr/local/lib/pingkit-agent"
VERSIONS_DIR="$ROOT/usr/local/lib/pingkit-agent.d"
PREV_LINK="$ROOT/usr/local/lib/pingkit-agent.prev"
BIN_LINK="$ROOT/usr/local/bin/pingkit-agent"
UNIT_FILE="$ROOT/etc/systemd/system/pingkit-agent.service"
UPDATE_SERVICE="$ROOT/etc/systemd/system/pingkit-agent-update.service"
UPDATE_TIMER="$ROOT/etc/systemd/system/pingkit-agent-update.timer"
ENV_DIR="$ROOT/etc/pingkit-agent"
ENV_FILE="$ENV_DIR/env"
STATE_DIR="$ROOT/var/lib/pingkit-agent"
# The agent's store, and the copy a new version makes before it changes the store's format.
STORE_FILE="$STATE_DIR/pingkit-agent.sqlite"
UPGRADE_COPY="$STATE_DIR/backup/before-upgrade.db"
AFTER_UPGRADE="$STORE_FILE.after-upgrade"
SYSCTL_FILE="$ROOT/etc/sysctl.d/60-pingkit-agent.conf"
# The updater's own record: root 0755, the file 0644. The update unit may write here and
# nowhere else under /var/lib but the agent's directory; the agent may only read it.
UPDATE_STATE_DIR="$ROOT/var/lib/pingkit-agent-update"
UPDATE_STATE_FILE="$UPDATE_STATE_DIR/state.json"
# Written before a new version is switched in and removed once it is judged, so a run stopped in
# between (a power cut) is finished by the next one.
PENDING_FILE="$UPDATE_STATE_DIR/pending"
SERVICE_USER="pingkit-agent"
STATUS_PORT=7474
# The most bytes a release tarball may be (the signed manifest's own limit, UpdateManifest).
ARTIFACT_LIMIT=67108864
# The most bytes of latest.json and of its signature (UpdateManifest.sizeLimit).
MANIFEST_LIMIT=4096
# How long a started version has to answer /livez before it is rolled back.
LIVEZ_SECONDS=120
# How many versions the skip list keeps, newest last.
SKIP_LIMIT=16

# Set by check_platform: arm64 or amd64, as a release names its tarballs.
ARCH=""
# Whether /livez answered from the version running before the swap: 1 when it did, so /livez
# alone judges the new one; 0 when it did not (or nothing ran), so systemd's view decides.
LIVEZ_USABLE=0
RESTART_OK=0
BASE_RESTARTS=""

say() { printf '%s\n' "$*"; }
fail() { printf 'PingKit Agent: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
PingKit Agent for 64-bit Raspberry Pi OS on a Pi 4 or 5, or Debian or Ubuntu on x86_64

  install.sh [--claim-code CODE]     install and start the agent
  install.sh --update                install the version this script pins, keep settings
  install.sh --uninstall [--purge]   remove it; --purge also deletes its state and user
  install.sh --enable-auto-update    add a daily check that installs signed updates (runs as root)
  install.sh --disable-auto-update   remove that check
  install.sh --help

CODE is the 8-character code your iPhone shows under Agents > Add an Agent. Without it,
type the code on the status page (http://<this machine>:7474/) instead.

A version that does not answer within 120 seconds of its start is replaced by the one
before it, which this script keeps in /usr/local/lib/pingkit-agent.prev.
USAGE
}

# ---- Seams: each one is a function so the tests can replace it ----------------------
pk_uname_m() { uname -m; }
pk_userland_arch() { if command -v dpkg >/dev/null 2>&1; then dpkg --print-architecture; else echo unknown; fi; }
pk_is_root() { [ "$(id -u)" = 0 ]; }
pk_has_systemd() { [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; }
# URL DEST MAX_BYTES: HTTPS only, redirects included, with timeouts, and never more than MAX_BYTES
# kept: the cap is enforced on the bytes as they arrive, because curl's --max-filesize needs a
# Content-Length (Debian 12's curl 7.88 ignores it without one) and wget has no cap. A download
# that goes past the cap, or that the tool calls failed, returns non-zero.
pk_fetch() {
  rm -f "$2" "$2.status"
  if command -v curl >/dev/null 2>&1; then
    { rc=0; curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --connect-timeout 30 --max-time 900 \
        --max-filesize "$3" -o - "$1" || rc=$?; echo "$rc" > "$2.status"; } | head -c "$(( $3 + 1 ))" > "$2"
  elif command -v wget >/dev/null 2>&1; then
    { rc=0; wget -q --https-only -T 30 -t 2 -O - "$1" || rc=$?; echo "$rc" > "$2.status"; } \
      | head -c "$(( $3 + 1 ))" > "$2"
  else
    fail "needs curl or wget to download the release"
  fi
  rc="$(cat "$2.status" 2>/dev/null || echo 1)"
  rm -f "$2.status"
  if [ "$(wc -c < "$2" | tr -d ' ')" -gt "$3" ]; then
    printf 'PingKit Agent: %s sent more than %s bytes; stopped reading it\n' "$1" "$3" >&2
    return 1
  fi
  [ "$rc" = 0 ]
}
pk_sha256() { # FILE -> hex
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}
pk_size() { wc -c < "$1" | tr -d ' '; } # FILE -> bytes
pk_sys() { "$@"; }           # every command that changes the system goes through here
pk_ping_range() { cat /proc/sys/net/ipv4/ping_group_range 2>/dev/null || echo "1 0"; }
pk_group_id() { getent group "$SERVICE_USER" | cut -d: -f3; }
pk_has_group() { getent group "$SERVICE_USER" >/dev/null 2>&1; }
pk_has_user() { getent passwd "$SERVICE_USER" >/dev/null 2>&1; }
pk_tty_read() { # prompt into the variable REPLY_CODE, from the terminal even under curl | sh
  REPLY_CODE=""
  if [ -r /dev/tty ] && [ -t 2 ]; then
    printf '%s' "$1" >&2
    read -r REPLY_CODE </dev/tty || REPLY_CODE=""
  fi
}
pk_address() { hostname -I 2>/dev/null | cut -d' ' -f1; }
pk_verify_manifest() { "$LIB_DIR/pingkit-agent" update-verify "$@"; } # exit 0 newer, 3 nothing to install
pk_clock_synced() { [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = yes ]; }
pk_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }
pk_epoch() { date +%s; }
pk_sleep() { sleep "$1"; }
pk_sync() { sync; }           # before every rename, so a power cut finds the old name or the whole new file
# Renames the link SRC over the link DEST in one step, never into the folder DEST names: GNU mv -T
# (Raspberry Pi OS, Debian, Ubuntu); BSD mv -h only so the tests run on a Mac.
pk_rename_link() {
  if mv --version >/dev/null 2>&1; then mv -T "$1" "$2"; else mv -h "$1" "$2"; fi
}
pk_unit_state() { systemctl is-active pingkit-agent.service 2>/dev/null || true; }
pk_unit_restarts() { systemctl show -p NRestarts --value pingkit-agent.service 2>/dev/null || true; }
# When systemd last started the agent's process; it changes only when a new one starts.
pk_unit_started() { systemctl show -p ExecMainStartTimestampMonotonic --value pingkit-agent.service 2>/dev/null || true; }
pk_livez() { # URL: 0 when the agent answers 200
  if command -v curl >/dev/null 2>&1; then
    curl -fsS -o /dev/null --max-time 5 "$1" 2>/dev/null
  elif command -v wget >/dev/null 2>&1; then
    wget -q -O /dev/null -T 5 "$1" 2>/dev/null
  else
    return 1
  fi
}

# ---- Checks -----------------------------------------------------------------------
check_platform() {
  machine="$(pk_uname_m)"
  case "$machine" in
    aarch64|arm64) ARCH=arm64 ;;
    x86_64|amd64) ARCH=amd64 ;;
    armv7l|armv6l|armhf)
      fail "PingKit Agent needs 64-bit Raspberry Pi OS. This system runs a 32-bit OS ($machine). Install Raspberry Pi OS (64-bit) on a Raspberry Pi 4 or 5, then run this again." ;;
    *)
      fail "PingKit Agent installs on 64-bit Raspberry Pi OS on a Raspberry Pi 4 or 5, or on Debian or Ubuntu on x86_64; this system is $machine. On other Linux hosts, use the Docker image (https://pingkit.app/agent/)." ;;
  esac
  userland="$(pk_userland_arch)"
  case "$userland" in
    "$ARCH"|unknown) ;;
    *)
      if [ "$ARCH" = arm64 ]; then
        fail "PingKit Agent needs 64-bit Raspberry Pi OS. This Pi runs a 64-bit kernel with a 32-bit system ($userland). Install Raspberry Pi OS (64-bit), then run this again."
      fi
      fail "PingKit Agent needs a 64-bit system. This machine runs a 64-bit kernel with a $userland system. Install the amd64 edition of Debian or Ubuntu, or use the Docker image (https://pingkit.app/agent/)." ;;
  esac
  pk_has_systemd || fail "needs systemd (Raspberry Pi OS, Debian and Ubuntu have it); this system does not run it"
}

# CODE -> normalised code on stdout, or nothing when it is not a claim code.
normalise_code() {
  code="$(printf '%s' "$1" | tr 'a-z' 'A-Z' | tr -d ' -')"
  case "$code" in
    *[!0-9ABCDEFGHJKMNPQRSTVWXYZ]*|"") return 1 ;;
  esac
  [ "${#code}" -eq 8 ] || return 1
  printf '%s' "$code"
}

# The pin for this machine's architecture. A copy pinned for the other architecture only says
# so, rather than calling itself damaged.
pinned_sum() {
  case "$ARCH" in
    amd64) pin="$PINGKIT_SHA256_AMD64" ;;
    *) pin="$PINGKIT_SHA256_ARM64" ;;
  esac
  if [ "$pin" = unpinned ] && { [ "$PINGKIT_SHA256_ARM64" != unpinned ] || [ "$PINGKIT_SHA256_AMD64" != unpinned ]; }; then
    fail "PingKit Agent $PINGKIT_VERSION has no $ARCH build pinned in this script, so it installs nothing here. Use the Docker image (https://pingkit.app/agent/)."
  fi
  case "$pin" in
    *[!0-9a-f]*|"") fail "this copy of the script has no pinned checksum, so it installs nothing. Use the copy from https://pingkit.app/agent/install.sh or from a release on github.com/pingkit/agent." ;;
  esac
  [ "${#pin}" -eq 64 ] || fail "the pinned checksum is not a SHA-256; this copy of the script is damaged"
  printf '%s' "$pin"
}

# ---- What a value may be, before this script stores or uses it ------------------------
# Each takes the text and answers 0 only for the shape named; nothing else is ever written to
# the state file or passed on.
# Numbers and version parts carry no leading zero, so one value has one spelling (the state file
# is compared byte for byte with the line rebuilt from it).
is_number() { case "$1" in ""|*[!0-9]*|0?*) return 1 ;; esac; [ "${#1}" -le 10 ]; }
is_key_id() { case "$1" in *[!0-9a-f]*) return 1 ;; esac; [ "${#1}" -eq 16 ]; }
is_sha256() { case "$1" in *[!0-9a-f]*) return 1 ;; esac; [ "${#1}" -eq 64 ]; }
is_version() { # x.y.z, each part 1 to 6 digits, no leading zero
  case "$1" in *[!0-9.]*|.*|*.|*..*|"") return 1 ;; esac
  case "$1" in 0[0-9]*|*.0[0-9]*) return 1 ;; esac
  [ "${#1}" -le 20 ] && [ "$(printf '%s' "$1" | tr -cd . | wc -c | tr -d ' ')" -eq 2 ]
}
is_stamp() {
  case "$1" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) return 0 ;;
  esac
  return 1
}
is_result() { case "$1" in ok|current|installing|refused|rolled_back|unanswered|download_failed|clock_unsynced) return 0 ;; esac; return 1; }
# KIND(id|version) LIST: empty, or items of KIND joined by single commas. The characters are checked
# before the list is split, and it is split on commas alone with globbing off, in a subshell, so
# no blank, newline or pattern in it can become a second item or a file name.
is_list() {
  [ -n "$2" ] || return 0
  case "$1:$2" in
    id:*[!0-9a-f,]*|version:*[!0-9.,]*|*:,*|*,|*,,*) return 1 ;;
  esac
  (
    set -f
    IFS=,
    for item in $2; do
      case "$1" in
        id) is_key_id "$item" || exit 1 ;;
        *) is_version "$item" || exit 1 ;;
      esac
    done
  )
}

# ---- The updater's state file ------------------------------------------------------
# One line of JSON this script writes and reads back. It is written only from values the
# checks above passed and from fixed words, so it needs no escaping; it is read by rebuilding
# that line from what it holds and refusing it unless the two match byte for byte.
ST_SEQ=0
ST_REVOKED=""
ST_SKIPPED=""
ST_CHECKED=""
ST_RESULT=""
ST_INSTALLED=""
TRACK_STATE=0

json_list() { [ -z "$1" ] || printf '"%s"' "$(printf '%s' "$1" | sed 's/,/","/g')"; }
json_stamp() { if [ -n "$1" ]; then printf '"%s"' "$1"; else printf 'null'; fi; }
state_json() { # the line for the ST_ values
  printf '{"highest_sequence":%s,"revoked":[%s],"skipped_versions":[%s],"last_check_at":%s,"last_result":"%s","installed_at":%s}\n' \
    "$ST_SEQ" "$(json_list "$ST_REVOKED")" "$(json_list "$ST_SKIPPED")" "$(json_stamp "$ST_CHECKED")" \
    "$ST_RESULT" "$(json_stamp "$ST_INSTALLED")"
}
# The value of one field of the line, or nothing; lists come back comma-separated.
state_field() { # TEXT NAME
  case "$2" in
    revoked|skipped_versions) printf '%s' "$1" | sed -n "s/^.*\"$2\":\[\([^]]*\)\].*\$/\1/p" | tr -d '"' ;;
    *) printf '%s' "$1" | sed -n "s/^.*\"$2\":\"\{0,1\}\([^\",}]*\)\"\{0,1\}[,}].*\$/\1/p" ;;
  esac
}

# Reads the state into the ST_ values: the defaults when there is none. A file that is not what this
# script writes (nothing is guessed from a damaged one: it holds the sequence and the revocations
# that stop a replayed manifest) stops the timer with nothing changed; a run by hand (MODE manual)
# sets it aside as state.json.damaged, says so, and starts the record again, so a file cut short
# by a power cut never blocks a reinstall.
state_read() { # MODE(auto|manual)
  [ ! -L "$UPDATE_STATE_DIR" ] || fail "$UPDATE_STATE_DIR is a link; refusing to read or write through it"
  [ -e "$UPDATE_STATE_FILE" ] || [ -L "$UPDATE_STATE_FILE" ] || return 0
  if state_check; then return 0; fi
  if [ "$1" = auto ]; then
    fail "$UPDATE_STATE_FILE is not a state file this script wrote; nothing was changed. Run sudo sh /usr/local/lib/pingkit-agent/install.sh --update by hand to set it aside and start the update record again"
  fi
  mv -f "$UPDATE_STATE_FILE" "$UPDATE_STATE_FILE.damaged"
  ST_SEQ=0; ST_REVOKED=""; ST_SKIPPED=""; ST_CHECKED=""; ST_RESULT=""; ST_INSTALLED=""
  say "$UPDATE_STATE_FILE was not a state file this script wrote (cut short or changed); it is kept as state.json.damaged and the update record starts again. The highest manifest sequence and the revoked keys it held are taken again from the next latest.json that verifies." >&2
}

# 0 when the state file is one this script wrote, with its values in the ST_ variables.
state_check() {
  { [ -f "$UPDATE_STATE_FILE" ] && [ ! -L "$UPDATE_STATE_FILE" ]; } || return 1
  [ "$(pk_size "$UPDATE_STATE_FILE")" -le 4096 ] || return 1
  [ "$(wc -l < "$UPDATE_STATE_FILE" | tr -d ' ')" -le 1 ] || return 1
  text="$(cat "$UPDATE_STATE_FILE")"
  ST_SEQ="$(state_field "$text" highest_sequence)"
  ST_REVOKED="$(state_field "$text" revoked)"
  ST_SKIPPED="$(state_field "$text" skipped_versions)"
  ST_CHECKED="$(state_field "$text" last_check_at)"
  ST_RESULT="$(state_field "$text" last_result)"
  ST_INSTALLED="$(state_field "$text" installed_at)"
  [ "$ST_CHECKED" != null ] || ST_CHECKED=""
  [ "$ST_INSTALLED" != null ] || ST_INSTALLED=""
  state_valid && [ "$(state_json)" = "$text" ]
}

state_valid() {
  is_number "$ST_SEQ" && is_list id "$ST_REVOKED" && is_list version "$ST_SKIPPED" && is_result "$ST_RESULT" \
    && { [ -z "$ST_CHECKED" ] || is_stamp "$ST_CHECKED"; } && { [ -z "$ST_INSTALLED" ] || is_stamp "$ST_INSTALLED"; }
}

# The updater's folder, made root 0755; refused when it is a link.
state_dir() {
  [ ! -L "$UPDATE_STATE_DIR" ] || { say "PingKit Agent: $UPDATE_STATE_DIR is a link; refusing to write through it" >&2; return 1; }
  mkdir -p "$UPDATE_STATE_DIR" && chmod 0755 "$UPDATE_STATE_DIR"
}

# Writes the state with RESULT: a temporary file in the same folder, synced, then renamed over the
# old one. Returns non-zero, having said why, when it could not (every step is checked here, not
# left to set -e, because callers that must report a failure call it inside a condition).
state_write() { # RESULT
  ST_RESULT="$1"
  ST_CHECKED="$(pk_now)"
  [ "$1" != ok ] || ST_INSTALLED="$ST_CHECKED"
  state_valid || { say "PingKit Agent: refusing to write an update state that does not check out ($1)" >&2; return 1; }
  state_dir || return 1
  tmp="$UPDATE_STATE_DIR/.state.json.$$"
  if rm -f "$tmp" && state_json > "$tmp" && chmod 0644 "$tmp" && pk_sync && mv -f "$tmp" "$UPDATE_STATE_FILE"; then
    return 0
  fi
  rm -f "$tmp"
  say "PingKit Agent: could not write $UPDATE_STATE_FILE" >&2
  return 1
}

# Stops with MESSAGE, and, on the timer's path, records RESULT first.
update_fail() { # RESULT MESSAGE
  if [ "$TRACK_STATE" = 1 ]; then state_write "$1" || true; fi
  fail "$2"
}

# ---- The pending marker -------------------------------------------------------------
# Three lines: the version being switched in, its folder, and how its start is judged.
P_VERSION=""
P_SLOT=""
P_LIVEZ=""
write_pending() { # SLOT
  state_dir || fail "could not prepare $UPDATE_STATE_DIR; nothing was changed"
  tmp="$PENDING_FILE.tmp.$$"
  if rm -f "$tmp" && printf 'version=%s\nslot=%s\nlivez=%s\n' "$PINGKIT_VERSION" "$1" "$LIVEZ_USABLE" > "$tmp" \
    && chmod 0644 "$tmp" && pk_sync && mv -f "$tmp" "$PENDING_FILE"; then
    return 0
  fi
  rm -f "$tmp"
  fail "could not write $PENDING_FILE; the version in use was not changed"
}
pending_check() {
  { [ -f "$PENDING_FILE" ] && [ ! -L "$PENDING_FILE" ] && [ "$(pk_size "$PENDING_FILE")" -le 256 ]; } || return 1
  P_VERSION="$(sed -n 's/^version=//p' "$PENDING_FILE" | head -n 1)"
  P_SLOT="$(sed -n 's/^slot=//p' "$PENDING_FILE" | head -n 1)"
  P_LIVEZ="$(sed -n 's/^livez=//p' "$PENDING_FILE" | head -n 1)"
  { is_version "$P_VERSION" && is_slot "$P_SLOT"; } || return 1
  case "$P_LIVEZ" in 0|1) ;; *) return 1 ;; esac
  [ "$(printf 'version=%s\nslot=%s\nlivez=%s' "$P_VERSION" "$P_SLOT" "$P_LIVEZ")" = "$(cat "$PENDING_FILE")" ]
}

# Finishes an update a previous run switched in and never judged: 0 when there was one (it is
# judged now, and a version that does not start is rolled back as it would have been), 1 when
# there was nothing to finish. A marker this script did not write stops the timer and is
# removed by a run by hand. Callers use its result, which turns set -e off in here and in all it
# calls, so every step that matters is checked by name, and the marker outlives any that failed.
settle_pending() { # MODE(auto|manual)
  [ -e "$PENDING_FILE" ] || [ -L "$PENDING_FILE" ] || return 1
  if ! pending_check; then
    [ "$1" = manual ] || fail "$PENDING_FILE is not a marker this script wrote; nothing was changed. Run sudo sh /usr/local/lib/pingkit-agent/install.sh --update by hand to clear it"
    rm -f "$PENDING_FILE"
    say "$PENDING_FILE was not a marker this script wrote; it is removed." >&2
    return 1
  fi
  if [ "$(slot_of "$LIB_DIR")" != "$P_SLOT" ]; then
    # Not switched in, or switched back by a run that stopped before the unit or the restart. Its
    # folder still there means the restart may be owed (roll_back collects it only after that).
    if [ -f "$LIB_DIR/pingkit-agent.service" ] && { [ -d "$VERSIONS_DIR/$P_SLOT" ] \
      || ! cmp -s "$LIB_DIR/pingkit-agent.service" "$UNIT_FILE"; }; then
      link_unit_and_state || fail "the unit of the version in use could not be put back; the next run tries again"
      start_service || fail "systemd did not take the unit of the version in use; the next run tries again"
      # By hand the run goes on: installing a version that starts may be the way out.
      [ "$RESTART_OK" = 1 ] || [ "$1" = manual ] || fail "the version in use could not be restarted; the next run tries again"
    fi
    say "An earlier update to $P_VERSION stopped before it was switched in or after it was put back; nothing of it is in use, and it is removed."
    rm -f "$PENDING_FILE"
    gc_slots
    return 1
  fi
  say "An earlier update to $P_VERSION did not finish: it was switched in but never checked. Checking it now."
  pinned="$PINGKIT_VERSION"
  PINGKIT_VERSION="$P_VERSION"
  LIVEZ_USABLE="$P_LIVEZ"
  # The run may have stopped between the switch and the unit.
  link_unit_and_state || fail "the unit of version $P_VERSION could not be put in place; the next run tries again"
  start_and_settle update
  PINGKIT_VERSION="$pinned"
  return 0
}

# The skip list with VERSION added at its end (once), keeping the newest SKIP_LIMIT.
skip_add() { # VERSION
  list="$(printf '%s' "$ST_SKIPPED" | tr ',' '\n' | grep -vxF "$1" | grep -v '^$' || true)"
  ST_SKIPPED="$(printf '%s\n%s\n' "$list" "$1" | grep -v '^$' | tail -n "$SKIP_LIMIT" | paste -sd, -)"
}
skip_remove() { # VERSION
  ST_SKIPPED="$(printf '%s' "$ST_SKIPPED" | tr ',' '\n' | grep -vxF "$1" | grep -v '^$' | paste -sd, - || true)"
}

# Download into WORK and verify; prints the unpacked folder. Nothing outside WORK changes.
fetch_and_verify() { # [SIZE, the bytes the signed manifest names]
  expected="$(pinned_sum)"
  name="pingkit-agent-$PINGKIT_VERSION-linux-$ARCH"
  url="$PINGKIT_RELEASE_BASE/v$PINGKIT_VERSION/$name.tar.gz"
  say "Downloading PingKit Agent $PINGKIT_VERSION ($ARCH)" >&2
  pk_fetch "$url" "$WORK/$name.tar.gz" "$ARTIFACT_LIMIT" >&2 || update_fail download_failed "could not download $url"
  size="$(pk_size "$WORK/$name.tar.gz")"
  [ "$size" -le "$ARTIFACT_LIMIT" ] || update_fail download_failed "the download is $size bytes, over the $ARTIFACT_LIMIT-byte limit. Refusing to install it; nothing was changed."
  if [ -n "${1:-}" ] && [ "$size" != "$1" ]; then
    update_fail download_failed "the download is $size bytes, not the $1 the signed latest.json names. Refusing to install it; nothing was changed."
  fi
  actual="$(pk_sha256 "$WORK/$name.tar.gz")"
  if [ "$actual" != "$expected" ]; then
    update_fail refused "the download's SHA-256 is $actual, not the pinned $expected. Refusing to install it; nothing was changed. Try again, and report it at https://github.com/pingkit/agent/issues if it repeats."
  fi
  say "Checksum verified ($expected)" >&2
  # Owners and modes come from this script, never the tarball (root's tar keeps both by default).
  tar --no-same-owner --no-same-permissions -xzf "$WORK/$name.tar.gz" -C "$WORK" || update_fail refused "the verified tarball did not unpack"
  dir="$WORK/$name"
  [ -x "$dir/pingkit-agent" ] && [ -x "$dir/swift-backtrace" ] && [ -d "$dir/PingKitCore_PingKitCore.resources" ] \
    && [ -f "$dir/pingkit-agent.service" ] \
    && [ -f "$dir/install.sh" ] && [ -f "$dir/pingkit-agent-update.service" ] && [ -f "$dir/pingkit-agent-update.timer" ] \
    || update_fail refused "the tarball is missing a file it should carry; nothing was installed"
  grep -qxF "version=$PINGKIT_VERSION" "$dir/BUILD-INFO" || update_fail refused "the tarball's BUILD-INFO does not name $PINGKIT_VERSION"
  printf '%s' "$dir"
}

# ---- Steps ------------------------------------------------------------------------
create_user() {
  if ! pk_has_group; then
    pk_sys groupadd --system "$SERVICE_USER"
  fi
  if ! pk_has_user; then
    pk_sys useradd --system --gid "$SERVICE_USER" --no-create-home --home-dir /nonexistent \
      --shell /usr/sbin/nologin "$SERVICE_USER"
  fi
}

# ---- Version folders and the links that name them ----------------------------------
is_slot() { case "$1" in ""|.*|*[!0-9a-z.-]*) return 1 ;; esac; [ "${#1}" -le 40 ]; }
# The folder LINK names, when it is a link this script made (pingkit-agent.d/SLOT), else nothing.
slot_of() { # LINK
  [ -L "$1" ] || return 0
  target="$(readlink "$1")"
  case "$target" in
    pingkit-agent.d/*) if is_slot "${target#pingkit-agent.d/}"; then printf '%s' "${target#pingkit-agent.d/}"; fi ;;
  esac
  return 0
}
# LINK names pingkit-agent.d/SLOT after one rename; until then it names what it did. Returns 0 only
# when LINK was read back and names SLOT, having said so otherwise: like every function from here
# to link_unit_and_state that a rollback uses, it runs inside conditions, where set -e is off.
point_link() { # LINK SLOT
  if is_slot "$2" && rm -f "$1.tmp.$$" && ln -s "pingkit-agent.d/$2" "$1.tmp.$$" && pk_rename_link "$1.tmp.$$" "$1" \
    && [ "$(slot_of "$1")" = "$2" ]; then
    return 0
  fi
  rm -f "$1.tmp.$$"
  say "PingKit Agent: could not point $1 at pingkit-agent.d/$2" >&2
  return 1
}
# The switch itself: the version in use becomes SLOT.
flip_to() { point_link "$LIB_DIR" "$1"; }
# A folder name for a new version that nothing uses yet.
new_slot() {
  n=$$
  while [ -e "$VERSIONS_DIR/$PINGKIT_VERSION-$n" ] || [ -L "$VERSIONS_DIR/$PINGKIT_VERSION-$n" ]; do n=$((n + 1)); done
  printf '%s' "$PINGKIT_VERSION-$n"
}
# Copies SRC to DEST through a synced temporary file and a rename, mode 0644.
copy_file() { # SRC DEST
  if rm -f "$2.tmp.$$" && cp "$1" "$2.tmp.$$" && chmod 0644 "$2.tmp.$$" && pk_sync && mv -f "$2.tmp.$$" "$2"; then
    return 0
  fi
  rm -f "$2.tmp.$$"
  say "PingKit Agent: could not write $2" >&2
  return 1
}

# Removes every version folder neither LIB_DIR nor PREV_LINK names, and stray temporary links.
# Nothing at all when LIB_DIR names no folder: the only working copy is never deleted.
gc_slots() {
  current="$(slot_of "$LIB_DIR")"
  { [ -n "$current" ] && [ -d "$VERSIONS_DIR/$current" ]; } || return 0
  previous="$(slot_of "$PREV_LINK")"
  for entry in "$VERSIONS_DIR"/* "$VERSIONS_DIR"/.[!.]*; do
    { [ -e "$entry" ] || [ -L "$entry" ]; } || continue
    name="${entry##*/}"
    [ "$name" = "$current" ] || [ "$name" = "$previous" ] || rm -rf "${entry:?}"
  done
  for entry in "$LIB_DIR".tmp.* "$PREV_LINK".tmp.*; do
    [ ! -L "$entry" ] || rm -f "$entry"
  done
}

# An install from before the version folders (agent 1.0.x: LIB_DIR a plain folder) is moved
# into one and linked; a link this script did not make is refused.
adopt_layout() {
  mkdir -p "$VERSIONS_DIR"
  chmod 0755 "$VERSIONS_DIR"
  if [ -L "$LIB_DIR" ]; then
    { [ -n "$(slot_of "$LIB_DIR")" ] && [ -d "$LIB_DIR" ]; } \
      || fail "$LIB_DIR is a link this script did not make, or names nothing; nothing was changed"
  elif [ -d "$LIB_DIR" ]; then
    old="$(sed -n 's/^version=//p' "$LIB_DIR/BUILD-INFO" 2>/dev/null | head -n 1)"
    is_version "$old" || old=unknown
    slot="$old-adopted"
    rm -rf "${VERSIONS_DIR:?}/${slot:?}"
    pk_sync
    # The one moment LIB_DIR is absent, once per machine, between these two renames.
    mv "$LIB_DIR" "$VERSIONS_DIR/$slot"
    if ! flip_to "$slot"; then
      if [ ! -L "$LIB_DIR" ]; then mv "$VERSIONS_DIR/$slot" "$LIB_DIR"; fi
      fail "could not link the installed version into $VERSIONS_DIR; it is back where it was"
    fi
  fi
  # Older plain folders beside it are copies, never the one in use.
  if [ -d "$PREV_LINK" ] && [ ! -L "$PREV_LINK" ]; then rm -rf "${PREV_LINK:?}"; fi
  rm -rf "${LIB_DIR:?}.new" "${LIB_DIR:?}.failed"
}

# Lays DIR out as a new version folder, points PREV_LINK at the version in use (with the unit it
# ran under), writes the pending marker, and switches LIB_DIR to the new folder in one rename.
# Nothing is started here.
install_files() { # DIR
  mkdir -p "$(dirname "$LIB_DIR")" "$(dirname "$BIN_LINK")" "$(dirname "$UNIT_FILE")"
  adopt_layout
  gc_slots
  slot="$(new_slot)"
  new="$VERSIONS_DIR/$slot"
  mkdir "$new"
  cp "$1/pingkit-agent" "$1/swift-backtrace" "$1/BUILD-INFO" "$1/install.sh" "$1/pingkit-agent-update.service" \
    "$1/pingkit-agent-update.timer" "$1/pingkit-agent.service" "$new/"
  cp -R "$1/PingKitCore_PingKitCore.resources" "$new/"
  chmod 0755 "$new" "$new/pingkit-agent" "$new/swift-backtrace"
  chmod 0644 "$new/install.sh" "$new/pingkit-agent-update.service" "$new/pingkit-agent-update.timer" \
    "$new/pingkit-agent.service" "$new/BUILD-INFO"
  chmod -R u=rwX,go=rX "$new/PingKitCore_PingKitCore.resources"
  current="$(slot_of "$LIB_DIR")"
  if [ -n "$current" ]; then
    # The unit the running version was started with goes with it, so a rollback restores both.
    if [ -f "$UNIT_FILE" ]; then copy_file "$UNIT_FILE" "$VERSIONS_DIR/$current/pingkit-agent.service"; fi
    point_link "$PREV_LINK" "$current"
  fi
  pk_sync
  # Synced again after its rename: /var may be another filesystem, and a switch that outlived its
  # marker would never be judged.
  # A store copy there now is an earlier upgrade's: what there is at a rollback is then this one's.
  # `-r` because the agent's user could leave a folder there, which must not stop updates.
  if [ -n "$current" ]; then
    rm -rf "$UPGRADE_COPY" "$AFTER_UPGRADE" "$AFTER_UPGRADE-wal" "$AFTER_UPGRADE-journal"
    write_pending "$slot"
    pk_sync
  fi
  flip_to "$slot"
  link_unit_and_state
  gc_slots
}

# The unit of the version in LIB_DIR, the command link, and the agent's own state directory. Every
# step is tried, the unit first; non-zero when any failed.
link_unit_and_state() {
  bad=0
  copy_file "$LIB_DIR/pingkit-agent.service" "$UNIT_FILE" || bad=1
  if ! { rm -f "$BIN_LINK.tmp.$$" && ln -s /usr/local/lib/pingkit-agent/pingkit-agent "$BIN_LINK.tmp.$$" \
    && pk_rename_link "$BIN_LINK.tmp.$$" "$BIN_LINK"; }; then
    rm -f "$BIN_LINK.tmp.$$"
    bad=1
  fi
  { mkdir -p "$STATE_DIR" && chmod 0700 "$STATE_DIR" && pk_sys chown "$SERVICE_USER:$SERVICE_USER" "$STATE_DIR"; } || bad=1
  # Where the timer is on, its units follow the version too; a failure there has said so and stops nothing.
  if [ -f "$UPDATE_TIMER" ] && [ -f "$LIB_DIR/pingkit-agent-update.service" ]; then install_update_units || true; fi
  return "$bad"
}

# Allow ICMP datagram sockets for the service group. ping_group_range is one system-wide
# range: if it already covers the group, leave it; if ping sockets are off ("1 0"), allow
# exactly this group and remember the old value for --uninstall; if another range is set,
# never narrow it, and say how to add the group by hand.
configure_ping() {
  gid="$(pk_group_id)"
  [ -n "$gid" ] || { say "Could not read the $SERVICE_USER group id; ping stays off (the agent uses ARP and TCP checks)."; return 0; }
  set -- $(pk_ping_range)
  low="${1:-1}"; high="${2:-0}"
  if [ "$low" -le "$gid" ] && [ "$gid" -le "$high" ]; then
    say "Ping: already allowed for group $gid ($low $high)."
    return 0
  fi
  if [ "$low" -gt "$high" ]; then
    mkdir -p "$(dirname "$SYSCTL_FILE")"
    {
      say "# PingKit Agent: ICMP datagram sockets (ping) for the pingkit-agent group only."
      say "# previous: $low $high"
      say "net.ipv4.ping_group_range = $gid $gid"
    } > "$SYSCTL_FILE"
    pk_sys sysctl -q -p "$SYSCTL_FILE" || say "Could not apply $SYSCTL_FILE now; it applies at the next boot."
    say "Ping: allowed for group $gid only ($SYSCTL_FILE)."
    return 0
  fi
  say "Ping: this system already sets ping_group_range to '$low $high', which leaves out group $gid."
  say "      The agent uses ARP and TCP checks instead. To add ping, widen that range to include $gid."
}

write_env() { # CODE (may be empty)
  mkdir -p "$ENV_DIR"
  if [ ! -f "$ENV_FILE" ]; then
    {
      say "# PingKit Agent settings (read by pingkit-agent.service). Every PINGKIT_ setting has a"
      say "# default; see https://pingkit.app/agent/ for the list. Restart after a change:"
      say "#   sudo systemctl restart pingkit-agent"
    } > "$ENV_FILE"
  fi
  if [ -n "$1" ]; then
    grep -v '^PINGKIT_CLAIM_CODE=' "$ENV_FILE" > "$ENV_FILE.new" || true
    say "PINGKIT_CLAIM_CODE=$1" >> "$ENV_FILE.new"
    mv "$ENV_FILE.new" "$ENV_FILE"
  fi
  chmod 0640 "$ENV_FILE"
  pk_sys chown "root:$SERVICE_USER" "$ENV_FILE"
}

# Reloads, enables and restarts the agent: 0 when systemd took the unit (a failed daemon-reload
# or enable after a swap is a failed start), with RESTART_OK and the restart count to watch.
start_service() {
  RESTART_OK=0
  BASE_STARTED="$(pk_unit_started)"
  pk_sys systemctl daemon-reload || { say "systemctl daemon-reload failed." >&2; return 1; }
  pk_sys systemctl enable pingkit-agent.service >/dev/null 2>&1 || pk_sys systemctl enable pingkit-agent.service \
    || { say "systemctl enable pingkit-agent failed." >&2; return 1; }
  if pk_sys systemctl restart pingkit-agent.service; then RESTART_OK=1; else say "systemctl restart pingkit-agent did not succeed." >&2; fi
  BASE_RESTARTS="$(pk_unit_restarts)"
  return 0
}

# The value of the last NAME= line of the env file, the way systemd's EnvironmentFile= reads it:
# blanks before the name and around the value, a carriage return, and one pair of quotes dropped.
# Root reads only this file (root's, 0640); never the agent's config.yaml or anything the agent
# can write, and it never runs the agent's own healthcheck.
env_value() { # NAME
  [ -f "$ENV_FILE" ] || return 0
  sed -n "s/^[[:space:]]*$1=//p" "$ENV_FILE" | tail -n 1 | tr -d '\r' \
    | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/"
}

# Where the agent answers /livez on this machine: loopback on its status port, or the address
# it binds when that is not a wildcard. Only a port 1 to 65535 and an IP literal are taken from
# the env file; anything else there leaves the default.
livez_url() {
  host=127.0.0.1
  port="$STATUS_PORT"
  value="$(env_value PINGKIT_PORT)"
  case "$value" in
    ""|*[!0-9]*|0*) ;;
    *) if [ "${#value}" -le 5 ] && [ "$value" -le 65535 ]; then port="$value"; fi ;;
  esac
  bind="$(env_value PINGKIT_BIND)"
  case "$bind" in
    ""|*[!0-9a-fA-F.:]*|0.0.0.0) ;;
    ::) host="[::1]" ;;
    *:*) [ "${#bind}" -gt 45 ] || host="[$bind]" ;;
    *) [ "${#bind}" -gt 15 ] || host="$bind" ;;
  esac
  page="$(env_value PINGKIT_STATUS_PAGE | tr 'A-Z' 'a-z')"
  case "$page" in off|false|no|0) host=127.0.0.1 ;; esac
  printf 'http://%s:%s/livez' "$host" "$port"
}

# Asks the version running now, before anything changes, whether it answers /livez here. Only
# then may a silent /livez after the swap count against the new one; otherwise (a bind or port
# this script cannot reach, or nothing running) systemd's own view decides.
probe_livez() {
  LIVEZ_USABLE=0
  [ -d "$LIB_DIR" ] || return 0
  if pk_livez "$(livez_url)"; then
    LIVEZ_USABLE=1
  else
    say "The running version does not answer on $(livez_url) here, so systemd's own view of the service decides whether the new one starts." >&2
  fi
}

# 0 when the version in LIB_DIR started, judged for up to LIVEZ_SECONDS. A /livez answer is
# a start, unless the restart failed and no new process has started since: then it is the old
# version still answering. With LIVEZ_USABLE=1 nothing else is: silence for the whole window is a failure.
# Otherwise systemd decides: the restart succeeded, the unit (Type=notify, so active means the
# agent said READY) never left active or activating, its restart count never moved, and it is
# active at the end.
settled() {
  url="$(livez_url)"
  deadline=$(( $(pk_epoch) + LIVEZ_SECONDS ))
  while :; do
    if pk_livez "$url" && { [ "$RESTART_OK" = 1 ] || [ "$(pk_unit_started)" != "$BASE_STARTED" ]; }; then return 0; fi
    unit=""
    if [ "$LIVEZ_USABLE" != 1 ]; then
      [ "$RESTART_OK" = 1 ] || return 1
      unit="$(pk_unit_state)"
      case "$unit" in active|activating|reloading) ;; *) return 1 ;; esac
      [ "$(pk_unit_restarts)" = "$BASE_RESTARTS" ] || return 1
    fi
    if [ "$(pk_epoch)" -ge "$deadline" ]; then
      { [ "$LIVEZ_USABLE" != 1 ] && [ "$unit" = active ]; } || return 1
      say "It did not answer on $url, but systemd reports it running." >&2
      return 0
    fi
    pk_sleep 2
  done
}

# The version that failed had changed the store's format, which the previous one refuses to open:
# puts back the copy it made just before (StoreBackups.upgradeCopyName), with the agent stopped.
# The store the failed version leaves is set aside, not deleted: an update judged late may have
# recorded days. Its logs go with it, since SQLite would play either into the copy. Done before
# the switch back, so a run cut short here leaves the failed version in use and its marker, and the
# next run judges and restores again.
#
# Root works here in a folder the agent's user owns, so nothing in it is trusted: the copy has to
# be a plain file in a real folder, and every rename is pk_rename_link's, which replaces a link at
# the target and never moves into what it points at.
restore_store() {
  { [ -f "$UPGRADE_COPY" ] && [ ! -L "$UPGRADE_COPY" ] && [ ! -L "$STATE_DIR/backup" ]; } || return 0
  # Anything at the store's names that is not a plain file is removed first, and one that cannot be
  # removed stops the restore before anything moves: never a store beside a log SQLite would replay.
  for log in "" -wal -journal; do
    if [ -L "$STORE_FILE$log" ] || { [ -e "$STORE_FILE$log" ] && [ ! -f "$STORE_FILE$log" ]; }; then
      rm -f "$STORE_FILE$log" 2>/dev/null || true
    fi
    if [ -L "$STORE_FILE$log" ] || { [ -e "$STORE_FILE$log" ] && [ ! -f "$STORE_FILE$log" ]; }; then
      say "PingKit Agent: the data from before the update could not be put back ($STORE_FILE$log is in the way)." >&2
      return 0
    fi
  done
  # The first store set aside is this update's; a second restore after a cut run keeps it.
  aside=1
  if [ -e "$AFTER_UPGRADE" ] && [ ! -L "$AFTER_UPGRADE" ]; then aside=0; fi
  # The logs first, then the store, which is linked to its new name rather than moved, so a run cut
  # here never leaves the agent without a store; the copy then replaces it in one rename.
  for log in -wal -journal; do
    [ -f "$STORE_FILE$log" ] || continue
    if [ "$aside" = 1 ]; then pk_rename_link "$STORE_FILE$log" "$AFTER_UPGRADE$log" || true; else rm -f "$STORE_FILE$log" || true; fi
  done
  if [ "$aside" = 1 ] && [ -f "$STORE_FILE" ]; then
    rm -f "$AFTER_UPGRADE.tmp" && ln -P "$STORE_FILE" "$AFTER_UPGRADE.tmp" && pk_rename_link "$AFTER_UPGRADE.tmp" "$AFTER_UPGRADE" || true
  fi
  rm -f "$STORE_FILE-shm" || true
  if [ ! -e "$STORE_FILE-wal" ] && [ ! -e "$STORE_FILE-journal" ] && pk_rename_link "$UPGRADE_COPY" "$STORE_FILE"; then
    # Its week (StoreBackups.upgradeCopyLife) counts from now, not from its last write; -h never
    # through a link, -c never makes a file.
    [ "$aside" = 0 ] || touch -c -h "$AFTER_UPGRADE" "$AFTER_UPGRADE-wal" "$AFTER_UPGRADE-journal" 2>/dev/null || true
    say "The agent's data from just before the update is back. What it recorded since is in $AFTER_UPGRADE, which only the newer version can read." >&2
  else
    say "PingKit Agent: the data from before the update could not be put back ($UPGRADE_COPY)." >&2
  fi
}
# A signal ends the run where it stands: the pending marker stays, and the next run judges the version.
signals_end_the_run() {
  trap 'signalled 129' HUP
  trap 'signalled 130' INT
  trap 'signalled 143' TERM
  trap - PIPE QUIT
}
signalled() { # EXIT CODE
  if [ -e "$PENDING_FILE" ]; then
    say "Stopped before the update was checked. The next run finishes it: sudo sh /usr/local/lib/pingkit-agent/install.sh --update" >&2
  fi
  exit "$1"
}

# Puts the version PREV_LINK names back in place of the one in LIB_DIR, with its unit, and starts
# it. Returns 0 when it started, 1 when it is back and did not start, 2 when the switch back itself
# failed: then nothing is removed or started, and both links name what they did. Local only: the
# previous version is the one this machine ran, never a download. Runs with set -e off (its
# result is used), so each step is checked here. RESTORED is 1 once the files and the unit are
# all back; until then the pending marker stays, and no folder is removed.
RESTORED=0
roll_back() {
  RESTORED=0
  failed="$(slot_of "$LIB_DIR")"
  back="$(slot_of "$PREV_LINK")"
  is_slot "$back" || return 2
  # A full or read-only disk is found here, with the failed version and its store untouched.
  if ! { rm -f "$LIB_DIR.tmp.$$" && ln -s "pingkit-agent.d/$back" "$LIB_DIR.tmp.$$" && rm -f "$LIB_DIR.tmp.$$"; }; then
    say "PingKit Agent: could not make a link beside $LIB_DIR" >&2
    return 2
  fi
  # From the stop to the start a signal is ignored: the agent would stay down, since systemd does
  # not restart what was stopped on purpose. PIPE and QUIT too: Ctrl-C kills a `| tee`, and the next
  # message would then end the run. Stopped first: a slow start may finish its copy now.
  trap '' HUP INT TERM PIPE QUIT
  pk_sys systemctl stop pingkit-agent.service || true
  restore_store
  if ! flip_to "$back" || [ "$(slot_of "$LIB_DIR")" != "$back" ]; then
    pk_sys systemctl start pingkit-agent.service || true
    signals_end_the_run
    return 2
  fi
  rm -f "$PREV_LINK" || true
  if [ ! -f "$LIB_DIR/pingkit-agent.service" ]; then
    copy_file "$VERSIONS_DIR/$failed/pingkit-agent.service" "$LIB_DIR/pingkit-agent.service" || true
  fi
  if link_unit_and_state; then
    RESTORED=1
  else
    say "PingKit Agent: the previous version is back, but its unit could not be put back whole; the next run tries again." >&2
  fi
  taken=0
  start_service || taken=1
  signals_end_the_run
  # Only now, and only if it did restart: the failed version's process may be running from its folder.
  if [ "$RESTORED" = 1 ] && [ "$RESTART_OK" = 1 ]; then gc_slots; fi
  if [ "$taken" = 0 ] && settled; then
    say "The previous version is running again."
    return 0
  fi
  say "The previous version did not start either. Logs: journalctl -u pingkit-agent" >&2
  return 1
}

# Records RESULT; when that fails, says so where nobody can miss it, since the next check will
# not know what happened.
record_loudly() { # RESULT
  if ! ( state_write "$1" ); then
    say "PingKit Agent: COULD NOT RECORD the outcome ($1) in $UPDATE_STATE_FILE. The next automatic check does not know it happened; see journalctl -u pingkit-agent-update." >&2
  fi
}

# Starts the version just installed and keeps it only if it starts. MODE says whether this is an
# update, whose outcome the updater's state records; an install records its own only where there is
# a state file already, so a version put back by hand is no longer called skipped. The pending
# marker is removed only once the outcome is settled: it stays, for the next run to finish, when a
# good start could not be recorded and when the previous version could not be put back whole.
start_and_settle() { # MODE(install|update)
  if start_service && settled; then
    if [ "$1" = update ] || [ -e "$UPDATE_STATE_FILE" ]; then
      skip_remove "$PINGKIT_VERSION"
      state_write ok || fail "version $PINGKIT_VERSION is running, but that could not be recorded; the next run checks it again"
    fi
    rm -f "$PENDING_FILE"
    return 0
  fi
  previous="$(slot_of "$PREV_LINK")"
  if [ -n "$previous" ] && [ -d "$PREV_LINK" ] && [ "$previous" != "$(slot_of "$LIB_DIR")" ]; then
    say "PingKit Agent $PINGKIT_VERSION did not start within $LIVEZ_SECONDS seconds; putting the previous version back." >&2
    outcome=0
    roll_back || outcome=$?
    if [ "$outcome" = 2 ]; then
      # Still "installing": the marker stays and the next run judges this version again.
      record_loudly installing
      fail "version $PINGKIT_VERSION did not start, and the previous version could not be switched back (a full or read-only disk?). Both are kept: the previous one is in $PREV_LINK. Make room, then run sudo sh /usr/local/lib/pingkit-agent/install.sh --update; the daily check, if it is on, tries again too. Logs: journalctl -u pingkit-agent"
    fi
    if [ "$outcome" = 0 ]; then
      skip_add "$PINGKIT_VERSION"
      record_loudly rolled_back
      [ "$RESTORED" != 1 ] || rm -f "$PENDING_FILE"
      fail "version $PINGKIT_VERSION did not start, so the previous version is back and $PINGKIT_VERSION will not be installed again automatically. Logs: journalctl -u pingkit-agent"
    fi
    # Neither started: the trouble is likely this machine, not the new version, so nothing is skipped.
    record_loudly unanswered
    [ "$RESTORED" != 1 ] || rm -f "$PENDING_FILE"
    fail "version $PINGKIT_VERSION did not start and the previous version, put back, did not answer either, so the problem may be this machine rather than $PINGKIT_VERSION; nothing is skipped. Logs: journalctl -u pingkit-agent"
  fi
  rm -f "$PENDING_FILE"
  fail "version $PINGKIT_VERSION is installed but did not start: it did not answer on /livez, and systemd does not report it running, within $LIVEZ_SECONDS seconds. Logs: journalctl -u pingkit-agent"
}

print_done() {
  address="$(pk_address)"
  [ -n "$address" ] || address="<the address of this machine>"
  say ""
  say "PingKit Agent $PINGKIT_VERSION is running."
  say "Status page: http://$address:$STATUS_PORT/"
  say "Logs:        journalctl -u pingkit-agent -f"
}

# ---- Commands -----------------------------------------------------------------------
do_install() { # CODE
  code="$1"
  check_platform
  pk_is_root || fail "run it as root: curl -fsSL https://pingkit.app/agent/install.sh | sudo sh"
  state_read manual
  settle_pending manual || true
  if [ -z "$code" ] && [ ! -f "$ENV_FILE" ]; then
    pk_tty_read "Code from your iPhone (Agents > Add an Agent), or Return to type it on the status page later: "
    if [ -n "$REPLY_CODE" ]; then
      code="$(normalise_code "$REPLY_CODE")" || fail "'$REPLY_CODE' is not a claim code (8 letters and digits, no I, L, O or U)"
    fi
  fi
  dir="$(fetch_and_verify)"
  create_user
  probe_livez
  install_files "$dir"
  configure_ping
  write_env "$code"
  start_and_settle install
  print_done
}

do_update() {
  check_platform
  pk_is_root || fail "run it as root: sudo sh install.sh --update"
  [ -x "$LIB_DIR/pingkit-agent" ] || fail "PingKit Agent is not installed here; run the script without --update"
  state_read manual
  settle_pending manual || true
  if [ "$PINGKIT_SHA256_ARM64:$PINGKIT_SHA256_AMD64" = unpinned:unpinned ]; then
    say "The update record and any unfinished update are in order. This installed copy installs nothing itself: the daily check does, if it is on, or run curl -fsSL https://pingkit.app/agent/install.sh | sudo sh"
    return 0
  fi
  if grep -qxF "version=$PINGKIT_VERSION" "$LIB_DIR/BUILD-INFO" 2>/dev/null; then
    say "PingKit Agent $PINGKIT_VERSION is already installed; nothing to do."
    return 0
  fi
  dir="$(fetch_and_verify)"
  create_user
  probe_livez
  install_files "$dir"
  configure_ping
  start_and_settle update
  print_done
}

# The opt-in: copies the units the installed version carries and starts the timer. Refused
# on a build with no signing key compiled in, where the timer could only ever fail.
do_enable_auto_update() {
  pk_is_root || fail "run it as root: sudo sh install.sh --enable-auto-update"
  [ -x "$LIB_DIR/pingkit-agent" ] || fail "PingKit Agent is not installed here; install it first"
  pk_verify_manifest --key-pinned || fail "this version of PingKit Agent cannot verify updates yet; update by hand with --update"
  [ ! -L "$UPDATE_STATE_DIR" ] || fail "$UPDATE_STATE_DIR is a link; refusing to use it"
  install_update_units
  pk_sys systemctl daemon-reload
  pk_sys systemctl enable --now pingkit-agent-update.timer
  say "Automatic updates are on: a daily check installs signed updates, as root."
  say "Turn them off with: sudo sh $LIB_DIR/install.sh --disable-auto-update"
}

# The units, and the updater's state directory. The update unit's StateDirectory= makes it too;
# it is made here as well so a run by hand finds it, and refused when it is a link. Non-zero, having
# said so, when a step failed: only --enable-auto-update stops on that, an update or a rollback
# under way goes on with the units that are there.
install_update_units() {
  if copy_file "$LIB_DIR/pingkit-agent-update.service" "$UPDATE_SERVICE" \
    && copy_file "$LIB_DIR/pingkit-agent-update.timer" "$UPDATE_TIMER" && state_dir; then
    return 0
  fi
  say "PingKit Agent: could not write the update timer's units or its folder." >&2
  return 1
}

do_disable_auto_update() {
  pk_is_root || fail "run it as root: sudo sh install.sh --disable-auto-update"
  pk_sys systemctl disable --now pingkit-agent-update.timer 2>/dev/null || true
  rm -f "$UPDATE_SERVICE" "$UPDATE_TIMER"
  pk_sys systemctl daemon-reload 2>/dev/null || true
  say "Automatic updates are off."
}

# One line of update-verify's output: the value of KEY, or nothing.
verdict_field() { # KEY
  printf '%s\n' "$VERDICT" | sed -n "s/^$1=//p" | head -n 1
}

# What the timer runs. Every pin comes from a manifest the installed binary has verified, never
# from a script off the network, and this script reads nothing of the manifest itself: only
# the lines update-verify prints, each checked for its shape. A refusal exits non-zero with
# nothing changed but the state file, which the journal and the agent's diagnostics page show;
# "nothing newer" is success.
do_auto_update() {
  check_platform
  pk_is_root || fail "run it as root"
  [ -x "$LIB_DIR/pingkit-agent" ] || fail "PingKit Agent is not installed here"
  state_read auto
  TRACK_STATE=1
  if settle_pending auto; then return 0; fi
  pk_fetch "$PINGKIT_MANIFEST_URL" "$WORK/latest.json" "$MANIFEST_LIMIT" || update_fail download_failed "could not download $PINGKIT_MANIFEST_URL"
  pk_fetch "$PINGKIT_MANIFEST_URL.sig" "$WORK/latest.json.sig" "$MANIFEST_LIMIT" || update_fail download_failed "could not download $PINGKIT_MANIFEST_URL.sig"
  set -- --arch "linux-$ARCH"
  [ "$ST_SEQ" = 0 ] || set -- "$@" --highest-sequence "$ST_SEQ"
  [ -z "$ST_REVOKED" ] || set -- "$@" --revoked "$ST_REVOKED"
  [ -z "$ST_SKIPPED" ] || set -- "$@" --skip "$ST_SKIPPED"
  if pk_clock_synced; then set -- "$@" --clock-synced; fi
  status=0
  VERDICT="$(pk_verify_manifest "$@" "$WORK/latest.json" "$WORK/latest.json.sig")" || status=$?
  result="$(verdict_field result)"
  case "$status" in
    0|3|75)
      # The state lines come with every verified result: store them before anything else, so a
      # lower sequence and a revoked key stay refused whatever happens next.
      sequence="$(verdict_field highest_sequence)"
      revoked="$(verdict_field revoked)"
      { is_number "$sequence" && is_list id "$revoked"; } \
        || update_fail refused "update-verify printed a state this script cannot read; nothing was changed"
      ST_SEQ="$sequence"
      ST_REVOKED="$revoked"
      ;;
  esac
  case "$status:$result" in
    0:available)
      # Recorded before anything is downloaded, so the sequence and the revocations this verified
      # manifest carried are kept whatever happens next.
      state_write installing ;;
    3:current|3:skipped|3:no_artifact)
      state_write current
      say "PingKit Agent is up to date ($result)."
      return 0 ;;
    75:clock_unsynced)
      state_write clock_unsynced
      say "PingKit Agent: this machine's clock is not synchronised (timedatectl NTPSynchronized is not yes), so nothing was installed." >&2
      exit 75 ;;
    *)
      reason="$(verdict_field reason)"
      case "$reason" in ""|*[!a-z_]*) reason=unknown ;; esac
      update_fail refused "latest.json did not verify (exit $status, $reason); nothing was changed" ;;
  esac
  version="$(verdict_field version)"
  sha="$(verdict_field sha256)"
  size="$(verdict_field size)"
  is_version "$version" || update_fail refused "latest.json named an unusable version; nothing was changed"
  is_sha256 "$sha" || update_fail refused "latest.json named an unusable SHA-256; nothing was changed"
  { is_number "$size" && [ "$size" -ge 1 ] && [ "$size" -le "$ARTIFACT_LIMIT" ]; } \
    || update_fail refused "latest.json named an unusable size; nothing was changed"
  PINGKIT_VERSION="$version"
  case "$ARCH" in
    amd64) PINGKIT_SHA256_AMD64="$sha" ;;
    *) PINGKIT_SHA256_ARM64="$sha" ;;
  esac
  dir="$(fetch_and_verify "$size")"
  probe_livez
  install_files "$dir"
  start_and_settle update
  say "PingKit Agent $PINGKIT_VERSION is installed."
}

do_uninstall() { # PURGE(0|1)
  pk_is_root || fail "run it as root: sudo sh install.sh --uninstall"
  pk_sys systemctl disable --now pingkit-agent-update.timer 2>/dev/null || true
  pk_sys systemctl disable --now pingkit-agent.service 2>/dev/null || true
  rm -f "$UNIT_FILE" "$BIN_LINK" "$UPDATE_SERVICE" "$UPDATE_TIMER" "$LIB_DIR".tmp.* "$PREV_LINK".tmp.* \
    "$UNIT_FILE".tmp.* "$BIN_LINK".tmp.* "$UPDATE_SERVICE".tmp.* "$UPDATE_TIMER".tmp.*
  rm -rf "${LIB_DIR:?}" "${PREV_LINK:?}" "${VERSIONS_DIR:?}" "${LIB_DIR:?}.new" "${LIB_DIR:?}.failed" "${ENV_DIR:?}" \
    "${UPDATE_STATE_DIR:?}"
  pk_sys systemctl daemon-reload 2>/dev/null || true
  if [ -f "$SYSCTL_FILE" ]; then
    previous="$(sed -n 's/^# previous: //p' "$SYSCTL_FILE")"
    rm -f "$SYSCTL_FILE"
    [ -n "$previous" ] && pk_sys sysctl -q -w "net.ipv4.ping_group_range=$previous" || true
  fi
  if [ "$1" = 1 ]; then
    rm -rf "${STATE_DIR:?}"
    pk_sys userdel "$SERVICE_USER" 2>/dev/null || true
    pk_sys groupdel "$SERVICE_USER" 2>/dev/null || true
    say "PingKit Agent, its state and its user are removed."
  else
    say "PingKit Agent is removed. Its state is kept in /var/lib/pingkit-agent and its user"
    say "pingkit-agent remains; --uninstall --purge removes both."
  fi
}

main() {
  mode=install
  code=""
  purge=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --claim-code|--claim)
        [ "$#" -ge 2 ] || fail "$1 needs the code from your iPhone"
        code="$(normalise_code "$2")" || fail "'$2' is not a claim code (8 letters and digits, no I, L, O or U)"
        shift 2 ;;
      --claim-code=*|--claim=*)
        value="${1#*=}"
        code="$(normalise_code "$value")" || fail "'$value' is not a claim code (8 letters and digits, no I, L, O or U)"
        shift ;;
      --update) [ "$mode" = install ] || fail "choose one of --update and --uninstall"; mode=update; shift ;;
      --uninstall) [ "$mode" = install ] || fail "choose one of --update and --uninstall"; mode=uninstall; shift ;;
      --enable-auto-update) [ "$mode" = install ] || fail "choose one action"; mode=enable-auto-update; shift ;;
      --disable-auto-update) [ "$mode" = install ] || fail "choose one action"; mode=disable-auto-update; shift ;;
      --auto-update) [ "$mode" = install ] || fail "choose one action"; mode=auto-update; shift ;;
      --purge) purge=1; shift ;;
      -h|--help) usage; return 0 ;;
      *) usage >&2; printf 'PingKit Agent: unknown option %s\n' "$1" >&2; exit 64 ;;
    esac
  done
  [ "$purge" = 0 ] || [ "$mode" = uninstall ] || fail "--purge goes with --uninstall"
  [ -z "$code" ] || [ "$mode" = install ] || fail "--claim-code goes with an install, not --$mode"

  WORK="$(mktemp -d)"
  # Never with the command a signal cut short read as a failed start.
  trap 'rm -rf "$WORK"' EXIT
  signals_end_the_run
  case "$mode" in
    install) do_install "$code" ;;
    update) do_update ;;
    uninstall) do_uninstall "$purge" ;;
    enable-auto-update) do_enable_auto_update ;;
    disable-auto-update) do_disable_auto_update ;;
    auto-update) do_auto_update ;;
  esac
}

# The tests source this file with PINGKIT_INSTALL_SOURCED=1 to replace the seams.
if [ "${PINGKIT_INSTALL_SOURCED:-0}" != 1 ]; then
  main "$@"
fi
