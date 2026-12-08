#!/bin/sh
# Stage an approved Workbench release in an isolated release directory and point `staged` at it.
#
# Supports two acquisition modes under one guarded state machine (`staged`/`current`/`healthy`/`previous`):
#   1. Released-product mode (no git/pnpm/TypeScript/build tools required on user hosts):
#        Downloads/verifies GitHub Release payload (or `--artifact <tarball>`) via SHA-256 and stages
#        via binary-stage.mjs (pre-validates archive entries, disk space, metadata, Electron runtime,
#        node-pty ABI, and browser store compatibility).
#   2. Source-development mode (`--source`, `--ref`, or existing git source checkout without `channel=release`):
#        Builds and validates cleanly from a detached git worktree (preserving all existing contracts).
#
# Staging never changes what the service boots (`current`) nor verified rollback targets (`healthy`, `previous`).
set -eu

self_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib.sh
. "$self_dir/lib.sh"
wb_init_paths

wb_bin="$self_dir/anvi-bench"
[ -f "$wb_bin" ] || wb_bin="${WORKBENCH_BIN_DIR:-$HOME/.local/bin}/anvi-bench"

cli_name="${WORKBENCH_CLI_NAME:-anvi-bench}"
usage="Usage: $cli_name update [--restart|--no-restart] [--release|--version <tag>|--artifact <tar.gz>] [--ref <git-ref> --allow-unapproved-ref] [--source <dir>]"

if [ "${1:-}" = "update" ]; then shift; fi

restart_mode="prompt"
target_ref_opt=""
source_dir_opt=""
allow_unapproved=false
initial=false
force_release_mode=false
requested_version=""
artifact_path=""

need_value() { [ "$#" -ge 2 ] && [ -n "$2" ] || { printf '%s\n' "Option $1 requires a value." "$usage" >&2; exit 2; }; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --restart) restart_mode="yes"; shift ;;
    --no-restart|--norestart) restart_mode="no"; shift ;;
    --ref) need_value "$@"; target_ref_opt="$2"; shift 2 ;;
    --source) need_value "$@"; source_dir_opt="$2"; shift 2 ;;
    --allow-unapproved-ref) allow_unapproved=true; shift ;;
    --release) force_release_mode=true; shift ;;
    --version) need_value "$@"; force_release_mode=true; requested_version="$2"; shift 2 ;;
    --artifact) need_value "$@"; force_release_mode=true; artifact_path="$2"; shift 2 ;;
    --initial) initial=true; restart_mode="no"; shift ;;
    --help|-h) printf '%s\n' "$usage"; exit 0 ;;
    *) printf '%s\n' "Unknown option: $1" "$usage" >&2; exit 2 ;;
  esac
done

mkdir -p "$state_dir" "$releases_dir"
if [ "$initial" != true ]; then
  wb_ui_heading "Workbench | Release Update"
fi

fail() {
  wb_log update-failure stage "$1" error "$2"
  wb_ui_msg_err ERROR "$2"
  exit 1
}

# 1. Exclusive update lock (also excludes a concurrent activation).
if ! wb_lock_update 0; then
  wb_ui_msg_err ERROR 'Another Workbench update or activation is already in progress.'
  wb_log update-failure stage lock error 'Another update or activation is in progress'
  exit 1
fi
printf '%s\n' "$$" > "$update_lock.owner" 2>/dev/null || true

# Decide release-artifact mode vs source-development mode cleanly.
update_mode="source"
if [ -n "$source_dir_opt" ] || [ -n "$target_ref_opt" ]; then
  if [ "$force_release_mode" = true ]; then
    fail pre-check 'Cannot combine --source/--ref with --release/--version/--artifact.'
  fi
  update_mode="source"
elif [ "$force_release_mode" = true ]; then
  update_mode="release"
else
  channel_file_val=""
  if [ -f "$state_dir/channel" ]; then
    channel_file_val=$(head -n 1 "$state_dir/channel" | tr -d '[:space:]')
  fi
  if [ "$channel_file_val" = "release" ]; then
    update_mode="release"
  else
    _active_chk=$(wb_pointer_raw current)
    [ -n "$_active_chk" ] || _active_chk=$(wb_pointer healthy)
    if [ -n "$_active_chk" ] && [ -f "$_active_chk/.workbench-release-meta.json" ] &&
       [ "$(wb_release_format "$_active_chk")" = "binary" ] && [ ! -f "$state_dir/source_path" ]; then
      update_mode="release"
    fi
  fi
fi

# ==============================================================================
# MODE A: Artifact-based release update (released-product installations)
# ==============================================================================
if [ "$update_mode" = "release" ]; then
  [ -n "$node_bin" ] && [ -x "$node_bin" ] || fail pre-check 'Node runtime not found for release validation.'
  command -v tar >/dev/null 2>&1 || fail pre-check 'tar is required.'
  command -v sha256sum >/dev/null 2>&1 || fail pre-check 'sha256sum is required.'

  raw_arch="${WORKBENCH_OVERRIDE_UNAME_M:-$(uname -m)}"
  case "$raw_arch" in
    x86_64|amd64) rel_arch="amd64" ;;
    aarch64|arm64) rel_arch="arm64" ;;
    *) fail pre-check "Unsupported CPU architecture '$raw_arch'." ;;
  esac

  binary_stage_script="${WORKBENCH_BINARY_STAGE_SCRIPT:-$self_dir/binary-stage.mjs}"
  [ -f "$binary_stage_script" ] || fail pre-check "Missing binary staging helper: $binary_stage_script"

  # Recover any interrupted earlier binary candidate directories not referenced by any pointer.
  _rr=$(cd "$releases_dir" && pwd -P)
  for _d in "$_rr"/*; do
    [ -d "$_d" ] && [ ! -L "$_d" ] || continue
    wb_valid_release_name "$(basename "$_d")" || continue
    [ -f "$_d/.workbench-candidate" ] || continue
    for _p in current staged healthy previous; do
      [ "$(wb_pointer_raw "$_p")" = "$_d" ] && continue 2
    done
    rm -rf -- "$_d"
    wb_log orphan-removed dir "$_d"
  done

  tmp_dl_dir=""
  step_pid=""
  cleanup_rel_tmp() {
    if [ -n "$tmp_dl_dir" ] && [ -d "$tmp_dl_dir" ]; then
      rm -rf -- "$tmp_dl_dir" 2>/dev/null || true
    fi
  }
  on_rel_signal() {
    trap '' HUP INT TERM
    if [ -n "$step_pid" ]; then kill -TERM "$step_pid" 2>/dev/null || true; wait "$step_pid" 2>/dev/null || true; fi
    wb_log update-failure stage interrupted error "Update interrupted by signal $1"
    printf '%s\n' "Update interrupted ($1). Running service and release pointers are unchanged." >&2
    cleanup_rel_tmp
    exit 130
  }
  trap 'on_rel_signal HUP' HUP
  trap 'on_rel_signal INT' INT
  trap 'on_rel_signal TERM' TERM
  trap 'cleanup_rel_tmp' EXIT

  old_umask=$(umask)
  umask 077
  tmp_dl_dir=$(mktemp -d "$releases_dir/.download.XXXXXX")
  umask "$old_umask"

  tarball_to_stage=""
  expected_sha=""
  target_tag="local-artifact"
  target_commit=""

  if [ -n "$artifact_path" ]; then
    [ -f "$artifact_path" ] || fail pre-check "Artifact file not found: $artifact_path"
    tarball_to_stage="$tmp_dl_dir/local-payload.tar.gz"
    cp -- "$artifact_path" "$tarball_to_stage" ||
      fail validate "Unable to snapshot local artifact."
    expected_sha=$(sha256sum "$tarball_to_stage" | awk '{print tolower($1)}')
    wb_ui_msg INFO "Validating explicitly supplied local release artifact..."
  else
    command -v curl >/dev/null 2>&1 || fail pre-check 'curl is required to fetch GitHub Releases.'
    github_repo="${WORKBENCH_GITHUB_REPO:-Anvilary/Workbench}"
    github_api="${WORKBENCH_GITHUB_API_BASE:-https://api.github.com}"
    allow_http="${WORKBENCH_ALLOW_LOCALHOST_HTTP:-0}"

    validate_rel_url() {
      case "$1" in
        https://api.github.com/*|https://github.com/*|https://objects.githubusercontent.com/*|https://release-assets.githubusercontent.com/*|https://github-releases.githubusercontent.com/*)
          return 0
          ;;
        https://*)
          fail fetch "Refusing untrusted HTTPS host outside GitHub Releases: $1"
          ;;
        http://127.0.0.1:*/*|http://localhost:*/*|http://127.0.0.1:*|http://localhost:*)
          if [ "$allow_http" = "1" ]; then
            _auth=${1#http://}
            _auth=${_auth%%/*}
            case "$_auth" in
              *@*) fail fetch "Refusing userinfo in localhost URL: $1" ;;
              127.0.0.1:[0-9]*|localhost:[0-9]*)
                case "${_auth#*:}" in
                  *[!0-9]*|'') fail fetch "Refusing invalid localhost port in URL: $1" ;;
                  *) return 0 ;;
                esac
                ;;
            esac
          fi
          fail fetch "Refusing insecure non-HTTPS URL: $1"
          ;;
        *) fail fetch "Refusing non-HTTPS URL: $1" ;;
      esac
    }

    fetch_rel_url() {
      _cur="$1"; _out="$2"
      _hdr="$tmp_dl_dir/curl-headers.$$"
      _hops=0
      while [ "$_hops" -lt 6 ]; do
        validate_rel_url "$_cur"
        _proto="=https"
        [ "$allow_http" = "1" ] && _proto="=https,http"
        rm -f -- "$_hdr"
        curl -sS --proto "$_proto" --tlsv1.2 --connect-timeout 15 --max-time 600 \
          --retry 3 --retry-delay 2 -H "Accept: application/vnd.github+json" \
          -H "User-Agent: anvilary-workbench-updater/1" -D "$_hdr" -o "$_out" "$_cur" || { rm -f -- "$_hdr"; return 1; }
        _status=$(awk 'toupper($1) ~ /^HTTP\// { code=$2 } END { print code }' "$_hdr" | tr -d '\r')
        case "$_status" in
          200|201|204)
            rm -f -- "$_hdr"
            return 0
            ;;
          301|302|303|307|308)
            _loc=$(awk 'tolower($0) ~ /^location:[[:space:]]*/ { sub(/^[^:]*:[[:space:]]*/, ""); sub(/\r$/, ""); sub(/[[:space:]]+$/, ""); loc=$0 } END { print loc }' "$_hdr")
            rm -f -- "$_hdr"
            [ -n "$_loc" ] || return 1
            case "$_loc" in
              http://*|https://*) _cur="$_loc" ;;
              /*)
                _origin=$(printf '%s' "$_cur" | sed -E 's|^([a-zA-Z0-9+.-]+://[^/]+).*|\1|')
                _cur="${_origin}${_loc}"
                ;;
              *) return 1 ;;
            esac
            _hops=$((_hops + 1))
            ;;
          *)
            rm -f -- "$_hdr"
            return 1
            ;;
        esac
      done
      return 1
    }

    printf '%s' "$github_repo" | grep -Eq '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$' || fail pre-check "Invalid repository identifier: $github_repo"
    if [ -n "$requested_version" ]; then
      printf '%s' "$requested_version" | grep -Eq '^[A-Za-z0-9._-]+$' || fail pre-check "Invalid version tag: $requested_version"
      meta_api_url="${github_api%/}/repos/${github_repo}/releases/tags/${requested_version}"
    else
      meta_api_url="${github_api%/}/repos/${github_repo}/releases/latest"
    fi
    wb_ui_msg INFO "Checking GitHub Releases ($meta_api_url)..."
    rel_json="$tmp_dl_dir/release.json"
    fetch_rel_url "$meta_api_url" "$rel_json" || fail fetch "Failed to fetch release metadata from $meta_api_url"

    "$node_bin" -e '
      const fs = require("node:fs");
      const data = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
      const arch = process.argv[2];
      const requested = process.argv[3];

      if (data.draft || data.prerelease) {
        throw new Error("Refusing draft or prerelease.");
      }

      const tag = data.tag_name || data.tag;
      if (typeof tag !== "string" || !/^v\d+\.\d+\.\d+$/.test(tag)) {
        throw new Error("Invalid stable release tag.");
      }
      if (requested && requested !== tag) {
        throw new Error("Requested release tag mismatch.");
      }

      const assets = Array.isArray(data.assets) ? data.assets : [];
      const payloadName =
        `anvilary-workbench-payload-${tag.slice(1)}-linux-${arch}.tar.gz`;

      function assetUrl(name, required = true) {
        const matches = assets.filter(
          (a) => (a.name || a.filename) === name
        );
        if (matches.length === 0 && !required) return "";
        if (matches.length !== 1) {
          throw new Error(`Missing or duplicate release asset: ${name}`);
        }
        const url = matches[0].browser_download_url || matches[0].url;
        if (
          typeof url !== "string" ||
          !url ||
          /[\x00-\x20\x7f]/.test(url)
        ) {
          throw new Error(`Invalid asset URL for ${name}`);
        }
        return url;
      }

      const fields = [
        tag,
        payloadName,
        assetUrl(payloadName),
        assetUrl("SHA256SUMS.txt"),
        assetUrl("latest-linux.json", false),
      ];
      process.stdout.write(fields.join("\n") + "\n");
    ' "$rel_json" "$rel_arch" "$requested_version" > "$tmp_dl_dir/fields" ||
      fail fetch 'Failed to parse GitHub Release metadata'

    {
      IFS= read -r target_tag &&
      IFS= read -r payload_name &&
      IFS= read -r payload_url &&
      IFS= read -r sums_url &&
      IFS= read -r latest_url
    } < "$tmp_dl_dir/fields" ||
      fail fetch 'Incomplete release metadata'

    validate_rel_url "$payload_url"
    validate_rel_url "$sums_url"
    [ -z "$latest_url" ] || validate_rel_url "$latest_url"

    sums_file="$tmp_dl_dir/SHA256SUMS.txt"
    fetch_rel_url "$sums_url" "$sums_file" || fail fetch 'Failed to download SHA256SUMS.txt'

    manifest_commit=""
    if [ -n "$latest_url" ]; then
      latest_file="$tmp_dl_dir/latest-linux.json"
      fetch_rel_url "$latest_url" "$latest_file" ||
        fail fetch 'Failed to download release manifest'

      manifest_commit=$("$node_bin" -e '
        const m = JSON.parse(
          require("node:fs").readFileSync(process.argv[1], "utf8")
        );
        const tag = process.argv[2];
        const arch = process.argv[3];

        if (
          typeof m.commit !== "string" ||
          !/^[a-f0-9]{7,40}$/.test(m.commit) ||
          (m.tag !== undefined && m.tag !== tag) ||
          (m.version !== undefined && `v${m.version}` !== tag) ||
          (m.arch !== undefined && m.arch !== arch)
        ) {
          throw new Error("Invalid or inconsistent release manifest.");
        }
        process.stdout.write(m.commit);
      ' "$latest_file" "$target_tag" "$rel_arch") ||
        fail validate 'Invalid release manifest'
    fi

    expected_sha=$(awk -v target="$payload_name" '
      {
        f=$2
        sub(/^\*/, "", f)
        if (f == target) {
          count++
          digest=tolower($1)
        }
      }
      END {
        if (count != 1) exit 1
        print digest
      }
    ' "$sums_file") ||
      fail validate "Missing or duplicate SHA-256 entry for $payload_name"

    printf '%s' "$expected_sha" | grep -Eq '^[0-9a-f]{64}$' ||
      fail validate "Invalid SHA-256 entry for $payload_name"

    tarball_to_stage="$tmp_dl_dir/$payload_name"
    wb_ui_msg INFO "Downloading verified release payload ($payload_name)..."
    fetch_rel_url "$payload_url" "$tarball_to_stage" || fail fetch "Failed to download $payload_name"

    actual_sha=$(sha256sum "$tarball_to_stage" | awk '{print tolower($1)}')
    if [ "$actual_sha" != "$expected_sha" ]; then
      fail validate "Checksum mismatch for $payload_name (expected $expected_sha, got $actual_sha)"
    fi

  fi

  stage_node="$node_bin"
  stage_script="$binary_stage_script"
  if [ -z "${WORKBENCH_BINARY_STAGE_SCRIPT:-}" ]; then
    _inspect_dir="$tmp_dl_dir/inspect"
    mkdir -p "$_inspect_dir"
    tar --no-same-owner --no-same-permissions -xzf "$tarball_to_stage" -C "$_inspect_dir" \
      ./.workbench-release-template.json ./runtime/node/bin/node ./scripts/workbench/binary-stage.mjs ./scripts/workbench/desktop-runtime.mjs ./packages/desktop/package.json ./packages/shared/src/workbench-env.mjs ./scripts/workbench/env.mjs 2>/dev/null || \
      tar --no-same-owner --no-same-permissions -xzf "$tarball_to_stage" -C "$_inspect_dir" \
        .workbench-release-template.json runtime/node/bin/node scripts/workbench/binary-stage.mjs scripts/workbench/desktop-runtime.mjs packages/desktop/package.json packages/shared/src/workbench-env.mjs scripts/workbench/env.mjs 2>/dev/null || true
    if [ -f "$_inspect_dir/runtime/node/bin/node" ] && [ -f "$_inspect_dir/scripts/workbench/binary-stage.mjs" ]; then
      chmod 755 "$_inspect_dir/runtime/node/bin/node" 2>/dev/null || true
      if "$_inspect_dir/runtime/node/bin/node" -v >/dev/null 2>&1; then
        stage_node="$_inspect_dir/runtime/node/bin/node"
        stage_script="$_inspect_dir/scripts/workbench/binary-stage.mjs"
      fi
    fi
  fi

  _probe=$(WORKBENCH_STATE_DIR="$state_dir" "$stage_node" "$stage_script" \
    --tarball "$tarball_to_stage" --sha256 "$expected_sha" --check-only 2>&1) ||
    fail validate "Invalid release archive: $_probe"

  "$node_bin" -e '
    const d = JSON.parse(process.argv[1]).template;
    const requestedTag = process.argv[2];
    const expectedCommit = process.argv[3];

    if (
      typeof d.tag !== "string" ||
      !/^v\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$/.test(d.tag) ||
      d.tag !== `v${d.version}` ||
      typeof d.commit !== "string" ||
      !/^[a-f0-9]{7,40}$/.test(d.commit) ||
      (requestedTag !== "local-artifact" && d.tag !== requestedTag) ||
      (expectedCommit && d.commit !== expectedCommit)
    ) {
      throw new Error("Release payload identity mismatch.");
    }

    process.stdout.write(d.tag + "\n" + d.commit + "\n");
  ' "$_probe" "$target_tag" "${manifest_commit:-}" > "$tmp_dl_dir/identity" ||
    fail validate 'Invalid release payload identity'

  {
    IFS= read -r target_tag &&
    IFS= read -r target_commit
  } < "$tmp_dl_dir/identity" ||
    fail validate 'Incomplete payload identity'

  healthy_dir=$(wb_pointer healthy)
  current_dir=$(wb_pointer current)
  staged_dir=$(wb_pointer staged)

  base_commit=""
  [ -z "$healthy_dir" ] || base_commit=$(wb_release_commit "$healthy_dir")
  [ -n "$base_commit" ] || [ -z "$current_dir" ] ||
    base_commit=$(wb_release_commit "$current_dir")

  release_matches_artifact() {
    [ -n "$1" ] || return 1
    "$node_bin" -e '
      try {
        const m = JSON.parse(
          require("node:fs").readFileSync(process.argv[1], "utf8")
        );
        process.exit(
          m.format === "binary" &&
          m.commit === process.argv[2] &&
          m.tag === process.argv[3] &&
          m.payloadSha256 === process.argv[4] ? 0 : 1
        );
      } catch {
        process.exit(1);
      }
    ' "$1/.workbench-release-meta.json" \
      "$target_commit" "$target_tag" "$expected_sha"
  }

  finish_release_update() {
    cleanup_rel_tmp
    trap - HUP INT TERM EXIT

    should_restart=false
    case "$restart_mode" in
      yes) should_restart=true ;;
      no) should_restart=false ;;
      prompt)
        if [ -t 0 ]; then
          printf '%s' 'Restart Workbench now to activate the update? [y/N] '
          read -r ans || ans="n"
          case "$ans" in
            [yY]|[yY][eE][sS]) should_restart=true ;;
          esac
        fi
        ;;
    esac

    if [ "$should_restart" = false ]; then
      wb_ui_msg WARNING "Activation pending: Update staged. The running release is unchanged."
      wb_ui_msg INFO "Activate the staged release with: $cli_name restart"
      exit 0
    fi

    exec 9>&-
    exec env WORKBENCH_CLI_NAME="$cli_name" /bin/sh "$wb_bin" restart
  }

  if [ "$initial" != true ]; then
    if release_matches_artifact "$staged_dir"; then
      wb_ui_msg SUCCESS "Release $(basename "$staged_dir") ($target_tag) is already staged."
      finish_release_update
    fi

    if [ -z "$staged_dir" ] &&
       [ "$healthy_dir" = "$current_dir" ] &&
       release_matches_artifact "$current_dir"; then
      wb_ui_msg SUCCESS "Workbench is already up to date ($target_tag, $target_commit)."
      exit 0
    fi
  fi

  ts=$(date -u +"%Y%m%d%H%M%S")
  short_commit=$(printf '%.7s' "$target_commit")
  release_id="${ts}-${short_commit}"
  [ ! -e "$releases_dir/$release_id" ] || release_id="${release_id}-$$"
  candidate_dir="$releases_dir/$release_id"

  wb_log update-start from "${base_commit:-none}" to "$target_commit" ref "$target_tag" release "$release_id"
  wb_ui_msg INFO "Staging binary release $release_id ($target_tag)..."

  headless_flag=""
  if [ "${WORKBENCH_HEADLESS:-0}" = "1" ] || [ -f "$state_dir/headless" ]; then
    headless_flag="--headless"
  fi
  WORKBENCH_STATE_DIR="$state_dir" "$stage_node" "$stage_script" \
    --tarball "$tarball_to_stage" --release-id "$release_id" --state-dir "$state_dir" \
    --ref "$target_tag" --sha256 "$expected_sha" ${headless_flag:+"$headless_flag"} >/dev/null ||
    fail validate "Binary release staging failed for $release_id"

  if [ ! -f "$state_dir/node_path" ] && command -v node >/dev/null 2>&1; then
    _sys_node=$(command -v node)
    case "$_sys_node" in
      "$releases_dir"/*/runtime/node/bin/node|*/node-exec) ;;
      *) printf '%s\n' "$_sys_node" > "$state_dir/node_path" 2>/dev/null || true ;;
    esac
  fi

  cleanup_rel_tmp
  trap - HUP INT TERM EXIT

  if [ "$initial" = true ]; then
    wb_set_pointer current "$candidate_dir"
    wb_log initial-release release "$release_id" commit "$target_commit"
    wb_ui_msg SUCCESS "Initial release $release_id installed. Start it with: $cli_name start"
    exit 0
  fi

  replaced=$(wb_pointer staged)
  wb_set_pointer staged "$candidate_dir"
  printf 'release\n' > "$state_dir/channel"
  wb_log stage-success release "$release_id" commit "$target_commit" replaced "${replaced:+$(basename "$replaced")}"
  wb_ui_msg SUCCESS "Release staged successfully: Workbench update staged successfully ($release_id, $target_tag)."

  finish_release_update
fi

# ==============================================================================
# MODE B: Source-development checkout build & stage (existing contributor flow)
# ==============================================================================
[ -n "$node_bin" ] || { wb_ui_msg_err ERROR 'node is not on PATH (set WORKBENCH_NODE_BIN).'; exit 1; }

# 2. Resolve the source repository (a .git directory or a linked worktree).
source_dir=""
if [ -n "$source_dir_opt" ]; then source_dir="$source_dir_opt"
elif [ -n "${WORKBENCH_SOURCE_DIR:-}" ]; then source_dir="$WORKBENCH_SOURCE_DIR"
elif [ -f "$state_dir/source_path" ]; then source_dir=$(cat "$state_dir/source_path" 2>/dev/null || true)
fi
if [ -z "$source_dir" ] || [ ! -e "$source_dir" ]; then
  if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then source_dir="$(git rev-parse --show-toplevel)"; fi
fi
if [ -z "$source_dir" ] || ! git -C "$source_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  fail pre-check "Configured source location '$source_dir' is not a valid Git repository or worktree (use --release or install.sh for packaged updates)."
fi
source_dir=$(git -C "$source_dir" rev-parse --show-toplevel)
printf '%s\n' "$source_dir" > "$state_dir/source_path"

# 3. Recover from earlier interrupted runs (SIGKILL, power loss). Ownership is proven, never assumed:
#    only directories directly inside releases_dir that are either marked as our candidate, or are
#    registered worktrees of the source repository without finished release metadata.
recover_orphans() {
  _rr=$(cd "$releases_dir" && pwd -P)
  _registered=$(git -C "$source_dir" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')
  for _d in "$_rr"/*; do
    [ -d "$_d" ] && [ ! -L "$_d" ] || continue
    wb_valid_release_name "$(basename "$_d")" || continue
    _owned=false
    [ -f "$_d/.workbench-candidate" ] && _owned=true
    if [ "$_owned" = false ] && [ ! -f "$_d/.workbench-release-meta.json" ] &&
       printf '%s\n' "$_registered" | grep -Fqx "$_d"; then _owned=true; fi
    [ "$_owned" = true ] || continue
    for _p in current staged healthy previous; do
      [ "$(wb_pointer_raw "$_p")" = "$_d" ] && continue 2
    done
    printf '%s\n' "Removing interrupted candidate from an earlier run: $_d" >&2
    if ! git -C "$source_dir" worktree remove --force "$_d" 2>/dev/null; then rm -rf -- "$_d"; fi
    wb_log orphan-removed dir "$_d"
  done
  git -C "$source_dir" worktree prune 2>/dev/null || true
}
recover_orphans

# 4. Cleanliness is enforced so the developer is alerted to uncommitted work; staging itself only reads
#    committed objects and never resets, checks out or cleans this worktree.
if [ -n "$(git -C "$source_dir" status --porcelain)" ]; then
  fail pre-check 'Git worktree is dirty. Commit, stash, or discard local changes before updating.'
fi

# 5. Target: the approved release channel. Never the branch the developer happens to have checked out.
channel="${WORKBENCH_UPDATE_CHANNEL:-}"
if [ -z "$channel" ] && [ -f "$state_dir/channel" ]; then channel=$(head -n 1 "$state_dir/channel" | tr -d '[:space:]'); fi
[ -n "$channel" ] || channel="origin/main"
target_ref="${target_ref_opt:-${WORKBENCH_UPDATE_REF:-$channel}}"
approved=true
wb_ui_msg INFO "Checking approved release channel ($target_ref)..."
if [ "$target_ref" != "$channel" ]; then
  approved=false
  if [ "$allow_unapproved" != true ]; then
    wb_ui_msg_err ERROR "'$target_ref' is not the approved release channel ('$channel'). Deploying another ref requires --allow-unapproved-ref."
    wb_log update-failure stage pre-check error "Unapproved ref refused: $target_ref"
    exit 1
  fi
  wb_ui_msg_err WARNING "Staging '$target_ref', which is NOT the approved channel '$channel'."
  if [ -t 0 ]; then
    printf '%s' "Type the ref to confirm: "
    read -r confirm || confirm=""
    [ "$confirm" = "$target_ref" ] || { wb_ui_msg_err ERROR 'Not confirmed; aborting.'; exit 1; }
  fi
fi

case "$target_ref" in
  origin/*)
    wb_ui_msg INFO 'Fetching upstream revisions from origin...'
    git -C "$source_dir" fetch origin || fail fetch 'Failed to fetch from upstream (origin).'
    ;;
esac

target_commit=$(git -C "$source_dir" rev-parse --verify "$target_ref^{commit}" 2>/dev/null || true)
[ -n "$target_commit" ] || fail pre-check "Cannot resolve target ref '$target_ref'."

# 6. Compare against what is deployed: verified healthy release, else current (legacy: dev checkout HEAD).
healthy_dir=$(wb_pointer healthy)
current_raw=$(wb_pointer_raw current)
staged_dir=$(wb_pointer staged)
base_commit=""
[ -n "$healthy_dir" ] && base_commit=$(wb_release_commit "$healthy_dir")
if [ -z "$base_commit" ] && [ -n "$current_raw" ]; then
  base_commit=$(wb_release_commit "$current_raw")
  [ -n "$base_commit" ] || base_commit=$(git -C "$current_raw" rev-parse HEAD 2>/dev/null || true)
fi

if [ "$initial" = true ] && wb_valid_release "$current_raw"; then
  wb_ui_msg INFO "Workbench already has an initial release; use $cli_name update."
  exit 0
fi
if [ -n "$staged_dir" ] && [ "$(wb_release_commit "$staged_dir")" = "$target_commit" ]; then
  wb_ui_msg SUCCESS "Release $(basename "$staged_dir") for $target_commit is already staged."
  wb_ui_msg WARNING "Activation pending: Activate it with: $cli_name restart"
  exit 0
fi
if [ "$initial" != true ] && [ "$base_commit" = "$target_commit" ] && [ -z "$staged_dir" ]; then
  wb_ui_msg SUCCESS "Workbench is already up to date ($target_commit)."
  exit 0
fi
if [ -n "$base_commit" ] && [ "$base_commit" != "$target_commit" ] &&
   ! git -C "$source_dir" merge-base --is-ancestor "$base_commit" "$target_commit" 2>/dev/null; then
  fail pre-check 'Upstream changes cannot be fast-forwarded (branches have diverged).'
fi

# 7. Runtime compatibility of the target release.
wb_ui_msg INFO 'Validating Node.js runtime compatibility...'
target_pkg=$(git -C "$source_dir" show "$target_commit:package.json" 2>/dev/null || true)
if [ -n "$target_pkg" ] && ! "$node_bin" -e '
    const pkg = JSON.parse(process.argv[1]);
    const m = pkg.engines && pkg.engines.node && pkg.engines.node.match(/>=\s*(\d+)/);
    if (m && parseInt(process.versions.node, 10) < parseInt(m[1], 10)) {
      console.error("Node version " + process.versions.node + " does not satisfy engines.node: " + pkg.engines.node);
      process.exit(1);
    }' "$target_pkg"; then
  fail pre-check 'Node runtime compatibility check failed'
fi

# 7b. Package manager and runtime execution preflight check before creating worktree
wb_ui_msg INFO 'Validating package manager compatibility...'
if ! corepack pnpm --version >/dev/null 2>&1; then
  fail pre-check "Corepack/pnpm execution failed using Node at '$node_bin'. Ensure Corepack and pnpm are compatible with the target release packageManager."
fi

# 8. Candidate worktree. Interruption (HUP/INT/TERM) aborts the running step, removes ONLY this candidate
#    (proven ours by path and marker) and leaves every pointer untouched. SIGKILL is recovered by step 3.
ts=$(date -u +"%Y%m%d%H%M%S")
short_commit=$(git -C "$source_dir" rev-parse --short "$target_commit")
release_id="${ts}-${short_commit}"
[ ! -e "$releases_dir/$release_id" ] || release_id="${release_id}-$$"
candidate_dir="$releases_dir/$release_id"
candidate_active=false
step_pid=""

cleanup_candidate() {
  [ "$candidate_active" = true ] || return 0
  candidate_active=false
  case "$candidate_dir" in "$releases_dir"/*) ;; *) return 0 ;; esac
  if [ -d "$candidate_dir" ] && [ ! -L "$candidate_dir" ]; then
    printf '%s\n' "Cleaning up candidate: $candidate_dir" >&2
    git -C "$source_dir" worktree remove --force "$candidate_dir" 2>/dev/null || rm -rf -- "$candidate_dir"
  fi
  git -C "$source_dir" worktree prune 2>/dev/null || true
}

on_signal() {
  trap '' HUP INT TERM
  if [ -n "$step_pid" ]; then kill -TERM "$step_pid" 2>/dev/null || true; wait "$step_pid" 2>/dev/null || true; fi
  wb_log update-failure stage interrupted error "Update interrupted by signal $1" release "$release_id"
  printf '%s\n' "Update interrupted ($1). Running service and release pointers are unchanged." >&2
  cleanup_candidate
  exit 130
}
trap 'on_signal HUP' HUP
trap 'on_signal INT' INT
trap 'on_signal TERM' TERM
trap 'cleanup_candidate' EXIT

# Run a build step in the background so a signal interrupts `wait` immediately instead of waiting for
# the step to finish. Locks are not inherited by build processes.
run_step() {
  ( cd "$candidate_dir" && exec "$@" 8>&- 9>&- ) &
  step_pid=$!
  _rc=0
  wait "$step_pid" || _rc=$?
  step_pid=""
  return "$_rc"
}

handle_candidate_failure() {
  wb_log update-failure stage "$1" error "$2" release "$release_id"
  wb_ui_msg_err ERROR "Update failed at stage: $1 ($2). Developer source checkout and running release remain untouched."
  exit 1   # EXIT trap removes the candidate
}

wb_log update-start from "$base_commit" to "$target_commit" ref "$target_ref" release "$release_id"
wb_ui_msg INFO "Staging release $release_id in an isolated candidate directory..."

candidate_active=true
if ! git -C "$source_dir" worktree add --detach "$candidate_dir" "$target_commit"; then
  candidate_active=false
  fail stage 'git worktree add failed'
fi
printf '{"pid":%s,"source":"%s"}\n' "$$" "$source_dir" > "$candidate_dir/.workbench-candidate"

wb_ui_msg INFO 'Installing dependencies with frozen lockfile...'
run_step corepack pnpm install --frozen-lockfile || handle_candidate_failure dependencies 'pnpm install failed'
wb_ui_msg INFO 'Running TypeScript typecheck...'
run_step corepack pnpm typecheck || handle_candidate_failure typecheck 'typecheck failed'
wb_ui_msg INFO 'Building production bundles...'
if [ -z "${WORKBENCH_HEADLESS:-}" ] && [ -f "$state_dir/headless" ]; then
  export WORKBENCH_HEADLESS=1
fi
if [ -z "${WORKBENCH_LIB_DIR:-}" ] && [ -f "$self_dir/activation-helper-api" ]; then
  export WORKBENCH_LIB_DIR="$self_dir"
fi
run_step corepack pnpm build || handle_candidate_failure build 'build failed'
wb_ui_msg INFO 'Validating release artifacts and supervisor compatibility...'
if [ ! -f "$candidate_dir/packages/server/dist/index.mjs" ] ||
   [ ! -f "$candidate_dir/packages/server/dist/ptyd.mjs" ] ||
   [ ! -f "$candidate_dir/packages/server/dist/terminal-state.mjs" ]; then
  handle_candidate_failure validate 'missing server bundle artifacts (dist/index.mjs, dist/ptyd.mjs, or dist/terminal-state.mjs)'
fi
if ! "$node_bin" -c "$candidate_dir/packages/server/dist/ptyd.mjs" 2>/dev/null; then
  handle_candidate_failure validate 'supervisor dist/ptyd.mjs is not valid JavaScript'
fi
if ! "$node_bin" -c "$candidate_dir/packages/server/dist/terminal-state.mjs" 2>/dev/null; then
  handle_candidate_failure validate 'supervisor dist/terminal-state.mjs is not valid JavaScript'
fi
if [ ! -d "$candidate_dir/packages/server/node_modules/node-pty" ]; then
  handle_candidate_failure validate 'node-pty dependency is missing'
fi
wb_ui_msg INFO 'Running profile test suite...'
run_step corepack pnpm --filter @anvilary/workbench-server exec tsx --test tests/unit/agents/profiles.test.ts ||
  handle_candidate_failure test 'profiles test failed'

# 9. Finalize: detach from git, write metadata, then drop the candidate marker (the release becomes valid).
trap '' HUP INT TERM
rm -f "$candidate_dir/.git"
git -C "$source_dir" worktree prune 2>/dev/null || true
channel_state=approved; [ "$approved" = true ] || channel_state=unapproved
if ! "$node_bin" -e '
  const [releaseId, commit, ref, channel, builtAt, source] = process.argv.slice(1);
  console.log(JSON.stringify({ releaseId, commit, ref, channel, builtAt, source, schema: 2, supervisor: true }));
' "$release_id" "$target_commit" "$target_ref" "$channel_state" "$ts" "$source_dir" > "$candidate_dir/.workbench-release-meta.json"; then
  handle_candidate_failure validate 'could not write release identity'
fi
rm -f "$candidate_dir/.workbench-candidate"
if ! wb_valid_release "$candidate_dir"; then
  handle_candidate_failure validate 'built release is missing service entry points'
fi
candidate_active=false
trap - HUP INT TERM EXIT

if [ "$initial" = true ]; then
  wb_set_pointer current "$candidate_dir"
  wb_log initial-release release "$release_id" commit "$target_commit"
  wb_ui_msg SUCCESS "Initial release $release_id installed. Start it with: $cli_name start"
  exit 0
fi

replaced=$(wb_pointer staged)
wb_set_pointer staged "$candidate_dir"
wb_log stage-success release "$release_id" commit "$target_commit" replaced "${replaced:+$(basename "$replaced")}"
wb_ui_msg SUCCESS "Release staged successfully: Workbench update staged successfully ($release_id)."

# 10. Activation.
should_restart=false
case "$restart_mode" in
  yes) should_restart=true ;;
  no) should_restart=false ;;
  prompt)
    if [ -t 0 ]; then
      printf '%s' 'Restart Workbench now to activate the update? [y/N] '
      read -r ans || ans="n"
      case "$ans" in [yY]|[yY][eE][sS]) should_restart=true ;; esac
    fi
    ;;
esac

if [ "$should_restart" = false ]; then
  wb_ui_msg WARNING "Activation pending: Update staged. The service keeps booting the current release, even after a crash or reboot."
  wb_ui_msg INFO "Activate the staged release with: $cli_name restart"
  exit 0
fi

exec 9>&-
exec env WORKBENCH_CLI_NAME="$cli_name" /bin/sh "$wb_bin" restart
