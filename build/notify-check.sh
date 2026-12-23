#!/bin/bash
. "${GITHUB_ACTION_PATH}/common.sh"

#
# Decide whether a notification will be mailed when the build succeeds:
#
#   * CONTAINER_BUILD_NOTIFICATIONS_TO, CONTAINER_BUILD_NOTIFICATIONS_CC and
#     CONTAINER_BUILD_NOTIFICATIONS_BCC: the addresses to mail (each
#     comma-separated), as To, Cc and Bcc; none in any means no notifications
#
#   * only for stable builds (ENVIRONMENT, from analyze.sh), unless
#     CONTAINER_BUILD_NOTIFICATIONS_TEST is "true" (any case)
#
#   * CONTAINER_BUILD_NOTIFICATIONS_FROM: the sender, an Amazon SES identity
#     of the account the images are pushed into; required when mailing
#
# Checking it here fails a misconfigured build before anything is built or
# pushed. The outcome goes into CONTAINER_BUILD_NOTIFY for the steps that
# follow, as either "true" or "false"
#
TO="${CONTAINER_BUILD_NOTIFICATIONS_TO:-}"
CC="${CONTAINER_BUILD_NOTIFICATIONS_CC:-}"
BCC="${CONTAINER_BUILD_NOTIFICATIONS_BCC:-}"
TEST="${CONTAINER_BUILD_NOTIFICATIONS_TEST:-}"
FROM="${CONTAINER_BUILD_NOTIFICATIONS_FROM:-}"

CONTAINER_BUILD_NOTIFY="false"
if is_local_dev && [ "${LOCAL_PUBLISH:-}" != "true" ] ; then
	say "Local build without publishing: no notification will be mailed"
elif [ -z "${TO//[[:space:],]/}${CC//[[:space:],]/}${BCC//[[:space:],]/}" ] ; then
	say "No addresses to notify were given (CONTAINER_BUILD_NOTIFICATIONS_TO, _CC, _BCC)"
elif [ "${ENVIRONMENT:-}" != "stable" ] && [ "${TEST,,}" != "true" ] ; then
	say "Not a stable build: no notification will be mailed"
else
	[ -n "${FROM}" ] || fail "Notifications are to be mailed, but no sender was given (CONTAINER_BUILD_NOTIFICATIONS_FROM)"
	[ "${ENVIRONMENT:-}" == "stable" ] || warn "Not a stable build, but a notification will be mailed for testing (CONTAINER_BUILD_NOTIFICATIONS_TEST)"
	say "A notification will be mailed from [${FROM}] when the build succeeds, to [${TO}], cc [${CC}], bcc [${BCC}]"
	CONTAINER_BUILD_NOTIFY="true"
fi

to_env CONTAINER_BUILD_NOTIFY
