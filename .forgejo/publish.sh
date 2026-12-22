#!/bin/sh
# Attaches files to the release of $TAG, making the release if there is none.
# Needs SERVER, REPO, TAG and TOKEN. Files a failed run already attached are replaced.
set -eu

api="$SERVER/api/v1/repos/$REPO/releases"

request() {
    curl -fsS -H "Authorization: token $TOKEN" "$@"
}

release=$(request "$api/tags/$TAG" 2>/dev/null) ||
    release=$(jq -n --arg tag "$TAG" '{tag_name: $tag, name: $tag}' |
        request -H "Content-Type: application/json" -d @- "$api")
id=$(printf '%s' "$release" | jq -er .id)

for file in "$@"; do
    name=${file##*/}
    for old in $(printf '%s' "$release" | jq --arg name "$name" '.assets[] | select(.name == $name) | .id'); do
        request -X DELETE "$api/$id/assets/$old"
    done
    request -o /dev/null -F "attachment=@$file" "$api/$id/assets?name=$name"
    echo "attached $name"
done
