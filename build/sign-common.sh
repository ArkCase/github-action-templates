#!/bin/bash

#
# Shared functions to load the image signing keys. Source it after common.sh.
#
# The keys' halves are each named by a variable, which may also hold the word
# "local" to take them from the environment instead. That's only meant for
# local builds (i.e. with act), since the workflow doesn't pass these values on:
#
#   CONTAINER_SIGN_PRIVATE: the AWS KMS key that signs (ID, alias or ARN),
#                           which never leaves KMS
#                           (local: CONTAINER_SIGN_KEY, CONTAINER_SIGN_PASSWORD,
#                           a cosign key pair's private half and its password)
#
#   CONTAINER_SIGN_PUBLIC:  the AWS secret (name or ARN) with "current.pub",
#                           the signing key's public half (the secret's trust
#                           store, "trusted-<n>.pub", is for the clusters)
#                           (local: CONTAINER_SIGN_CURRENT)
#
# Both may contain the string ${ACCOUNT_ID}, which is replaced with the ID of
# the AWS account the images are pushed into. The key and the secret must live
# in that same account, and the key in the build's region.
#
# Nothing loaded here is written to disk or to the step environment: each
# step that needs the keys loads them anew. The local private values are
# masked.
#

SIGN_LOCAL="local"

#
# usage: sign_mask VALUE
#
# Mask every line of the given value in the workflow's logs
#
sign_mask()
{
	local LINE=""
	while IFS="" read -r LINE ; do
		[ -n "${LINE}" ] && echo "::add-mask::${LINE}"
	done <<< "${1}"
	return 0
}

#
# usage: sign_account
#
# Output the ID of the AWS account the images are pushed into, which is
# the account of the build's AWS credentials
#
sign_account()
{
	local ACCOUNT_ID=""
	ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)" || return 1
	[[ "${ACCOUNT_ID}" =~ ^[0-9]{12}$ ]] || return 1
	echo "${ACCOUNT_ID}"
	return 0
}

#
# usage: sign_read_secret ID FIELD_VAR=FIELD [FIELD_VAR=FIELD ...]
#
# Read the AWS secret with the given ID (after expanding ${ACCOUNT_ID}),
# make sure it lives in the target account, and store each of the given
# fields of its (JSON) value in the given variable (empty if missing).
#
sign_read_secret()
{
	local SECRET_ID="${1}"
	shift

	local ACCOUNT_ID=""
	ACCOUNT_ID="$(sign_account)" || fail "Failed to identify the AWS account the images are pushed into"
	SECRET_ID="${SECRET_ID//'${ACCOUNT_ID}'/${ACCOUNT_ID}}"

	# An ARN may point to a secret in another region than the build's
	local REGION="${AWS_REGION:-}"
	[[ "${SECRET_ID}" =~ ^arn:[^:]+:secretsmanager:([^:]+): ]] && REGION="${BASH_REMATCH[1]}"

	local RESPONSE=""
	RESPONSE="$(aws secretsmanager get-secret-value --region "${REGION}" --secret-id "${SECRET_ID}" --output json)" || fail "Failed to read the secret [${SECRET_ID}]"

	local ARN=""
	# jq's errors may quote the secret, so they're never shown
	ARN="$(printf '%s' "${RESPONSE}" | jq -r '.ARN // empty' 2>/dev/null)" || fail "Failed to parse the secret [${SECRET_ID}]"
	[[ "${ARN}" =~ ^arn:[^:]+:secretsmanager:[^:]+:([0-9]{12}): ]] || fail "Failed to identify the account of the secret [${SECRET_ID}]"
	[ "${BASH_REMATCH[1]}" == "${ACCOUNT_ID}" ] || fail "The secret [${SECRET_ID}] is not in the account the images are pushed into"

	local SPEC=""
	local VAR=""
	local FIELD=""
	local VALUE=""
	for SPEC in "${@}" ; do
		VAR="${SPEC%%=*}"
		FIELD="${SPEC#*=}"
		VALUE="$(printf '%s' "${RESPONSE}" | jq -r --arg FIELD "${FIELD}" '.SecretString | fromjson | .[$FIELD] // empty' 2>/dev/null)" || fail "Failed to parse the secret [${SECRET_ID}]"
		printf -v "${VAR}" '%s' "${VALUE}"
	done
	return 0
}

#
# usage: sign_load_private
#
# Load the signing key's reference for cosign into SIGN_KEY_REF. For a local
# key, that's env://COSIGN_KEY, and the key and its password are loaded into
# SIGN_KEY and SIGN_PASSWORD, masked (neither may be empty). For a KMS key,
# it's the key's ARN (so all the signatures of one step are made with the same
# key, even if its alias moves), and SIGN_KMS_PUBLIC gets its public key (DER,
# base64-encoded).
#
sign_load_private()
{
	SIGN_KEY_REF=""
	SIGN_KEY=""
	SIGN_PASSWORD=""
	SIGN_KMS_PUBLIC=""
	if [ "${CONTAINER_SIGN_PRIVATE:-}" == "${SIGN_LOCAL}" ] ; then
		SIGN_KEY="${CONTAINER_SIGN_KEY:-}"
		SIGN_PASSWORD="${CONTAINER_SIGN_PASSWORD:-}"
		sign_mask "${SIGN_KEY}"
		sign_mask "${SIGN_PASSWORD}"
		[ -n "${SIGN_KEY}" ] || fail "The private signing key is empty"
		[ -n "${SIGN_PASSWORD}" ] || fail "The private signing key's password is empty"
		SIGN_KEY_REF="env://COSIGN_KEY"
		return 0
	fi

	[ -n "${CONTAINER_SIGN_PRIVATE:-}" ] || fail "No signing key was given (CONTAINER_SIGN_PRIVATE)"

	local ACCOUNT_ID=""
	ACCOUNT_ID="$(sign_account)" || fail "Failed to identify the AWS account the images are pushed into"
	local KEY_ID="${CONTAINER_SIGN_PRIVATE//'${ACCOUNT_ID}'/${ACCOUNT_ID}}"

	local RESPONSE=""
	RESPONSE="$(aws kms describe-key --key-id "${KEY_ID}" --output json)" || fail "Failed to find the signing key [${KEY_ID}]"
	local FIELDS=""
	FIELDS="$(printf '%s' "${RESPONSE}" | jq -r '.KeyMetadata | [ .Arn, .AWSAccountId, .KeyUsage, .KeyState ] | @tsv')" || fail "Failed to parse the signing key [${KEY_ID}]"
	local ARN="" KEY_ACCOUNT="" USAGE="" STATE=""
	IFS=$'\t' read -r ARN KEY_ACCOUNT USAGE STATE <<< "${FIELDS}"
	[ "${KEY_ACCOUNT}" == "${ACCOUNT_ID}" ] || fail "The signing key [${KEY_ID}] is not in the account the images are pushed into"
	[ "${USAGE}" == "SIGN_VERIFY" ] || fail "The key [${KEY_ID}] is not a signing key"
	[ "${STATE}" == "Enabled" ] || fail "The signing key [${KEY_ID}] is not enabled"

	RESPONSE="$(aws kms get-public-key --key-id "${ARN}" --output json)" || fail "Failed to read the public key of the signing key [${KEY_ID}]"
	SIGN_KMS_PUBLIC="$(printf '%s' "${RESPONSE}" | jq -r '.PublicKey // empty')" || fail "Failed to parse the public key of the signing key [${KEY_ID}]"
	[ -n "${SIGN_KMS_PUBLIC}" ] || fail "The signing key [${KEY_ID}] has no public key"

	SIGN_KEY_REF="awskms:///${ARN}"
	return 0
}

#
# usage: sign_load_public
#
# Load the current public key into SIGN_CURRENT. It may not be empty.
#
sign_load_public()
{
	SIGN_CURRENT=""
	if [ "${CONTAINER_SIGN_PUBLIC:-}" == "${SIGN_LOCAL}" ] ; then
		SIGN_CURRENT="${CONTAINER_SIGN_CURRENT:-}"
	elif [ -n "${CONTAINER_SIGN_PUBLIC:-}" ] ; then
		sign_read_secret "${CONTAINER_SIGN_PUBLIC}" SIGN_CURRENT="current.pub"
	else
		fail "No public signing key source was given (CONTAINER_SIGN_PUBLIC)"
	fi
	[ -n "${SIGN_CURRENT}" ] || fail "The current public signing key is empty"
	return 0
}

#
# usage: sign_check_pair
#
# After sign_load_private and sign_load_public: fail if the signing key isn't
# the current public key's pair. A local key can only be opened by cosign, so
# it's only checked once cosign is installed.
#
# Checking the signatures after signing isn't enough: cosign accepts any valid
# signature, and an image that was signed before already has one.
#
sign_check_pair()
{
	local PAIR="${SIGN_KMS_PUBLIC}"
	if [ -z "${PAIR}" ] ; then
		command -v cosign &>/dev/null || return 0
		PAIR="$(COSIGN_KEY="${SIGN_KEY}" COSIGN_PASSWORD="${SIGN_PASSWORD}" cosign public-key --key "env://COSIGN_KEY" 2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null | base64 -w 0)" || fail "Failed to open the private signing key"
	fi
	local CURRENT=""
	CURRENT="$(printf '%s\n' "${SIGN_CURRENT}" | openssl pkey -pubin -outform DER 2>/dev/null | base64 -w 0)" || fail "The current public signing key is not valid"
	[ "${CURRENT}" == "${PAIR}" ] || fail "The signing key is not the current public key's pair"
	return 0
}
