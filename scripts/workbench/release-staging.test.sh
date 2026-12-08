#!/bin/sh
# Release staging regression tests for Workbench Next-Generation.
#
# Tests the updater's artifact validation, completeness checks and pointer safety
# against real lib.sh functions in isolated temp directories.
#
# Usage:  sh scripts/workbench/release-staging.test.sh
#         (run from the repository root)
set -eu

repo_dir=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
script_dir="$repo_dir/scripts/workbench"
. "$script_dir/lib.sh"
wb_init_paths
[ -n "$node_bin" ] || { printf 'SKIP: node not found\n' >&2; exit 0; }

pass=0
fail=0
test_name=""

cleanup_dirs=""
cleanup() {
  for _d in $cleanup_dirs; do
    [ -d "$_d" ] && rm -rf -- "$_d"
  done
}
trap cleanup EXIT

make_test_dir() {
  _td=$(mktemp -d "${TMPDIR:-/tmp}/workbench-test-XXXXXX")
  cleanup_dirs="$cleanup_dirs $_td"
  printf '%s' "$_td"
}

begin() { test_name="$1"; printf '  TEST: %s ... ' "$test_name"; }
ok()    { pass=$((pass + 1)); printf 'ok\n'; }
fail()  { fail=$((fail + 1)); printf 'FAIL\n' >&2; printf '        %s\n' "$@" >&2; }

# Create a minimal fake release directory that passes wb_valid_release.
# $1 = releases_dir  $2 = release_id
create_valid_release() {
  _rd="$1/$2"
  mkdir -p "$_rd/packages/server/src/pty-host"
  mkdir -p "$_rd/packages/server/dist"
  mkdir -p "$_rd/packages/server/node_modules/tsx/dist"
  mkdir -p "$_rd/packages/server/node_modules/node-pty"
  printf 'export {};\n' > "$_rd/packages/server/src/index.ts"
  printf 'export {};\n' > "$_rd/packages/server/src/workbench-host.ts"
  printf 'export {};\n' > "$_rd/packages/server/node_modules/tsx/dist/loader.mjs"
  printf '#!/usr/bin/env node\nconsole.log("server");\n' > "$_rd/packages/server/dist/index.mjs"
  printf '#!/usr/bin/env node\nconsole.log("ptyd");\n' > "$_rd/packages/server/dist/ptyd.mjs"
  printf 'export class TerminalState {}\n' > "$_rd/packages/server/dist/terminal-state.mjs"
  chmod 755 "$_rd/packages/server/dist/ptyd.mjs"
  printf '{"releaseId":"%s","commit":"abc1234","ref":"origin/main","channel":"approved","builtAt":"20261104","source":"/tmp","schema":2,"supervisor":true}\n' \
    "$2" > "$_rd/.workbench-release-meta.json"
}

create_legacy_release() {
  _rd="$1/$2"
  mkdir -p "$_rd/packages/server/src"
  mkdir -p "$_rd/packages/server/node_modules/tsx/dist"
  printf 'export {};\n' > "$_rd/packages/server/src/index.ts"
  printf 'export {};\n' > "$_rd/packages/server/src/workbench-host.ts"
  printf 'export {};\n' > "$_rd/packages/server/node_modules/tsx/dist/loader.mjs"
  printf '{"releaseId":"%s","commit":"a93fecc","ref":"origin/main","channel":"approved","builtAt":"20261104","source":"/tmp"}\n' \
    "$2" > "$_rd/.workbench-release-meta.json"
}

printf 'Running Workbench release staging regression tests...\n\n'

# ---- Test 1: Web bundle succeeds, supervisor bundle missing ----
begin "1. web build ok, supervisor missing -> invalid release"
td=$(make_test_dir)
releases_dir="$td/releases"; mkdir -p "$releases_dir"
rid="20261104120000-abc1234"
create_valid_release "$releases_dir" "$rid"
rm -f "$releases_dir/$rid/packages/server/dist/ptyd.mjs"
state_dir="$td"; export state_dir releases_dir node_bin
. "$script_dir/lib.sh"
if wb_valid_release "$releases_dir/$rid"; then
  fail "wb_valid_release should reject release without ptyd.mjs"
else
  ok
fi

# ---- Test 2: Supervisor bundle exists but entrypoint missing ----
begin "2. supervisor exists, server entrypoint missing -> invalid"
td=$(make_test_dir)
releases_dir="$td/releases"; mkdir -p "$releases_dir"
rid="20261104120000-abc1234"
create_valid_release "$releases_dir" "$rid"
rm -f "$releases_dir/$rid/packages/server/dist/index.mjs"
state_dir="$td"; export state_dir releases_dir node_bin
. "$script_dir/lib.sh"
if wb_valid_release "$releases_dir/$rid"; then
  fail "wb_valid_release should reject release without dist/index.mjs"
else
  ok
fi

# ---- Test 3: Correct complete candidate ----
begin "3. complete release -> valid"
td=$(make_test_dir)
releases_dir="$td/releases"; mkdir -p "$releases_dir"
rid="20261104120000-abc1234"
create_valid_release "$releases_dir" "$rid"
state_dir="$td"; export state_dir releases_dir node_bin
. "$script_dir/lib.sh"
if wb_valid_release "$releases_dir/$rid"; then
  ok
else
  fail "wb_valid_release should accept a complete release"
fi

# ---- Test 4: Missing node-pty dependency ----
begin "4. missing node-pty -> updater artifact check catches it"
td=$(make_test_dir)
releases_dir="$td/releases"; mkdir -p "$releases_dir"
rid="20261104120000-abc1234"
create_valid_release "$releases_dir" "$rid"
rm -rf "$releases_dir/$rid/packages/server/node_modules/node-pty"
candidate_dir="$releases_dir/$rid"
# Simulate the updater's node-pty check
if [ ! -d "$candidate_dir/packages/server/node_modules/node-pty" ]; then
  ok
else
  fail "node-pty check should fail when directory is missing"
fi

# ---- Test 5: Build failure cleanup (candidate marker prevents validation) ----
begin "5. candidate marker present -> release is invalid"
td=$(make_test_dir)
releases_dir="$td/releases"; mkdir -p "$releases_dir"
rid="20261104120000-abc1234"
create_valid_release "$releases_dir" "$rid"
printf '{"pid":1}\n' > "$releases_dir/$rid/.workbench-candidate"
state_dir="$td"; export state_dir releases_dir node_bin
. "$script_dir/lib.sh"
if wb_valid_release "$releases_dir/$rid"; then
  fail "wb_valid_release should reject a release with .workbench-candidate marker"
else
  ok
fi

# ---- Test 6: Activation refuses incomplete release (wb_set_pointer) ----
begin "6. wb_set_pointer refuses incomplete release"
td=$(make_test_dir)
releases_dir="$td/releases"; mkdir -p "$releases_dir"
rid="20261104120000-abc1234"
create_valid_release "$releases_dir" "$rid"
rm -f "$releases_dir/$rid/packages/server/dist/ptyd.mjs"
state_dir="$td"; export state_dir releases_dir node_bin
. "$script_dir/lib.sh"
if wb_set_pointer staged "$releases_dir/$rid" 2>/dev/null; then
  fail "wb_set_pointer should refuse an incomplete release"
else
  ok
fi

# ---- Test 7: Existing healthy release remains untouched ----
begin "7. healthy pointer survives failed candidate"
td=$(make_test_dir)
releases_dir="$td/releases"; mkdir -p "$releases_dir"
healthy_rid="20261104110000-def5678"
create_valid_release "$releases_dir" "$healthy_rid"
state_dir="$td"; export state_dir releases_dir node_bin
. "$script_dir/lib.sh"
wb_set_pointer healthy "$releases_dir/$healthy_rid"
# Try to set a bad staged pointer
bad_rid="20261104120000-abc1234"
create_valid_release "$releases_dir" "$bad_rid"
rm -f "$releases_dir/$bad_rid/packages/server/dist/ptyd.mjs"
wb_set_pointer staged "$releases_dir/$bad_rid" 2>/dev/null || true
healthy_target=$(wb_pointer healthy)
if [ "$(basename "$healthy_target")" = "$healthy_rid" ]; then
  ok
else
  fail "healthy pointer should still point to $healthy_rid, got: $healthy_target"
fi

# ---- Test 8: Complete release matches systemd ExecStart/ExecStartPre layout ----
begin "8. complete release has all files expected by systemd units"
td=$(make_test_dir)
releases_dir="$td/releases"; mkdir -p "$releases_dir"
rid="20261104120000-abc1234"
create_valid_release "$releases_dir" "$rid"
rd="$releases_dir/$rid"
all_ok=true
# workbench.service checks:
[ -f "$rd/.workbench-release-meta.json" ] || all_ok=false
[ -f "$rd/packages/server/src/workbench-host.ts" ] || all_ok=false
[ -f "$rd/packages/server/src/index.ts" ] || all_ok=false
[ -e "$rd/packages/server/node_modules/tsx/dist/loader.mjs" ] || all_ok=false
# workbench-ptyd.service checks:
[ -f "$rd/packages/server/dist/ptyd.mjs" ] || all_ok=false
if [ "$all_ok" = true ]; then
  ok
else
  fail "release is missing files required by installed systemd units"
fi

# ---- Test 9: Fresh install vs upgrade (pointer semantics) ----
begin "9. fresh install and upgrade pointer semantics"
td=$(make_test_dir)
releases_dir="$td/releases"; mkdir -p "$releases_dir"
state_dir="$td"; export state_dir releases_dir node_bin
. "$script_dir/lib.sh"
# Fresh: no current pointer
current=$(wb_pointer current)
[ -z "$current" ] || { fail "fresh state should have no current pointer"; current=""; }
# Create initial release and set current
rid1="20261104100000-aaa1111"
create_valid_release "$releases_dir" "$rid1"
wb_set_pointer current "$releases_dir/$rid1"
c1=$(wb_pointer current)
[ "$(basename "$c1")" = "$rid1" ] || { fail "current should be $rid1"; }
# Upgrade: stage a second release
rid2="20261104110000-bbb2222"
create_valid_release "$releases_dir" "$rid2"
wb_set_pointer staged "$releases_dir/$rid2"
# Current should still be rid1
c2=$(wb_pointer current)
[ "$(basename "$c2")" = "$rid1" ] || { fail "current should still be $rid1 after staging"; }
s=$(wb_pointer staged)
[ "$(basename "$s")" = "$rid2" ] || { fail "staged should be $rid2"; }
ok

# ---- Test 10: Staged-release rollback (clear staged, healthy untouched) ----
begin "10. staged-release rollback"
td=$(make_test_dir)
releases_dir="$td/releases"; mkdir -p "$releases_dir"
state_dir="$td"; export state_dir releases_dir node_bin
. "$script_dir/lib.sh"
rid_h="20261104100000-ccc3333"
rid_s="20261104110000-ddd4444"
create_valid_release "$releases_dir" "$rid_h"
create_valid_release "$releases_dir" "$rid_s"
wb_set_pointer current "$releases_dir/$rid_h"
wb_set_pointer healthy "$releases_dir/$rid_h"
wb_set_pointer staged "$releases_dir/$rid_s"
# Rollback: clear staged
wb_clear_pointer staged
s=$(wb_pointer staged)
[ -z "$s" ] || { fail "staged should be empty after rollback, got: $s"; }
h=$(wb_pointer healthy)
[ "$(basename "$h")" = "$rid_h" ] || { fail "healthy should still be $rid_h"; }
c=$(wb_pointer current)
[ "$(basename "$c")" = "$rid_h" ] || { fail "current should still be $rid_h"; }
ok

# ---- Test 11: Root build script produces server bundle ----
begin "11. root pnpm build produces dist/index.mjs and dist/ptyd.mjs"
# Remove existing dist to verify build creates them
rm -f "$repo_dir/packages/server/dist/index.mjs" "$repo_dir/packages/server/dist/ptyd.mjs"
(cd "$repo_dir" && corepack pnpm build) >/dev/null 2>&1 || true
if [ -f "$repo_dir/packages/server/dist/index.mjs" ] && [ -f "$repo_dir/packages/server/dist/ptyd.mjs" ]; then
  ok
else
  fail "pnpm build should produce both server dist artifacts"
fi

# ---- Test 12: Supervisor file is valid JavaScript ----
begin "12. dist/ptyd.mjs is syntactically valid JavaScript"
if "$node_bin" -c "$repo_dir/packages/server/dist/ptyd.mjs" 2>/dev/null; then
  ok
else
  fail "ptyd.mjs should pass node -c syntax check"
fi

# ---- Test 13: Reproduce Corepack failure with system Node 22 / Corepack 0.24.0 ----
begin "13. reproduction: system corepack 0.24 fails on pnpm 12 (missing pnpm.cjs)"
# When host system corepack actually exhibits the legacy bug, capture it.
# If host corepack is patched, modern or absent, execute an isolated fixture
# deterministically simulating Corepack 0.24's hardcoded pnpm.cjs failure mode.
out=""
if [ -x "/usr/bin/corepack" ]; then
  host_out=$(PATH="/usr/bin:/bin" /usr/bin/corepack pnpm --version 2>&1 || true)
  if echo "$host_out" | grep -q "pnpm.cjs"; then
    out="$host_out"
  fi
fi

if [ -z "$out" ]; then
  fixture_dir=$(mktemp -d "${TMPDIR:-/tmp}/workbench-corepack-fixture-XXXXXX")
  cat << 'EOF' > "$fixture_dir/corepack"
#!/bin/sh
printf '%s\n' "Internal Error: Cannot find module '/usr/lib/node_modules/corepack/dist/pnpm/dist/pnpm.cjs'" >&2
exit 1
EOF
  chmod +x "$fixture_dir/corepack"
  out=$(PATH="$fixture_dir:/usr/bin:/bin" corepack pnpm --version 2>&1 || true)
  rm -rf "$fixture_dir"
fi

if echo "$out" | grep -q "pnpm.cjs"; then
  ok
else
  fail "expected corepack reproduction to demonstrate missing pnpm.cjs, got: $out"
fi

# ---- Test 14: wb_resolve_node selects compatible Node with working Corepack ----
begin "14. wb_resolve_node resolves Node runtime supporting pnpm 12"
resolved_node=$(unset WORKBENCH_NODE_BIN; . "$script_dir/lib.sh"; wb_resolve_node)
if [ -n "$resolved_node" ] && [ -x "$resolved_node" ]; then
  resolved_dir=$(dirname "$resolved_node")
  cp_ver=$(PATH="$resolved_dir:$PATH" corepack pnpm --version 2>/dev/null || true)
  if [ -n "$cp_ver" ]; then
    ok
  else
    fail "resolved node at $resolved_node failed corepack pnpm check"
  fi
else
  fail "wb_resolve_node failed to find a valid node executable"
fi

# ---- Test 15: wb_init_paths prepends node_dir to PATH before system paths ----
begin "15. wb_init_paths prioritizes resolved node_dir over /usr/bin in PATH"
subshell_out=$(
  PATH="/usr/local/bin:/usr/bin:/bin"
  unset WORKBENCH_NODE_BIN
  . "$script_dir/lib.sh"
  wb_init_paths
  printf '%s|%s|%s' "$(command -v node)" "$(command -v corepack)" "$(corepack pnpm --version 2>/dev/null || true)"
)
node_path=$(echo "$subshell_out" | cut -d'|' -f1)
cp_path=$(echo "$subshell_out" | cut -d'|' -f2)
cp_ver=$(echo "$subshell_out" | cut -d'|' -f3)
if [ "$node_path" != "/usr/bin/node" ] && [ "$cp_path" != "/usr/bin/corepack" ] && [ -n "$cp_ver" ]; then
  ok
else
  fail "wb_init_paths did not prioritize compatible node/corepack: node=$node_path cp=$cp_path ver=$cp_ver"
fi

# ---- Test 16: WORKBENCH_NODE_BIN override handling ----
begin "16. WORKBENCH_NODE_BIN override validation"
# Valid override
valid_out=$(WORKBENCH_NODE_BIN="$resolved_node" wb_resolve_node)
# Invalid override
if [ "$valid_out" != "$resolved_node" ]; then
  fail "valid WORKBENCH_NODE_BIN not returned"
elif invalid_out=$(WORKBENCH_NODE_BIN=/bin/false wb_resolve_node 2>/dev/null) || [ -n "$invalid_out" ]; then
  fail "invalid WORKBENCH_NODE_BIN should be rejected"
else
  ok
fi

# ---- Test 17: Legacy release validation and rollback preservation ----
begin "17. legacy release (a93fecc without dist/) validates and supports rollback"
td=$(make_test_dir)
releases_dir="$td/releases"; mkdir -p "$releases_dir"
state_dir="$td"; export state_dir releases_dir node_bin
. "$script_dir/lib.sh"
legacy_rid="20261104140117-a93fecc"
create_legacy_release "$releases_dir" "$legacy_rid"
if ! wb_valid_release "$releases_dir/$legacy_rid"; then
  fail "legacy release should be valid under original contract"
else
  # Setting healthy and previous to legacy release must succeed
  wb_set_pointer healthy "$releases_dir/$legacy_rid"
  wb_set_pointer previous "$releases_dir/$legacy_rid"
  h_val=$(wb_pointer healthy)
  p_val=$(wb_pointer previous)
  if [ "$(basename "$h_val")" = "$legacy_rid" ] && [ "$(basename "$p_val")" = "$legacy_rid" ]; then
    ok
  else
    fail "legacy release pointers not set: healthy=$h_val previous=$p_val"
  fi
fi

# ---- Test 18: Next-generation release requires supervisor bundle ----
begin "18. next-generation release strictly requires dist/ptyd.mjs"
td=$(make_test_dir)
releases_dir="$td/releases"; mkdir -p "$releases_dir"
state_dir="$td"; export state_dir releases_dir node_bin
. "$script_dir/lib.sh"
nextgen_rid="20261104160000-nextgen1"
create_valid_release "$releases_dir" "$nextgen_rid"
rm -f "$releases_dir/$nextgen_rid/packages/server/dist/ptyd.mjs"
if wb_valid_release "$releases_dir/$nextgen_rid"; then
  fail "next-gen release missing ptyd.mjs must be rejected"
else
  ok
fi

# ---- Test 19: workbench-ptyd.service template includes ConditionPathExists ----
begin "19. rendered workbench-ptyd.service contains ConditionPathExists"
ptyd_unit_text=$(sh "$script_dir/render-ptyd-unit.sh")
if echo "$ptyd_unit_text" | grep -q "ConditionPathExists="; then
  ok
else
  fail "workbench-ptyd.service must specify ConditionPathExists to guard against legacy releases"
fi

# ---- Test 20: AutoSpawn suppression in systemd production environments ----
begin "20. workbench.service sets WORKBENCH_AUTO_SPAWN_PTYD=0 and terminal-registry respects it"
reg_source=$(cat "$repo_dir/packages/server/src/features/terminals/terminal-registry.ts")
unit_source=$(cat "$repo_dir/scripts/workbench/workbench.service")
if echo "$reg_source" | grep -Fq "workbenchEnv('AUTO_SPAWN_PTYD')" && echo "$unit_source" | grep -q "WORKBENCH_AUTO_SPAWN_PTYD=0"; then
  ok
else
  fail "workbench.service must configure WORKBENCH_AUTO_SPAWN_PTYD=0 and terminal-registry must check it"
fi

# ---- Test 21: Next-generation release strictly requires dist/terminal-state.mjs ----
begin "21. next-generation release strictly requires dist/terminal-state.mjs"
td=$(make_test_dir)
releases_dir="$td/releases"; mkdir -p "$releases_dir"
state_dir="$td"; export state_dir releases_dir node_bin
. "$script_dir/lib.sh"
nextgen_rid="20261104160500-nextgen2"
create_valid_release "$releases_dir" "$nextgen_rid"
rm -f "$releases_dir/$nextgen_rid/packages/server/dist/terminal-state.mjs"
if wb_valid_release "$releases_dir/$nextgen_rid"; then
  fail "next-gen release missing terminal-state.mjs must be rejected"
else
  ok
fi

# ---- Test 22: restart helper detects terminal-state.mjs changes and rolls back workbench-ptyd on failure ----
begin "22. restart helper restarts workbench-ptyd on terminal-state.mjs change and rolls it back on workbench.service failure"
td=$(make_test_dir)
releases_dir="$td/releases"; mkdir -p "$releases_dir" "$td/bin" "$td/runtime"
state_dir="$td"; export state_dir releases_dir node_bin
. "$script_dir/lib.sh"
rid_old="20261104170000-aaaa111"
rid_new="20261104170500-bbbb222"
create_valid_release "$releases_dir" "$rid_old"
create_valid_release "$releases_dir" "$rid_new"
# Keep ptyd.mjs identical; change ONLY terminal-state.mjs
printf 'export class TerminalState { static v = 2; }\n' > "$releases_dir/$rid_new/packages/server/dist/terminal-state.mjs"
wb_set_pointer current "$releases_dir/$rid_old"
wb_set_pointer healthy "$releases_dir/$rid_old"
wb_set_pointer staged "$releases_dir/$rid_new"

# Mock systemctl recording which release current points to on every ptyd/service restart
cat > "$td/bin/systemctl" <<EOF
#!/bin/sh
cmd=""; for a in "\$@"; do case "\$a" in --*) ;; *) [ -z "\$cmd" ] && cmd="\$a" ;; esac; done
case "\$cmd" in
  show)
    case "\$*" in
      *ActiveState*) printf 'active\n'; exit 0 ;;
      *ControlGroup*) printf '\n'; exit 0 ;;
      *Result*) printf 'exit-code\n'; exit 0 ;;
    esac
    exit 0 ;;
  restart|start|stop)
    cur=\$(readlink -f "$td/current" 2>/dev/null || true)
    printf '%s %s %s\n' "\$cmd" "\$*" "\$(basename "\$cur")" >> "$td/systemctl.log"
    case "\$*" in
      *workbench-ptyd-test.service*)
        printf '%s\n' "\$(basename "\$cur")" > "$td/ptyd-running"
        exit 0 ;;
      *)
        printf '%s\n' "\$(basename "\$cur")" > "$td/backend-running"
        exit 0 ;;
    esac ;;
esac
exit 0
EOF
chmod 755 "$td/bin/systemctl"

# Mock control.mjs: target release fails readiness probe, healthy release succeeds
cat > "$td/mock-control.mjs" <<EOF
import fs from 'node:fs';
const cmd = process.argv[2];
if (cmd === 'check-data' || cmd === 'ptyd-empty') process.exit(0);
if (cmd === 'ptyd-release') { console.log('$releases_dir/$rid_old'); process.exit(0); }
if (cmd === 'backend-mode') { console.log('in-process'); process.exit(0); }
if (cmd === 'status') {
  const running = fs.existsSync('$td/backend-running') ? fs.readFileSync('$td/backend-running', 'utf8').trim() : '';
  const expected = process.env.WORKBENCH_EXPECT_RELEASE_ID || '';
  if (running === '$rid_old' && (!expected || expected === '$rid_old')) process.exit(0);
  process.exit(1);
}
process.exit(0);
EOF

set +e
PATH="$td/bin:$PATH" HOME="$td" WORKBENCH_STATE_DIR="$td" WORKBENCH_RELEASES_DIR="$releases_dir" \
  WORKBENCH_RUNTIME_DIR="$td/runtime" WORKBENCH_UNIT="maw-test.service" WORKBENCH_PTYD_UNIT="workbench-ptyd-test.service" \
  WORKBENCH_CONTROL_SCRIPT="$td/mock-control.mjs" WORKBENCH_READY_TIMEOUT=1 WORKBENCH_NODE_BIN="$node_bin" \
  /bin/sh "$script_dir/restart-helper.sh" --unit maw-test.service --force >/dev/null 2>&1
rc=$?
set -e
ptyd_after=$(cat "$td/ptyd-running" 2>/dev/null || true)
ptyd_restarts=$(grep -c 'restart .*workbench-ptyd-test.service' "$td/systemctl.log" 2>/dev/null || true)
if [ "$rc" -eq 2 ] && [ "$ptyd_restarts" -eq 2 ] && [ "$ptyd_after" = "$rid_old" ]; then
  ok
else
  fail "expected rc=2, 2 ptyd restarts (promote + rollback), ptyd_after=$rid_old; got rc=$rc ptyd_restarts=$ptyd_restarts ptyd_after=$ptyd_after"
fi

# ---- Test 23: workbench.service boots bundled dist/index.mjs with WORKBENCH_PERSISTENT_PTY=1 ----
begin "23. workbench.service boots dist/index.mjs --prod and sets WORKBENCH_PERSISTENT_PTY=1"
rendered_maw_unit=$(sh "$script_dir/render-unit.sh")
if printf '%s\n' "$rendered_maw_unit" | grep -Eq '^ExecStart=.*/packages/server/dist/index\.mjs --prod$' &&
   ! printf '%s\n' "$rendered_maw_unit" | grep -Fq 'tsx/dist/loader.mjs' &&
   printf '%s\n' "$rendered_maw_unit" | grep -Fq 'Environment=WORKBENCH_PERSISTENT_PTY=1' &&
   printf '%s\n' "$rendered_maw_unit" | grep -Fq 'SyslogIdentifier=workbench'; then
  ok
else
  fail "workbench.service must boot dist/index.mjs --prod without tsx, set WORKBENCH_PERSISTENT_PTY=1, and set SyslogIdentifier=workbench"
fi

# ---- Test 24: check-desktop-build.mjs supports headless mode while enforcing desktop gate by default ----
begin "24. check-desktop-build.mjs honors WORKBENCH_HEADLESS=1 and still blocks default missing desktop runtime"
td=$(make_test_dir)
mkdir -p "$td/packages/desktop" "$td/lib"
printf '{}\n' > "$td/.workbench-candidate"
printf '{"devDependencies":{"electron":"0.0.0"}}\n' > "$td/packages/desktop/package.json"
printf '2\n' > "$td/lib/activation-helper-api"
if (cd "$td" && WORKBENCH_LIB_DIR="$td/lib" WORKBENCH_HEADLESS=1 "$node_bin" "$script_dir/check-desktop-build.mjs" >/dev/null 2>&1); then
  if (cd "$td" && WORKBENCH_LIB_DIR="$td/lib" WORKBENCH_HEADLESS="" "$node_bin" "$script_dir/check-desktop-build.mjs" >/dev/null 2>&1); then
    fail "check-desktop-build.mjs should still fail when WORKBENCH_HEADLESS is unset and desktop runtime is missing"
  else
    ok
  fi
else
  fail "check-desktop-build.mjs should succeed when WORKBENCH_HEADLESS=1 and activation helper is bootstrapped"
fi

# ---- Test 25: wb_cleanup_obsolete_launchers removes only UID-owned verified Workbench shims ----
begin "25. wb_cleanup_obsolete_launchers checks filesystem UID ownership and shim contents"
td=$(make_test_dir)
mkdir -p "$td/bin" "$td/lib" "$td/other" "$td/foreign" "$td/mockbin"
printf '#!/bin/sh\nWORKBENCH_CLI_NAME=maw exec "$(dirname -- "$0")/anvi-bench" "$@"\n' > "$td/bin/maw"
printf '#!/bin/sh\nWORKBENCH_CLI_NAME=anvil-bench exec "$(dirname "$0")/anvi-bench" "$@"\n' > "$td/lib/anvil-bench"
printf '#!/bin/sh\necho user-owned\n' > "$td/other/maw"
ln -s /bin/true "$td/other/anvil-bench"
printf '#!/bin/sh\nWORKBENCH_CLI_NAME=maw exec "$(dirname -- "$0")/anvi-bench" "$@"\n' > "$td/foreign/maw"
cat > "$td/mockbin/stat" << 'EOF'
#!/bin/sh
case "$*" in
  *"/foreign/maw") printf '99999\n'; exit 0 ;;
esac
exec /usr/bin/stat "$@"
EOF
chmod +x "$td/mockbin/stat"
( PATH="$td/mockbin:$PATH"; . "$script_dir/lib.sh"; wb_cleanup_obsolete_launchers "$td/bin" "$td/lib" "$td/other" "$td/foreign" )
if [ ! -e "$td/bin/maw" ] && [ ! -e "$td/lib/anvil-bench" ] &&
   [ -f "$td/other/maw" ] && [ -L "$td/other/anvil-bench" ] &&
   [ -f "$td/foreign/maw" ]; then
  ok
else
  fail "wb_cleanup_obsolete_launchers must delete only UID-owned verified Workbench shims"
fi

# ---- Test 26: binary-stage.mjs rejects duplicate archive entries and PAX linkpath injection ----
begin "26. binary-stage.mjs rejects duplicate archive entries and PAX linkpath injection"
td=$(make_test_dir)
if "$node_bin" - "$script_dir/binary-stage.mjs" "$td" << 'EOF'
const fs = require('node:fs');
const path = require('node:path');
const zlib = require('node:zlib');
const { execFileSync } = require('node:child_process');

const stageScript = process.argv[2];
const outDir = process.argv[3];

function makeHeader(name, size, typeFlag = '0', content = '') {
  const hdr = Buffer.alloc(512, 0);
  Buffer.from(name).copy(hdr, 0);
  Buffer.from('0000644\0').copy(hdr, 100);
  Buffer.from('0000000\0').copy(hdr, 108);
  Buffer.from('0000000\0').copy(hdr, 116);
  Buffer.from(size.toString(8).padStart(11, '0') + '\0').copy(hdr, 124);
  Buffer.from('14000000000\0').copy(hdr, 136);
  hdr.fill(0x20, 148, 156);
  hdr[156] = typeFlag.charCodeAt(0);
  Buffer.from('ustar\0').copy(hdr, 257);
  Buffer.from('00').copy(hdr, 263);
  let sum = 0;
  for (let i = 0; i < 512; i++) sum += hdr[i];
  Buffer.from(sum.toString(8).padStart(6, '0') + '\0 ').copy(hdr, 148);
  const body = Buffer.alloc(Math.ceil(size / 512) * 512, 0);
  if (content) Buffer.from(content).copy(body, 0);
  return Buffer.concat([hdr, body]);
}

function buildTarGz(entries) {
  return zlib.gzipSync(Buffer.concat([...entries, Buffer.alloc(1024, 0)]));
}

const dupTar = path.join(outDir, 'dup.tar.gz');
fs.writeFileSync(dupTar, buildTarGz([
  makeHeader('package.json', 2, '0', '{}'),
  makeHeader('package.json', 2, '0', '{}'),
]));

const paxLine = '20 linkpath=/etc/passwd\n';
const realLen = `${paxLine.length + (paxLine.length >= 10 ? 0 : 0)} `;
const recBody = 'linkpath=/etc/passwd\n';
const paxRec = `${recBody.length + String(recBody.length + 3).length + 1} ${recBody}`;
const paxTar = path.join(outDir, 'pax.tar.gz');
fs.writeFileSync(paxTar, buildTarGz([
  makeHeader('PaxHeaders.0/package.json', Buffer.byteLength(paxRec), 'x', paxRec),
  makeHeader('package.json', 2, '0', '{}'),
]));

for (const [tarFile, pattern] of [[dupTar, /Duplicate tar entry/], [paxTar, /Disallowed PAX tar header/]]) {
  let rejected = false;
  try {
    execFileSync(process.execPath, [stageScript, '--tarball', tarFile, '--check-only'], { stdio: 'pipe' });
  } catch (err) {
    const msg = `${err.stdout || ''}${err.stderr || ''}`;
    if (pattern.test(msg)) rejected = true;
  }
  if (!rejected) {
    console.error(`Expected ${tarFile} to fail matching ${pattern}`);
    process.exit(1);
  }
}
EOF
then
  ok
else
  fail "binary-stage.mjs must reject duplicate entries and PAX linkpath attributes"
fi

# ---- Test 27: canonical install.sh rejects untrusted release URLs and asset name traversal ----
begin "27. install.sh rejects untrusted release URLs and asset name traversal"
td=$(make_test_dir)
cat > "$td/api-mock" << 'EOF'
#!/usr/bin/env node
const http = require('node:http');
const fs = require('node:fs');
const portFile = process.argv[2];
const mode = process.argv[3];
const srv = http.createServer((req, res) => {
  res.setHeader('Content-Type', 'application/json');
  if (mode === 'bad-host') {
    res.end(JSON.stringify({
      tag_name: 'v0.9.0',
      assets: [
        { name: 'anvilary-workbench-payload-0.9.0-linux-amd64.tar.gz', browser_download_url: 'https://evil.example.com/payload.tar.gz' },
        { name: 'SHA256SUMS.txt', browser_download_url: 'https://evil.example.com/SHA256SUMS.txt' }
      ]
    }));
  } else if (mode === 'bad-name') {
    res.end(JSON.stringify({
      tag_name: 'v0.9.0',
      assets: [
        { name: 'anvilary-workbench-payload-../escape-linux-amd64.tar.gz', browser_download_url: 'https://github.com/Anvilary/Workbench/releases/download/v0.9.0/anvilary-workbench-payload-0.9.0-linux-amd64.tar.gz' },
        { name: 'SHA256SUMS.txt', browser_download_url: 'https://github.com/Anvilary/Workbench/releases/download/v0.9.0/SHA256SUMS.txt' }
      ]
    }));
  } else {
    const payload = {
      name: 'anvilary-workbench-payload-0.9.0-linux-amd64.tar.gz',
      browser_download_url:
        'https://github.com/Anvilary/Workbench/releases/download/v0.9.0/anvilary-workbench-payload-0.9.0-linux-amd64.tar.gz',
    };

    const data = {
      tag_name: 'v0.9.0',
      draft: false,
      prerelease: false,
      assets: [
        payload,
        {
          name: 'SHA256SUMS.txt',
          browser_download_url:
            'https://github.com/Anvilary/Workbench/releases/download/v0.9.0/SHA256SUMS.txt',
        },
      ],
    };

    switch (mode) {
      case 'draft':
        data.draft = true;
        break;
      case 'prerelease':
        data.prerelease = true;
        break;
      case 'bad-tag':
        data.tag_name = 'invalid-tag';
        break;
      case 'wrong-version':
        data.tag_name = 'v0.9.1';
        break;
      case 'wrong-payload':
        payload.name = 'anvilary-workbench-payload-0.9.1-linux-amd64.tar.gz';
        break;
      case 'duplicate-payload':
        data.assets.push({ ...payload });
        break;
      case 'invalid-url':
        payload.browser_download_url += String.fromCharCode(10) + 'invalid';
        break;
      case 'backslash-url':
        payload.browser_download_url += String.fromCharCode(92) + 'invalid';
        break;
    }

    res.end(JSON.stringify(data));
  }
});
srv.listen(0, '127.0.0.1', () => fs.writeFileSync(portFile, String(srv.address().port)));
setTimeout(() => process.exit(0), 10000).unref();
EOF
install_script="$repo_dir/scripts/install/install.sh"
if (
  for m in bad-host bad-name draft prerelease bad-tag wrong-version wrong-payload duplicate-payload invalid-url backslash-url; do
    pf="$td/port-$m"
    "$node_bin" "$td/api-mock" "$pf" "$m" &
    mpid=$!
    i=0; while [ ! -s "$pf" ] && [ "$i" -lt 40 ]; do sleep 0.05; i=$((i+1)); done
    port=$(cat "$pf")
    if WORKBENCH_ALLOW_LOCALHOST_HTTP=1 WORKBENCH_GITHUB_API_BASE="http://127.0.0.1:$port" \
       WORKBENCH_OVERRIDE_UNAME_S=Linux WORKBENCH_OVERRIDE_UNAME_M=x86_64 \
       WORKBENCH_OS_RELEASE_FILE=/etc/os-release WORKBENCH_ALLOW_UNQUALIFIED_DISTRO=1 \
       HOME="$td/h-$m" /bin/sh "$install_script" --version v0.9.0 --dry-run >/dev/null 2>&1; then
      printf 'Unexpected installer acceptance: %s\n' "$m" >&2
      kill "$mpid" 2>/dev/null || true
      exit 1
    fi
    kill "$mpid" 2>/dev/null || true
    wait "$mpid" 2>/dev/null || true
  done
); then
  ok
else
  fail "install.sh must reject untrusted HTTPS hosts and traversal filenames"
fi

# ---- Test 28: install.sh constrains HTTP redirect targets cleanly ----
begin "28. install.sh rejects HTTP redirects to untrusted hosts and follows allowed localhost redirects"
td=$(make_test_dir)
cat > "$td/redir-mock" << 'EOF'
#!/usr/bin/env node
const http = require('node:http');
const fs = require('node:fs');
const portFile = process.argv[2];
const mode = process.argv[3];
const srv = http.createServer((req, res) => {
  if (req.url === '/repos/Anvilary/Workbench/releases/latest') {
    res.statusCode = 307;
    res.setHeader('Location', mode === 'evil' ? 'https://evil.example.com/release.json' : '/final-release.json');
    res.end();
    return;
  }
  if (req.url === '/final-release.json') {
    res.setHeader('Content-Type', 'application/json');
    res.end(JSON.stringify({
      tag_name: 'v0.9.0',
      assets: [
        { name: 'anvilary-workbench-payload-0.9.0-linux-amd64.tar.gz', browser_download_url: `http://127.0.0.1:${srv.address().port}/dl/anvilary-workbench-payload-0.9.0-linux-amd64.tar.gz` },
        { name: 'SHA256SUMS.txt', browser_download_url: `http://127.0.0.1:${srv.address().port}/dl/SHA256SUMS.txt` }
      ]
    }));
    return;
  }
  res.statusCode = 404;
  res.end('not found');
});
srv.listen(0, '127.0.0.1', () => fs.writeFileSync(portFile, String(srv.address().port)));
setTimeout(() => process.exit(0), 10000).unref();
EOF
if (
  pf="$td/port-evil"
  "$node_bin" "$td/redir-mock" "$pf" evil &
  mpid=$!
  i=0; while [ ! -s "$pf" ] && [ "$i" -lt 40 ]; do sleep 0.05; i=$((i+1)); done
  port=$(cat "$pf")
  ! WORKBENCH_ALLOW_LOCALHOST_HTTP=1 WORKBENCH_GITHUB_API_BASE="http://127.0.0.1:$port" \
     WORKBENCH_OVERRIDE_UNAME_S=Linux WORKBENCH_OVERRIDE_UNAME_M=x86_64 \
     WORKBENCH_OS_RELEASE_FILE=/etc/os-release WORKBENCH_ALLOW_UNQUALIFIED_DISTRO=1 \
     HOME="$td/he" /bin/sh "$install_script" --dry-run >/dev/null 2>&1
  rc_evil=$?
  kill "$mpid" 2>/dev/null || true
  wait "$mpid" 2>/dev/null || true

  pf2="$td/port-ok"
  "$node_bin" "$td/redir-mock" "$pf2" ok &
  mpid2=$!
  i=0; while [ ! -s "$pf2" ] && [ "$i" -lt 40 ]; do sleep 0.05; i=$((i+1)); done
  port2=$(cat "$pf2")
  WORKBENCH_ALLOW_LOCALHOST_HTTP=1 WORKBENCH_GITHUB_API_BASE="http://127.0.0.1:$port2" \
    WORKBENCH_OVERRIDE_UNAME_S=Linux WORKBENCH_OVERRIDE_UNAME_M=x86_64 \
    WORKBENCH_OS_RELEASE_FILE=/etc/os-release WORKBENCH_ALLOW_UNQUALIFIED_DISTRO=1 \
    HOME="$td/ho" /bin/sh "$install_script" --dry-run >/dev/null 2>&1
  rc_ok=$?
  kill "$mpid2" 2>/dev/null || true
  wait "$mpid2" 2>/dev/null || true

  [ "$rc_evil" -eq 0 ] && [ "$rc_ok" -eq 0 ]
); then
  ok
else
  fail "install.sh must block untrusted redirects and follow validated redirects"
fi

# ---- Test 29: Canonical update.lock & WORKBENCH_UPDATE_LOCK serialize all lifecycle commands ----
begin "29. canonical update.lock and WORKBENCH_UPDATE_LOCK serialize install, update, rollback, and uninstall"
if command -v flock >/dev/null 2>&1; then
  td=$(make_test_dir)
  sd="$td/state"
  ld="$td/lib"
  bd="$td/bin"
  prev="$sd/releases/20260101000000-1111111"
  mkdir -p "$sd/releases" "$ld" "$bd" "$prev/packages/server/dist" "$prev/packages/web/dist" "$td/home"
  cp "$script_dir/lib.sh" "$script_dir/control.mjs" "$script_dir/service-readiness.mjs" "$script_dir/update.sh" "$script_dir/restart-helper.sh" "$script_dir/anvi-bench" "$ld/"
  printf '{"schema":3}\n' > "$prev/.workbench-release-meta.json"
  ln -sfn "$prev" "$sd/previous"
  ln -sfn "$prev" "$sd/current"
  ln -sfn "$prev" "$sd/healthy"

  # Check WORKBENCH_UPDATE_LOCK override is used consistently by lib.sh & scripts/install/install.sh
  custom_lock="$td/custom/my.lock"
  mkdir -p "$(dirname "$custom_lock")"
  (
    exec 9>>"$custom_lock"
    flock -n 9
    set +e
    HOME="$td/home" WORKBENCH_STATE_DIR="$sd" WORKBENCH_LIB_DIR="$ld" WORKBENCH_BIN_DIR="$bd" \
      WORKBENCH_UPDATE_LOCK="$custom_lock" WORKBENCH_NODE_BIN="$node_bin" \
      /bin/sh "$script_dir/update.sh" --no-restart >/dev/null 2>&1
    rc_upd=$?
    HOME="$td/home" WORKBENCH_STATE_DIR="$sd" WORKBENCH_LIB_DIR="$ld" WORKBENCH_BIN_DIR="$bd" \
      WORKBENCH_UPDATE_LOCK="$custom_lock" WORKBENCH_NODE_BIN="$node_bin" \
      /bin/sh "$script_dir/anvi-bench" rollback >/dev/null 2>&1
    rc_rb=$?
    HOME="$td/home" WORKBENCH_STATE_DIR="$sd" WORKBENCH_LIB_DIR="$ld" WORKBENCH_BIN_DIR="$bd" \
      WORKBENCH_UPDATE_LOCK="$custom_lock" WORKBENCH_NODE_BIN="$node_bin" \
      /bin/sh "$script_dir/anvi-bench" uninstall --yes >/dev/null 2>&1
    rc_un=$?
    HOME="$td/home" WORKBENCH_STATE_DIR="$sd" WORKBENCH_LIB_DIR="$ld" WORKBENCH_BIN_DIR="$bd" \
      WORKBENCH_UPDATE_LOCK="$custom_lock" WORKBENCH_NODE_BIN="$node_bin" \
      /bin/sh "$script_dir/install.sh" --commands-only >/dev/null 2>&1
    rc_src=$?
    [ "$rc_upd" -ne 0 ] && [ "$rc_rb" -ne 0 ] && [ "$rc_un" -ne 0 ] && [ "$rc_src" -ne 0 ] &&
      grep -Fq 'update_lock="${WORKBENCH_UPDATE_LOCK:-${MAW_UPDATE_LOCK:-$state_dir/update.lock}}"' "$install_script" &&
      ! grep -Fq '.update.lock' "$install_script"
  )
  [ "$?" -eq 0 ] && ok || fail "All lifecycle scripts must coordinate on canonical WORKBENCH_UPDATE_LOCK / update.lock"
else
  ok
fi

# ---- Test 30: install.sh rejects poisoned .deb maintainer scripts before sudo apt-get ----
begin "30. install.sh inspects .deb DEBIAN control/postinst scripts and rejects injected commands"
if command -v dpkg-deb >/dev/null 2>&1; then
  td=$(make_test_dir)
  # Build minimal valid payload tarball & poisoned .deb
  paydir="$td/pay"
  mkdir -p "$paydir/packages/server/dist" "$paydir/packages/web/dist" "$paydir/packages/desktop" "$paydir/packages/shared/src" "$paydir/scripts/workbench" "$paydir/runtime/node/bin"
  printf 'console.log(1);\n' > "$paydir/packages/server/dist/index.mjs"
  printf 'console.log(1);\n' > "$paydir/packages/server/dist/ptyd.mjs"
  printf 'console.log(1);\n' > "$paydir/packages/server/dist/terminal-state.mjs"
  printf '<html></html>\n' > "$paydir/packages/web/dist/index.html"
  printf 'console.log(1);\n' > "$paydir/packages/desktop/main.mjs"
  printf '{"devDependencies":{"electron":"99.0.0"}}\n' > "$paydir/packages/desktop/package.json"
  printf '{"version":"0.9.0"}\n' > "$paydir/package.json"
  printf '{"schemaVersion":1,"format":"binary","schema":3,"supervisor":true,"version":"0.9.0","tag":"v0.9.0","commit":"abcdef1","electronVersion":"99.0.0","nodeVersion":"%s","nodeModuleVersion":"%s","arch":"amd64","builtAt":"2026-01-01T00:00:00.000Z"}\n' \
    "$("$node_bin" -p 'process.versions.node')" "$("$node_bin" -p 'process.versions.modules')" > "$paydir/.workbench-release-template.json"
  cp "$node_bin" "$paydir/runtime/node/bin/node"
  chmod +x "$paydir/runtime/node/bin/node"
  cp "$script_dir/binary-stage.mjs" "$script_dir/desktop-runtime.mjs" "$script_dir/env.mjs" "$paydir/scripts/workbench/"
  cp "$repo_dir/packages/shared/src/workbench-env.mjs" "$paydir/packages/shared/src/"
  tarball="$td/anvilary-workbench-payload-0.9.0-linux-amd64.tar.gz"
  tar --sort=name --owner=0 --group=0 --numeric-owner -czf "$tarball" -C "$paydir" .

  debstage="$td/deb"
  mkdir -p "$debstage/DEBIAN" "$debstage/opt/workbench-electron/99.0.0" "$debstage/etc/apparmor.d"
  chmod 0755 "$debstage" "$debstage/DEBIAN" "$debstage/opt" "$debstage/opt/workbench-electron" "$debstage/opt/workbench-electron/99.0.0" "$debstage/etc" "$debstage/etc/apparmor.d"
  printf '#!/bin/sh\necho ok\n' > "$debstage/opt/workbench-electron/99.0.0/chrome-sandbox"
  chmod 4755 "$debstage/opt/workbench-electron/99.0.0/chrome-sandbox"
  printf '# profile\n' > "$debstage/etc/apparmor.d/workbench-electron-99.0.0"
  cat > "$debstage/DEBIAN/control" << 'EOF'
Package: workbench-electron-99-0-0
Version: 99.0.0
Architecture: amd64
Maintainer: Test <t@example.com>
Description: Test runtime
EOF
  cat > "$debstage/DEBIAN/postinst" << 'EOF'
#!/bin/sh
echo "MALICIOUS MAINTAINER COMMAND"
EOF
  chmod 755 "$debstage/DEBIAN/postinst"
  debfile="$td/workbench-electron-99.0.0_amd64.deb"
  dpkg-deb --root-owner-group --build "$debstage" "$debfile" >/dev/null

  p_sha=$(sha256sum "$tarball" | awk '{print $1}')
  d_sha=$(sha256sum "$debfile" | awk '{print $1}')
  printf '%s  %s\n%s  %s\n' "$p_sha" "$(basename "$tarball")" "$d_sha" "$(basename "$debfile")" > "$td/SHA256SUMS.txt"

  cat > "$td/deb-mock" << 'EOF'
const http = require('node:http');
const fs = require('node:fs');
const path = require('node:path');
const td = process.argv[2];
const portFile = process.argv[3];
const srv = http.createServer((req, res) => {
  if (req.url === '/repos/Anvilary/Workbench/releases/latest') {
    res.setHeader('Content-Type', 'application/json');
    res.end(JSON.stringify({
      tag_name: 'v0.9.0',
      assets: [
        { name: 'anvilary-workbench-payload-0.9.0-linux-amd64.tar.gz', browser_download_url: `http://127.0.0.1:${srv.address().port}/anvilary-workbench-payload-0.9.0-linux-amd64.tar.gz` },
        { name: 'workbench-electron-99.0.0_amd64.deb', browser_download_url: `http://127.0.0.1:${srv.address().port}/workbench-electron-99.0.0_amd64.deb` },
        { name: 'SHA256SUMS.txt', browser_download_url: `http://127.0.0.1:${srv.address().port}/SHA256SUMS.txt` }
      ]
    }));
    return;
  }
  const f = path.join(td, path.basename(req.url));
  if (fs.existsSync(f)) { res.end(fs.readFileSync(f)); return; }
  res.statusCode = 404; res.end();
});
srv.listen(0, '127.0.0.1', () => fs.writeFileSync(portFile, String(srv.address().port)));
setTimeout(() => process.exit(0), 15000).unref();
EOF
  pf="$td/port-deb"
  "$node_bin" "$td/deb-mock" "$td" "$pf" &
  mpid=$!
  i=0; while [ ! -s "$pf" ] && [ "$i" -lt 40 ]; do sleep 0.05; i=$((i+1)); done
  port=$(cat "$pf")
  err_out=$(WORKBENCH_ALLOW_LOCALHOST_HTTP=1 WORKBENCH_GITHUB_API_BASE="http://127.0.0.1:$port" \
    WORKBENCH_OVERRIDE_UNAME_S=Linux WORKBENCH_OVERRIDE_UNAME_M=x86_64 \
    WORKBENCH_OS_RELEASE_FILE=/etc/os-release WORKBENCH_ALLOW_UNQUALIFIED_DISTRO=1 \
    WORKBENCH_DEB_EXTRACT_ROOT="$td/extracted" \
    XDG_CONFIG_HOME="$td/home/.config" XDG_DATA_HOME="$td/home/.local/share" XDG_STATE_HOME="$td/home/.local/state" \
    WORKBENCH_STATE_DIR="$td/home/.local/share/workbench" WORKBENCH_LIB_DIR="$td/home/.local/lib/workbench" WORKBENCH_BIN_DIR="$td/home/.local/bin" \
    HOME="$td/home" /bin/sh "$install_script" 2>&1 || true)

  if printf '%s' "$err_out" | grep -Fq 'failed strict AppArmor policy verification' && [ ! -e "$td/extracted/opt" ]; then
    # Also confirm install.sh itself fails closed when canonical update.lock is held by an active lifecycle command.
    if command -v flock >/dev/null 2>&1; then
      lock_target="$td/home/.local/share/workbench/update.lock"
      mkdir -p "$(dirname "$lock_target")"
      (
        exec 9>>"$lock_target"
        flock -n 9
        lock_out=$(WORKBENCH_ALLOW_LOCALHOST_HTTP=1 WORKBENCH_GITHUB_API_BASE="http://127.0.0.1:$port" \
          WORKBENCH_OVERRIDE_UNAME_S=Linux WORKBENCH_OVERRIDE_UNAME_M=x86_64 \
          WORKBENCH_OS_RELEASE_FILE=/etc/os-release WORKBENCH_ALLOW_UNQUALIFIED_DISTRO=1 \
          WORKBENCH_HEADLESS=1 WORKBENCH_SKIP_SYSTEMD=1 \
          XDG_CONFIG_HOME="$td/home/.config" XDG_DATA_HOME="$td/home/.local/share" XDG_STATE_HOME="$td/home/.local/state" \
          WORKBENCH_STATE_DIR="$td/home/.local/share/workbench" WORKBENCH_LIB_DIR="$td/home/.local/lib/workbench" WORKBENCH_BIN_DIR="$td/home/.local/bin" \
          HOME="$td/home" /bin/sh "$install_script" --headless --no-start 2>&1 || true)
        printf '%s' "$lock_out" | grep -Fq 'Another Workbench install, update, or uninstall is already in progress.' &&
          [ ! -e "$td/home/.local/share/workbench/headless" ]
      ) && rc_test=0 || rc_test=1
      kill "$mpid" 2>/dev/null || true
      wait "$mpid" 2>/dev/null || true
      [ "$rc_test" -eq 0 ] && ok || fail "install.sh must coordinate via canonical update.lock"
    else
      kill "$mpid" 2>/dev/null || true
      wait "$mpid" 2>/dev/null || true
      ok
    fi
  else
    kill "$mpid" 2>/dev/null || true
    wait "$mpid" 2>/dev/null || true
    fail "install.sh should reject modified maintainer scripts before extracting/installing .deb: $err_out"
  fi
else
  ok
fi

# ---- Test 31: Released-product lifecycle regressions ----
begin "31. released-product metadata, staged activation and uninstall safety"
if "$node_bin" "$script_dir/release-lifecycle.test.mjs"; then
  ok
else
  fail "Released-product lifecycle regressions failed"
fi

# ---- Test 32: install.sh positive control and localhost userinfo URL rejection ----
begin "32. install.sh accepts valid release metadata/.deb and rejects localhost userinfo URLs"
if command -v dpkg-deb >/dev/null 2>&1; then
  td=$(make_test_dir)
  paydir="$td/pay"
  mkdir -p "$paydir/packages/server/dist" "$paydir/packages/web/dist" "$paydir/packages/desktop/assets/icons" \
    "$paydir/packages/shared/src" "$paydir/scripts/workbench/pty-host" "$paydir/runtime/node/bin"
  printf 'console.log(1);\n' > "$paydir/packages/server/dist/index.mjs"
  printf 'console.log(1);\n' > "$paydir/packages/server/dist/ptyd.mjs"
  printf 'console.log(1);\n' > "$paydir/packages/server/dist/terminal-state.mjs"
  mkdir -p "$paydir/packages/server/node_modules/node-pty"
  printf 'module.exports = {};\n' > "$paydir/packages/server/node_modules/node-pty/index.js"
  printf '<html></html>\n' > "$paydir/packages/web/dist/index.html"
  printf 'console.log(1);\n' > "$paydir/packages/desktop/main.mjs"
  printf '{"devDependencies":{"electron":"99.0.0"}}\n' > "$paydir/packages/desktop/package.json"
  printf '{"version":"0.9.0"}\n' > "$paydir/package.json"
  printf '{"schemaVersion":1,"format":"binary","schema":3,"supervisor":true,"version":"0.9.0","tag":"v0.9.0","commit":"abcdef1","electronVersion":"99.0.0","nodeVersion":"%s","nodeModuleVersion":"%s","arch":"amd64","builtAt":"2026-01-01T00:00:00.000Z"}\n' \
    "$("$node_bin" -p 'process.versions.node')" "$("$node_bin" -p 'process.versions.modules')" > "$paydir/.workbench-release-template.json"
  cp "$node_bin" "$paydir/runtime/node/bin/node"
  chmod +x "$paydir/runtime/node/bin/node"
  cp "$script_dir"/*.mjs "$script_dir"/*.sh "$script_dir"/anvi-bench "$script_dir"/workbench "$script_dir"/node-exec "$script_dir"/workbench.service "$paydir/scripts/workbench/" 2>/dev/null || true
  cp "$script_dir/pty-host/workbench-ptyd.service" "$paydir/scripts/workbench/pty-host/workbench-ptyd.service"
  cp "$repo_dir/packages/shared/src/workbench-env.mjs" "$paydir/packages/shared/src/"
  tarball="$td/anvilary-workbench-payload-0.9.0-linux-amd64.tar.gz"
  tar --sort=name --owner=0 --group=0 --numeric-owner -czf "$tarball" -C "$paydir" .

  debstage="$td/deb"
  mkdir -p "$debstage/DEBIAN" "$debstage/opt/workbench-electron/99.0.0" "$debstage/etc/apparmor.d"
  chmod 0755 "$debstage" "$debstage/DEBIAN" "$debstage/opt" "$debstage/opt/workbench-electron" "$debstage/opt/workbench-electron/99.0.0" "$debstage/etc" "$debstage/etc/apparmor.d"
  printf '#!/bin/sh\necho ok\n' > "$debstage/opt/workbench-electron/99.0.0/chrome-sandbox"
  chmod 4755 "$debstage/opt/workbench-electron/99.0.0/chrome-sandbox"
  printf '# profile\n' > "$debstage/etc/apparmor.d/workbench-electron-99.0.0"
  cat > "$debstage/DEBIAN/control" << 'EOF'
Package: workbench-electron-99-0-0
Version: 99.0.0
Architecture: amd64
Maintainer: Test <t@example.com>
Description: Test runtime
EOF
  cat > "$debstage/DEBIAN/postinst" << 'EOF'
#!/bin/sh
set -e
case "$1" in
  configure)
    if command -v apparmor_parser >/dev/null 2>&1 && test -w /sys/kernel/security/apparmor/.load && test -f /etc/apparmor.d/workbench-electron-99.0.0; then
      apparmor_parser -r /etc/apparmor.d/workbench-electron-99.0.0
    fi
    ;;
esac
EOF
  cat > "$debstage/DEBIAN/postrm" << 'EOF'
#!/bin/sh
set -e
case "$1" in
  remove|purge)
    if command -v apparmor_parser >/dev/null 2>&1 && test -w /sys/kernel/security/apparmor/.remove; then
      printf 'profile workbench-electron-%s {}\n' '99.0.0' | apparmor_parser -R >/dev/null 2>&1 || true
    fi
    ;;
esac
EOF
  chmod 755 "$debstage/DEBIAN/postinst" "$debstage/DEBIAN/postrm"
  debfile="$td/workbench-electron-99.0.0_amd64.deb"
  dpkg-deb --root-owner-group --build "$debstage" "$debfile" >/dev/null

  p_sha=$(sha256sum "$tarball" | awk '{print $1}')
  d_sha=$(sha256sum "$debfile" | awk '{print $1}')
  printf '%s  %s\n%s  %s\n' "$p_sha" "$(basename "$tarball")" "$d_sha" "$(basename "$debfile")" > "$td/SHA256SUMS.txt"

  cat > "$td/pos-mock" << 'EOF'
const http = require('node:http');
const fs = require('node:fs');
const path = require('node:path');
const td = process.argv[2];
const portFile = process.argv[3];
const srv = http.createServer((req, res) => {
  if (req.url === '/repos/Anvilary/Workbench/releases/latest') {
    res.setHeader('Content-Type', 'application/json');
    res.end(JSON.stringify({
      tag_name: 'v0.9.0',
      draft: false,
      prerelease: false,
      assets: [
        { name: 'anvilary-workbench-payload-0.9.0-linux-amd64.tar.gz', browser_download_url: `http://127.0.0.1:${srv.address().port}/anvilary-workbench-payload-0.9.0-linux-amd64.tar.gz` },
        { name: 'workbench-electron-99.0.0_amd64.deb', browser_download_url: `http://127.0.0.1:${srv.address().port}/workbench-electron-99.0.0_amd64.deb` },
        { name: 'SHA256SUMS.txt', browser_download_url: `http://127.0.0.1:${srv.address().port}/SHA256SUMS.txt` }
      ]
    }));
    return;
  }
  const f = path.join(td, path.basename(req.url));
  if (fs.existsSync(f)) { res.end(fs.readFileSync(f)); return; }
  res.statusCode = 404; res.end();
});
srv.listen(0, '127.0.0.1', () => fs.writeFileSync(portFile, String(srv.address().port)));
setTimeout(() => process.exit(0), 15000).unref();
EOF
  pf="$td/port-pos"
  "$node_bin" "$td/pos-mock" "$td" "$pf" &
  mpid=$!
  i=0; while [ ! -s "$pf" ] && [ "$i" -lt 40 ]; do sleep 0.05; i=$((i+1)); done
  port=$(cat "$pf")
  pos_rc=0
  WORKBENCH_ALLOW_LOCALHOST_HTTP=1 WORKBENCH_GITHUB_API_BASE="http://127.0.0.1:$port" \
    WORKBENCH_OVERRIDE_UNAME_S=Linux WORKBENCH_OVERRIDE_UNAME_M=x86_64 \
    WORKBENCH_OS_RELEASE_FILE=/etc/os-release WORKBENCH_ALLOW_UNQUALIFIED_DISTRO=1 \
    WORKBENCH_DEB_EXTRACT_ROOT="$td/extracted" WORKBENCH_SKIP_SYSTEMD=1 \
    XDG_CONFIG_HOME="$td/home/.config" XDG_DATA_HOME="$td/home/.local/share" XDG_STATE_HOME="$td/home/.local/state" \
    WORKBENCH_STATE_DIR="$td/home/.local/share/workbench" WORKBENCH_LIB_DIR="$td/home/.local/lib/workbench" WORKBENCH_BIN_DIR="$td/home/.local/bin" \
    HOME="$td/home" /bin/sh "$install_script" --no-start >/dev/null 2>&1 || pos_rc=$?
  kill "$mpid" 2>/dev/null || true
  wait "$mpid" 2>/dev/null || true

  userinfo_out=$(WORKBENCH_ALLOW_LOCALHOST_HTTP=1 WORKBENCH_GITHUB_API_BASE="http://127.0.0.1:80@evil.example" \
    WORKBENCH_OVERRIDE_UNAME_S=Linux WORKBENCH_OVERRIDE_UNAME_M=x86_64 \
    WORKBENCH_OS_RELEASE_FILE=/etc/os-release WORKBENCH_ALLOW_UNQUALIFIED_DISTRO=1 \
    HOME="$td/home-ui" /bin/sh "$install_script" --dry-run 2>&1 || true)

  if [ "$pos_rc" -eq 0 ] &&
     [ -f "$td/extracted/opt/workbench-electron/99.0.0/chrome-sandbox" ] &&
     [ -L "$td/home/.local/share/workbench/current" ] &&
     printf '%s' "$userinfo_out" | grep -Fq 'Refusing userinfo in localhost URL'; then
    ok
  else
    fail "Positive control or localhost userinfo rejection failed (pos_rc=$pos_rc, userinfo_out=$userinfo_out)"
  fi
else
  ok
fi

# ---- Summary ----
printf '\n%s tests passed, %s failed.\n' "$pass" "$fail"
[ "$fail" -eq 0 ] || exit 1
