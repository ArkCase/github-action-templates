#!/bin/bash
. "${GITHUB_ACTION_PATH}/common.sh"
. "${GITHUB_ACTION_PATH}/sign-common.sh"

#
# The images are signed by the KMS key, which never leaves KMS. A local key is
# handed to cosign through its environment instead (env://COSIGN_KEY), so it
# never touches the disk or the command line, and cosign reads COSIGN_PASSWORD
# on its own. Each signature is verified against the current public key, so a
# signing key that doesn't match it fails the build. The older keys in the
# public keys' trust store are only for the clusters, to accept the images
# signed before a rotation.
#
sign_load_private
sign_load_public
sign_check_pair

WORK_DIR="$(mktemp -d --tmpdir="${RUNNER_TEMP:-/tmp}" ".cosign-XXXXXX.tmp")" || fail "Failed to create the temporary work directory"

cleanup()
{
	local RC="${?}"
	rm -rf "${WORK_DIR}" &>/dev/null || true
	return "${RC}"
}
trap cleanup EXIT

#
# In ECR, cosign's signatures are untagged OCI referrers of the image, which
# the lifecycle policy's rule for untagged images would expire. So we tag the
# newest one with a name built from the image's digest, which none of the
# lifecycle rules match: it will be kept until its image is deleted.
#
BUNDLE_ARTIFACT_TYPE="application/vnd.dev.sigstore.bundle.v0.3+json"
SIGNATURE_PREDICATE_TYPE="https://sigstore.dev/cosign/sign/v1"
OCI_MANIFEST_TYPE="application/vnd.oci.image.manifest.v1+json"

find_signature()
{
	local REPOSITORY="${1}"
	local DIGEST="${2}"
	local FILTER="{\"artifactTypes\":[\"${BUNDLE_ARTIFACT_TYPE}\"]}"
	local SELECTOR='[ .referrers[]? | select(.annotations["dev.sigstore.bundle.predicateType"]? == $TYPE) ] | sort_by(.annotations["org.opencontainers.image.created"]? // "") | last | .digest // empty'
	local JSON=""

	JSON="$(aws ecr list-image-referrers --region "${AWS_REGION}" --repository-name "${REPOSITORY}" --subject-id "imageDigest=${DIGEST}" --filter "${FILTER}" --output json)" || return ${?}
	jq -r --arg TYPE "${SIGNATURE_PREDICATE_TYPE}" "${SELECTOR}" <<< "${JSON}"
}

tag_signature()
{
	local REPOSITORY="${1}"
	local DIGEST="${2}"
	local TAG="${DIGEST/:/-}.bundle"
	local SIGNATURE=""
	local MANIFEST=""
	local OUT=""
	local ATTEMPT=""

	# The referrers may take a moment to be listed after the push
	for ATTEMPT in 1 2 3 4 5 ; do
		SIGNATURE="$(find_signature "${REPOSITORY}" "${DIGEST}")" || fail "Failed to list the referrers for [${REPOSITORY}@${DIGEST}]"
		[ -n "${SIGNATURE}" ] && break
		sleeping "The signature for [${REPOSITORY}@${DIGEST}] isn't listed yet (attempt ${ATTEMPT}) ..."
		sleep 5
	done
	[ -n "${SIGNATURE}" ] || fail "No signature was found for [${REPOSITORY}@${DIGEST}]"

	MANIFEST="$(aws ecr batch-get-image --region "${AWS_REGION}" --repository-name "${REPOSITORY}" --image-ids "imageDigest=${SIGNATURE}" --accepted-media-types "${OCI_MANIFEST_TYPE}" --output json | jq -r '.images[0].imageManifest // empty')" || fail "Failed to retrieve the signature manifest [${REPOSITORY}@${SIGNATURE}]"
	[ -n "${MANIFEST}" ] || fail "The signature manifest [${REPOSITORY}@${SIGNATURE}] was not found"

	# The digest check makes sure the manifest is stored exactly as it was
	doing "Tagging the signature [${REPOSITORY}@${SIGNATURE}] as [${TAG}] ..."
	OUT="$(aws ecr put-image --region "${AWS_REGION}" --repository-name "${REPOSITORY}" --image-tag "${TAG}" --image-manifest "${MANIFEST}" --image-manifest-media-type "${OCI_MANIFEST_TYPE}" --image-digest "${SIGNATURE}" 2>&1)" || {
		# Already tagged like this (i.e. it's a re-run)
		[[ "${OUT}" == *ImageAlreadyExistsException* ]] || fail "Failed to tag the signature [${REPOSITORY}@${SIGNATURE}] as [${TAG}]: ${OUT}"
	}
	ok "The signature for [${REPOSITORY}@${DIGEST}] is tagged as [${TAG}]"
}

#
# The signing config describes where the signatures are recorded: a Rekor
# transparency log if one is given, or nowhere besides the registry if not.
# Using our own config also keeps cosign from fetching the public Sigstore one.
#
SIGNING_CONFIG="${WORK_DIR}/signing-config.json"
SIGNING_CONFIG_ARGS=()
if [ -n "${CONTAINER_SIGN_TLOG:-}" ] ; then
	[[ "${CONTAINER_SIGN_TLOG}" =~ ^https?://([^/:]+) ]] || fail "The transparency log URL is not valid: [${CONTAINER_SIGN_TLOG}]"
	TLOG_OPERATOR="${BASH_REMATCH[1]}"
	SIGNING_CONFIG_ARGS+=(
		--rekor="url=${CONTAINER_SIGN_TLOG},api-version=1,start-time=1970-01-01T00:00:00Z,operator=${TLOG_OPERATOR}"
		--rekor-config="ANY"
	)
	say "The signatures will be recorded in the transparency log at [${CONTAINER_SIGN_TLOG}]"
else
	say "No transparency log was given, so the signatures will only be stored in the registry"
fi
run cosign signing-config create "${SIGNING_CONFIG_ARGS[@]}" --out "${SIGNING_CONFIG}" || fail "Failed to create the signing config"

# Used to check each signature right after it's made
PUBLIC_KEY="${WORK_DIR}/current.pub"
printf '%s\n' "${SIGN_CURRENT}" > "${PUBLIC_KEY}" || fail "Failed to store the current public key"
say "Verifying with the current public key:\n$(<"${PUBLIC_KEY}")"

#
# Each repository the image was pushed to gets its own signature. One signature
# per repository covers all of the image's tags in it, since it's bound to the
# digest, and not to any tag.
#
TARGETS=()
TARGETS+=("${PRIVATE_REGISTRY}/${IMAGE_URI}")
"${PUSH_TO_PUBLIC}" && TARGETS+=("${PUBLIC_REGISTRY}/${IMAGE_URI}")

# The digest each registry reported when the image was pushed to it
REPO_DIGESTS="$(docker inspect --format '{{ range .RepoDigests }}{{ println . }}{{ end }}' "${AUTHORITATIVE_TAG}" 2>&1)" || fail "Failed to retrieve the repository digests for [${AUTHORITATIVE_TAG}]: ${REPO_DIGESTS}"

for TARGET in "${TARGETS[@]}" ; do
	IMAGE=""
	while read -r REPO_DIGEST ; do
		[[ "${REPO_DIGEST}" == "${TARGET}@sha256:"* ]] || continue
		IMAGE="${REPO_DIGEST}"
		break
	done <<< "${REPO_DIGESTS}"
	[ -n "${IMAGE}" ] || fail "No digest was found for the image as pushed to [${TARGET}]"

	doing "Signing [${IMAGE}] ..."
	if [ -n "${SIGN_KEY}" ] ; then
		COSIGN_KEY="${SIGN_KEY}" COSIGN_PASSWORD="${SIGN_PASSWORD}" run cosign sign --yes --key "${SIGN_KEY_REF}" --signing-config "${SIGNING_CONFIG}" "${IMAGE}" || fail "Failed to sign [${IMAGE}]"
	else
		run cosign sign --yes --key "${SIGN_KEY_REF}" --signing-config "${SIGNING_CONFIG}" "${IMAGE}" || fail "Failed to sign [${IMAGE}]"
	fi

	# The inclusion in the transparency log (if any) can't be checked here without
	# that log's trusted root, so we only check the signature itself against our key
	OUT="$(cosign verify --key "${PUBLIC_KEY}" --rekor-threshold=0 "${IMAGE}" 2>&1)" || fail "The signature for [${IMAGE}] could not be verified:\n${OUT}"
	ok "Signed and verified [${IMAGE}]"

	# Only the private registry is ECR with a lifecycle policy (ECR Public has none)
	is_local_dev || [ "${TARGET}" != "${PRIVATE_REGISTRY}/${IMAGE_URI}" ] || tag_signature "${IMAGE_URI}" "${IMAGE#*@}"
done
