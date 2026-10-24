#!/usr/bin/env bash
set -euo pipefail
if [[ "${SELECT_FOR_FIGMA_PRIVATE_BUS:-}" != 1 ]]; then
  bus_config=$(mktemp /tmp/select-for-figma-test-bus.XXXXXX.conf)
  cat >"$bus_config" <<'XML'
<busconfig>
  <type>session</type><listen>unix:tmpdir=/tmp</listen><auth>EXTERNAL</auth>
  <policy context="default">
    <allow send_destination="*"/><allow receive_sender="*"/><allow own="*"/>
  </policy>
</busconfig>
XML
  trap 'rm -f "$bus_config"' EXIT
  dbus-run-session --config-file="$bus_config" -- env SELECT_FOR_FIGMA_PRIVATE_BUS=1 bash "$0" "$@"
  exit
fi
# Run inside nix develop. The display and Chromium profile are private.
app_binary="${1:-$PWD/build-flake/select-for-figma}"
app_command=("$app_binary")
if [[ "$app_binary" == --flake ]]; then
  # Build once before starting pointer drivers, and keep the source immutable
  # throughout the suite even if the working tree is edited during a check.
  flake_source=$(nix flake metadata --json --no-write-lock-file . | python3 -c 'import json,sys; print(json.load(sys.stdin)["path"])')
  nix build "path:$flake_source#default" --no-link
  app_command=(nix run "path:$flake_source#default" --)
fi
check_dir=$(mktemp -d /tmp/select-for-figma-ui-check.XXXXXX)
xvfb_binary="${XVFB_BINARY:-Xvfb}"
"$xvfb_binary" -displayfd 3 -screen 0 1200x900x24 -nolisten tcp -ac 3>"$check_dir/display" >"$check_dir/xvfb.log" 2>&1 &
display_pid=$!
python3 tools/auth-fixture.py "$check_dir/port" >"$check_dir/fixture.log" 2>&1 &
fixture_pid=$!
"${SELECT_FOR_FIGMA_NOTIFICATION_FIXTURE:-$PWD/build-flake/notification-fixture}" "$check_dir/notifications-ready" >"$check_dir/notifications.log" 2>&1 &
notification_pid=$!
trap 'kill "$notification_pid" "$fixture_pid" "$display_pid" 2>/dev/null || true' EXIT
for ((i=0; i<100; i++)); do
  if [[ -s "$check_dir/display" && -s "$check_dir/port" && -s "$check_dir/notifications-ready" ]]; then break; fi
  sleep 0.05
done
[[ -s "$check_dir/display" && -s "$check_dir/port" && -s "$check_dir/notifications-ready" ]]
[[ "$(cat "$check_dir/display")" =~ ^[0-9]+$ ]]
export DISPLAY=":$(cat "$check_dir/display")" GDK_BACKEND=x11 GSK_RENDERER=gl
export GIO_USE_VFS=local GTK_A11Y=none GTK_USE_PORTAL=0
unset WAYLAND_DISPLAY
run_check() {
  local name="$1"; shift
  if [[ -n "${SELECT_FOR_FIGMA_CHECKS:-}" && " $SELECT_FOR_FIGMA_CHECKS " != *" $name "* ]]; then return; fi
  local driver_pids=()
  if [[ "$name" == auth-account-* ]]; then
    for step in sign-in account; do
      python3 tools/drag-fixture.py "$check_dir/$name.png.$step.drag.json" >"$check_dir/$name-$step-driver.log" 2>&1 & driver_pids+=("$!")
    done
  fi
  if [[ "$name" == zane-keyboard || "$name" == editor-shortcuts || "$name" == editor-drag-* || "$name" == editor-input || "$name" == keyboard-input || "$name" == file-drop ]]; then python3 tools/drag-fixture.py "$check_dir/$name.png.drag.json" >"$check_dir/$name-driver.log" 2>&1 & driver_pids+=("$!"); fi
  if [[ "$name" == overflow-drag || "$name" == interaction-* || "$name" == drag || "$name" == header-drag || "$name" == middle-click || "$name" == group-create || "$name" == group-header-drag || "$name" == group-overview-drag || "$name" == group-member-drag || "$name" == group-drawer-drag || "$name" == group-tab-drag || "$name" == group-join-drag || "$name" == group-extract-drag || "$name" == group-transfer-drag ]]; then python3 tools/drag-fixture.py "$check_dir/$name.png.drag.json" >"$check_dir/$name-driver.log" 2>&1 & driver_pids+=("$!"); fi
  if [[ "$name" == middle-click ]]; then python3 tools/drag-fixture.py "$check_dir/$name.png.overview.drag.json" >"$check_dir/$name-overview-driver.log" 2>&1 & driver_pids+=("$!"); fi
  if [[ "$name" == group-create ]]; then python3 tools/drag-fixture.py "$check_dir/$name.png.menu.drag.json" >"$check_dir/$name-menu-driver.log" 2>&1 & driver_pids+=("$!"); fi
  export SELECT_FOR_FIGMA_TEST_ZANE_LOG="$check_dir/$name.zane.log"
  if ! timeout 25s "${app_command[@]}" "$@" --software-rendering --screenshot="$check_dir/$name.png" >"$check_dir/$name.log" 2>&1; then
    if [[ "${#driver_pids[@]}" -gt 0 ]]; then kill "${driver_pids[@]}" 2>/dev/null || true; fi
    cat "$check_dir/$name.log"; return 1
  fi
  for pid in "${driver_pids[@]}"; do wait "$pid" || { cat "$check_dir/$name"*driver.log; return 1; }; done
  if rg -q 'CRITICAL|assertion .*failed|Authentication handoff: FAIL|diagnostic: FAIL' "$check_dir/$name.log"; then
    cat "$check_dir/$name.log"; return 1
  fi
  rg 'Header height:|Tab strip:|Narrow header:|diagnostic:|Authentication handoff:' "$check_dir/$name.log"
}
run_instance_check() {
  local name="$1" mode="$2"
  if [[ -n "${SELECT_FOR_FIGMA_CHECKS:-}" && " $SELECT_FOR_FIGMA_CHECKS " != *" $name "* ]]; then return; fi
  "${SELECT_FOR_FIGMA_INSTANCE_FIXTURE:-$PWD/build-flake/instance-fixture}" "$mode" "$check_dir/$name.ready" >"$check_dir/$name-primary.log" 2>&1 &
  local primary_pid=$!
  for ((i=0; i<100; i++)); do
    if [[ -s "$check_dir/$name.ready" ]]; then break; fi
    sleep 0.05
  done
  local status=0 valid=0
  timeout 25s "${app_command[@]}" --render-test --software-rendering >"$check_dir/$name.log" 2>&1 || status=$?
  if [[ "$mode" == same ]]; then
    if [[ "$status" == 0 ]] && rg -q '^Forwarded activation: PASS$' "$check_dir/$name-primary.log"; then valid=1; fi
  else
    if [[ "$status" == 1 ]] && rg -q 'An older Select for Figma process is still running' "$check_dir/$name.log" && rg -q "kill -TERM $primary_pid" "$check_dir/$name.log" && ! rg -q 'Forwarded activation' "$check_dir/$name-primary.log"; then valid=1; fi
  fi
  kill "$primary_pid" 2>/dev/null || true
  wait "$primary_pid" 2>/dev/null || true
  if [[ "$valid" != 1 ]]; then cat "$check_dir/$name.log" "$check_dir/$name-primary.log"; return 1; fi
  printf '%s diagnostic: PASS\n' "$name"
}
run_instance_check instance-stale legacy
run_instance_check instance-forward same
SELECT_FOR_FIGMA_TEST_ZANE=1 SELECT_FOR_FIGMA_TEST_CODEX="$PWD/tools/zane-fixture.py" run_check zane --render-test
SELECT_FOR_FIGMA_TEST_ZANE=1 SELECT_FOR_FIGMA_TEST_ZANE_SPEECH=1 SELECT_FOR_FIGMA_TEST_CODEX="$PWD/tools/zane-fixture.py" run_check zane-speech --render-test
SELECT_FOR_FIGMA_TEST_ZANE=1 SELECT_FOR_FIGMA_TEST_ZANE_MODELS=1 SELECT_FOR_FIGMA_TEST_CODEX="$PWD/tools/zane-fixture.py" run_check zane-models --render-test
SELECT_FOR_FIGMA_TEST_ZANE=1 SELECT_FOR_FIGMA_TEST_ZANE_CURSOR=1 SELECT_FOR_FIGMA_TEST_CODEX="$PWD/tools/zane-fixture.py" run_check zane-cursor --render-test
SELECT_FOR_FIGMA_TEST_ZANE=1 SELECT_FOR_FIGMA_TEST_ZANE_CURSOR=1 SELECT_FOR_FIGMA_TEST_ZANE_ACTIONS=1 SELECT_FOR_FIGMA_TEST_CODEX="$PWD/tools/zane-fixture.py" run_check zane-actions --render-test
SELECT_FOR_FIGMA_TEST_ZANE=1 SELECT_FOR_FIGMA_TEST_ZANE_USER_MODE=1 SELECT_FOR_FIGMA_TEST_CODEX="$PWD/tools/zane-fixture.py" run_check zane-user-mode --render-test
SELECT_FOR_FIGMA_TEST_ZANE=1 SELECT_FOR_FIGMA_TEST_ZANE_USER_MODE=1 SELECT_FOR_FIGMA_TEST_ZANE_USER_INPUT=1 SELECT_FOR_FIGMA_TEST_CODEX="$PWD/tools/zane-fixture.py" run_check zane-user-input --render-test
SELECT_FOR_FIGMA_TEST_ZANE=1 SELECT_FOR_FIGMA_TEST_ZANE_SCRIPT=1 SELECT_FOR_FIGMA_TEST_ZANE_CANVAS_SCRIPT=1 SELECT_FOR_FIGMA_TEST_CODEX="$PWD/tools/zane-fixture.py" run_check zane-canvas-script --render-test
SELECT_FOR_FIGMA_TEST_ZANE=1 SELECT_FOR_FIGMA_TEST_ZANE_SCRIPT=1 SELECT_FOR_FIGMA_TEST_ZANE_CANVAS_SCRIPT=1 SELECT_FOR_FIGMA_TEST_ZANE_USER_MODE=1 SELECT_FOR_FIGMA_TEST_ZANE_USER_INPUT=1 SELECT_FOR_FIGMA_TEST_CODEX="$PWD/tools/zane-fixture.py" run_check zane-user-canvas-script --render-test
SELECT_FOR_FIGMA_TEST_ZANE=1 SELECT_FOR_FIGMA_TEST_ZANE_SCRIPT=1 SELECT_FOR_FIGMA_TEST_CODEX="$PWD/tools/zane-fixture.py" run_check zane-script --render-test
SELECT_FOR_FIGMA_TEST_ZANE=1 SELECT_FOR_FIGMA_TEST_ZANE_SCRIPT=1 SELECT_FOR_FIGMA_TEST_ZANE_USER_MODE=1 SELECT_FOR_FIGMA_TEST_ZANE_USER_INPUT=1 SELECT_FOR_FIGMA_TEST_CODEX="$PWD/tools/zane-fixture.py" run_check zane-user-script --render-test
SELECT_FOR_FIGMA_TEST_ZANE=1 SELECT_FOR_FIGMA_TEST_ZANE_CURSOR=1 SELECT_FOR_FIGMA_TEST_ZANE_FOLLOWUP=1 SELECT_FOR_FIGMA_TEST_CODEX="$PWD/tools/zane-fixture.py" run_check zane-followup --render-test
SELECT_FOR_FIGMA_TEST_ZANE=1 SELECT_FOR_FIGMA_TEST_CODEX="$PWD/tools/zane-fixture.py" SELECT_FOR_FIGMA_TEST_ZANE_API="http://127.0.0.1:$(cat "$check_dir/port")/zane/comments" run_check zane-comments --render-test
SELECT_FOR_FIGMA_TEST_ZANE=1 SELECT_FOR_FIGMA_TEST_ZANE_NATIVE=1 SELECT_FOR_FIGMA_TEST_CODEX="$PWD/tools/zane-fixture.py" run_check zane-native --render-test
SELECT_FOR_FIGMA_TEST_ZANE=1 SELECT_FOR_FIGMA_TEST_ZANE_NATIVE=1 SELECT_FOR_FIGMA_TEST_ZANE_SITE_HOOKS=1 SELECT_FOR_FIGMA_TEST_CODEX="$PWD/tools/zane-fixture.py" run_check zane-site-hooks --render-test
SELECT_FOR_FIGMA_TEST_ZANE=1 SELECT_FOR_FIGMA_TEST_ZANE_NATIVE=1 SELECT_FOR_FIGMA_TEST_ZANE_SITE_HOOKS=1 SELECT_FOR_FIGMA_TEST_ZANE_KEYBOARD=1 SELECT_FOR_FIGMA_TEST_CODEX="$PWD/tools/zane-fixture.py" run_check zane-keyboard --render-test
SELECT_FOR_FIGMA_TEST_CREATION_RACE=1 SELECT_FOR_FIGMA_TEST_ZANE=1 SELECT_FOR_FIGMA_TEST_CODEX="$PWD/tools/zane-fixture.py" run_check creation-race --render-test
SELECT_FOR_FIGMA_TEST_ZANE=1 SELECT_FOR_FIGMA_TEST_ZANE_CANCEL=1 SELECT_FOR_FIGMA_TEST_CODEX="$PWD/tools/zane-fixture.py" run_check zane-cancel --render-test
SELECT_FOR_FIGMA_TEST_ZANE=1 SELECT_FOR_FIGMA_TEST_ZANE_RECOVER=1 SELECT_FOR_FIGMA_TEST_CODEX="$PWD/tools/zane-fixture.py" run_check zane-recover --render-test
SELECT_FOR_FIGMA_TEST_LOGIN_SEARCH=1 run_check native --self-test
SELECT_FOR_FIGMA_TEST_NARROW=1 run_check narrow --self-test
SELECT_FOR_FIGMA_TEST_SHORTCUTS=1 run_check shortcuts --self-test
SELECT_FOR_FIGMA_TEST_ABOUT=1 run_check about --self-test
SELECT_FOR_FIGMA_TEST_GROUPS=1 run_check groups --self-test
SELECT_FOR_FIGMA_TEST_GROUP_CREATION=1 run_check group-create --self-test
SELECT_FOR_FIGMA_TEST_GHOST_GROUPS=1 run_check ghost-groups --self-test
SELECT_FOR_FIGMA_TEST_OVERFLOW=1 run_check overflow --self-test
SELECT_FOR_FIGMA_TEST_OVERFLOW=1 SELECT_FOR_FIGMA_TEST_OVERFLOW_DRAG=1 run_check overflow-drag --self-test
SELECT_FOR_FIGMA_TEST_OVERFLOW=1 SELECT_FOR_FIGMA_TEST_OVERFLOW_GROUP=1 run_check overflow-group --self-test
SELECT_FOR_FIGMA_TEST_DRAG_INTERACTION=1 run_check interaction-tab-header --self-test
SELECT_FOR_FIGMA_TEST_DRAG_INTERACTION=1 SELECT_FOR_FIGMA_TEST_INTERACTION_OVERVIEW=1 run_check interaction-tab-overview --self-test
SELECT_FOR_FIGMA_TEST_DRAG_INTERACTION=1 SELECT_FOR_FIGMA_TEST_INTERACTION_WHOLE=1 run_check interaction-group-header --self-test
SELECT_FOR_FIGMA_TEST_DRAG_INTERACTION=1 SELECT_FOR_FIGMA_TEST_INTERACTION_WHOLE=1 SELECT_FOR_FIGMA_TEST_INTERACTION_OVERVIEW=1 run_check interaction-group-overview --self-test
SELECT_FOR_FIGMA_TEST_DRAG_INTERACTION=1 SELECT_FOR_FIGMA_TEST_INTERACTION_UNGROUP=1 SELECT_FOR_FIGMA_TEST_INTERACTION_OVERVIEW=1 run_check interaction-ungroup --self-test
SELECT_FOR_FIGMA_TEST_DRAG_INTERACTION=1 SELECT_FOR_FIGMA_TEST_INTERACTION_MERGE=1 run_check interaction-merge-header --self-test
SELECT_FOR_FIGMA_TEST_DRAG_INTERACTION=1 SELECT_FOR_FIGMA_TEST_INTERACTION_MERGE=1 SELECT_FOR_FIGMA_TEST_INTERACTION_OVERVIEW=1 run_check interaction-merge-overview --self-test
SELECT_FOR_FIGMA_TEST_GROUP_DRAG=1 run_check group-header-drag --self-test
SELECT_FOR_FIGMA_TEST_GROUP_DRAG=1 SELECT_FOR_FIGMA_TEST_GROUP_DRAG_OVERVIEW=1 run_check group-overview-drag --self-test
SELECT_FOR_FIGMA_TEST_GROUP_DRAG=1 SELECT_FOR_FIGMA_TEST_GROUP_DRAG_MEMBERS=1 run_check group-member-drag --self-test
SELECT_FOR_FIGMA_TEST_GROUP_DRAG=1 SELECT_FOR_FIGMA_TEST_GROUP_DRAG_OVERVIEW=1 SELECT_FOR_FIGMA_TEST_GROUP_DRAG_MEMBERS=1 run_check group-drawer-drag --self-test
SELECT_FOR_FIGMA_TEST_GROUP_DRAG=1 SELECT_FOR_FIGMA_TEST_GROUP_DRAG_PLAIN=1 run_check group-tab-drag --self-test
SELECT_FOR_FIGMA_TEST_GROUP_DRAG=1 SELECT_FOR_FIGMA_TEST_GROUP_DRAG_OVERVIEW=1 SELECT_FOR_FIGMA_TEST_GROUP_DRAG_JOIN=1 run_check group-join-drag --self-test
SELECT_FOR_FIGMA_TEST_GROUP_DRAG=1 SELECT_FOR_FIGMA_TEST_GROUP_DRAG_OVERVIEW=1 SELECT_FOR_FIGMA_TEST_GROUP_DRAG_MEMBERS=1 SELECT_FOR_FIGMA_TEST_GROUP_DRAG_PLAIN=1 run_check group-extract-drag --self-test
SELECT_FOR_FIGMA_TEST_GROUP_DRAG=1 SELECT_FOR_FIGMA_TEST_GROUP_DRAG_OVERVIEW=1 SELECT_FOR_FIGMA_TEST_GROUP_DRAG_MEMBERS=1 SELECT_FOR_FIGMA_TEST_GROUP_DRAG_JOIN=1 run_check group-transfer-drag --self-test
SELECT_FOR_FIGMA_TEST_TAB_CHROME=1 run_check tab-chrome --self-test
SELECT_FOR_FIGMA_TEST_MIDDLE_CLICK=1 run_check middle-click --self-test
SELECT_FOR_FIGMA_TEST_COPY_RESTORE=1 run_check tab-copy-restore --self-test
SELECT_FOR_FIGMA_TEST_TAB_OPEN_CONTEXT=1 run_check tab-open-context --render-test
SELECT_FOR_FIGMA_TEST_TAB_COPIES=1 run_check tab-copies --render-test
SELECT_FOR_FIGMA_TEST_NEW_FILE_ROUTING=1 run_check new-file-routing --self-test
SELECT_FOR_FIGMA_TEST_OVERVIEW_NEW_TAB=1 run_check overview-new-tab --self-test
SELECT_FOR_FIGMA_TEST_DOWNLOADS=1 run_check downloads --self-test
SELECT_FOR_FIGMA_TEST_HOME_CARD=1 run_check home --self-test
SELECT_FOR_FIGMA_TEST_TAB_SLIDE=1 run_check tab-slide --render-test
SELECT_FOR_FIGMA_TEST_TAB_SWITCHER=1 run_check tab-switcher --render-test
SELECT_FOR_FIGMA_TEST_EDITOR_THEME=1 run_check editor-theme --render-test
SELECT_FOR_FIGMA_TEST_RENDER_OVERVIEW=1 run_check overview --render-test
SELECT_FOR_FIGMA_TEST_RENDER_OVERVIEW=1 SELECT_FOR_FIGMA_TEST_RENDER_GROUPS=1 run_check group-previews --render-test
SELECT_FOR_FIGMA_TEST_RENDER_OVERVIEW=1 SELECT_FOR_FIGMA_TEST_RENDER_GROUPS=1 SELECT_FOR_FIGMA_TEST_DRAWER_LAYOUT=1 run_check drawer-layout --render-test
SELECT_FOR_FIGMA_TEST_RENDER_OVERVIEW=1 SELECT_FOR_FIGMA_TEST_DRAG=1 run_check drag --render-test
SELECT_FOR_FIGMA_TEST_RENDER_OVERVIEW=1 SELECT_FOR_FIGMA_TEST_DRAG=1 SELECT_FOR_FIGMA_TEST_HEADER_DRAG=1 run_check header-drag --render-test
SELECT_FOR_FIGMA_TEST_RENDER_STATE=1 run_check render-state --render-test
SELECT_FOR_FIGMA_TEST_PAGE_ZOOM=1 run_check page-zoom --render-test
SELECT_FOR_FIGMA_TEST_PREVIEW_WINDOWS=1 run_check preview-windows --render-test
SELECT_FOR_FIGMA_TEST_EDITOR_SHORTCUTS=1 run_check editor-shortcuts --render-test
SELECT_FOR_FIGMA_TEST_EDITOR_DRAG=1 SELECT_FOR_FIGMA_TEST_SIDEBAR_DRAG=1 run_check editor-drag-sidebar --render-test
SELECT_FOR_FIGMA_TEST_EDITOR_DRAG=1 run_check editor-drag-pointer --render-test
SELECT_FOR_FIGMA_TEST_EDITOR_DRAG=1 SELECT_FOR_FIGMA_TEST_EDITOR_DRAG_HTML5=1 run_check editor-drag-html5 --render-test
SELECT_FOR_FIGMA_TEST_EDITOR_DRAG=1 SELECT_FOR_FIGMA_TEST_EDITOR_DRAG_CANCEL=1 run_check editor-drag-cancel --render-test
SELECT_FOR_FIGMA_TEST_EDITOR_INPUT=1 run_check editor-input --render-test
GTK_IM_MODULE=simple SELECT_FOR_FIGMA_TEST_KEYBOARD_INPUT=1 run_check keyboard-input --render-test
SELECT_FOR_FIGMA_TEST_FILE_DROP=1 run_check file-drop --render-test
SELECT_FOR_FIGMA_TEST_COPY=1 run_check copy --render-test
SELECT_FOR_FIGMA_TEST_CLIPBOARD=1 SELECT_FOR_FIGMA_TEST_CURSOR=1 run_check render --render-test
GDK_SCALE=2 SELECT_FOR_FIGMA_TEST_NARROW=1 SELECT_FOR_FIGMA_TEST_CLIPBOARD=1 SELECT_FOR_FIGMA_TEST_CURSOR=1 run_check render-scale2 --render-test
export SELECT_FOR_FIGMA_AUTH_TEST_URL="http://127.0.0.1:$(cat "$check_dir/port")/profile?role=main"
SELECT_FOR_FIGMA_TEST_ZANE_ACCOUNT=1 run_check zane-account --auth-test
export SELECT_FOR_FIGMA_AUTH_TEST_URL="http://127.0.0.1:$(cat "$check_dir/port")/start/close"
run_check auth-close --auth-test
export SELECT_FOR_FIGMA_AUTH_TEST_URL="http://127.0.0.1:$(cat "$check_dir/port")/start/blank"
run_check auth-blank --auth-test
export SELECT_FOR_FIGMA_AUTH_TEST_URL="http://127.0.0.1:$(cat "$check_dir/port")/start/account-close"
SELECT_FOR_FIGMA_TEST_AUTH_ACCOUNT=1 run_check auth-account-close --auth-test
export SELECT_FOR_FIGMA_AUTH_TEST_URL="http://127.0.0.1:$(cat "$check_dir/port")/start/account-blank"
SELECT_FOR_FIGMA_TEST_AUTH_ACCOUNT=1 run_check auth-account-blank --auth-test
export SELECT_FOR_FIGMA_AUTH_TEST_URL="http://127.0.0.1:$(cat "$check_dir/port")/notifications"
SELECT_FOR_FIGMA_TEST_NOTIFICATIONS=1 run_check notifications --auth-test
if [[ -z "${SELECT_FOR_FIGMA_CHECKS:-}" || " $SELECT_FOR_FIGMA_CHECKS " == *" notifications "* ]]; then
  rg -q '^Native notification received$' "$check_dir/notifications.log"
  rg -q '^Chromium notification received$' "$check_dir/notifications.log"
  printf 'Native and Chromium notification delivery: PASS\n'
fi
printf 'UI check artifacts: %s\n' "$check_dir"
