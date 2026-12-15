#!/usr/bin/env bash
# Shared Tangled CI entrypoint. Each architecture's workflow calls this with
# the executor's Nix system, the OCI architecture, and whether this job
# assembles the shared multi-arch tags.
set -euo pipefail

system=${1:?usage: run.sh <system> <arch> <assemble>}
arch=${2:?usage: run.sh <system> <arch> <assemble>}
assemble=${3:?usage: run.sh <system> <arch> <assemble>}

: "${IMAGE:?IMAGE must name the target repository}"

image="path:.#packages.$system.image"

build_image() {
  nix flake check --no-build path:.
  nix build --no-link --print-out-paths "path:.#packages.$system.conntrack-stats-exporter"

  out=$(nix build --no-link --print-out-paths "$image")
  echo "image archive: $out"
  stat --format='size: %s bytes' "$out"
  tar --list --file="$out"
}

# Do not publish from pull requests, including untrusted fork runs, but still
# build the image to catch breakage.
if [ "${TANGLED_PIPELINE_KIND:-}" = "pull_request" ]; then
  build_image
  echo "pull request run; skipping publish"
  exit 0
fi

# DOCKERHUB_TOKEN is a repository secret.
if [ -z "${DOCKERHUB_TOKEN:-}" ]; then
  echo "DOCKERHUB_TOKEN is not set; skipping publish"
  exit 1
fi

# Tag policy: only main publishes latest; other branches publish their
# sanitized bookmark name; only semver tags publish; missing or invalid refs
# fail closed.
commit_sha=${TANGLED_SHA:?TANGLED_SHA is not set}
commit_tag="sha-$commit_sha"
ref_type=${TANGLED_REF_TYPE:-}
ref_name=${TANGLED_REF_NAME:-}
if [ -z "$ref_type" ] && [ -n "${TANGLED_REF:-}" ]; then
  case "$TANGLED_REF" in
    refs/tags/*)
      ref_type=tag
      ref_name=${TANGLED_REF#refs/tags/}
      ;;
    refs/heads/*)
      ref_type=branch
      ref_name=${TANGLED_REF#refs/heads/}
      ;;
  esac
fi

sanitize_tag() {
  local tag=${1//\//-}
  tag=${tag//[^A-Za-z0-9_.-]/-}
  while [[ "$tag" == [-.]* ]]; do
    tag=${tag#?}
  done
  printf '%s' "${tag:0:128}"
}

tags=()
if [ "$ref_type" = "tag" ] && [ -n "$ref_name" ]; then
  if [[ ! "$ref_name" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ ]]; then
    echo "tag $ref_name is not semver; skipping publish"
    exit 0
  fi
  tags+=("$ref_name")
  if [[ "$ref_name" =~ ^v([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
    tags+=("v${BASH_REMATCH[1]}.${BASH_REMATCH[2]}" "v${BASH_REMATCH[1]}")
  elif [[ "$ref_name" =~ ^v([0-9]+)\.([0-9]+)\.([0-9]+)- ]]; then
    # Pre-release tags also publish the bare version tag.
    tags+=("${ref_name#v}")
  fi
  tags+=("$commit_tag")
elif [ "$ref_type" = "branch" ] && [ -n "$ref_name" ]; then
  if [ "$ref_name" = "main" ]; then
    tags+=("latest" "$commit_tag")
  else
    branch_tag=$(sanitize_tag "$ref_name")
    if [ "$branch_tag" = "latest" ]; then
      echo "branch $ref_name maps to the reserved tag latest; skipping publish"
      exit 0
    fi
    tags+=("$branch_tag" "$commit_tag")
  fi
else
  echo "ref $ref_type ${ref_name:-<none>} is neither a branch nor a semver tag; skipping publish"
  exit 0
fi

printf 'tags: %s\n' "${tags[*]}"

# A semver tag is only pushed after the branch pipeline for the same commit has
# published the multi-arch commit tag. Do not build on a tag push: the assembler
# copies that image index to the version tags, and the other architecture exits.
if [ "$ref_type" = "tag" ] && [ "$assemble" != "1" ]; then
  echo "tag push; $arch workflow does not publish tags"
  exit 0
fi

workdir=$(mktemp -d)
authfile="$workdir/auth.json"
trap 'rm -rf "$workdir"' EXIT

echo "$DOCKERHUB_TOKEN" | \
  skopeo login --username jwkohnen --password-stdin \
    --authfile "$authfile" docker.io

if [ "$ref_type" = "tag" ]; then
  for tag in "${tags[@]}"; do
    # The commit tag is already published by the branch pipeline.
    if [ "$tag" = "$commit_tag" ]; then
      continue
    fi
    skopeo --insecure-policy copy --authfile "$authfile" --all \
      "docker://$IMAGE:$commit_tag" "docker://$IMAGE:$tag"
  done
  exit 0
fi

build_image

# Docker Hub has no way to stage an image out of band, so each architecture
# pushes its own suffixed tags. The microVM has no /etc/containers/policy.json.
# The source is the image built locally in this job, so skip signature policy
# checks.
for tag in "${tags[@]}"; do
  skopeo --insecure-policy copy --authfile "$authfile" \
    "docker-archive:$out" "docker://$IMAGE:$tag-$arch"
done

if [ "$assemble" != "1" ]; then
  exit 0
fi

# Wait for the other architecture's tags. The build workflows run in parallel
# on their own executors; a separate waiting workflow would hold one of the two
# single-slot executors and deadlock.
if [ "$arch" = "amd64" ]; then
  other=arm64
else
  other=amd64
fi
wait_seconds=${MANIFEST_WAIT_SECONDS:-300}
deadline=$((SECONDS + wait_seconds))
# --raw fetches the manifest only. A plain inspect also downloads the image
# config blob, which Docker Hub serves from its CDN, and that download is the
# one thing the guest could not do while pushing the same image worked. The
# error is printed rather than swallowed, so a failure is not just a timeout.
for tag in "${tags[@]}"; do
  while :; do
    if err=$(skopeo inspect --authfile "$authfile" --raw \
      "docker://$IMAGE:$tag-$other" 2>&1 >/dev/null); then
      break
    fi
    printf '%s waiting for %s: %s\n' \
      "$(date -u +%H:%M:%S)" "$IMAGE:$tag-$other" "${err%%$'\n'*}" >&2
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "timed out after ${wait_seconds}s waiting for $IMAGE:$tag-$other" >&2
      exit 1
    fi
    sleep 10
  done
done

# Assemble the single-architecture images into one OCI image index. The index
# is a few hundred bytes; it references the two images and does not contain
# their layers. Every tag points at the same pair of images, so fetch the
# first architecture tag once per platform.
source_tag=${tags[0]}
mkdir -p "$workdir/oci/blobs/sha256"
printf '{"imageLayoutVersion":"1.0.0"}' > "$workdir/oci/oci-layout"
for platform in amd64 arm64; do
  skopeo --insecure-policy copy --authfile "$authfile" \
    "docker://$IMAGE:$source_tag-$platform" "oci:$workdir/oci-$platform:latest"
  cp -r "$workdir/oci-$platform/blobs/sha256/." "$workdir/oci/blobs/sha256/"
  jq --arg arch "$platform" \
    '.manifests[0] + {platform: {architecture: $arch, os: "linux"}}' \
    "$workdir/oci-$platform/index.json" > "$workdir/desc-$platform.json"
done

jq -s '{schemaVersion: 2, mediaType: "application/vnd.oci.image.index.v1+json", manifests: .}' \
  "$workdir/desc-amd64.json" "$workdir/desc-arm64.json" > "$workdir/index-blob.json"
digest=$(sha256sum "$workdir/index-blob.json" | cut -d' ' -f1)
size=$(stat -c%s "$workdir/index-blob.json")
cp "$workdir/index-blob.json" "$workdir/oci/blobs/sha256/$digest"
jq -n --arg digest "sha256:$digest" --argjson size "$size" \
  '{schemaVersion: 2, mediaType: "application/vnd.oci.image.index.v1+json",
    manifests: [{mediaType: "application/vnd.oci.image.index.v1+json",
                 digest: $digest, size: $size,
                 annotations: {"org.opencontainers.image.ref.name": "latest"}}]}' \
  > "$workdir/oci/index.json"
tar --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner \
  -C "$workdir/oci" -cf "$workdir/multiarch.tar" oci-layout index.json blobs

# Push each shared tag once, as a manifest list containing both architectures.
for tag in "${tags[@]}"; do
  skopeo --insecure-policy copy --authfile "$authfile" --all \
    "oci-archive:$workdir/multiarch.tar" "docker://$IMAGE:$tag"
done
