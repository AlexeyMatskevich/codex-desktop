#!/usr/bin/env bash
#
# Regenerate codex/sources.json for the Codex CLI that the desktop app pinned
# in sources.json ships. Run after scripts/update.sh.
#
# The CLI packaged here is the one the desktop app itself runs, not whatever
# is newest on GitHub, so the version comes out of the desktop release and
# only the download comes from GitHub. Nothing is taken on trust from an
# unauthenticated fetch:
#
#   sources.json                        (hash from OpenAI's signed apt index)
#     -> chatgpt_*.deb                  (downloaded, checked against that hash)
#          -> resources/codex           (the CLI the app runs: its version,
#                                        and its SHA256)
#   GitHub release rust-v<version>      (openai/codex)
#     -> codex-package-<target>.tar.zst (SHA256 GitHub computed on upload;
#                                        Sigstore signature from the release
#                                        workflow, verified with cosign)
#          -> bin/codex                 (must be byte-identical to the
#                                        desktop's resources/codex)
#
# Nix fetches the tarballs again at build time and checks them against the
# hashes recorded here, and the codex-matches-desktop flake check compares the
# installed bin/codex with the desktop's on every architecture.
#
# Exit status 75 (EX_TEMPFAIL) means the desktop release is ahead of GitHub:
# the release for the bundled version does not exist yet (GitHub answers
# 404), or it does but an asset or a signature is still missing less than a
# day after it was published. The hourly job then leaves both sources files
# alone and tries again, so the app and the CLI still only ever land
# together. Anything else, including an asset still missing after a day,
# which is more likely a rename than a slow upload, is an error.
#
set -euo pipefail

readonly REPO="openai/codex"
readonly API_URL="https://api.github.com/repos/$REPO"
readonly DOWNLOAD_URL="https://github.com/$REPO/releases/download"

# Who may have signed a release tarball: the release workflow, run for the
# tag of that release, and nothing else.
readonly OIDC_ISSUER="https://token.actions.githubusercontent.com"
signer_identity() { printf 'https://github.com/%s/.github/workflows/rust-release.yml@refs/tags/%s' "$REPO" "$1"; }

# Rust target of the release tarball -> Nix system. The musl builds: they are
# the ones the desktop app bundles, and they are static.
readonly TARGETS=("x86_64-unknown-linux-musl:x86_64-linux" "aarch64-unknown-linux-musl:aarch64-linux")

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly ROOT
readonly DESKTOP_SOURCES="$ROOT/sources.json"
readonly SOURCES_JSON="$ROOT/codex/sources.json"

log() { printf '\033[0;32m==>\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*" >&2; }
die() { printf '\033[0;31merror:\033[0m %s\n' "$*" >&2; exit 1; }
pending() { printf '\033[1;33mpending:\033[0m %s\n' "$*" >&2; exit 75; }

require_tools() {
  local missing=()
  for tool in cosign curl dpkg-deb jq nix sha256sum tar zstd; do
    command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
  done
  [ ${#missing[@]} -eq 0 ] || die "missing required tools: ${missing[*]} (try: nix develop)"
}

fetch() {
  curl --fail --silent --show-error --location --retry 5 --retry-all-errors --retry-delay 2 --max-time 900 "$@"
}

# A GitHub API path into a file, authenticated when a token is around (CI has
# one), so the hourly job is not at the mercy of the anonymous rate limit.
# Prints the HTTP status: a 404 is an answer here, not a failure. Transient
# errors (429, 5xx) are retried.
github_api() {
  local auth=()
  if [ -n "${GITHUB_TOKEN:-}" ]; then
    auth=(--header "Authorization: Bearer $GITHUB_TOKEN")
  fi
  curl --silent --show-error --location --retry 5 --retry-delay 2 --max-time 300 \
    "${auth[@]}" --header "Accept: application/vnd.github+json" \
    --output "$1" --write-out '%{http_code}' "$API_URL/$2"
}

# The desktop .deb for this machine's architecture, so the CLI inside it can
# be run to ask its version.
host_system() {
  case "$(uname -m)" in
    x86_64) echo x86_64-linux ;;
    aarch64 | arm64) echo aarch64-linux ;;
    *) die "unsupported architecture $(uname -m)" ;;
  esac
}

main() {
  local check_only=false force=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --check) check_only=true; shift ;;
      --force) force=true; shift ;;
      --help)
        cat <<'USAGE'
Usage: scripts/update-codex.sh [--check] [--force]

Rewrites codex/sources.json for the Codex CLI that the desktop app in
sources.json ships.

  --check   Report whether codex/sources.json is behind sources.json and
            exit non-zero if it is, without writing anything.
  --force   Rewrite it even when it already names the pinned desktop
            release, so its contents can be compared against the sources.
USAGE
        exit 0 ;;
      *) die "unknown argument: $1" ;;
    esac
  done

  local desktop_version current_desktop
  desktop_version="$(jq -r .version "$DESKTOP_SOURCES")"
  current_desktop="$(jq -r '.desktopVersion // "none"' "$SOURCES_JSON" 2>/dev/null || echo none)"
  log "codex-desktop $desktop_version, codex/sources.json follows $current_desktop"

  if [ "$current_desktop" = "$desktop_version" ] && [ "$force" = false ]; then
    log "already up to date"
    exit 0
  fi

  if [ "$check_only" = true ]; then
    log "update needed: codex/sources.json follows $current_desktop, not $desktop_version"
    exit 1
  fi

  require_tools

  local workdir
  workdir="$(mktemp -d)"
  # Expanded now, not at trap time: $workdir is a local that is out of scope
  # by the time the EXIT trap runs.
  # shellcheck disable=SC2064
  trap "rm -rf '$workdir'" EXIT

  # The .deb, checked against the hash sources.json took from the signed index.
  local system deb_url deb_sri deb_sha actual_sha
  system="$(host_system)"
  deb_url="$(jq -r --arg s "$system" '.sources[$s].url' "$DESKTOP_SOURCES")"
  deb_sri="$(jq -r --arg s "$system" '.sources[$s].hash' "$DESKTOP_SOURCES")"
  deb_sha="$(nix hash convert --hash-algo sha256 --to base16 "$deb_sri")"

  log "fetching $deb_url"
  fetch --output "$workdir/desktop.deb" "$deb_url"
  actual_sha="$(sha256sum "$workdir/desktop.deb" | cut -d' ' -f1)"
  [ "$actual_sha" = "$deb_sha" ] ||
    die "codex-desktop .deb hash mismatch: got $actual_sha, sources.json pins $deb_sha"
  log "codex-desktop .deb matches sources.json"

  mkdir "$workdir/deb"
  dpkg-deb --fsys-tarfile "$workdir/desktop.deb" |
    tar --extract --no-same-permissions --no-same-owner --directory "$workdir/deb" \
      ./usr/lib/chatgpt/resources/codex
  rm "$workdir/desktop.deb"

  # The bundled CLI is a static executable whose bytes the signed index
  # vouches for, so asking it its version is as safe as reading a file, and
  # unlike a string search it cannot pick up the wrong number.
  local bundled bundled_sha version_line version
  bundled="$workdir/deb/usr/lib/chatgpt/resources/codex"
  bundled_sha="$(sha256sum "$bundled" | cut -d' ' -f1)"
  mkdir "$workdir/home"
  version_line="$(HOME="$workdir/home" CODEX_HOME="$workdir/home" "$bundled" --version 2>/dev/null)"
  version="${version_line#codex-cli }"
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] ||
    die "the bundled CLI reports '$version_line', not 'codex-cli <version>'"
  log "codex-desktop $desktop_version ships codex $version ($system $bundled_sha)"

  local tag="rust-v$version"
  local status
  status="$(github_api "$workdir/release.json" "releases/tags/$tag")" ||
    die "could not ask GitHub for release $tag"
  case "$status" in
    200) ;;
    404) pending "openai/codex has no release $tag yet" ;;
    *) die "GitHub answered HTTP $status for release $tag" ;;
  esac
  jq -e '.draft == false' "$workdir/release.json" >/dev/null ||
    pending "release $tag is still a draft"

  # Assets go up after the release is created. Missing ones are worth
  # waiting a day for, not longer.
  local published age
  published="$(jq -r '.published_at // .created_at // empty' "$workdir/release.json")"
  age=$(($(date +%s) - $(date -d "${published:?release $tag has no publication date}" +%s)))
  missing() {
    if [ "$age" -gt 86400 ]; then
      die "$* (release $tag was published $((age / 3600)) hours ago; was it renamed?)"
    fi
    pending "$*"
  }

  local json entry target target_system asset digest size url sha tarball
  json="$(jq -n \
    --arg version "$version" \
    --arg desktopVersion "$desktop_version" \
    --arg tag "$tag" \
    '{version: $version, desktopVersion: $desktopVersion, tag: $tag, sources: {}}')"

  for entry in "${TARGETS[@]}"; do
    target="${entry%%:*}"
    target_system="${entry##*:}"
    asset="codex-package-$target.tar.zst"

    digest="$(jq -r --arg n "$asset" '.assets[] | select(.name == $n) | .digest // empty' "$workdir/release.json")"
    size="$(jq -r --arg n "$asset" '.assets[] | select(.name == $n) | .size // empty' "$workdir/release.json")"
    [ -n "$digest" ] && [ -n "$size" ] || missing "release $tag has no $asset yet, or no digest for it"
    sha="${digest#sha256:}"
    [[ "$digest" == sha256:* && "$sha" =~ ^[0-9a-f]{64}$ ]] ||
      die "$asset: GitHub's digest is not a SHA256: $digest"

    url="$DOWNLOAD_URL/$tag/$asset"
    tarball="$workdir/$asset"
    log "fetching $url"
    jq -e --arg n "$asset.sigstore" 'any(.assets[]; .name == $n)' "$workdir/release.json" >/dev/null ||
      missing "release $tag has no signature for $asset yet"
    fetch --output "$tarball" "$url"
    fetch --output "$tarball.sigstore" "$url.sigstore"

    actual_sha="$(sha256sum "$tarball" | cut -d' ' -f1)"
    [ "$actual_sha" = "$sha" ] ||
      die "$asset hash mismatch: got $actual_sha, GitHub lists $sha"

    cosign verify-blob \
      --bundle "$tarball.sigstore" \
      --certificate-identity "$(signer_identity "$tag")" \
      --certificate-oidc-issuer "$OIDC_ISSUER" \
      "$tarball" >/dev/null 2>"$workdir/cosign.log" || {
      cat "$workdir/cosign.log" >&2
      die "$asset: the Sigstore signature does not verify as $(signer_identity "$tag")"
    }
    log "$asset: signed by $(signer_identity "$tag")"

    # The package must say it is what its name says.
    mkdir "$workdir/$target"
    tar --extract --zstd --file "$tarball" --directory "$workdir/$target" \
      codex-package.json bin/codex
    jq -e --arg v "$version" --arg t "$target" \
      '.version == $v and .target == $t and .entrypoint == "bin/codex"' \
      "$workdir/$target/codex-package.json" >/dev/null ||
      die "$asset: codex-package.json does not describe codex $version for $target"

    # And for the architecture whose .deb was read: the CLI must be the very
    # build the desktop app runs. The other architecture is held to the same
    # by the codex-matches-desktop flake check on its own CI runner.
    if [ "$target_system" = "$system" ]; then
      local packaged_sha
      packaged_sha="$(sha256sum "$workdir/$target/bin/codex" | cut -d' ' -f1)"
      [ "$packaged_sha" = "$bundled_sha" ] ||
        die "$asset: bin/codex is $packaged_sha, the desktop app ships $bundled_sha"
      log "$asset: bin/codex is byte-identical to the desktop's resources/codex"
    fi
    rm -rf "$tarball" "${workdir:?}/${target:?}"

    json="$(jq \
      --arg system "$target_system" \
      --arg target "$target" \
      --arg url "$url" \
      --arg hash "$(nix hash convert --hash-algo sha256 --to sri "$sha")" \
      --argjson size "$size" \
      '.sources[$system] = {target: $target, url: $url, hash: $hash, size: $size}' \
      <<<"$json")"
  done

  printf '%s\n' "$json" >"$SOURCES_JSON"
  log "wrote $SOURCES_JSON at codex $version"
}

main "$@"
