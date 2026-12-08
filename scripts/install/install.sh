#!/bin/sh
# Anvilary Workbench Canonical Linux Installer (POSIX sh)
#
# Quick installation:
#   curl -fsSL https://anvilary.tools/workbench/install.sh | sh
#
# Inspect-before-execution alternative:
#   curl -fsSLO https://anvilary.tools/workbench/install.sh
#   less install.sh
#   sh install.sh
#
# Architecture (Alternative A):
#   1. System Electron runtime (`workbench-electron-<ev>_<arch>.deb`) installed via apt-get
#      strictly when missing or unverified, owning only `/opt/workbench-electron/<ev>` and AppArmor.
#   2. Self-contained immutable user-space release payload (`anvilary-workbench-payload-<ver>-linux-<arch>.tar.gz`)
#      containing prebuilt backend, ptyd supervisor, Web UI, desktop code, production node_modules,
#      stripped ABI-matched Node binary, and user lifecycle scripts under `~/.local/share/workbench/`.
#
# Trust Model:
#   - Enforces HTTPS (TLS >= 1.2) to GitHub Releases and verified `SHA256SUMS.txt` integrity digests
#     before invoking `sudo apt-get` or extracting any archive.
#   - `SHA256SUMS.txt` originates from the same GitHub Release publisher and protects against in-transit
#     corruption; transport authenticity relies on HTTPS TLS.
#     Release artifacts are qualified against their exact source revision and recorded digests.
#   - Entire script body sits inside main() and is invoked at the final line so interrupted
#     `curl | sh` streams do not execute truncated commands.
set -eu

main() {
  GITHUB_REPO="${WORKBENCH_GITHUB_REPO:-Anvilary/Workbench}"
  GITHUB_API_BASE="${WORKBENCH_GITHUB_API_BASE:-https://api.github.com}"
  ALLOW_LOCALHOST_HTTP="${WORKBENCH_ALLOW_LOCALHOST_HTTP:-0}"
  REQUESTED_VERSION="${WORKBENCH_INSTALL_VERSION:-}"
  NO_START=0
  DRY_RUN=0
  HEADLESS="${WORKBENCH_HEADLESS:-0}"
  FORCE_RESTART=0

  usage() {
    cat <<'EOF'
Usage: install.sh [options]

Options:
  --version <tag>   Install a specific approved release tag (default: latest stable release)
  --no-start        Stage/configure services and desktop integration without starting or restarting
  --headless        Skip Electron runtime .deb and desktop integration setup
  --force           Authorize restart if active coding agents remain inside workbench.service cgroup
  --dry-run         Detect platform, resolve release metadata, and exit without modifying state
  -h, --help        Show this help message
EOF
  }

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --version)
        [ "$#" -ge 2 ] && [ -n "$2" ] || { printf '%s\n' 'Error: --version requires a value.' >&2; exit 2; }
        REQUESTED_VERSION="$2"
        shift 2
        ;;
      --no-start) NO_START=1; shift ;;
      --headless) HEADLESS=1; shift ;;
      --force) FORCE_RESTART=1; shift ;;
      --dry-run) DRY_RUN=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) printf 'Error: unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
  done

  wb_i_log()  { printf '[Anvilary] INFO     %s\n' "$*"; }
  wb_i_warn() { printf '[Anvilary] WARNING  %s\n' "$*" >&2; }
  wb_i_die()  { printf '[Anvilary] ERROR    %s\n' "$*" >&2; exit 1; }

  require_cmd() {
    command -v "$1" >/dev/null 2>&1 || wb_i_die "Required command '$1' was not found on PATH."
  }

  validate_url() {
    case "$1" in
      https://api.github.com/*|https://github.com/*|https://objects.githubusercontent.com/*|https://release-assets.githubusercontent.com/*|https://github-releases.githubusercontent.com/*)
        return 0
        ;;
      https://*)
        wb_i_die "Refusing untrusted HTTPS host outside GitHub Releases: $1"
        ;;
      http://127.0.0.1:*/*|http://localhost:*/*|http://127.0.0.1:*|http://localhost:*)
        if [ "$ALLOW_LOCALHOST_HTTP" = "1" ]; then
          _auth=${1#http://}
          _auth=${_auth%%/*}
          case "$_auth" in
            *@*) wb_i_die "Refusing userinfo in localhost URL: $1" ;;
            127.0.0.1:[0-9]*|localhost:[0-9]*)
              case "${_auth#*:}" in
                *[!0-9]*|'') wb_i_die "Refusing invalid localhost port in URL: $1" ;;
                *) return 0 ;;
              esac
              ;;
          esac
        fi
        wb_i_die "Refusing insecure non-HTTPS URL: $1"
        ;;
      *) wb_i_die "Refusing unsupported URL scheme: $1" ;;
    esac
  }

  curl_fetch() {
    _cur_url="$1"
    _dest="$2"
    _hdr="$TMP_DIR/curl-headers.$$"
    _hops=0
    while [ "$_hops" -lt 6 ]; do
      validate_url "$_cur_url"
      _proto="=https"
      [ "$ALLOW_LOCALHOST_HTTP" = "1" ] && _proto="=https,http"
      rm -f -- "$_hdr"
      case "$_cur_url" in
        https://api.github.com/*)
          if [ -n "${GITHUB_TOKEN:-}" ]; then
            curl -sS --proto "$_proto" --tlsv1.2 --connect-timeout 15 --max-time 600 \
              --retry 3 --retry-delay 2 \
              -H "Accept: application/vnd.github+json" \
              -H "User-Agent: anvilary-workbench-installer/1" \
              -H "Authorization: Bearer ${GITHUB_TOKEN}" \
              -D "$_hdr" -o "$_dest" "$_cur_url" || { rm -f -- "$_hdr"; return 1; }
          else
            curl -sS --proto "$_proto" --tlsv1.2 --connect-timeout 15 --max-time 600 \
              --retry 3 --retry-delay 2 \
              -H "Accept: application/vnd.github+json" \
              -H "User-Agent: anvilary-workbench-installer/1" \
              -D "$_hdr" -o "$_dest" "$_cur_url" || { rm -f -- "$_hdr"; return 1; }
          fi
          ;;
        *)
          curl -sS --proto "$_proto" --tlsv1.2 --connect-timeout 15 --max-time 600 \
            --retry 3 --retry-delay 2 \
            -H "User-Agent: anvilary-workbench-installer/1" \
            -D "$_hdr" -o "$_dest" "$_cur_url" || { rm -f -- "$_hdr"; return 1; }
          ;;
      esac
      _status=$(awk 'toupper($1) ~ /^HTTP\// { code=$2 } END { print code }' "$_hdr" | tr -d '\r')
      case "$_status" in
        200|201|204)
          rm -f -- "$_hdr"
          return 0
          ;;
        301|302|303|307|308)
          _loc=$(awk 'tolower($0) ~ /^location:[[:space:]]*/ { sub(/^[^:]*:[[:space:]]*/, ""); sub(/\r$/, ""); sub(/[[:space:]]+$/, ""); loc=$0 } END { print loc }' "$_hdr")
          rm -f -- "$_hdr"
          [ -n "$_loc" ] || wb_i_die "HTTP redirect without Location header from $_cur_url"
          case "$_loc" in
            http://*|https://*) _cur_url="$_loc" ;;
            /*)
              _origin=$(printf '%s' "$_cur_url" | sed -E 's|^([a-zA-Z0-9+.-]+://[^/]+).*|\1|')
              _cur_url="${_origin}${_loc}"
              ;;
            *) wb_i_die "Refusing unsupported relative redirect '$_loc' from $_cur_url" ;;
          esac
          _hops=$((_hops + 1))
          ;;
        *)
          rm -f -- "$_hdr"
          wb_i_warn "HTTP request failed (${_status:-unknown}) for $_cur_url"
          return 1
          ;;
      esac
    done
    wb_i_die "Too many HTTP redirects fetching $1"
  }

  # 1. Privilege and environment sanity checks before mutating anything.
  : "${HOME:?HOME is required}"
  if [ "$(id -u)" -eq 0 ]; then
    wb_i_die 'Do not run install.sh as root or via sudo. Run it as your normal desktop user; sudo will be invoked only if a system Electron runtime .deb must be installed.'
  fi

  require_cmd curl
  require_cmd tar
  require_cmd gzip
  require_cmd sha256sum
  require_cmd awk
  require_cmd grep
  require_cmd sed
  require_cmd python3

  os_name="${WORKBENCH_OVERRIDE_UNAME_S:-$(uname -s)}"
  [ "$os_name" = "Linux" ] || wb_i_die "Unsupported operating system '$os_name'. Qualified desktop target: Ubuntu 24.04 LTS+ Linux (x86_64)."

  os_release="${WORKBENCH_OS_RELEASE_FILE:-/etc/os-release}"
  [ -r "$os_release" ] || wb_i_die "Cannot detect Linux distribution ($os_release is missing). Qualified target: Ubuntu 24.04 LTS+ Linux (x86_64)."

  distro_id=""; distro_like=""; distro_pretty=""
  while IFS='=' read -r _k _v; do
    _v="${_v%\"}"
    _v="${_v#\"}"
    case "$_k" in
      ID) distro_id="$_v" ;;
      ID_LIKE) distro_like="$_v" ;;
      PRETTY_NAME) distro_pretty="$_v" ;;
    esac
  done < "$os_release"

  supported=0
  case "$distro_id" in
    ubuntu|pop|linuxmint|elementary|zorin|neon) supported=1 ;;
  esac
  if [ "$supported" -eq 0 ]; then
    case " $distro_like " in
      *" ubuntu "*) supported=1 ;;
    esac
  fi
  if [ "$supported" -ne 1 ] && [ "${WORKBENCH_ALLOW_UNQUALIFIED_DISTRO:-0}" = "1" ]; then
    supported=1
    wb_i_warn "Proceeding on unqualified Linux distribution '${distro_pretty:-$distro_id}' via WORKBENCH_ALLOW_UNQUALIFIED_DISTRO=1."
  fi
  [ "$supported" -eq 1 ] || wb_i_die "Unsupported Linux distribution '${distro_pretty:-$distro_id}'. Qualified target: Ubuntu 24.04 LTS+ (x86_64). Set WORKBENCH_ALLOW_UNQUALIFIED_DISTRO=1 only for unsupported self-testing."

  raw_arch="${WORKBENCH_OVERRIDE_UNAME_M:-$(uname -m)}"
  case "$raw_arch" in
    x86_64|amd64) ARCH="amd64" ;;
    aarch64|arm64) ARCH="arm64" ;;
    *) wb_i_die "Unsupported CPU architecture '$raw_arch'. Qualified target: x86_64 (amd64)." ;;
  esac

  if [ "$HEADLESS" != "1" ] && [ -z "${WORKBENCH_DEB_EXTRACT_ROOT:-}" ]; then
    require_cmd dpkg
    require_cmd apt-get
  fi
  if [ "${WORKBENCH_SKIP_SYSTEMD:-0}" != "1" ] && [ "$DRY_RUN" -eq 0 ]; then
    require_cmd systemctl
  fi

  wb_i_log "Detected platform: ${distro_pretty:-$distro_id} (${ARCH})"

  state_dir="${WORKBENCH_STATE_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/workbench}"
  lib_dir="${WORKBENCH_LIB_DIR:-$HOME/.local/lib/workbench}"
  bin_dir="${WORKBENCH_BIN_DIR:-$HOME/.local/bin}"
  unit_dir="${WORKBENCH_SYSTEMD_USER_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user}"
  unit_name="${WORKBENCH_UNIT:-workbench.service}"
  ptyd_unit_name="${WORKBENCH_PTYD_UNIT:-workbench-ptyd.service}"
  runtime_name="${WORKBENCH_RUNTIME_NAME:-workbench}"
  ptyd_runtime_name="${WORKBENCH_PTYD_RUNTIME_NAME:-workbench-ptyd}"

  # Enforce existing legacy migration boundary before modifying user state.
  legacy_state="${XDG_DATA_HOME:-$HOME/.local/share}/maw"
  legacy_unit=false
  for _legacy in maw.service maw-ptyd.service; do
    if [ -e "$unit_dir/$_legacy" ] || [ -L "$unit_dir/$_legacy" ]; then
      [ "$(readlink "$unit_dir/$_legacy" 2>/dev/null || true)" = "/dev/null" ] || legacy_unit=true
    fi
  done
  if [ "$legacy_unit" = "true" ] || { [ -L "$legacy_state/current" ] && [ ! -f "$state_dir/migration/identity-v1.json" ]; }; then
    wb_i_die 'A legacy maw installation exists. Complete legacy identity migration before running install.sh.'
  fi

  # 2. Private temporary directory + cleanup trap.
  old_umask=$(umask)
  umask 077
  TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/workbench-install.XXXXXX")
  chmod 700 "$TMP_DIR"
  umask "$old_umask"

  cleanup_install() {
    rm -rf -- "${TMP_DIR:-}" 2>/dev/null || true
  }
  on_install_sig() {
    trap '' HUP INT TERM
    cleanup_install
    exit 130
  }
  trap 'cleanup_install' EXIT
  trap 'on_install_sig' HUP INT TERM

  # 3. Resolve approved GitHub Release metadata.
  printf '%s' "$GITHUB_REPO" | grep -Eq '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$' || wb_i_die "Invalid repository identifier: $GITHUB_REPO"
  if [ -n "$REQUESTED_VERSION" ]; then
    printf '%s' "$REQUESTED_VERSION" | grep -Eq '^[A-Za-z0-9._-]+$' || wb_i_die "Invalid version tag: $REQUESTED_VERSION"
    release_api_url="${GITHUB_API_BASE%/}/repos/${GITHUB_REPO}/releases/tags/${REQUESTED_VERSION}"
  else
    release_api_url="${GITHUB_API_BASE%/}/repos/${GITHUB_REPO}/releases/latest"
  fi
  wb_i_log "Resolving release metadata from ${release_api_url}..."
  release_json="$TMP_DIR/release.json"
  curl_fetch "$release_api_url" "$release_json" || wb_i_die "Failed to fetch release metadata from ${release_api_url}."

  # Parse structured release metadata without evaluating shell code.
  parsed_file="$TMP_DIR/release-fields"

  python3 - "$release_json" "$ARCH" "$REQUESTED_VERSION" > "$parsed_file" <<'PY_META'
import json
import re
import sys

filename, arch, requested = sys.argv[1:]

def fail(message):
    print(message, file=sys.stderr)
    raise SystemExit(1)

try:
    with open(filename, encoding="utf-8") as f:
        data = json.load(f)
except (OSError, ValueError) as exc:
    fail(f"Invalid release metadata: {exc}")

if not isinstance(data, dict):
    fail("Release metadata must be a JSON object.")

if data.get("draft", False) is not False:
    fail("Release is a draft; refusing to install.")

if data.get("prerelease", False) is not False:
    fail("Release is a prerelease; refusing stable install.")

tag = data.get("tag_name", "")

if not isinstance(tag, str) or not re.fullmatch(
    r"v[0-9]+\.[0-9]+\.[0-9]+", tag
):
    fail("Invalid stable release tag.")

if requested and tag != requested:
    fail(
        f"Requested release {requested} does not match "
        f"returned release {tag}."
    )

assets = data.get("assets")

if not isinstance(assets, list):
    fail("Release assets must be a JSON array.")

def find_asset(predicate, required=True):
    matches = []

    for asset in assets:
        if not isinstance(asset, dict):
            fail("Invalid release asset metadata.")

        name = asset.get("name", "")

        if isinstance(name, str) and predicate(name):
            url = asset.get("browser_download_url", "")

            if not isinstance(url, str) or not url:
                fail(f"Missing download URL for {name}.")

            if any(ord(c) <= 32 or ord(c) in (92, 127) for c in url):
                fail(f"Invalid control character in URL for {name}.")

            matches.append((name, url))

    if len(matches) > 1:
        fail("Ambiguous release assets; refusing installation.")

    if not matches:
        if required:
            fail("Required release asset is missing.")
        return "", ""

    return matches[0]

version = tag[1:]
expected_payload = (
    f"anvilary-workbench-payload-{version}-linux-{arch}.tar.gz"
)

payload = find_asset(
    lambda name: name == expected_payload
)

deb = find_asset(
    lambda name: re.fullmatch(
        rf"workbench-electron-[0-9]+\.[0-9]+\.[0-9]+_{arch}\.deb",
        name,
    ) is not None,
    required=False,
)

sums = find_asset(
    lambda name: name == "SHA256SUMS.txt"
)

latest = find_asset(
    lambda name: name == "latest-linux.json",
    required=False,
)

for value in (
    tag,
    payload[0],
    payload[1],
    deb[0],
    deb[1],
    sums[1],
    latest[1],
):
    print(value)
PY_META

  {
    IFS= read -r RELEASE_TAG
    IFS= read -r PAYLOAD_NAME
    IFS= read -r PAYLOAD_URL
    IFS= read -r DEB_NAME
    IFS= read -r DEB_URL
    IFS= read -r SHA_URL
    IFS= read -r LATEST_URL
  } < "$parsed_file"

  validate_url "$PAYLOAD_URL"
  validate_url "$SHA_URL"
  [ -z "${DEB_URL:-}" ] || validate_url "$DEB_URL"
  printf '%s' "$PAYLOAD_NAME" | grep -Eq "^anvilary-workbench-payload-[0-9A-Za-z._-]+-linux-${ARCH}\\.tar\\.gz$" ||
    wb_i_die "Unexpected payload asset filename: $PAYLOAD_NAME"
  if [ -n "${DEB_NAME:-}" ]; then
    printf '%s' "$DEB_NAME" | grep -Eq "^workbench-electron-[0-9]+\\.[0-9]+\\.[0-9]+_${ARCH}\\.deb$" ||
      wb_i_die "Unexpected Electron .deb asset filename: $DEB_NAME"
  fi

  wb_i_log "Selected release: ${RELEASE_TAG} (${PAYLOAD_NAME})"

  if [ "$DRY_RUN" -eq 1 ]; then
    wb_i_log "Dry run complete. Would download, verify SHA-256, and stage:"
    wb_i_log "  Checksums: ${SHA_URL}"
    wb_i_log "  Payload:   ${PAYLOAD_URL}"
    [ -z "${DEB_URL:-}" ] || wb_i_log "  Runtime:   ${DEB_URL} (installed via sudo apt-get if Electron runtime missing)"
    exit 0
  fi

  sums_path="$TMP_DIR/SHA256SUMS.txt"
  payload_path="$TMP_DIR/$PAYLOAD_NAME"
  wb_i_log "Downloading integrity manifest (SHA256SUMS.txt)..."
  curl_fetch "$SHA_URL" "$sums_path" || wb_i_die "Failed to download SHA256SUMS.txt."

  lookup_sha() {
    awk -v target="$1" '
      {
        f=$2
        sub(/^\*/, "", f)
        if (f == target) {
          digest=tolower($1)
          count++
        }
      }
      END {
        if (count == 1) print digest
      }
    ' "$sums_path"
  }

  verify_sha256() {
    _file="$1"; _name="$2"
    _expected=$(lookup_sha "$_name")
    printf '%s' "$_expected" | grep -Eq '^[0-9a-f]{64}$' || wb_i_die "SHA256SUMS.txt lacks a valid entry for $_name."
    _actual=$(sha256sum "$_file" | awk '{print tolower($1)}')
    [ "$_actual" = "$_expected" ] || wb_i_die "Integrity verification FAILED for $_name (expected $_expected, got $_actual)."
    wb_i_log "Verified SHA-256 for $_name ($(printf '%.12s' "$_actual")...)"
  }

  wb_i_log "Downloading ${PAYLOAD_NAME} from GitHub Releases..."
  curl_fetch "$PAYLOAD_URL" "$payload_path" || wb_i_die "Failed to download ${PAYLOAD_NAME}."
  verify_sha256 "$payload_path" "$PAYLOAD_NAME"

  # Inspect payload before touching system packages: extract only template + node binary cleanly into temp inspect dir.
  inspect_dir="$TMP_DIR/inspect"
  mkdir -p "$inspect_dir"
  tar --no-same-owner --no-same-permissions -xzf "$payload_path" -C "$inspect_dir" \
    ./.workbench-release-template.json ./runtime/node/bin/node ./scripts/workbench/binary-stage.mjs ./scripts/workbench/desktop-runtime.mjs ./packages/desktop/package.json ./packages/shared/src/workbench-env.mjs ./scripts/workbench/env.mjs 2>/dev/null || \
    tar --no-same-owner --no-same-permissions -xzf "$payload_path" -C "$inspect_dir" \
      .workbench-release-template.json runtime/node/bin/node scripts/workbench/binary-stage.mjs scripts/workbench/desktop-runtime.mjs packages/desktop/package.json packages/shared/src/workbench-env.mjs scripts/workbench/env.mjs || \
    wb_i_die "Release payload is missing required metadata or staging helpers."

  staged_node="$inspect_dir/runtime/node/bin/node"
  chmod 755 "$staged_node"
  "$staged_node" "$inspect_dir/scripts/workbench/binary-stage.mjs" \
    --tarball "$payload_path" \
    --sha256 "$(lookup_sha "$PAYLOAD_NAME")" \
    --check-only >/dev/null || wb_i_die "Release archive preflight validation failed."

  payload_tag=$("$staged_node" -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).tag || "")' "$inspect_dir/.workbench-release-template.json")
  expected_deb_ev=$("$staged_node" -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).electronVersion || "")' "$inspect_dir/.workbench-release-template.json")
  [ -z "$RELEASE_TAG" ] || [ "$payload_tag" = "$RELEASE_TAG" ] ||
    wb_i_die "Release metadata mismatch: API tag '$RELEASE_TAG' does not match verified payload tag '$payload_tag'."

  # Acquire the canonical lifecycle lock before modifying installation state.
  require_cmd flock
  update_lock="${WORKBENCH_UPDATE_LOCK:-${MAW_UPDATE_LOCK:-$state_dir/update.lock}}"
  (umask 077; mkdir -p "$state_dir" "$(dirname -- "$update_lock")")
  exec 9>>"$update_lock"
  flock -n 9 || wb_i_die 'Another Workbench install, update, or uninstall is already in progress.'

  payload_desktop_ev=$("$staged_node" -e '
    const pkg = JSON.parse(
      require("fs").readFileSync(process.argv[1], "utf8")
    );
    process.stdout.write(pkg.devDependencies?.electron || "");
  ' "$inspect_dir/packages/desktop/package.json")

  [ "$payload_desktop_ev" = "$expected_deb_ev" ] ||
    wb_i_die "Electron version mismatch between release metadata and desktop package."

  if [ -n "${DEB_NAME:-}" ]; then
    [ "$DEB_NAME" = "workbench-electron-${expected_deb_ev}_${ARCH}.deb" ] ||
      wb_i_die "Electron runtime asset does not match the verified payload."
  fi

  # 4. Verify or install versioned Electron system runtime (.deb) BEFORE staging user payload.
  if [ "$HEADLESS" != "1" ]; then
    electron_needed=0
    if ! "$staged_node" -e '
      const { assertRuntime } = await import(process.argv[1]);
      await assertRuntime(process.argv[2]);
    ' "file://$inspect_dir/scripts/workbench/desktop-runtime.mjs" "$inspect_dir" >/dev/null 2>&1; then
      electron_needed=1
    fi

    if [ "$electron_needed" -eq 1 ]; then
      [ -n "${DEB_URL:-}" ] || wb_i_die "Required Electron runtime is missing on this host and release ${RELEASE_TAG} did not include a .deb package."
      require_cmd dpkg-deb
      deb_path="$TMP_DIR/$DEB_NAME"
      wb_i_log "Downloading versioned Electron runtime (${DEB_NAME})..."
      curl_fetch "$DEB_URL" "$deb_path" || wb_i_die "Failed to download ${DEB_NAME}."
      [ -f "$deb_path" ] && [ ! -L "$deb_path" ] || wb_i_die "Downloaded runtime package path is unsafe."
      verify_sha256 "$deb_path" "$DEB_NAME"

      # Bind verified .deb metadata and file contents strictly to the verified payload's Electron version.
      expected_deb_pkg="workbench-electron-$(printf '%s' "$expected_deb_ev" | tr '.' '-')"
      actual_deb_pkg=$(dpkg-deb --field "$deb_path" Package 2>/dev/null || true)
      actual_deb_ver=$(dpkg-deb --field "$deb_path" Version 2>/dev/null || true)
      actual_deb_arch=$(dpkg-deb --field "$deb_path" Architecture 2>/dev/null || true)
      [ "$actual_deb_pkg" = "$expected_deb_pkg" ] ||
        wb_i_die "Runtime .deb package '$actual_deb_pkg' does not match expected '$expected_deb_pkg'."
      [ "$actual_deb_ver" = "$expected_deb_ev" ] ||
        wb_i_die "Runtime .deb version '$actual_deb_ver' does not match verified payload Electron version '$expected_deb_ev'."
      [ "$actual_deb_arch" = "$ARCH" ] ||
        wb_i_die "Runtime .deb architecture '$actual_deb_arch' does not match host '$ARCH'."

      dpkg-deb -c "$deb_path" | awk -v ev="$expected_deb_ev" '
        BEGIN { sandbox_ok = 0 }
        {
          perms = $1
          path = $6
          sub(/^\.\//, "", path)
          sub(/\/$/, "", path)
          if (substr(perms, 1, 1) ~ /[lspcbh]/) {
            print "Disallowed non-regular/symlink entry in .deb: " path > "/dev/stderr"
            exit 1
          }
          allowed = (path == "" || path == "." || path == "opt" || path == "opt/workbench-electron" ||
            path == ("opt/workbench-electron/" ev) || index(path, "opt/workbench-electron/" ev "/") == 1 ||
            path == "etc" || path == "etc/apparmor.d" || path == ("etc/apparmor.d/workbench-electron-" ev))
          if (!allowed) {
            print "Unexpected destination path inside .deb: " path > "/dev/stderr"
            exit 1
          }
          if (path == ("opt/workbench-electron/" ev "/chrome-sandbox")) {
            if (substr(perms, 1, 4) != "-rws") {
              print "chrome-sandbox missing SUID bit: " perms > "/dev/stderr"
              exit 1
            }
            sandbox_ok = 1
          } else if (perms ~ /[sS]/) {
            print "Unexpected setuid/setgid entry inside .deb: " path " (" perms ")" > "/dev/stderr"
            exit 1
          }
        }
        END {
          if (sandbox_ok != 1) {
            print "chrome-sandbox missing inside runtime .deb" > "/dev/stderr"
            exit 1
          }
        }
      ' || wb_i_die "Runtime .deb security inspection failed for ${DEB_NAME}."

      # Inspect DEBIAN control metadata and maintainer scripts before privileged installation.
      deb_ctrl_dir="$TMP_DIR/deb-ctrl"
      rm -rf -- "$deb_ctrl_dir"
      mkdir -m 700 "$deb_ctrl_dir"
      dpkg-deb --control "$deb_path" "$deb_ctrl_dir" || wb_i_die "Failed to inspect .deb control metadata for ${DEB_NAME}."
      for _cf in "$deb_ctrl_dir"/* "$deb_ctrl_dir"/.*; do
        _bn=$(basename -- "$_cf")
        case "$_bn" in
          .|..) continue ;;
          control|postinst|postrm)
            [ -f "$_cf" ] && [ ! -L "$_cf" ] || wb_i_die "Unsafe maintainer file type in ${DEB_NAME}: $_bn"
            ;;
          *)
            wb_i_die "Unexpected maintainer control file in ${DEB_NAME}: $_bn"
            ;;
        esac
      done
      if grep -Eiq '^(Pre-Depends|Breaks|Replaces|Conflicts):' "$deb_ctrl_dir/control"; then
        wb_i_die "Unexpected package relationship header in ${DEB_NAME} control file."
      fi
      for _ms in postinst postrm; do
        [ -f "$deb_ctrl_dir/$_ms" ] || continue
        if [ "$_ms" = "postinst" ]; then
          expected_ms="#!/bin/sh
set -e
case \"\$1\" in
  configure)
    if command -v apparmor_parser >/dev/null 2>&1 && test -w /sys/kernel/security/apparmor/.load && test -f /etc/apparmor.d/workbench-electron-${expected_deb_ev}; then
      apparmor_parser -r /etc/apparmor.d/workbench-electron-${expected_deb_ev}
    fi
    ;;
esac"
        else
          expected_ms="#!/bin/sh
set -e
case \"\$1\" in
  remove|purge)
    if command -v apparmor_parser >/dev/null 2>&1 && test -w /sys/kernel/security/apparmor/.remove; then
      printf 'profile workbench-electron-%s {}\n' '${expected_deb_ev}' | apparmor_parser -R >/dev/null 2>&1 || true
    fi
    ;;
esac"
        fi
        actual_ms=$(sed -e :a -e '/^\n*$/{$d;N;ba' -e '}' "$deb_ctrl_dir/$_ms")
        [ "$actual_ms" = "$expected_ms" ] ||
          wb_i_die "Maintainer script $_ms in ${DEB_NAME} failed strict AppArmor policy verification."
      done

      verify_sha256 "$deb_path" "$DEB_NAME" >/dev/null
      if [ -n "${WORKBENCH_DEB_EXTRACT_ROOT:-}" ]; then
        wb_i_log "Extracting verified .deb into isolated test root: ${WORKBENCH_DEB_EXTRACT_ROOT}"
        mkdir -p "$WORKBENCH_DEB_EXTRACT_ROOT"
        dpkg-deb -x "$deb_path" "$WORKBENCH_DEB_EXTRACT_ROOT"
      else
        require_cmd sudo
        wb_i_log "Installing verified Electron runtime package via sudo apt-get..."
        if ( : </dev/tty ) 2>/dev/null; then
          sudo -v </dev/tty || wb_i_die "Administrator authorization failed."
          sudo apt-get update -qq </dev/tty || true
          sudo apt-get install -y --no-install-recommends "$deb_path" </dev/tty
        else
          sudo -n apt-get install -y --no-install-recommends "$deb_path" || \
            wb_i_die "Electron runtime installation requires sudo privileges. Re-run interactively or install ${DEB_NAME} with sudo apt-get install."
        fi
      fi
    else
      wb_i_log "Matching system Electron runtime already verified; keeping existing runtime untouched."
    fi
  fi

  # 5. Prepare installation directories while holding the lifecycle lock.
  install -d -m 700 "$state_dir" "$state_dir/releases" "$lib_dir" "${XDG_STATE_HOME:-$HOME/.local/state}/workbench/logs"
  install -d "$bin_dir"

  target_commit=$("$staged_node" -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).commit)' "$inspect_dir/.workbench-release-template.json")
  ts=$(date -u +"%Y%m%d%H%M%S")
  short_commit=$(printf '%.7s' "$target_commit")
  release_id="${ts}-${short_commit}"
  [ ! -e "$state_dir/releases/$release_id" ] || release_id="${release_id}-$$"
  candidate_dir="$state_dir/releases/$release_id"

  was_installed=0
  if [ -L "$state_dir/current" ] || [ -e "$state_dir/current" ]; then
    current_target=$(readlink -f "$state_dir/current" 2>/dev/null || true)
    case "$current_target" in
      "$(cd "$state_dir/releases" && pwd -P)"/*)
        was_installed=1
        ;;
      *)
        wb_i_warn "Preserving legacy current ($current_target) as $state_dir/legacy-current."
        [ ! -e "$state_dir/legacy-current" ] && [ ! -L "$state_dir/legacy-current" ] || \
          wb_i_die "$state_dir/legacy-current already exists; inspect before reinstalling."
        mv "$state_dir/current" "$state_dir/legacy-current"
        ;;
    esac
  fi

  wb_i_log "Staging release ${release_id} (${RELEASE_TAG}) into user release store..."
  headless_arg=""
  if [ "$HEADLESS" = "1" ] || [ -n "${WORKBENCH_DEB_EXTRACT_ROOT:-}" ]; then
    headless_arg="--headless"
  fi
  WORKBENCH_STATE_DIR="$state_dir" "$staged_node" "$inspect_dir/scripts/workbench/binary-stage.mjs" \
    --tarball "$payload_path" \
    --release-id "$release_id" \
    --state-dir "$state_dir" \
    --ref "$RELEASE_TAG" \
    --sha256 "$(lookup_sha "$PAYLOAD_NAME")" \
    ${headless_arg:+"$headless_arg"} >/dev/null

  # Commit installation mode only after successful payload staging.
  if [ "$HEADLESS" = "1" ]; then
    printf 'headless\n' > "$state_dir/headless"
  elif [ "$was_installed" -eq 0 ]; then
    rm -f -- "$state_dir/headless"
  fi

  # Preserve existing source node_path if transitioning from a source install, so rollback to old source releases works.
  if [ ! -f "$state_dir/node_path" ] && command -v node >/dev/null 2>&1; then
    _sys_node=$(command -v node)
    case "$_sys_node" in
      "$state_dir/releases"/*/runtime/node/bin/node|*/node-exec) ;;
      *) printf '%s\n' "$_sys_node" > "$state_dir/node_path" ;;
    esac
  fi

  printf 'release\n' > "$state_dir/channel"

  # Set staged or initial current pointer atomically via candidate lib.sh.
  . "$candidate_dir/scripts/workbench/lib.sh"
  wb_init_paths
  if [ "$was_installed" -eq 0 ]; then
    WORKBENCH_SYNC_HELPERS=1 wb_sync_release_helpers "$candidate_dir" 0
    wb_set_pointer current "$candidate_dir"
    wb_init_paths
    wb_log initial-release release "$release_id" commit "$target_commit"

    # Render systemd user units pointing at node-exec (never restarting active workbench-ptyd).
    install -d "$unit_dir"
    WORKBENCH_STATE_DIR="$state_dir" WORKBENCH_BIN_DIR="$bin_dir" WORKBENCH_NODE_BIN="$lib_dir/node-exec" WORKBENCH_RUNTIME_NAME="$runtime_name" \
      /bin/sh "$lib_dir/render-unit.sh" > "$unit_dir/$unit_name.tmp" && mv -f "$unit_dir/$unit_name.tmp" "$unit_dir/$unit_name"
    chmod 644 "$unit_dir/$unit_name"

    WORKBENCH_STATE_DIR="$state_dir" WORKBENCH_BIN_DIR="$bin_dir" WORKBENCH_NODE_BIN="$lib_dir/node-exec" WORKBENCH_PTYD_RUNTIME_NAME="$ptyd_runtime_name" \
      /bin/sh "$lib_dir/render-ptyd-unit.sh" > "$unit_dir/$ptyd_unit_name.tmp" && mv -f "$unit_dir/$ptyd_unit_name.tmp" "$unit_dir/$ptyd_unit_name"
    chmod 644 "$unit_dir/$ptyd_unit_name"

    # Install/refresh desktop icons & launcher entry on non-headless installs.
    if [ "$HEADLESS" != "1" ]; then
      wb_refresh_desktop_assets "$candidate_dir" "$bin_dir/anvi-bench"
    fi

    if [ "${WORKBENCH_SKIP_SYSTEMD:-0}" != "1" ] && command -v systemctl >/dev/null 2>&1; then
      wb_sctl daemon-reload || true
      if [ "$HEADLESS" != "1" ]; then
        wb_sctl enable "$unit_name" "$ptyd_unit_name" >/dev/null 2>&1 || true
      fi
    fi

    if [ "$NO_START" -eq 0 ] && [ "${WORKBENCH_SKIP_SYSTEMD:-0}" != "1" ]; then
      exec 9>&- 2>/dev/null || true
      wb_i_log "Activating and verifying Anvilary Workbench (${RELEASE_TAG})..."
      _force_arg=""
      [ "$FORCE_RESTART" -eq 1 ] && _force_arg="--force"
      "$bin_dir/anvi-bench" start ${_force_arg:+"$_force_arg"}
      "$bin_dir/anvi-bench" --version
      "$bin_dir/anvi-bench" status
    else
      exec 9>&- 2>/dev/null || true
      "$bin_dir/anvi-bench" --version || true
      wb_i_log "Staged successfully (--no-start or systemd skipped). Activate with: ${bin_dir}/anvi-bench start"
    fi
  else
    wb_set_pointer staged "$candidate_dir"
    wb_log stage-success release "$release_id" commit "$target_commit" replaced ""

    # If reinstalling after uninstall (releases/current kept while helpers or units were removed),
    # restore missing helpers and unit definitions before activation or --no-start.
    if [ ! -x "$bin_dir/anvi-bench" ] || [ ! -x "$lib_dir/node-exec" ]; then
      _preserve_dv=0
      [ -f "$lib_dir/desktop-runtime-version" ] && _preserve_dv=1
      WORKBENCH_SYNC_HELPERS=1 wb_sync_release_helpers "$candidate_dir" "$_preserve_dv"
    fi
    _wrote_missing_unit=0
    install -d "$unit_dir"
    if [ ! -f "$unit_dir/$unit_name" ]; then
      WORKBENCH_STATE_DIR="$state_dir" WORKBENCH_BIN_DIR="$bin_dir" WORKBENCH_NODE_BIN="$lib_dir/node-exec" WORKBENCH_RUNTIME_NAME="$runtime_name" WORKBENCH_PTYD_UNIT="$ptyd_unit_name" \
        /bin/sh "$candidate_dir/scripts/workbench/render-unit.sh" > "$unit_dir/$unit_name.tmp" && mv -f "$unit_dir/$unit_name.tmp" "$unit_dir/$unit_name"
      chmod 644 "$unit_dir/$unit_name"
      _wrote_missing_unit=1
    fi
    if [ ! -f "$unit_dir/$ptyd_unit_name" ]; then
      WORKBENCH_STATE_DIR="$state_dir" WORKBENCH_BIN_DIR="$bin_dir" WORKBENCH_NODE_BIN="$lib_dir/node-exec" WORKBENCH_PTYD_RUNTIME_NAME="$ptyd_runtime_name" \
        /bin/sh "$candidate_dir/scripts/workbench/render-ptyd-unit.sh" > "$unit_dir/$ptyd_unit_name.tmp" && mv -f "$unit_dir/$ptyd_unit_name.tmp" "$unit_dir/$ptyd_unit_name"
      chmod 644 "$unit_dir/$ptyd_unit_name"
      _wrote_missing_unit=1
    fi
    if [ "$_wrote_missing_unit" -eq 1 ] && [ "${WORKBENCH_SKIP_SYSTEMD:-0}" != "1" ] && command -v systemctl >/dev/null 2>&1; then
      wb_sctl daemon-reload || true
      if [ "$HEADLESS" != "1" ]; then
        wb_sctl enable "$unit_name" "$ptyd_unit_name" >/dev/null 2>&1 || true
      fi
    fi

    if [ "$NO_START" -eq 0 ] && [ "${WORKBENCH_SKIP_SYSTEMD:-0}" != "1" ]; then
      exec 9>&- 2>/dev/null || true
      wb_i_log "Activating and verifying Anvilary Workbench (${RELEASE_TAG})..."
      _force_arg=""
      [ "$FORCE_RESTART" -eq 1 ] && _force_arg="--force"
      WORKBENCH_SYNC_HELPERS=1 "$candidate_dir/scripts/workbench/anvi-bench" restart ${_force_arg:+"$_force_arg"}
      if [ "$HEADLESS" != "1" ]; then
        rm -f -- "$state_dir/headless"
        wb_refresh_desktop_assets "$candidate_dir" "$bin_dir/anvi-bench"
        if command -v systemctl >/dev/null 2>&1; then
          wb_sctl enable "$unit_name" "$ptyd_unit_name" >/dev/null 2>&1 || true
        fi
      fi
      "$bin_dir/anvi-bench" --version
      "$bin_dir/anvi-bench" status
    else
      if [ ! -f "$lib_dir/lib.sh" ] || ! grep -Fq 'wb_sync_release_helpers' "$lib_dir/lib.sh" 2>/dev/null; then
        _preserve_dv=0
        [ -f "$lib_dir/desktop-runtime-version" ] && _preserve_dv=1
        WORKBENCH_SYNC_HELPERS=1 wb_sync_release_helpers "$candidate_dir" "$_preserve_dv"
      fi
      exec 9>&- 2>/dev/null || true
      [ ! -x "$bin_dir/anvi-bench" ] || "$bin_dir/anvi-bench" --version || true
      wb_i_log "Staged successfully (--no-start or systemd skipped). Activate with: ${bin_dir}/anvi-bench restart"
    fi
  fi

  case ":${PATH}:" in
    *":${bin_dir}:"*) ;;
    *) wb_i_warn "${bin_dir} is not on PATH; add export PATH=\"${bin_dir}:\$PATH\" to your shell profile." ;;
  esac
  wb_i_log "Installation complete (${RELEASE_TAG})."
}

main "$@"
