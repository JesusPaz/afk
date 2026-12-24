#!/bin/bash
set -euo pipefail
# The iPhone archive is unsigned, and exportArchive reads entitlements from the archived signature. Without
# this ad hoc one, the exported app would silently have no push notifications.
app="${1:?app inside the archive}"
entitlements=$(mktemp)
trap 'rm -f "$entitlements"' EXIT
plutil -create xml1 "$entitlements"
plutil -insert aps-environment -string production "$entitlements"
for nested in "$app"/Frameworks/*; do
    [[ ! -e "$nested" ]] || codesign --force --sign - "$nested"
done
codesign --force --sign - --entitlements "$entitlements" "$app"
