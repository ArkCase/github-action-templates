#!/bin/bash
. "${GITHUB_ACTION_PATH}/common.sh"

#
# Finds the published images to sign again, for sign-images.sh, as SIGN_IMAGES
# (a comma-separated list of image references by digest).
#
# They're the ones behind the version's plain tag: the build's exact tag
# without its run number (_b<n>), e.g. 1.2.3 (stable) or devel-1.2.3. That's
# the tag the images are pulled by: the exact one is only for telling the
# builds apart. It's computed as build.sh computes it, from what analyze.sh
# found, so it names the image the branch's newest build of the version
# published, in each registry it was published to.
#
PRERELEASE="${REVISION_PRERELEASE:+-}${REVISION_PRERELEASE:-}"
METADATA="${REVISION_METADATA:+_}${REVISION_METADATA:-}"
TAG="${REVISION_PREFIX}${REVISION_BASE_NUMBER}${PRERELEASE}${METADATA}"

TARGETS=()
TARGETS+=("${PRIVATE_REGISTRY}/${IMAGE_URI}")
"${PUSH_TO_PUBLIC}" && TARGETS+=("${PUBLIC_REGISTRY}/${IMAGE_URI}")

IMAGES=()
for TARGET in "${TARGETS[@]}" ; do
	DIGEST="$(docker buildx imagetools inspect --format '{{ .Manifest.Digest }}' "${TARGET}:${TAG}" 2>&1)" || fail "Failed to find the image [${TARGET}:${TAG}]: ${DIGEST}"
	[[ "${DIGEST}" =~ ^sha256:[0-9a-f]{64}$ ]] || fail "Failed to find the digest of the image [${TARGET}:${TAG}]: ${DIGEST}"
	say "Will sign [${TARGET}:${TAG}] (${DIGEST})"
	IMAGES+=("${TARGET}@${DIGEST}")
done

to_env SIGN_IMAGES="$(IFS="," ; echo -n "${IMAGES[*]}")"
