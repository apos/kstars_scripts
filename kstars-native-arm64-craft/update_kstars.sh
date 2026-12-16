#!/usr/bin/env bash
#
# update_kstars.sh — build a newer KStars, package it, and swap it into
# /Applications/kstars.app. Same workflow as install.sh's steps 4-6, split
# out for when you already have Craft bootstrapped and just want to update.
# See README.md ("Updating to a newer KStars") for the manual equivalent.
#
# Usage:
#   ./update_kstars.sh
#   CRAFT_PREFIX=/other/path ./update_kstars.sh
#
# Requires an existing Craft install at $CRAFT_PREFIX (default: ~/CraftRoot)
# — run install.sh first if you don't have one yet.

set -euo pipefail

CRAFT_PREFIX="${CRAFT_PREFIX:-$HOME/CraftRoot}"

log() { echo ""; echo "== $* =="; }

if [[ ! -f "$CRAFT_PREFIX/craft/craftenv.sh" ]]; then
	echo "error: no Craft install found at $CRAFT_PREFIX. Run install.sh first." >&2
	exit 1
fi

# shellcheck disable=SC1091
# craftenv.sh tests the optional variable $CRAFT_PYTHON_BIN unguarded, which aborts under `set -u`.
set +u
source "$CRAFT_PREFIX/craft/craftenv.sh"
set -u

# ---------------------------------------------------------------------------
# 0. Craft-Kern und Blueprints aktualisieren (sonst "kein Update")
# ---------------------------------------------------------------------------
# Craft vergleicht nur gegen den LOKALEN Stand seiner beiden Git-Repos. Sind sie
# veraltet, kennt es neue KStars-Versionen schlicht nicht. `craft craft` ist hier
# keine Lösung: es lädt zuerst alle Blueprints und scheitert, sobald diese neuer als
# der Kern sind (KeyError: 'native'). Deshalb beide Repos direkt per git holen.
# Die Blueprints tragen lokal einen Patch (libs/libftdi/libftdi.py) -> stash/pop.
BP_DIR="$CRAFT_PREFIX/etc/blueprints/locations/craft-blueprints-kde"
log "Updating craft-blueprints-kde and the Craft core (git pull --ff-only)"
if [[ -d "$BP_DIR/.git" ]]; then
	stashed=0
	if [[ -n "$(git -C "$BP_DIR" status --porcelain)" ]]; then
		git -C "$BP_DIR" stash >/dev/null && stashed=1
	fi
	git -C "$BP_DIR" pull --ff-only
	if [[ "$stashed" == 1 ]]; then
		git -C "$BP_DIR" stash pop || {
			echo "error: local blueprint patch no longer applies cleanly; resolve in $BP_DIR (git stash list)" >&2
			exit 1
		}
	fi
fi
git -C "$CRAFT_PREFIX/craft" pull --ff-only

# ---------------------------------------------------------------------------
# 1. Bauen: nur wenn Craft eine neuere Version kennt (FORCE=1 baut immer neu)
# ---------------------------------------------------------------------------
# `craft --check-for-updates kstars` ist unzuverlässig (meldete "No update available",
# obwohl 3.8.6 neben installiertem 3.8.5 existierte). Deshalb "Latest" gegen
# "Installed" aus `craft --search` vergleichen.
log "Checking for a newer KStars"
search=$(craft --search kstars 2>&1)
latest=$(sed -n 's/^ *Latest version: *//p' <<<"$search" | head -1)
installed=$(sed -n 's/^ *Installed versions: *//p' <<<"$search" | head -1)
echo "Craft: latest=${latest:-?}  installed=${installed:-?}"
if [[ -z "$latest" ]]; then
	echo "error: could not read the latest KStars version from 'craft --search kstars':" >&2
	echo "$search" | tail -5 >&2
	exit 1
fi
# Craft's database only says what Craft built. What counts is the app you run: if an
# earlier run built 3.8.6 but packaging or the swap failed, /Applications still has the
# old version and a re-run must not report "current".
app_version=$(defaults read /Applications/kstars.app/Contents/Info.plist CFBundleShortVersionString 2>/dev/null || echo "none")
echo "Installed app: /Applications/kstars.app = $app_version"
if [[ "$installed" == *"$latest"* && "$app_version" == "$latest" && "${FORCE:-0}" != 1 ]]; then
	echo "KStars $latest is built and installed. Nothing to do (FORCE=1 rebuilds anyway)."
	exit 0
fi

log "Building KStars $latest (rebuilds INDI too if it changed)"
craft kstars

# ---------------------------------------------------------------------------
# 2. DMG: package a fresh self-contained .dmg
# ---------------------------------------------------------------------------
log "Packaging a self-contained .dmg"
# `craft --package` bundles the image directories of ALL dependencies. If
# $CRAFT_PREFIX/build was cleaned out to save disk space ("image directory … does not
# exist"), re-fetch the whole dependency tree once (`craft -i kstars`, several GB,
# ~25 min) and retry. Cleaning `build` is fine for building, but costs this on packaging.
if ! craft --package kstars; then
	echo "Packaging failed, most likely because dependency image dirs are missing." >&2
	echo "Restoring them from the KDE binary cache (fetch only; NOT 'craft -i kstars', that recompiles KStars)." >&2
	# Fetch-binary every runtime dependency except the locally built ones (INDI, KStars),
	# which still have their image dirs from the build above.
	craft --resolve-deps Runtime -p kstars 2>&1 | sed -nE 's/^pretending ([^:]+):.*/\1/p' | while IFS= read -r pkg; do
		case "$pkg" in libs/indilib/*|kde/applications/kstars) continue ;; esac
		craft --fetch-binary "$pkg" >/dev/null 2>&1 || echo "  no binary package for $pkg (needs a local build)" >&2
	done
	if ! craft --package kstars; then
		echo "error: still cannot package. Packages without a cached binary must be rebuilt locally, one by one:" >&2
		echo "  craft --fetch --unpack --compile --install <category/package>   (no qmerge needed)" >&2
		echo "then re-run this script. See README, 'Updating to a newer KStars'." >&2
		exit 1
	fi
fi

# Pick the DMG of the version we just built (its file name carries it, e.g.
# kstars-stable-3.8.6-<hash>-3.8.6-macos-clang-arm64.dmg), newest first. Older DMGs stay in
# tmp/ and must never win: an earlier `find … -newer … | head -1` installed the old 3.8.5 DMG
# over itself and still printed "Updated".
DMG=$(ls -t "$CRAFT_PREFIX"/tmp/kstars-*-"${latest}"-macos-*.dmg 2>/dev/null | head -1 || true)
if [[ -z "$DMG" ]]; then
	echo "error: craft --package succeeded but no kstars-*-${latest}-macos-*.dmg found under $CRAFT_PREFIX/tmp" >&2
	exit 1
fi
echo "DMG: $DMG"

# ---------------------------------------------------------------------------
# 3. DMG updaten: swap it into /Applications/kstars.app
# ---------------------------------------------------------------------------
log "Installing the updated app to /Applications/kstars.app"
MOUNT_DIR=$(mktemp -d /tmp/kstars-dmg-mount.XXXXXX)
hdiutil attach "$DMG" -nobrowse -mountpoint "$MOUNT_DIR" >/dev/null
rm -rf /Applications/kstars.app
cp -R "$MOUNT_DIR/kstars.app" /Applications/kstars.app
xattr -cr /Applications/kstars.app
hdiutil detach "$MOUNT_DIR" >/dev/null
rmdir "$MOUNT_DIR" 2>/dev/null || true

# Do not claim success unless the app you now run really is the version we built.
new_version=$(defaults read /Applications/kstars.app/Contents/Info.plist CFBundleShortVersionString 2>/dev/null || echo "none")
if [[ "$new_version" != "$latest" ]]; then
	echo "error: /Applications/kstars.app is $new_version after the swap, expected $latest" >&2
	exit 1
fi

# Recycle KStars' private D-Bus launchd job (see README's "Known gotcha"). The
# job caches the *code requirement* of the binary it was registered against, so
# even though the path (/Applications/kstars.app/.../dbus-daemon) is unchanged,
# the just-swapped binary is a different build and the cached job goes stale
# ("needs LWCR update") — next launch then hangs after "DBus Started" with no
# window. install.sh's pre-build check only catches a *missing* Program path;
# here the path stays valid, so recycle unconditionally after every swap.
UID_NUM=$(id -u)
launchctl bootout "gui/$UID_NUM/org.freedesktop.dbus-kstars" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/org.freedesktop.dbus-kstars.plist"
# Drop a dead session-bus socket reference if the old job left one behind.
sock=$(launchctl getenv DBUS_LAUNCHD_SESSION_BUS_SOCKET 2>/dev/null || true)
[[ -n "$sock" && ! -S "$sock" ]] && launchctl unsetenv DBUS_LAUNCHD_SESSION_BUS_SOCKET
# KStars re-registers a fresh, correct job pointing at /Applications/kstars.app
# on its next launch.

# Keep LaunchServices pointed at exactly one copy (/Applications/kstars.app),
# and keep Spotlight out of the Craft build tree entirely — see README's "Which
# copy do I actually run" section. The build-intermediate .app bundles (archive,
# archive-dbg, image-RelWithDebInfo-*, work/build/{bin,kstars}) plus Craft's own
# install prefix are regenerated by every `craft kstars` / `craft --package
# kstars` run, so this has to happen on every update, not just the initial
# install. Enumerate them rather than hardcode a list that drifts between
# Craft/KStars versions.
touch "$CRAFT_PREFIX/.metadata_never_index"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister
if [[ -x "$LSREGISTER" ]]; then
	while IFS= read -r stale; do
		[[ -n "$stale" ]] && "$LSREGISTER" -u "$stale" 2>/dev/null || true
	done < <(find "$CRAFT_PREFIX" -maxdepth 10 -type d -iname 'kstars.app' 2>/dev/null)
fi

log "Done"
mdls -name kMDItemVersion /Applications/kstars.app 2>/dev/null || true
echo "Updated: /Applications/kstars.app"

# ---------------------------------------------------------------------------
# 4. Aufräumen: Zwischenstände und Downloads löschen (KEEP_BUILD=1 behält sie)
# ---------------------------------------------------------------------------
# Weg kann alles, was der nächste Lauf neu erzeugt oder lädt: build/**/work,
# build/**/archive* und download/. Die image-*-Verzeichnisse MÜSSEN bleiben,
# `craft --package` braucht die aller Laufzeit-Abhängigkeiten (siehe Schritt 2).
log "Cleaning up"
if [[ "${KEEP_BUILD:-0}" == 1 ]]; then
	echo "KEEP_BUILD=1: nothing removed. $CRAFT_PREFIX uses $(du -sh "$CRAFT_PREFIX" | cut -f1)."
else
	before=$(du -sk "$CRAFT_PREFIX" | cut -f1)
	if [[ -d "$CRAFT_PREFIX/build" ]]; then
		find "${CRAFT_PREFIX:?}/build" -mindepth 3 -maxdepth 4 -type d \( -name work -o -name 'archive*' -o -name 'image-*' \) -prune -print0 |
			while IFS= read -r -d '' dir; do
				case "${dir##*/}" in work | archive*) rm -rf "${dir:?}" ;; esac
			done
	fi
	rm -rf "${CRAFT_PREFIX:?}/download"
	mkdir "$CRAFT_PREFIX/download"
	after=$(du -sk "$CRAFT_PREFIX" | cut -f1)
	echo "Removed $(((before - after) / 1024)) MB (build work/archive dirs, downloads). $CRAFT_PREFIX now uses $((after / 1024)) MB."
	echo "Kept: image-* dirs (needed for packaging). The next build takes longer because it starts from scratch."
fi
