#!@bash@/bin/bash
# The shebang is filled in at build time.
# shellcheck shell=bash disable=SC2239
#
# Run by the app's wrapper before every start. Prints the directory the
# wrapper exports as CODEX_ELECTRON_BUNDLED_PLUGINS_RESOURCES_PATH, or fails,
# in which case the variable stays unset and the app reads the store copy.
#
# Why a copy at all: the app installs its bundled plugins (Chrome, browser
# use, LaTeX, ...) by copying them out of its resources with Node's fs.cp,
# which keeps the source's permissions. Out of the Nix store that is 0444
# files in 0555 directories, so the app cannot write the .mcp.json it
# generates into its own copy, and a later upgrade cannot delete the old one.
# A writable copy of the same files, made once per package build, avoids
# both. The variable is the app's own override for where those plugins are.
#
# The app takes that directory for its whole resources directory, though,
# not only for plugins/: the plugin reconciler resolves the browser-use
# runtime (cua_node), the Codex CLI and the rest under it too. So the copy
# is a resources directory of its own: plugins/ copied and writable, every
# other entry a link to the store's.
#
# The second job is the plugins' native binaries. The Chrome extension's
# native messaging host is started by Chrome from ~/.codex/plugins/cache,
# outside any FHS environment, so the store copy is patched against
# nixpkgs' glibc, and the copies the app makes from it point at that glibc.
# A later build of the same app version can carry another glibc, and the app
# does not copy a plugin again for the same version, so its cached binaries
# are replaced here when they no longer match the store.
set -u
PATH=@coreutils@/bin

resources=@resources@
plugins=$resources/plugins
binaries=@binaries@
key=@key@
store=@storeDir@

[ -n "${HOME:-}" ] || exit 1

refresh() {
  local src=$1 dst=$2 sum_src sum_dst
  [ -f "$dst" ] || return 0
  sum_src=$(sha256sum <"$src") || return 0
  sum_dst=$(sha256sum <"$dst") || return 0
  [ "$sum_src" = "$sum_dst" ] && return 0
  chmod u+w "${dst%/*}" 2>/dev/null
  if cp -f "$src" "$dst.nix-new" && chmod u+w "$dst.nix-new"; then
    mv -f "$dst.nix-new" "$dst" || rm -f "$dst.nix-new"
  else
    rm -f "$dst.nix-new"
  fi
}

refresh_binaries() {
  local codex_home="${CODEX_HOME:-$HOME/.codex}" name version rel src
  while IFS=$'\t' read -r name version rel; do
    src="$plugins/openai-bundled/plugins/$name/$rel"
    refresh "$src" "$codex_home/plugins/cache/openai-bundled/$name/$version/$rel"
    refresh "$src" "$codex_home/.tmp/bundled-marketplaces/openai-bundled/plugins/$name/$rel"
  done <"$binaries"
}
refresh_binaries 2>/dev/null

cache="${XDG_CACHE_HOME:-$HOME/.cache}/codex-desktop-nix"
root="$cache/$key"

link_resources() {
  local entry
  for entry in "$resources"/* "$resources"/.[!.]*; do
    [ -e "$entry" ] || continue
    [ "${entry##*/}" = plugins ] && continue
    ln -s "$entry" "$1/${entry##*/}" || return 1
  done
}

# The root appears whole or not at all: it is assembled under a temporary
# name and renamed into place.
if [ ! -d "$root/plugins" ]; then
  mkdir -p "$cache" || exit 1
  tmp=$(mktemp -d "$cache/.tmp-XXXXXX") || exit 1
  if ! {
    cp -r "$plugins" "$tmp/plugins" &&
      chmod -R u+w "$tmp/plugins" &&
      link_resources "$tmp" &&
      mv -T "$tmp" "$root"
  } 2>/dev/null; then
    chmod -R u+w "$tmp" 2>/dev/null
    rm -rf "$tmp"
    # Another start may have finished the same copy first.
    [ -d "$root/plugins" ] || exit 1
  fi
fi

# Copies for other builds go once their build is gone from the store: one
# that is still running cannot have been collected, since the running app is
# a garbage collector root. Assembly leftovers go after an hour.
now=$(date +%s)
for old in "$cache"/* "$cache"/.tmp-*; do
  [ -d "$old" ] && [ "$old" != "$root" ] || continue
  case ${old##*/} in
    .tmp-*)
      mtime=$(stat -c %Y "$old" 2>/dev/null) || continue
      [ $((now - mtime)) -gt 3600 ] || continue
      ;;
    *)
      [ -e "$store/${old##*/}" ] && continue
      ;;
  esac
  chmod -R u+w "$old" 2>/dev/null
  rm -rf "$old" 2>/dev/null
done

printf '%s\n' "$root"
