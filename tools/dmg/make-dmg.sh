#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# © 2026 The Plume authors.
#
# Packs the ad-hoc signed Plume.app into an unsigned disk image for testers (product decisions P9 and P10):
#
#   tools/dmg/make-dmg.sh <Plume.app> <out dir> <version>
#
# writes <out dir>/Plume-<version>-arm64.dmg and Plume-<version>-arm64.dmg.sha256 (shasum -a 256 format). The image
# holds Plume.app (copied with ditto), a link to /Applications and « Read me - Lisez-moi - Leesmij.txt » with the
# « Open Anyway » steps in English, French and Dutch. HFS+, UDZO (zlib level 9); no background picture and no window
# layout (no Finder scripting on CI). The image is verified (hdiutil verify), then mounted read-only and checked: the
# signature (codesign --verify --deep --strict), the architecture (arm64 only, product decision P2) and the link.
# macOS only (ditto, hdiutil, codesign, lipo).
set -euo pipefail

usage() {
  echo "usage: $0 <Plume.app> <out dir> <version>" >&2
  exit 2
}

[ "$#" -eq 3 ] || usage
app="$1"
outdir="$2"
version="$3"

if ! [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "error: version '$version' is not x.y.z" >&2
  exit 2
fi
if [ ! -d "$app/Contents/MacOS" ]; then
  echo "error: '$app' is not an app bundle" >&2
  exit 2
fi

name="Plume-${version}-arm64.dmg"
readme="Read me - Lisez-moi - Leesmij.txt"
work="$(mktemp -d "${TMPDIR:-/tmp}/plume-dmg.XXXXXX")"
mnt="$work/mnt"
attached=no

# shellcheck disable=SC2329  # invoked by the EXIT trap
cleanup() {
  if [ "$attached" = yes ]; then
    hdiutil detach "$mnt" -quiet || hdiutil detach "$mnt" -force -quiet || true
  fi
  rm -rf "$work" || true
}
trap cleanup EXIT

# The staging folder: the app, the /Applications link and the read-me.
stage="$work/stage"
mkdir -p "$stage"
ditto "$app" "$stage/Plume.app"
ln -s /Applications "$stage/Applications"
cat > "$stage/$readme" << EOF
Plume $version - test build for Macs with Apple silicon (macOS 14 Sonoma or later)

ENGLISH

1. Drag Plume onto the Applications folder.
2. Open Plume from the Applications folder. This test build is not signed by Apple, so macOS refuses to open it the
   first time: click Done (not Move to Trash).
3. Choose Apple menu > System Settings > Privacy & Security, scroll down to Security, then click Open Anyway next to
   the message about Plume. The button appears for about an hour after you tried to open the app.
4. Confirm with your login password (or Touch ID); if macOS asks again, click Open Anyway. From then on Plume opens
   like any other app.

Apple's guide: https://support.apple.com/guide/mac-help/mh40616/mac

FRANÇAIS

1. Faites glisser Plume sur le dossier Applications.
2. Ouvrez Plume depuis le dossier Applications. Cette version de test n’est pas signée par Apple : la première fois,
   macOS refuse de l’ouvrir. Cliquez sur Terminé (et non sur Placer dans la corbeille).
3. Choisissez le menu Pomme > Réglages Système > Confidentialité et sécurité, faites défiler jusqu’à Sécurité, puis
   cliquez sur Ouvrir quand même, à côté du message qui concerne Plume. Le bouton reste affiché environ une heure
   après la tentative d’ouverture.
4. Confirmez avec votre mot de passe de session (ou Touch ID) ; si macOS le demande à nouveau, cliquez sur Ouvrir
   quand même. Plume s’ouvre ensuite comme toute autre app.

Guide d’Apple : https://support.apple.com/fr-fr/guide/mac-help/mh40616/mac

NEDERLANDS

1. Sleep Plume naar Applications (de map Apps).
2. Open Plume vanuit de map Apps. Deze testversie is niet door Apple ondertekend, dus de eerste keer weigert macOS
   de app te openen: klik op Gereed (niet op Verplaats naar prullenmand).
3. Kies Apple-menu > Systeeminstellingen > Privacy en beveiliging, scrol omlaag naar Beveiliging en klik op Open toch
   naast de melding over Plume. De knop blijft ongeveer een uur zichtbaar nadat je de app probeerde te openen.
4. Bevestig met je inlogwachtwoord (of Touch ID); als macOS het opnieuw vraagt, klik je op Open toch. Daarna kun je
   Plume openen zoals elke andere app.

Handleiding van Apple: https://support.apple.com/nl-nl/guide/mac-help/mh40616/mac

Plume is free software (GPL-3.0-or-later): https://github.com/pepite-labs/plume
EOF
# TextEdit reads a plain-text file as UTF-8 only when told so (else it guesses Mac OS Roman).
xattr -w com.apple.TextEncoding 'UTF-8;134217984' "$stage/$readme" || true

# hdiutil create sometimes fails on CI runners with « Resource busy »: up to three attempts.
mkdir -p "$outdir"
dmg="$outdir/$name"
created=no
for attempt in 1 2 3; do
  if hdiutil create -volname "Plume $version" -srcfolder "$stage" -fs HFS+ -format UDZO \
       -imagekey zlib-level=9 -ov "$dmg"; then
    created=yes
    break
  fi
  echo "hdiutil create failed (attempt $attempt), retrying" >&2
  sleep 5
done
if [ "$created" != yes ]; then
  echo "error: hdiutil create failed three times" >&2
  exit 1
fi
hdiutil verify "$dmg"

# Checks on the mounted, read-only copy: what a tester gets.
mkdir -p "$mnt"
hdiutil attach "$dmg" -readonly -nobrowse -noautoopen -mountpoint "$mnt"
attached=yes
ls -la "$mnt"
codesign --verify --deep --strict "$mnt/Plume.app"
archs="$(lipo -archs "$mnt/Plume.app/Contents/MacOS/Plume")"
echo "architectures: $archs"
if [ "$archs" != arm64 ]; then
  echo "error: the app in the image must be arm64 only, got: $archs" >&2
  exit 1
fi
if [ ! -L "$mnt/Applications" ] || [ "$(readlink "$mnt/Applications")" != /Applications ]; then
  echo "error: Applications in the image is not a link to /Applications" >&2
  exit 1
fi
if [ ! -s "$mnt/$readme" ]; then
  echo "error: '$readme' is missing from the image" >&2
  exit 1
fi
hdiutil detach "$mnt" -quiet || { sleep 3; hdiutil detach "$mnt" -force -quiet; }
attached=no

(cd "$outdir" && shasum -a 256 "$name" > "$name.sha256" && cat "$name.sha256")
