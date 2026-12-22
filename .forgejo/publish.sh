#!/bin/sh
# Attaches files to the release of $TAG on Forgejo or GitHub, making the release if there is none.
# Needs API (the repo's API URL), TAG, COMMIT and TOKEN. Files a failed run already attached are replaced.
set -eu

request() {
    curl -fsS -H "Authorization: token $TOKEN" "$@"
}

release=$(request "$API/releases/tags/$TAG" 2>/dev/null) ||
    release=$(jq -n --arg tag "$TAG" --arg commit "$COMMIT" '{tag_name: $tag, name: $tag, target_commitish: $commit}' |
        request -H "Content-Type: application/json" -d @- "$API/releases")
upload=$(printf '%s' "$release" | jq -er '.upload_url | sub("{.*"; "")')

for file in "$@"; do
    name=${file##*/}
    # Only GitHub gives an asset its own API URL
    for old in $(printf '%s' "$release" | jq -r --arg name "$name" '.url as $url | .assets[] | select(.name == $name) | .url // "\($url)/assets/\(.id)"'); do
        request -X DELETE "$old"
    done
    request -o /dev/null -H "Content-Type: application/octet-stream" --data-binary "@$file" "$upload?name=$name"
    echo "attached $name"
done
