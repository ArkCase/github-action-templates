#!/bin/bash

#
# Shared functions to load the image signing keys. Source it after common.sh.
#
# The keys' halves are each named by a variable, which holds either the ID
# (name or ARN) of the AWS secret that contains them, or the word "local" to
# take them from the environment instead. That's only meant for local builds
# (i.e. with act), since the workflow doesn't pass these values on:
#
#   CONTAINER_SIGN_PRIVATE: the secret with "current.key" and "current.pass"
#                           (local: CONTAINER_SIGN_KEY, CONTAINER_SIGN_PASSWORD)
#
#   CONTAINER_SIGN_PUBLIC:  the secret with "current.pub" and "previous.pub"
#                           (local: CONTAINER_SIGN_CURRENT, CONTAINER_SIGN_PREVIOUS)
#
# The secret IDs may contain the string ${ACCOUNT_ID}, which is replaced with
# the ID of the AWS account the images are pushed into. The secrets must live
# in that same account.
#
# Nothing loaded here is written to disk or to the step environment: each
# step that needs the keys loads them anew. The private values are masked.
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
# Load the private key and its password into SIGN_KEY and SIGN_PASSWORD,
# masking them. Neither may be empty.
#
sign_load_private()
{
	SIGN_KEY=""
	SIGN_PASSWORD=""
	if [ "${CONTAINER_SIGN_PRIVATE:-}" == "${SIGN_LOCAL}" ] ; then
		SIGN_KEY="${CONTAINER_SIGN_KEY:-}"
		SIGN_PASSWORD="${CONTAINER_SIGN_PASSWORD:-}"
	elif [ -n "${CONTAINER_SIGN_PRIVATE:-}" ] ; then
		sign_read_secret "${CONTAINER_SIGN_PRIVATE}" SIGN_KEY="current.key" SIGN_PASSWORD="current.pass"
	else
		fail "No private signing key source was given (CONTAINER_SIGN_PRIVATE)"
	fi
	sign_mask "${SIGN_KEY}"
	sign_mask "${SIGN_PASSWORD}"
	[ -n "${SIGN_KEY}" ] || fail "The private signing key is empty"
	[ -n "${SIGN_PASSWORD}" ] || fail "The private signing key's password is empty"
	return 0
}

#
# usage: sign_load_public
#
# Load the current and previous public keys into SIGN_CURRENT and
# SIGN_PREVIOUS. The current key may not be empty.
#
sign_load_public()
{
	SIGN_CURRENT=""
	SIGN_PREVIOUS=""
	if [ "${CONTAINER_SIGN_PUBLIC:-}" == "${SIGN_LOCAL}" ] ; then
		SIGN_CURRENT="${CONTAINER_SIGN_CURRENT:-}"
		SIGN_PREVIOUS="${CONTAINER_SIGN_PREVIOUS:-}"
	elif [ -n "${CONTAINER_SIGN_PUBLIC:-}" ] ; then
		sign_read_secret "${CONTAINER_SIGN_PUBLIC}" SIGN_CURRENT="current.pub" SIGN_PREVIOUS="previous.pub"
	else
		fail "No public signing key source was given (CONTAINER_SIGN_PUBLIC)"
	fi
	[ -n "${SIGN_CURRENT}" ] || fail "The current public signing key is empty"
	return 0
}
