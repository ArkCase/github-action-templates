#!/bin/bash
. "${GITHUB_ACTION_PATH}/common.sh"

#
# Finds the images the build just pushed, for sign-images.sh: the digest each
# registry reported for the image when it was pushed to it, as SIGN_IMAGES (a
# comma-separated list of image references by digest).
#
TARGETS=()
TARGETS+=("${PRIVATE_REGISTRY}/${IMAGE_URI}")
"${PUSH_TO_PUBLIC}" && TARGETS+=("${PUBLIC_REGISTRY}/${IMAGE_URI}")

REPO_DIGESTS="$(docker inspect --format '{{ range .RepoDigests }}{{ println . }}{{ end }}' "${AUTHORITATIVE_TAG}" 2>&1)" || fail "Failed to retrieve the repository digests for [${AUTHORITATIVE_TAG}]: ${REPO_DIGESTS}"

IMAGES=()
for TARGET in "${TARGETS[@]}" ; do
	IMAGE=""
	while read -r REPO_DIGEST ; do
		[[ "${REPO_DIGEST}" == "${TARGET}@sha256:"* ]] || continue
		IMAGE="${REPO_DIGEST}"
		break
	done <<< "${REPO_DIGESTS}"
	[ -n "${IMAGE}" ] || fail "No digest was found for the image as pushed to [${TARGET}]"
	say "Will sign [${IMAGE}]"
	IMAGES+=("${IMAGE}")
done

to_env SIGN_IMAGES="$(IFS="," ; echo -n "${IMAGES[*]}")"
