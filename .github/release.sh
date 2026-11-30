#!/usr/bin/env bash
# Packs the addon exactly as it is in the repository (without the files starting with a dot) and
# uploads it to a GitHub release and to Wago. Run by .github/workflows/release.yml on a version tag.
#
# Not the BigWigs packager: QuestMaster's TOCs list Classic Era and WoW Forever together on purpose
# (the Forever client has loaded _Vanilla, _Camelot or _Forever), which the packager refuses.
set -euo pipefail

ADDON="${ADDON:?}"
WAGO_ID="${WAGO_ID:?}"
TAG="${GITHUB_REF_NAME:?}"
DRY_RUN="${DRY_RUN:-}"   # started by hand (Actions > Release > Run workflow): pack and show, upload nothing

# The tag has to be the version in the TOC - nothing else is uploaded
VERSION="$(sed -n 's/^## Version:[[:space:]]*//p' "$ADDON.toc" | tr -d '\r' | head -n 1)"
if [[ -n "$DRY_RUN" ]]; then
    echo "Trial run: $ADDON $VERSION is packed and shown, nothing is uploaded."
    TAG="$VERSION"
elif [[ "$VERSION" != "$TAG" ]]; then
    echo "The tag $TAG is not the version in $ADDON.toc ($VERSION) - nothing uploaded." >&2
    exit 1
fi

# The package: <ADDON>/... as players unpack it into Interface/AddOns
PKG="$RUNNER_TEMP/pkg"
rm -rf "$PKG"
mkdir -p "$PKG/$ADDON"
git archive --format=tar HEAD | tar -x -C "$PKG/$ADDON"
find "$PKG/$ADDON" -maxdepth 1 -name '.*' -exec rm -rf {} +
ZIP="$RUNNER_TEMP/$ADDON-$TAG.zip"
(cd "$PKG" && zip -q -r -X "$ZIP" "$ADDON")
echo "Packed $(find "$PKG/$ADDON" -type f | wc -l) files: $(du -h "$ZIP" | cut -f1)"

# The game versions, from every TOC's interface numbers, as Wago names them
GAME="$(curl -sSf --retry 3 https://addons.wago.io/api/data/game | jq -c '.patches')"
PAIRS=""
for i in $(grep -h '^## Interface:' ./*.toc | tr -d '\r' | sed 's/^## Interface://' | tr ',' '\n' | tr -d ' ' | sort -u); do
    case "$i" in
        11???) type=classic ;;
        16???) type=forever ;;
        20???) type=bc ;;
        30???) type=wotlk ;;
        380??) type=titan ;;
        40???) type=cata ;;
        50???) type=mop ;;
        *) type=retail ;;
    esac
    version="$((i / 10000)).$(((i / 100) % 100)).$((i % 100))"
    # the version itself if Wago knows it, else the newest it knows below it, else its newest
    pick="$(jq -r --arg t "$type" --arg v "$version" '
        def n: split(".") | map(tonumber);
        (.[$t] // []) as $l
        | if any($l[]; . == $v) then $v
          else ((([$l[] | select(n <= ($v | n))] | max_by(n)) // ($l | max_by(n))) // empty)
          end' <<< "$GAME")"
    if [[ -n "$pick" ]]; then PAIRS+="$type"$'\t'"$pick"$'\n'; fi
done
SUPPORT="$(printf '%s' "$PAIRS" | jq -R -s -c '
    split("\n") | map(select(length > 0) | split("\t")) | group_by(.[0])
    | map({key: ("supported_" + .[0][0] + "_patches"), value: (map(.[1]) | unique)}) | from_entries')"
echo "Game versions: $SUPPORT"

NOTES=""
if [[ -f .release-notes.md ]]; then NOTES="$(cat .release-notes.md)"; fi
METADATA="$(jq -n -c --arg label "$TAG" --arg changelog "$NOTES" --argjson support "$SUPPORT" \
    '{label: $label, stability: "stable", changelog: $changelog} + $support')"

if [[ -n "$DRY_RUN" ]]; then
    echo "Top of the package:"; (cd "$PKG/$ADDON" && ls -A | head -n 40)
    echo "Metadata (without the notes): $(jq -c 'del(.changelog)' <<< "$METADATA")"
    echo "Notes: $(printf '%s' "$NOTES" | head -n 1)"
    exit 0
fi

if gh release view "$TAG" >/dev/null 2>&1; then
    gh release upload "$TAG" "$ZIP" --clobber
else
    gh release create "$TAG" "$ZIP" --title "$ADDON $TAG" --notes-file .release-notes.md
fi
echo "GitHub release: done."

# Wago after GitHub: a file Wago refuses (too large, HTTP 413) still reaches players through the GitHub
# release, and the run fails so it is seen. Run again once Wago takes it: the release is only updated.
echo "Uploading $ADDON $TAG to https://addons.wago.io (project $WAGO_ID)"
CODE="$(printf '%s' "$METADATA" | curl -sS --retry 3 --retry-delay 10 -w '%{http_code}' -o "$RUNNER_TEMP/wago.json" \
    -H "authorization: Bearer ${WAGO_API_TOKEN:?}" -H "accept: application/json" \
    -F "metadata=<-" -F "file=@$ZIP" "https://addons.wago.io/api/projects/$WAGO_ID/version")"
case "$CODE" in
    200|201) echo "Wago: uploaded." ;;
    *) echo "Wago: error $CODE" >&2; cat "$RUNNER_TEMP/wago.json" >&2 || true; exit 1 ;;
esac

