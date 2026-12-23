#!/bin/bash
. "${GITHUB_ACTION_PATH}/common.sh"
. "${GITHUB_ACTION_PATH}/sign-common.sh"

#
# Signing is enabled by default, and only the (case-insensitive) value "true"
# enables it expressly. Any other non-empty value disables it.
#
#   * not set:          sign if CONTAINER_SIGN_PRIVATE is set, else don't
#   * set to "true":    sign, and CONTAINER_SIGN_PRIVATE must be set
#   * set to any other: don't sign
#
# When signing, both halves of the key are loaded here, so a missing or
# broken key, or a KMS key that isn't the current public key's pair, fails
# the build before it starts (see sign-common.sh)
#
# The outcome replaces CONTAINER_SIGN_ENABLED for the steps that follow, as
# either "true" or "false"
#
ENABLED="${CONTAINER_SIGN_ENABLED:-}"

CONTAINER_SIGN_ENABLED="false"
if is_local_dev && [ "${LOCAL_PUBLISH:-}" != "true" ] ; then
	say "Local build without publishing: the images will not be signed"
elif [ -n "${ENABLED}" ] && [ "${ENABLED,,}" != "true" ] ; then
	say "Image signing is disabled (CONTAINER_SIGN_ENABLED=${ENABLED@Q})"
elif [ -z "${CONTAINER_SIGN_PRIVATE:-}" ] ; then
	[ -z "${ENABLED}" ] || fail "Image signing is enabled, but no signing key was given (CONTAINER_SIGN_PRIVATE)"
	say "No signing key was given (CONTAINER_SIGN_PRIVATE)"
else
	sign_load_private
	sign_load_public
	sign_check_pair
	CONTAINER_SIGN_ENABLED="true"
fi

"${CONTAINER_SIGN_ENABLED}" && ok "The published images will be signed" || say "The published images will NOT be signed"
to_env CONTAINER_SIGN_ENABLED
