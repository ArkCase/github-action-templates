#!/bin/bash
. "${GITHUB_ACTION_PATH}/common.sh"
. "${GITHUB_ACTION_PATH}/sign-common.sh"

#
# Mail the notification of a successful build (notify-check.sh decides whether
# to) through Amazon SES, with the build's AWS credentials. It names:
#
#   * every tag pushed, the authoritative one (with the build number) apart
#   * the image's digest
#   * the build's variant (main, fips, ...) and the platform it was built for
#   * the public key that signed it, attached as signing-key.pem, and how to
#     verify the signatures with it (or that it's unsigned)
#
# The same information is attached as data.json, for programs to read
#

#
# usage: split_addresses ARRAY CSV
#
# Split the comma-separated addresses in CSV into the array named ARRAY,
# trimmed, leaving out the empty ones
#
split_addresses()
{
	local -n ADDRESSES="${1}"
	local LIST=()
	local ADDRESS=""
	ADDRESSES=()
	IFS="," read -r -a LIST <<< "${2}"
	for ADDRESS in "${LIST[@]}" ; do
		ADDRESS="${ADDRESS#"${ADDRESS%%[![:space:]]*}"}"
		ADDRESS="${ADDRESS%"${ADDRESS##*[![:space:]]}"}"
		[ -n "${ADDRESS}" ] && ADDRESSES+=("${ADDRESS}")
	done
	return 0
}

split_addresses TO "${CONTAINER_BUILD_NOTIFICATIONS_TO:-}"
split_addresses CC "${CONTAINER_BUILD_NOTIFICATIONS_CC:-}"
split_addresses BCC "${CONTAINER_BUILD_NOTIFICATIONS_BCC:-}"
[ $(( ${#TO[@]} + ${#CC[@]} + ${#BCC[@]} )) -gt 0 ] || fail "No addresses to notify were given (CONTAINER_BUILD_NOTIFICATIONS_TO, _CC, _BCC)"
FROM="${CONTAINER_BUILD_NOTIFICATIONS_FROM:-}"
[ -n "${FROM}" ] || fail "No sender was given (CONTAINER_BUILD_NOTIFICATIONS_FROM)"

WORK_DIR="$(mktemp -d --tmpdir="${RUNNER_TEMP:-/tmp}" ".notify-XXXXXX.tmp")" || fail "Failed to create the temporary work directory"

cleanup()
{
	local RC="${?}"
	rm -rf "${WORK_DIR}" &>/dev/null
	return "${RC}"
}
trap cleanup EXIT

#
# What was pushed: BUILDS is a CSV whose values can't have spaces
#
BUILDS=( ${BUILDS//,/ } )
OTHER_TAGS=()
for BUILD in "${BUILDS[@]}" ; do
	[ "${BUILD}" == "${AUTHORITATIVE_TAG}" ] || OTHER_TAGS+=("${BUILD}")
done

# The digest each registry reported when the image was pushed to it
REPO_DIGESTS="$(docker inspect --format '{{ range .RepoDigests }}{{ println . }}{{ end }}' "${AUTHORITATIVE_TAG}" 2>&1)" || fail "Failed to retrieve the repository digests for [${AUTHORITATIVE_TAG}]: ${REPO_DIGESTS}"
DIGESTS=()
while read -r REPO_DIGEST ; do
	[ -n "${REPO_DIGEST}" ] && DIGESTS+=("${REPO_DIGEST}")
done <<< "${REPO_DIGESTS}"
[ ${#DIGESTS[@]} -gt 0 ] || fail "No digest was found for [${AUTHORITATIVE_TAG}]"

# The image's digest, as its authoritative repository has it
DIGEST=""
for REPO_DIGEST in "${DIGESTS[@]}" ; do
	[[ "${REPO_DIGEST}" == "${AUTHORITATIVE_TAG%:*}@"* ]] || continue
	DIGEST="${REPO_DIGEST#*@}"
	break
done
[ -n "${DIGEST}" ] || fail "No digest was found for [${AUTHORITATIVE_TAG}] in its repository"

# The platform, as Docker names it (os/architecture[/variant]), and the CPU's usual name
PLATFORM="$(docker inspect --format '{{ .Os }} {{ .Architecture }} {{ .Variant }}' "${AUTHORITATIVE_TAG}" 2>&1)" || fail "Failed to retrieve the platform of [${AUTHORITATIVE_TAG}]: ${PLATFORM}"
read -r OS ARCHITECTURE CPU_VARIANT <<< "${PLATFORM}"
[ -n "${OS}" ] && [ -n "${ARCHITECTURE}" ] || fail "Failed to retrieve the platform of [${AUTHORITATIVE_TAG}]"
PLATFORM="${OS}/${ARCHITECTURE}"
[ -n "${CPU_VARIANT}" ] && PLATFORM+="/${CPU_VARIANT}"
case "${PLATFORM}" in
	*/amd64 ) PLATFORM+=" (x86_64)" ;;
	*/arm64 | */arm64/* ) PLATFORM+=" (aarch64)" ;;
esac

#
# The mail
#
SUBJECT="Published ${IMAGE_URI}:${EXACT_REVISION} (${GITHUB_REPOSITORY} build #${GITHUB_RUN_NUMBER})"

BODY="The container image ${IMAGE_URI} was built and published by ${GITHUB_REPOSITORY}, build #${GITHUB_RUN_NUMBER}:"$'\n'
BODY+="  ${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"$'\n'
BODY+=$'\n'
BODY+="Source: ${GITHUB_REF_NAME} @ ${GITHUB_SHA}"$'\n'
BODY+="Environment: ${ENVIRONMENT}"$'\n'
BODY+="Variant: ${VARIANT}"$'\n'
BODY+="Platform: ${PLATFORM}"$'\n'
BODY+="Digest: ${DIGEST}"$'\n'
BODY+=$'\n'
BODY+="Authoritative tag:"$'\n'
BODY+="  ${AUTHORITATIVE_TAG}"$'\n'
BODY+=$'\n'
BODY+="Other tags:"$'\n'
if [ ${#OTHER_TAGS[@]} -gt 0 ] ; then
	for TAG in "${OTHER_TAGS[@]}" ; do
		BODY+="  ${TAG}"$'\n'
	done
else
	BODY+="  (none)"$'\n'
fi
BODY+=$'\n'

# The attachment's name: SES refuses some extensions (e.g. .cer, .crt, .der), but not .pem
KEY_FILE="signing-key.pem"
KEY_ATTACHMENT=""
if [ "${CONTAINER_SIGN_ENABLED:-}" == "true" ] ; then
	sign_load_public
	KEY_ATTACHMENT="$(printf '%s\n' "${SIGN_CURRENT}" | base64 -w 0)" || fail "Failed to encode the current public signing key"
	FINGERPRINT="$(printf '%s\n' "${SIGN_CURRENT}" | openssl pkey -pubin -outform DER 2>/dev/null | sha256sum)" || fail "The current public signing key is not valid"
	FINGERPRINT="${FINGERPRINT%% *}"
	BODY+="Signed with the attached key ${KEY_FILE} (SHA-256 of its DER encoding: ${FINGERPRINT})."$'\n'
	BODY+=$'\n'
	BODY+="To verify the signature with it:"$'\n'
	BODY+="  cosign verify --key ${KEY_FILE} --rekor-threshold=0 "'${TAG}'$'\n'
	BODY+=$'\n'
	BODY+='where ${TAG} is the authoritative tag, one of the other tags, or a tag using the digest'$'\n'
	BODY+="(e.g. ${AUTHORITATIVE_TAG%:*}@${DIGEST})."$'\n'
else
	BODY+="Not signed."$'\n'
fi

#
# The same, for programs: data.json
#
DATA="$(jq -n \
	--arg DIGEST "${DIGEST}" \
	--arg REPOSITORY "${IMAGE_URI}" \
	--arg REGISTRY "${AUTHORITATIVE_TAG%%/*}" \
	--arg TAG "${EXACT_REVISION}" \
	--arg VERSION "${REVISION_BASE_NUMBER}" \
	--arg PRERELEASE "${REVISION_PRERELEASE:-}" \
	--arg METADATA "${REVISION_METADATA:-}" \
	--argjson BUILD "${GITHUB_RUN_NUMBER}" \
	--arg ENVIRONMENT "${ENVIRONMENT}" \
	--arg OS "${OS}" \
	--arg ARCHITECTURE "${ARCHITECTURE}" \
	--arg VARIANT "${VARIANT}" \
	--arg AUTHORITATIVE "${AUTHORITATIVE_TAG}" \
	--argjson ALTERNATES "$(jq -n '$ARGS.positional' --args "${OTHER_TAGS[@]}")" \
	--arg SIGNED_WITH "${SIGN_CURRENT:-}" \
	--arg URL "${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}" \
	--arg REF "${GITHUB_REF_NAME}" \
	--arg COMMIT "${GITHUB_SHA}" \
	'{
		digest: $DIGEST,
		image: {
			repository: $REPOSITORY,
			registry: $REGISTRY,
			tag: $TAG,
			tagInfo: { version: $VERSION, prerelease: $PRERELEASE, metadata: $METADATA, build: $BUILD }
		},
		environment: $ENVIRONMENT,
		os: $OS,
		architecture: $ARCHITECTURE,
		variant: $VARIANT,
		tags: { authoritative: $AUTHORITATIVE, alternates: $ALTERNATES },
		signedWith: (if $SIGNED_WITH == "" then null else $SIGNED_WITH end),
		build: { url: $URL, ref: $REF, commit: $COMMIT }
	}')" || fail "Failed to compose the notification's data"

# The attachments' content goes in base64, the AWS CLI's default form for binary values
ATTACHMENTS="$(jq -n --arg DATA "$(printf '%s\n' "${DATA}" | base64 -w 0)" \
	'[ { FileName: "data.json", ContentType: "application/json", ContentDisposition: "ATTACHMENT", RawContent: $DATA } ]')" || fail "Failed to compose the notification's attachments"
if [ -n "${KEY_ATTACHMENT}" ] ; then
	ATTACHMENTS="$(jq --arg KEY_FILE "${KEY_FILE}" --arg KEY "${KEY_ATTACHMENT}" \
		'. + [ { FileName: $KEY_FILE, ContentType: "application/x-pem-file", ContentDisposition: "ATTACHMENT", RawContent: $KEY } ]' <<< "${ATTACHMENTS}")" || fail "Failed to compose the notification's attachments"
fi

CONTENT="${WORK_DIR}/content.json"
jq -n --arg SUBJECT "${SUBJECT}" --arg BODY "${BODY}" --argjson ATTACHMENTS "${ATTACHMENTS}" \
	'{ Simple: { Subject: { Data: $SUBJECT, Charset: "UTF-8" }, Body: { Text: { Data: $BODY, Charset: "UTF-8" } }, Attachments: $ATTACHMENTS } }' > "${CONTENT}" || fail "Failed to compose the notification"

DESTINATION="${WORK_DIR}/destination.json"
# Each list is given as one JSON array (an empty list is left out)
jq -n \
	--argjson TO "$(jq -n '$ARGS.positional' --args "${TO[@]}")" \
	--argjson CC "$(jq -n '$ARGS.positional' --args "${CC[@]}")" \
	--argjson BCC "$(jq -n '$ARGS.positional' --args "${BCC[@]}")" \
	'{ ToAddresses: $TO, CcAddresses: $CC, BccAddresses: $BCC } | with_entries(select(.value | length > 0))' > "${DESTINATION}" || fail "Failed to compose the notification's recipients"

doing "Mailing the notification [${SUBJECT}] from [${FROM}] to [${TO[*]}], cc [${CC[*]}], bcc [${BCC[*]}] ..."
MESSAGE_ID="$(aws sesv2 send-email --region "${AWS_REGION}" --from-email-address "${FROM}" --destination "file://${DESTINATION}" --content "file://${CONTENT}" --query MessageId --output text 2>&1)" || fail "Failed to mail the notification: ${MESSAGE_ID}"
ok "Mailed the notification (message ID ${MESSAGE_ID})"
