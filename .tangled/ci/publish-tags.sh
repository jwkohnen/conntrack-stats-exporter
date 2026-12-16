#!/usr/bin/env bash
# Publish semver tag aliases from the multi-arch commit image already published
# by the branch pipeline. Runs on amd64 only; does not build.
set -euo pipefail

: "${IMAGE:?IMAGE must name the target repository}"

# DOCKERHUB_TOKEN is a repository secret.
if [ -z "${DOCKERHUB_TOKEN:-}" ]; then
  echo "DOCKERHUB_TOKEN is not set; skipping publish"
  exit 1
fi

# Use the checked-out commit, not TANGLED_SHA: for an annotated or signed tag
# the pushed object and TANGLED_SHA are the tag object, while HEAD is the
# commit that the branch pipeline tagged.
commit_sha=$(git rev-parse HEAD)
commit_tag="sha-$commit_sha"

ref_name=${TANGLED_REF_NAME:-}
if [ -z "$ref_name" ] && [ -n "${TANGLED_REF:-}" ]; then
  case "$TANGLED_REF" in
    refs/tags/*)
      ref_name=${TANGLED_REF#refs/tags/}
      ;;
  esac
fi
if [ -z "$ref_name" ]; then
  echo "no tag ref; skipping publish"
  exit 0
fi

if [[ ! "$ref_name" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ ]]; then
  echo "tag $ref_name is not semver; skipping publish"
  exit 0
fi

tags=("$ref_name")
if [[ "$ref_name" =~ ^v([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
  tags+=("v${BASH_REMATCH[1]}.${BASH_REMATCH[2]}" "v${BASH_REMATCH[1]}")
elif [[ "$ref_name" =~ ^v([0-9]+)\.([0-9]+)\.([0-9]+)- ]]; then
  # Pre-release tags also publish the bare version tag.
  tags+=("${ref_name#v}")
fi

printf 'publishing %s from %s\n' "${tags[*]}" "$commit_tag"

workdir=$(mktemp -d)
authfile="$workdir/auth.json"
trap 'rm -rf "$workdir"' EXIT

echo "$DOCKERHUB_TOKEN" | \
  skopeo login --username jwkohnen --password-stdin \
    --authfile "$authfile" docker.io

for tag in "${tags[@]}"; do
  skopeo --insecure-policy copy --authfile "$authfile" --all \
    "docker://$IMAGE:$commit_tag" "docker://$IMAGE:$tag"
done
