#!/usr/bin/env bash
set -euo pipefail
name=$1 version=$2 stable=$3 image=$4 packages=$5
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "malformed version" >&2; exit 1; }
field() { python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$@"; }
id=$(field "$image/image.json" image_id)
tag=$(field "$image/image.json" image)
approved=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["engine"]["image_id"])' "$packages/candidate.json")
[ "$id" = "$approved" ] || { echo "the image is not the approved one" >&2; exit 1; }
(cd "$image" && sha256sum -c ./*.tar.sha256)
docker load --input "$image"/*.tar
[ "$(docker image inspect --format '{{.Id}}' "$tag")" = "$id" ] || { echo "the archive holds another image" >&2; exit 1; }
if [ -n "${GH_TOKEN:-}" ]; then printf %s "$GH_TOKEN" | docker login ghcr.io --username "$GITHUB_ACTOR" --password-stdin; fi
docker tag "$tag" "$name:$version"
docker push "$name:$version"
digest=$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$name:$version" | sed -n "s|^$name@||p" | head -n 1)
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "the registry returned no digest" >&2; exit 1; }
if [ "$stable" = true ]; then
  docker tag "$tag" "$name:stable"
  docker push "$name:stable"
fi
echo "digest=$digest" >>"${GITHUB_OUTPUT:-/dev/stdout}"
