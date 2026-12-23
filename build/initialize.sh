#!/bin/bash
. "${GITHUB_ACTION_PATH}/common.sh"

to_env TIMESTAMP="$(date -u "+%Y%m%d-%H%M%SZ")"

# With PARAM_SIGN_ONLY set to "true" (any case), nothing is built or published:
# the images published before are only signed again (ecr-publish.yml's
# sign-only). The steps that follow read SIGN_ONLY, as either "true" or "false"
PARAM_SIGN_ONLY="${PARAM_SIGN_ONLY:-}"
[ "${PARAM_SIGN_ONLY,,}" == "true" ] && SIGN_ONLY="true" || SIGN_ONLY="false"
to_env SIGN_ONLY

# If we're not given an explicit revision, and the
# matrix revision is NOT the value "*", then this means
# we have to build for a specific revision, and thus
# we treat the value from MATRIX_REVISION as if it were
# a parameter given to us on invocation.
[ -z "${PARAM_REVISION}" ] && [ "${MATRIX_REVISION}" != "*" ] && PARAM_REVISION="${MATRIX_REVISION}"
to_env MATRIX_REVISION VARIANT="${MATRIX_VARIANT}"
to_env PARAM_REVISION PARAM_PORTAL

[ "${MATRIX_REVISION}" == "*" ] \
	&& REVISION_SUFFIX="all" \
	|| REVISION_SUFFIX="${MATRIX_REVISION}"

# See if we have a revision-specific file with build arguments to provide

# By processing the candidates in a specific order we can add precedence
# because later-defined arguments will override earlier-defined ones
CANDIDATES=(
	"all/all"
	"${VARIANT}/all"
)
[ -n "${REVISION_SUFFIX}" ] && [ "${REVISION_SUFFIX}" != "all" ] && \
	CANDIDATES+=( "all/${REVISION_SUFFIX}" "${VARIANT}/${REVISION_SUFFIX}" )

ARGS_TEMP="$(mktemp --tmpdir="${GITHUB_ACTION_PATH}" ".build-args-XXXXXX.tmp")"

cleanup()
{
	local RC="${?}"
	rm -rf "${ARGS_TEMP}" &>/dev/null
	return "${RC}"
}
trap cleanup EXIT

DOCKERFILE=""
ARGS_DIR="${GITHUB_WORKSPACE}/.build-args"
for CANDIDATE in "${CANDIDATES[@]}" ; do
	[[ "${CANDIDATE}" =~ ^(.*)/(.*)$ ]] || continue

	CANDIDATE_VARIANT="${BASH_REMATCH[1]}"
	CANDIDATE_REVISION="${BASH_REMATCH[2]}"

	SCRIPT_NAME="${CANDIDATE_VARIANT}/dynamic-${CANDIDATE_REVISION}"
	SCRIPT="${ARGS_DIR}/${SCRIPT_NAME}"

	FILE_NAME="${CANDIDATE_VARIANT}/static-${CANDIDATE_REVISION}"
	FILE="${ARGS_DIR}/${FILE_NAME}"

	DF="${GITHUB_WORKSPACE}/Dockerfile"
	[ "${CANDIDATE_VARIANT}" == "all" ] || DF+=".${CANDIDATE_VARIANT}"
	[ "${CANDIDATE_REVISION}" == "all" ] || DF+=".${CANDIDATE_REVISION}"
	[ -f "${DF}" ] && DOCKERFILE="${DF}"

	BUILD_ARGS=""
	RC=0
	if [ -f "${SCRIPT}" ] ; then
		[ -x "${SCRIPT}" ] || fail "The build arguments script [${SCRIPT_NAME}] is not executable"
		BUILD_ARGS="$( set -o allexport ; . "${ARGS_TEMP}" ; "${SCRIPT}" )" || RC=${?}
		[ ${RC} -eq 0 ] || fail "Failed to compute the build arguments from [${SCRIPT_NAME}] (rc=${RC}): ${BUILD_ARGS}"
		say "The script [${SCRIPT_NAME}] produced the following (raw) build arguments:"
		say "--------------------------------------------------------------------------------"
		say "${BUILD_ARGS}"
		say "--------------------------------------------------------------------------------"
	elif [ -f "${FILE}" ] ; then
		[ -r "${FILE}" ] || fail "The build arguments file [${FILE_NAME}] is not readable"
		BUILD_ARGS="$(<"${FILE}")" || RC=${?}
		[ ${RC} -eq 0 ] || fail "Failed to read the build arguments from [${FILE_NAME}] (rc=${RC})"
		say "The file [${FILE_NAME}] produced the following (raw) build arguments:"
		say "--------------------------------------------------------------------------------"
		say "${BUILD_ARGS}"
		say "--------------------------------------------------------------------------------"
	else
		continue
	fi

	# The output must be a list of key-value pairs. Each key will be renamed
	# as BUILD_ARG_${KEY} and will be set as a build argument via docker's
	# --build-arg ${KEY}=${VALUE} mechanism.
	while read VAR ; do
		[[ "${VAR}" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*(.*)[[:space:]]*$ ]] || continue
		KEY="BUILD_ARG_${BASH_REMATCH[1]}"
		VALUE="${BASH_REMATCH[2]}"

		# Remove prior values, and buffer them
		PREV="$(grep -v "^${KEY}=" "${ARGS_TEMP}")" || true
		(
			# Output the old values without the new value
			echo "${PREV}"
			# Output the new value
			echo "${KEY}=${VALUE}"
		) | sort | sed -e '/^\s*$/d' > "${ARGS_TEMP}"
	done <<< "${BUILD_ARGS}"
done

# Use whatever Dockerfile is available
[ -n "${DOCKERFILE}" ] || fail "No Dockerfile found!!"
to_env DOCKERFILE

# Now we output the variables, only keeping the last definition
# (this may be unnecessary, but is a good safety measure anyway)
while read VAR ; do
	to_env "${VAR}"
done < <( sort -u "${ARGS_TEMP}" )
