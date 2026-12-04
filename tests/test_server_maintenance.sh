#!/bin/bash
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT

MOCK_BIN="$TEST_DIR/bin"
mkdir -p "$MOCK_BIN" "$TEST_DIR/server" "$TEST_DIR/discord" "$TEST_DIR/lib"
cp "$ROOT/lib/config.sh" "$TEST_DIR/lib/config.sh"
export MOCK_BIN TEST_DIR
export INSTALLED_UNITS="$TEST_DIR/installed-units"
export ACTIVE_UNITS="$TEST_DIR/active-units"
export MAINTENANCE_EVENTS="$TEST_DIR/events"
export REAL_TIMEOUT="$(command -v timeout)"

cat > "$MOCK_BIN/sudo" <<'EOF'
#!/bin/bash
case "${1:-}" in
  systemctl)
    shift
    exec "$MOCK_BIN/systemctl" "$@"
    ;;
  -u)
    shift 2
    exec "$@"
    ;;
  *)
    exit 2
    ;;
esac
EOF
cat > "$MOCK_BIN/systemctl" <<'EOF'
#!/bin/bash
action="$1"
unit="${2:-}"
case "$action" in
  cat)
    grep -Fxq "$unit" "$INSTALLED_UNITS"
    ;;
  is-active)
    unit="${3:-}"
    grep -Fxq "$unit" "$ACTIVE_UNITS"
    ;;
  stop)
    printf 'stop %s\n' "$unit" >> "$MAINTENANCE_EVENTS"
    [ "${FAIL_STOP_UNIT:-}" != "$unit" ] || exit 1
    grep -Fvx "$unit" "$ACTIVE_UNITS" > "$ACTIVE_UNITS.tmp" || true
    mv "$ACTIVE_UNITS.tmp" "$ACTIVE_UNITS"
    ;;
  start)
    printf 'start %s\n' "$unit" >> "$MAINTENANCE_EVENTS"
    [ "${FAIL_START_UNIT:-}" != "$unit" ] || exit 1
    printf '%s\n' "$unit" >> "$ACTIVE_UNITS"
    ;;
  *)
    exit 2
    ;;
esac
EOF
cat > "$MOCK_BIN/steamcmd" <<'EOF'
#!/bin/bash
if [[ " $* " == *' +app_info_print 896660 '* ]]; then
  printf 'metadata %s\n' "$*" >> "$MAINTENANCE_EVENTS"
  [ "${FAIL_METADATA:-0}" -eq 0 ] || exit 1
  cat "$TEST_DIR/app-info"
  exit 0
fi
printf 'steamcmd %s\n' "$*" >> "$MAINTENANCE_EVENTS"
[ "${FAIL_UPDATE:-0}" -eq 0 ]
EOF
cat > "$MOCK_BIN/timeout" <<'EOF'
#!/bin/bash
if [ "${FAIL_DISCORD_TIMEOUT:-0}" -eq 1 ]; then
  exit 124
fi
if [ "${FAIL_METADATA_TIMEOUT:-0}" -eq 1 ] && [ "${2:-}" = 20s ]; then
  exit 124
fi
exec "$REAL_TIMEOUT" "$@"
EOF
cat > "$TEST_DIR/discord/update" <<'EOF'
#!/bin/bash
if [ -n "${VSS_ENV_FILE:-}" ] || [ -n "${VSS_CONFIG_LOADED:-}" ]; then
  echo 'Inherited a previously loaded profile' >&2
  exit 1
fi
unit="valheim-server.$VSS_SERVER_NAME.service"
if grep -Fxq "$unit" "$ACTIVE_UNITS"; then
  echo 'Discord update ran before the service stopped' >&2
  exit 1
fi
source "$TEST_DIR/lib/config.sh"
vss_load_config "$TEST_DIR" || exit 1
printf 'discord %s %s\n' "$VSS_SERVER_NAME" "$STATUSMESSAGEID" >> "$MAINTENANCE_EVENTS"
[ "${FAIL_DISCORD:-0}" -eq 0 ]
EOF
chmod +x "$MOCK_BIN/"*
chmod +x "$TEST_DIR/discord/update"
export PATH="$MOCK_BIN:$PATH"

source "$ROOT/setup" >/dev/null
CWD="$TEST_DIR"
cat > "$CWD/.env" <<'EOF'
VSS_COMMON_CONFIG_VERSION=3
WEBHOOKURL='https://discord.com/api/webhooks/123456/fake-token'
WEBHOOKID=123456
WEBHOOKTOKEN=fake-token
EOF
cat > "$CWD/.env.Alpha" <<'EOF'
VHSERVERWORLD=Alpha
STATUSMESSAGEID=111
EOF
cat > "$CWD/.env.Beta" <<'EOF'
VHSERVERWORLD=Beta
STATUSMESSAGEID=222
EOF
printf '%s\n' valheim-server.Alpha.service valheim-server.Beta.service > "$INSTALLED_UNITS"
printf '%s\n' valheim-server.Alpha.service > "$ACTIVE_UNITS"
: > "$MAINTENANCE_EVENTS"
VHSERVERDIR="$TEST_DIR/server"
STEAMCMDPATH="$MOCK_BIN/steamcmd"
USERSERVICE='valheim'
unset VSSSTEAMBRANCH

if ! run_server_maintenance --with-update > "$TEST_DIR/success.out" 2>&1; then
  cat "$TEST_DIR/success.out"
  echo "FAIL: maintenance update failed" >&2
  exit 1
fi
if [ "$(cat "$ACTIVE_UNITS")" != 'valheim-server.Alpha.service' ]; then
  echo "FAIL: maintenance did not restore only the previously active service" >&2
  exit 1
fi
if [ "$(grep -c '^stop ' "$MAINTENANCE_EVENTS")" -ne 2 ] ||
   [ "$(grep -c '^start ' "$MAINTENANCE_EVENTS")" -ne 1 ] ||
   ! grep -Fxq 'start valheim-server.Alpha.service' "$MAINTENANCE_EVENTS" ||
   grep -Fxq 'start valheim-server.Beta.service' "$MAINTENANCE_EVENTS"; then
  echo "FAIL: maintenance did not stop all instances and restore only the active one" >&2
  exit 1
fi
stop_line="$(grep -n '^stop ' "$MAINTENANCE_EVENTS" | tail -n 1 | cut -d: -f1)"
steam_line="$(grep -n '^steamcmd ' "$MAINTENANCE_EVENTS" | cut -d: -f1)"
start_line="$(grep -n '^start ' "$MAINTENANCE_EVENTS" | cut -d: -f1)"
if [ "$stop_line" -ge "$steam_line" ] || [ "$steam_line" -ge "$start_line" ]; then
  echo "FAIL: maintenance update was not ordered after stops and before restarts" >&2
  exit 1
fi
for profile in Alpha Beta; do
  case "$profile" in Alpha) id=111 ;; Beta) id=222 ;; esac
  discord_line="$(grep -n "^discord $profile $id$" "$MAINTENANCE_EVENTS" | cut -d: -f1)"
  if [ -z "$discord_line" ] || [ "$discord_line" -le "$stop_line" ] || [ "$discord_line" -ge "$steam_line" ]; then
    echo "FAIL: Discord was not updated once for $profile after stopping and before SteamCMD" >&2
    exit 1
  fi
done
if [ "$(grep -c '^discord ' "$MAINTENANCE_EVENTS")" -ne 2 ]; then
  echo 'FAIL: maintenance duplicated Discord updates' >&2
  exit 1
fi
if ! grep -Fxq "steamcmd +force_install_dir $VHSERVERDIR +login anonymous +app_update 896660 -beta public validate +exit" "$MAINTENANCE_EVENTS" ||
   ! grep -Fxq 'VSSSTEAMBRANCH=public' "$CWD/.env"; then
  echo "FAIL: maintenance did not use the default branch" >&2
  exit 1
fi
printf -v expected_command ' %q' sudo -u "$USERSERVICE" "$STEAMCMDPATH" +force_install_dir "$VHSERVERDIR" \
  +login anonymous +app_update 896660 -beta public validate +exit
if ! grep -Fxq "SteamCMD command:$expected_command" "$TEST_DIR/success.out"; then
  echo 'FAIL: maintenance did not display the executed SteamCMD command' >&2
  exit 1
fi

VSS_SERVER_NAME=Alpha
load_server_profile() { [ "$1" = Alpha ]; }
VSSSTEAMBRANCH=default_pre1_0
write_env_value "$CWD/.env" VSSSTEAMBRANCH default_pre1_0
configured_before="$(sha256sum "$CWD/.env")"
: > "$MAINTENANCE_EVENTS"
if ! setup_main --maintenance-update --with-update > "$TEST_DIR/configured-branch.out" 2>&1 ||
   ! grep -Fxq "steamcmd +force_install_dir $VHSERVERDIR +login anonymous +app_update 896660 -beta default_pre1_0 validate +exit" "$MAINTENANCE_EVENTS" ||
   [ "$configured_before" != "$(sha256sum "$CWD/.env")" ]; then
  echo "FAIL: direct maintenance did not use the configured shared branch" >&2
  exit 1
fi

: > "$MAINTENANCE_EVENTS"
if ! setup_main --maintenance-update --with-update public-test > "$TEST_DIR/branch.out" 2>&1 ||
   ! grep -Fxq "steamcmd +force_install_dir $VHSERVERDIR +login anonymous +app_update 896660 -beta public-test validate +exit" "$MAINTENANCE_EVENTS" ||
   ! grep -Fxq 'VSSSTEAMBRANCH=public-test' "$CWD/.env" ||
   [ "$(cat "$ACTIVE_UNITS")" != 'valheim-server.Alpha.service' ]; then
  echo "FAIL: direct maintenance did not pass the branch or restore the active service" >&2
  exit 1
fi

: > "$MAINTENANCE_EVENTS"
if setup_main --maintenance-update --with-update typo > "$TEST_DIR/invalid.out" 2>&1 ||
   ! grep -Fq 'Invalid Valheim Steam branch' "$TEST_DIR/invalid.out" ||
   [ -s "$MAINTENANCE_EVENTS" ]; then
  echo "FAIL: invalid Steam branch was accepted or maintenance started" >&2
  exit 1
fi
VSSSTEAMBRANCH=unknown
if setup_main --maintenance-update --with-update > "$TEST_DIR/invalid-config.out" 2>&1 ||
   ! grep -Fq 'Invalid Valheim Steam branch: unknown' "$TEST_DIR/invalid-config.out" ||
   [ -s "$MAINTENANCE_EVENTS" ]; then
  echo "FAIL: invalid configured branch was accepted or maintenance started" >&2
  exit 1
fi
if ! setup_main --maintenance-update --with-update public > "$TEST_DIR/override.out" 2>&1 ||
   ! grep -Fxq "steamcmd +force_install_dir $VHSERVERDIR +login anonymous +app_update 896660 -beta public validate +exit" "$MAINTENANCE_EVENTS"; then
  echo "FAIL: explicit branch did not override the invalid shared setting" >&2
  exit 1
fi
: > "$MAINTENANCE_EVENTS"
VSSSTEAMBRANCH=''
write_env_value "$CWD/.env" VSSSTEAMBRANCH ''
if ! run_server_maintenance --with-update > "$TEST_DIR/empty-config.out" 2>&1 ||
   ! grep -Fxq 'VSSSTEAMBRANCH=public' "$CWD/.env" ||
   ! grep -Fxq "steamcmd +force_install_dir $VHSERVERDIR +login anonymous +app_update 896660 -beta public validate +exit" "$MAINTENANCE_EVENTS"; then
  echo "FAIL: empty configured branch did not default and persist to public" >&2
  exit 1
fi
: > "$MAINTENANCE_EVENTS"
if setup_main --maintenance-update '' > "$TEST_DIR/invalid.out" 2>&1 ||
   setup_main --maintenance-update public > "$TEST_DIR/invalid.out" 2>&1 ||
   setup_main --maintenance-update --with-update branch= > "$TEST_DIR/invalid.out" 2>&1 ||
   setup_main --maintenance-update --with-update public extra > "$TEST_DIR/invalid.out" 2>&1 ||
   setup_main --maintenance-update --with-update public --no-upgrade > "$TEST_DIR/invalid.out" 2>&1 ||
   setup_main --maintenance-update --no-update public > "$TEST_DIR/invalid.out" 2>&1 ||
   [ -s "$MAINTENANCE_EVENTS" ]; then
  echo "FAIL: invalid maintenance arguments were accepted or maintenance started" >&2
  exit 1
fi
: > "$MAINTENANCE_EVENTS"
if ! setup_main --maintenance-update --with-update branch=public > "$TEST_DIR/branch-equals.out" 2>&1 ||
   ! grep -Fxq "steamcmd +force_install_dir $VHSERVERDIR +login anonymous +app_update 896660 -beta public validate +exit" "$MAINTENANCE_EVENTS" ||
   ! grep -Fxq 'VSSSTEAMBRANCH=public' "$CWD/.env"; then
  echo 'FAIL: branch= syntax did not select the explicit branch' >&2
  exit 1
fi
: > "$MAINTENANCE_EVENTS"
if (write_env_value() { return 1; }; run_server_maintenance --with-update default_old) > "$TEST_DIR/write-failed.out" 2>&1 ||
   ! grep -Fq 'Could not save VSSSTEAMBRANCH; maintenance was not run.' "$TEST_DIR/write-failed.out" ||
   [ -s "$MAINTENANCE_EVENTS" ]; then
  echo 'FAIL: branch write failure did not prevent maintenance' >&2
  exit 1
fi

printf '%s\n' valheim-server.Alpha.service > "$ACTIVE_UNITS"
: > "$MAINTENANCE_EVENTS"
configured_before="$(sha256sum "$CWD/.env")"
if ! (VSSSTEAMBRANCH=invalid VHSERVERDIR='' STEAMCMDPATH='' USERSERVICE='' \
    setup_main --maintenance-update) > "$TEST_DIR/no-upgrade.out" 2>&1 ||
   [ "$configured_before" != "$(sha256sum "$CWD/.env")" ] ||
   [ "$(cat "$ACTIVE_UNITS")" != 'valheim-server.Alpha.service' ] ||
   [ "$(grep -c '^stop ' "$MAINTENANCE_EVENTS")" -ne 2 ] ||
   [ "$(grep -c '^discord ' "$MAINTENANCE_EVENTS")" -ne 2 ] ||
   [ "$(grep -c '^start ' "$MAINTENANCE_EVENTS")" -ne 1 ] ||
   grep -q '^steamcmd ' "$MAINTENANCE_EVENTS" ||
   grep -Fq 'SteamCMD command:' "$TEST_DIR/no-upgrade.out" ||
   ! grep -Fxq 'start valheim-server.Alpha.service' "$MAINTENANCE_EVENTS" ||
   ! grep -Fq 'Skipping SteamCMD update.' "$TEST_DIR/no-upgrade.out"; then
  echo 'FAIL: restart without upgrade did not preserve service and Discord behavior' >&2
  exit 1
fi
stop_line="$(grep -n '^stop ' "$MAINTENANCE_EVENTS" | tail -n 1 | cut -d: -f1)"
discord_line="$(grep -n '^discord ' "$MAINTENANCE_EVENTS" | head -n 1 | cut -d: -f1)"
last_discord_line="$(grep -n '^discord ' "$MAINTENANCE_EVENTS" | tail -n 1 | cut -d: -f1)"
start_line="$(grep -n '^start ' "$MAINTENANCE_EVENTS" | cut -d: -f1)"
if [ "$stop_line" -ge "$discord_line" ] || [ "$last_discord_line" -ge "$start_line" ]; then
  echo 'FAIL: restart without upgrade did not update Discord between stop and start' >&2
  exit 1
fi
mkdir -p "$TEST_DIR/server with spaces"
VHSERVERDIR="$TEST_DIR/server with spaces"
: > "$MAINTENANCE_EVENTS"
if ! run_server_maintenance --with-update public > "$TEST_DIR/quoted-command.out" 2>&1; then
  echo 'FAIL: maintenance failed with a server path containing spaces' >&2
  exit 1
fi
printf -v expected_command ' %q' sudo -u "$USERSERVICE" "$STEAMCMDPATH" +force_install_dir "$VHSERVERDIR" \
  +login anonymous +app_update 896660 -beta public validate +exit
if ! grep -Fxq "SteamCMD command:$expected_command" "$TEST_DIR/quoted-command.out" ||
   ! grep -Fxq "steamcmd +force_install_dir $VHSERVERDIR +login anonymous +app_update 896660 -beta public validate +exit" "$MAINTENANCE_EVENTS"; then
  echo 'FAIL: displayed command did not quote the server path or match the executed branch' >&2
  exit 1
fi
VHSERVERDIR="$TEST_DIR/server"
: > "$MAINTENANCE_EVENTS"
if FAIL_STOP_UNIT=valheim-server.Beta.service setup_main --maintenance-update --no-update \
    > "$TEST_DIR/no-upgrade-stop-failure.out" 2>&1 ||
   ! grep -Fxq 'start valheim-server.Alpha.service' "$MAINTENANCE_EVENTS" ||
   grep -q '^steamcmd ' "$MAINTENANCE_EVENTS"; then
  echo 'FAIL: restart-only stop failure did not restore previously active service' >&2
  exit 1
fi
: > "$MAINTENANCE_EVENTS"
if FAIL_START_UNIT=valheim-server.Alpha.service setup_main --maintenance-update --no-update \
    > "$TEST_DIR/no-upgrade-start-failure.out" 2>&1 ||
   ! grep -Fq 'Failed to restart valheim-server.Alpha.service' "$TEST_DIR/no-upgrade-start-failure.out" ||
   grep -q '^steamcmd ' "$MAINTENANCE_EVENTS"; then
  echo 'FAIL: restart-only start failure was not reported' >&2
  exit 1
fi

printf '%s\n' valheim-server.Beta.service > "$ACTIVE_UNITS"
: > "$MAINTENANCE_EVENTS"
if FAIL_UPDATE=1 run_server_maintenance --with-update public > "$TEST_DIR/failure.out" 2>&1; then
  echo "FAIL: maintenance reported success after SteamCMD failed" >&2
  exit 1
fi
if [ "$(cat "$ACTIVE_UNITS")" != 'valheim-server.Beta.service' ] ||
   ! grep -Fxq 'start valheim-server.Beta.service' "$MAINTENANCE_EVENTS" ||
   ! grep -Fxq "steamcmd +force_install_dir $VHSERVERDIR +login anonymous +app_update 896660 -beta public validate +exit" "$MAINTENANCE_EVENTS"; then
  echo "FAIL: previously active instances were not restored after an update failure" >&2
  exit 1
fi

sed -i 's/^STATUSMESSAGEID=.*/STATUSMESSAGEID=/' "$TEST_DIR/.env.Beta"
export STATUSMESSAGEID=111 VSS_ENV_FILE="$TEST_DIR/.env.Alpha" VSS_CONFIG_LOADED=1
: > "$MAINTENANCE_EVENTS"
if ! FAIL_DISCORD=1 run_server_maintenance --with-update public > "$TEST_DIR/discord-failure.out" 2>&1 ||
   ! grep -Fxq 'discord Alpha 111' "$MAINTENANCE_EVENTS" ||
   grep -q '^discord Beta ' "$MAINTENANCE_EVENTS" ||
   ! grep -Fq 'Discord maintenance update failed or timed out for profile Alpha' "$TEST_DIR/discord-failure.out" ||
   ! grep -Fq 'No valid Discord status message ID for profile Beta' "$TEST_DIR/discord-failure.out" ||
   ! grep -Fxq 'start valheim-server.Beta.service' "$MAINTENANCE_EVENTS"; then
  echo 'FAIL: Discord failure or missing message ID affected maintenance restoration' >&2
  exit 1
fi
: > "$MAINTENANCE_EVENTS"
if ! FAIL_DISCORD_TIMEOUT=1 run_server_maintenance --with-update public > "$TEST_DIR/discord-timeout.out" 2>&1 ||
   ! grep -Fq 'Discord maintenance update failed or timed out for profile Alpha' "$TEST_DIR/discord-timeout.out" ||
   ! grep -Fxq 'start valheim-server.Beta.service' "$MAINTENANCE_EVENTS"; then
  echo 'FAIL: Discord timeout prevented maintenance or service restoration' >&2
  exit 1
fi

mkdir -p "$VHSERVERDIR/steamapps"
cat > "$VHSERVERDIR/steamapps/appmanifest_896660.acf" <<'EOF'
"AppState"
{
  "appid" "896660"
  "buildid" "12345"
  "InstalledDepots"
  {
    "buildid" "99999"
  }
}
EOF
cat > "$TEST_DIR/app-info" <<'EOF'
"896660"
{
  "common"
  {
    "public"
    {
      "buildid" "99999"
    }
  }
  "depots"
  {
    "branches"
    {
      "default_old"
      {
        "buildid" "54321"
      }
      "public"
      {
        "buildid" "12345"
      }
    }
  }
}
EOF
: > "$MAINTENANCE_EVENTS"
if ! run_server_maintenance --no-update > "$TEST_DIR/build-no-upgrade.out" 2>&1 ||
   ! run_server_maintenance --no-upgrade > "$TEST_DIR/build-no-upgrade.out" 2>&1 ||
   grep -q '^metadata ' "$MAINTENANCE_EVENTS"; then
  echo 'FAIL: restart-only maintenance queried Steam metadata' >&2
  exit 1
fi
: > "$MAINTENANCE_EVENTS"
if FAIL_UPDATE=1 run_server_maintenance --with-update default_old > "$TEST_DIR/build-update-failure.out" 2>&1 ||
   grep -q '^metadata ' "$MAINTENANCE_EVENTS" ||
   ! grep -Fxq 'VSSSTEAMBRANCH=default_old' "$CWD/.env" ||
   ! grep -Fxq 'start valheim-server.Beta.service' "$MAINTENANCE_EVENTS"; then
  echo 'FAIL: failed update queried metadata or did not restore services' >&2
  exit 1
fi
: > "$MAINTENANCE_EVENTS"
if ! run_server_maintenance --with-update public > "$TEST_DIR/build-match.out" 2>&1 ||
   ! grep -Fq 'Installed build 12345 matches the published build for public; multiple branches may share a build.' "$TEST_DIR/build-match.out" ||
   ! grep -Fq '+app_info_update 1 +app_info_print 896660 +exit' "$MAINTENANCE_EVENTS"; then
  echo 'FAIL: installed and published build IDs were not compared' >&2
  exit 1
fi
start_line="$(grep -n '^start ' "$MAINTENANCE_EVENTS" | tail -n 1 | cut -d: -f1)"
metadata_line="$(grep -n '^metadata ' "$MAINTENANCE_EVENTS" | cut -d: -f1)"
if [ "$start_line" -ge "$metadata_line" ]; then
  echo 'FAIL: metadata check delayed service restoration' >&2
  exit 1
fi
: > "$MAINTENANCE_EVENTS"
if ! run_server_maintenance --with-update default_old > "$TEST_DIR/build-mismatch.out" 2>&1 ||
   ! grep -Fq 'Steam build mismatch for default_old: installed 12345, published 54321.' "$TEST_DIR/build-mismatch.out" ||
   ! grep -Fxq 'start valheim-server.Beta.service' "$MAINTENANCE_EVENTS"; then
  echo 'FAIL: build mismatch was not reported non-fatally' >&2
  exit 1
fi
for failure in FAIL_METADATA FAIL_METADATA_TIMEOUT; do
  : > "$MAINTENANCE_EVENTS"
  if ! (export "$failure=1"; run_server_maintenance --with-update public) > "$TEST_DIR/build-failure.out" 2>&1 ||
     ! grep -Fq 'SteamCMD metadata lookup failed or timed out' "$TEST_DIR/build-failure.out" ||
     ! grep -Fxq 'start valheim-server.Beta.service' "$MAINTENANCE_EVENTS"; then
    echo 'FAIL: metadata lookup failure prevented service restoration' >&2
    exit 1
  fi
done
printf 'malformed metadata\n' > "$TEST_DIR/app-info"
if ! run_server_maintenance --with-update public > "$TEST_DIR/build-malformed.out" 2>&1 ||
   ! grep -Fq 'published build ID for public not found (installed: 12345)' "$TEST_DIR/build-malformed.out"; then
  echo 'FAIL: malformed metadata was not reported non-fatally' >&2
  exit 1
fi
rm "$VHSERVERDIR/steamapps/appmanifest_896660.acf"
if ! run_server_maintenance --with-update public > "$TEST_DIR/build-missing.out" 2>&1 ||
   ! grep -Fq 'Steam build check unavailable: cannot read' "$TEST_DIR/build-missing.out"; then
  echo 'FAIL: missing manifest was not reported non-fatally' >&2
  exit 1
fi

echo "multi-server maintenance update OK"
