#!/usr/bin/env bash

# allow variables in printf format string
# shellcheck disable=SC2059

# Plain file backup

# set last edit date + time
MODULE="file";
MODULE_VERSION="1.3.1";

DIR="${BASH_SOURCE%/*}"
if [[ ! -d "$DIR" ]]; then DIR="$PWD"; fi
. "${DIR}/borg.backup.functions.init.sh";

# include and exclude file
INCLUDE_FILE="borg.backup.${MODULE}.include";
EXCLUDE_FILE="borg.backup.${MODULE}.exclude";
# init verify, compact and check file
BACKUP_INIT_FILE="borg.backup.${MODULE}.init";
BACKUP_COMPACT_FILE="borg.backup.${MODULE}.compact";
BACKUP_CHECK_FILE="borg.backup.${MODULE}.check";
# lock file
BACKUP_LOCK_FILE="borg.backup.${MODULE}.lock";

# verify valid data
. "${DIR}/borg.backup.functions.verify.sh";

# exit if include file is missing
error=0;
if [ ! -f "${BASE_FOLDER}${INCLUDE_FILE}" ]; then
	echo "[! $(date +'%F %T')] The include folder file ${INCLUDE_FILE} is missing";
	. "${DIR}/borg.backup.functions.close.sh" 1;
	error=1;
fi;
# ACL dump can be turned off with ACL_DUMP_ENABLED="false" (default: true)
# ACL dump tool depends on the OS:
# Linux: getfacl (POSIX ACL), macOS: ls -le (NFSv4 style ACL), else skip
DO_ACL_BACKUP=0;
ACL_DUMP_TOOL="";
_acl_enabled=1;
if [[ "${ACL_DUMP_ENABLED,,}" =~ ^(false|no|off|0)$ ]]; then
	_acl_enabled=0;
elif [ "$(uname -s)" = "Darwin" ]; then
	ACL_DUMP_TOOL="darwin";
elif [ -n "$(command -v getfacl)" ]; then
	ACL_DUMP_TOOL="getfacl";
fi;
if [ ${_acl_enabled} -eq 0 ]; then
	echo "[#] ACL dump is disabled (ACL_DUMP_ENABLED=${ACL_DUMP_ENABLED})";
elif [ -z "${ACL_DUMP_TOOL}" ]; then
	echo "[! $(date +'%F %T')] The command 'getfacl' is not available, no ACL dump will be made";
else
	DO_ACL_BACKUP=1;
	# base folder for the ACL dump, the module sub folder is created inside
	ACL_DUMP_FOLDER_BASE=${ACL_DUMP_FOLDER_BASE:-"/backup/"};
	# normalize: collapse multiple / and always end with one /
	while [[ "${ACL_DUMP_FOLDER_BASE}" == *//* ]]; do
		ACL_DUMP_FOLDER_BASE=${ACL_DUMP_FOLDER_BASE//\/\//\/};
	done;
	[[ "${ACL_DUMP_FOLDER_BASE}" != */ ]] && ACL_DUMP_FOLDER_BASE=${ACL_DUMP_FOLDER_BASE}"/";
	# fixed module sub folder, only this folder is written to
	ACL_DUMP_FOLDER="${ACL_DUMP_FOLDER_BASE}borg.backup.${MODULE}.acl/";
	_acl_error=0;
	_acl_check="";
	# base folder must be absolute, no relative parts
	if [[ "${ACL_DUMP_FOLDER_BASE}" != /* ]]; then
		echo "[! $(date +'%F %T')] The ACL dump base folder '${ACL_DUMP_FOLDER_BASE}' must be an absolute path";
		_acl_error=1;
	elif [[ "${ACL_DUMP_FOLDER_BASE}" =~ (^|/)\.\.?(/|$) ]]; then
		echo "[! $(date +'%F %T')] The ACL dump base folder '${ACL_DUMP_FOLDER_BASE}' must not contain '.' or '..'";
		_acl_error=1;
	else
		# block root, top level system folders and virtual file systems (Linux + macOS)
		case "${ACL_DUMP_FOLDER_BASE%/}" in
			""|/bin|/boot|/dev|/etc|/lib|/lib32|/lib64|/libx32|/opt|/proc|/root|/run|/sbin|/srv|/sys|/usr|/var|\
			/dev/*|/proc/*|/sys/*|/run/*|\
			/Applications|/Library|/System|/System/*|/Users|/Volumes|/cores|/private|/private/etc|/private/var)
				echo "[! $(date +'%F %T')] The ACL dump base folder '${ACL_DUMP_FOLDER_BASE}' is not allowed";
				_acl_error=1;
				;;
		esac;
	fi;
	if [ ${_acl_error} -eq 0 ]; then
		if [ -e "${ACL_DUMP_FOLDER%/}" ] || [ -h "${ACL_DUMP_FOLDER%/}" ]; then
			# sub folder exists (e.g. from a previous run): must be a real folder, no symlink
			_acl_check="${ACL_DUMP_FOLDER%/}";
			if [ -h "${_acl_check}" ] || [ ! -d "${_acl_check}" ]; then
				echo "[! $(date +'%F %T')] The ACL dump folder '${ACL_DUMP_FOLDER}' exists but is not a folder or is a symbolic link";
				_acl_error=1;
			fi;
		else
			# does not exist: walk up to the first existing parent
			# dirname of "/" is "/", so this always ends
			_acl_check=$(dirname "${ACL_DUMP_FOLDER%/}");
			while [ ! -e "${_acl_check}" ]; do
				_acl_check=$(dirname "${_acl_check}");
			done;
			if [ ! -d "${_acl_check}" ]; then
				echo "[! $(date +'%F %T')] The ACL dump base folder path '${_acl_check}' is not a folder";
				_acl_error=1;
			fi;
		fi;
	fi;
	# must be a folder we can write to (create files/folders) and enter
	if [ ${_acl_error} -eq 0 ] && { [ ! -w "${_acl_check}" ] || [ ! -x "${_acl_check}" ]; }; then
		echo "[! $(date +'%F %T')] The ACL dump folder '${ACL_DUMP_FOLDER}' is not writable (checked: '${_acl_check}')";
		_acl_error=1;
	fi;
	if [ ${_acl_error} -eq 1 ]; then
		. "${DIR}/borg.backup.functions.close.sh" 1;
		error=1;
	fi;
fi;
if [ "$error" -eq 1 ]; then
	exit 1;
fi;

# FUNCTIONS: ACL dump

# macOS ACL dump in a getfacl like format, recursive like getfacl -R
# only files that have an ACL are written, inherited entries are skipped
# as they come back from the parent folder
# output per file:
#   # file: /absolute/path
#   user:clemens allow read,write
#   <empty line>
# restore per file: printf '%s\n' "<acl lines>" | chmod -E "<file>"
# usage: acl_dump_darwin <path>... >> dump
acl_dump_darwin() {
	local f acl;
	# -H: follow symlinks given as argument, but not inside (same as getfacl -R)
	find -H "$@" -print0 | while IFS= read -r -d '' f; do
		# skip the long listing line, drop inherited entries, strip "N: " prefix
		acl=$(/bin/ls -lde "${f}" 2>/dev/null | tail -n +2 | grep -v '^ *[0-9][0-9]*: [^ ]* inherited ' | sed -E 's/^ *[0-9]+: //');
		if [ -n "${acl}" ]; then
			printf '# file: %s\n%s\n\n' "${f}" "${acl}";
		fi;
	done;
}

# short hash for the ACL dump file name, sha1sum (Linux) or shasum (macOS)
# usage: acl_hash <string>
acl_hash() {
	if [ -n "$(command -v sha1sum)" ]; then
		printf '%s' "$1" | sha1sum | cut -c1-8;
	elif [ -n "$(command -v shasum)" ]; then
		printf '%s' "$1" | shasum | cut -c1-8;
	else
		printf '%s' "$1" | cksum | cut -d ' ' -f 1;
	fi;
}

printf "${PRINTF_SUB_BLOCK}" "INCLUDE" "$(date +'%F %T')" "${MODULE}";
# folders to backup
FOLDERS=();
# this if for debug output with quoted folders
FOLDERS_Q=();
# include list
while read -r include_folder; do
	# strip any leading spaces from that folder
	include_folder=$(echo "${include_folder}" | sed -e 's/^[ \t]*//');
	# check that those folders exist, warn on error,
	# but do not exit unless there are no valid folders at all
	# skip folders that are with # in front (comment)
	if [[ "${include_folder}" =~ ${REGEX_COMMENT} ]]; then
		echo "# [C] Comment: '${include_folder}'";
	else
		# skip if it is empty
		if [ -n "${include_folder}" ]; then
			# if this is a glob, do a double check that the base folder actually exists (?)
			if [[ "${include_folder}" =~ $REGEX_GLOB ]]; then
				# if this is */ then allow it
				# remove last element beyond the last /
				# if there is no path, just allow it (general rule)
				_include_folder=${include_folder%/*};
				# if still a * inside -> add as is, else check for folder
				if [[ "${include_folder}" =~ $REGEX_GLOB ]]; then
					FOLDER_OK=1;
					echo "+ [I] Backup folder with folder path glob '${include_folder}'";
					# glob (*) would be escape so we replace it with a temp part and then reinsert it
					FOLDERS_Q+=($(printf "%q" "$(echo "${include_folder}" | sed 's/\*/_STARGLOB_/g')" | sed 's/_STARGLOB_/\*/g'));
					FOLDERS+=("${include_folder}");
				elif [ ! -d "${_include_folder}" ]; then
					echo "- [I] Backup folder with glob '${include_folder}' does not exist or is not accessable";
				else
					FOLDER_OK=1;
					echo "+ [I] Backup folder with glob '${include_folder}'";
					# we need glob fix
					FOLDERS_Q+=($(printf "%q" "$(echo "${include_folder}" | sed 's/\*/_STARGLOB_/g')" | sed 's/_STARGLOB_/\*/g'));
					FOLDERS+=("${include_folder}");
				fi;
			# normal folder
			elif [ ! -d "${include_folder}" ] && [ ! -e "${include_folder}" ]; then
				echo "- [I] Backup folder or file '${include_folder}' does not exist or is not accessable";
			else
				FOLDER_OK=1;
				# if it is a folder, remove the last / or the symlink check will not work
				if [ -d "${include_folder}" ]; then
					_include_folder=${include_folder%/*};
				else
					_include_folder=${include_folder};
				fi;
				# Warn if symlink & folder -> only smylink will be backed up
				if [ -h "${_include_folder}" ]; then
					echo "~ [I] Target '${include_folder}' is a symbolic link. No real data will be backed up";
				else
					echo "+ [I] Backup folder or file '${include_folder}'";
				fi;
				FOLDERS_Q+=($(printf "%q" "${include_folder}"));
				FOLDERS+=("${include_folder}");
			fi;
		fi;
	fi;
done<"${BASE_FOLDER}${INCLUDE_FILE}";

# exclude list, only if file exists and is larger than zero
if [ -s "${BASE_FOLDER}${EXCLUDE_FILE}" ]; then
	printf "${PRINTF_SUB_BLOCK}" "EXCLUDE" "$(date +'%F %T')" "${MODULE}";
	# check that the folders in that exclude file are actually valid,
	# remove non valid ones and warn
	#TMP_EXCLUDE_FILE=$(mktemp --tmpdir ${EXCLUDE_FILE}.XXXXXXXX); # non mac
	TMP_EXCLUDE_FILE=$(mktemp "${TEMPDIR}${EXCLUDE_FILE}".XXXXXXXX);
	while read -r exclude_folder; do
		# strip any leading spaces from that folder
		exclude_folder=$(echo "${exclude_folder}" | sed -e 's/^[ \t]*//');
		# folder or any type of file is ok
		# because of glob files etc, exclude only comments (# start)
		if [[ "${exclude_folder}" =~ ${REGEX_COMMENT} ]]; then
			echo "# [C] Comment: '${exclude_folder}'";
		else
			# skip if it is empty
			if [ -n "${exclude_folder}" ]; then
				# if it DOES NOT start with a / we assume free folder and add as is
				if [[ "${exclude_folder}" != /* ]]; then
					echo "${exclude_folder}" >> "${TMP_EXCLUDE_FILE}";
					echo "+ [E] General exclude: '${exclude_folder}'";
				# if this is a glob, do a double check that the base folder actually exists (?)
				elif [[ "${exclude_folder}" =~ $REGEX_GLOB ]]; then
					# remove last element beyond the last /
					# if there is no path, just allow it (general rule)
					_exclude_folder=${exclude_folder%/*};
					if [ ! -d "${_exclude_folder}" ]; then
						echo "- [E] Exclude folder with glob '${exclude_folder}' does not exist or is not accessable";
					else
						echo "${exclude_folder}" >> "${TMP_EXCLUDE_FILE}";
						echo "+ [E] Exclude folder with glob '${exclude_folder}'";
					fi;
				# do a warning for a possible invalid folder
				# but we do not a exclude if the data does not exist
				elif [ ! -d "${exclude_folder}" ] && [ ! -e "${exclude_folder}" ]; then
					echo "- [E] Exclude folder or file '${exclude_folder}' does not exist or is not accessable";
				else
					echo "${exclude_folder}" >> "${TMP_EXCLUDE_FILE}";
					# if it is a folder, remove the last / or the symlink check will not work
					if [ -d "${exclude_folder}" ]; then
						_exclude_folder=${exclude_folder%/*};
					else
						_exclude_folder=${exclude_folder};
					fi;
					# warn if target is symlink folder
					if [ -h "${_exclude_folder}" ]; then
						echo "~ [I] Target '${exclude_folder}' is a symbolic link. No real data will be excluded from backup";
					else
						echo "+ [E] Exclude folder or file '${exclude_folder}'";
					fi;
				fi;
			fi;
		fi;
	done<"${BASE_FOLDER}${EXCLUDE_FILE}";
	# avoid blank file add by checking if the tmp file has a size >0
	if [ -s "${TMP_EXCLUDE_FILE}" ]; then
		OPT_EXCLUDE="--exclude-from=${TMP_EXCLUDE_FILE}";
	fi;
fi;

# set a special file prefix
BACKUP_SET_PREFIX="${MODULE},";
# add the repository set before we add the folders
# base command
COMMAND="${BORG_COMMAND} create -v ${OPT_LIST} ${OPT_PROGRESS} ${OPT_COMPRESSION} -s ${OPT_REMOTE} ${OPT_EXCLUDE} ";
# add repoistory, after that the folders will be added on call
COMMAND=${COMMAND}${REPOSITORY}::${ONE_TIME_TAG}${BACKUP_SET_PREFIX}${BACKUP_SET};
# if info print info and then abort run
. "${DIR}/borg.backup.functions.info.sh";

if [ $FOLDER_OK -eq 1 ]; then
	# ADD ACL file dump
	if [ ${DO_ACL_BACKUP} -eq 1 ]; then
		printf "${PRINTF_SUB_BLOCK}" "ACL DUMP" "$(date +'%F %T')" "${MODULE}";
		# create the base folder if not existing
		if [ ${DRYRUN} -eq 0 ]; then
			# clean up folder if existing, we want to start from scratch
			if [ -d "${ACL_DUMP_FOLDER}" ]; then
				rm -rf "${ACL_DUMP_FOLDER}";
			fi;
			mkdir -p "${ACL_DUMP_FOLDER}";
		fi;
		# restore original IFS so we can do he command print
		IFS=${_IFS};
		# loop over folders and collect ACL information
		if [ "${ACL_DUMP_TOOL}" = "darwin" ]; then
			GETACL_COMMAND_BASE=("acl_dump_darwin");
		else
			# remove "--skip-base", so we get all the settings
			GETACL_COMMAND_BASE=("getfacl" "-R" "-p" "--");
		fi;
		for folder in "${FOLDERS[@]}"; do
			# start with an empty dump file
			# dump file inside the module ACL folder
			# build a safe, unique file name for this include entry
			_acl_name="${folder#/}";                         # strip leading /
			_acl_name="${_acl_name%/}";                      # strip trailing /
			_acl_name="${_acl_name//\*/STAR}";               # keep the glob visible
			_acl_name="${_acl_name//[^[:alnum:]._-]/_}";     # / space ? [ ] etc -> _
			_acl_name="${_acl_name:0:150}";                  # stay below 255 bytes
			_acl_hash=$(acl_hash "${folder}");
			ACL_DUMP_FILE="${ACL_DUMP_FOLDER}${_acl_name:-root}.${_acl_hash}.acl.dump";
			# expand globs into real paths: IFS='' = no word splitting (spaces stay),
			# nullglob = a glob without match gives an empty list instead of the literal pattern
			IFS='';
			shopt -s nullglob;
			# shellcheck disable=SC2206
			_acl_paths=( ${folder} );
			shopt -u nullglob;
			IFS=${_IFS};
			if [ ${#_acl_paths[@]} -eq 0 ]; then
				echo "[!] No files found for ACL dump of '${folder}', skipped";
				continue;
			fi;
			GETACL_COMMAND=("${GETACL_COMMAND_BASE[@]}" "${_acl_paths[@]}")
			if [ ${DEBUG} -eq 1 ]; then
				printf '%q ' "${GETACL_COMMAND[@]}";
				echo ">> \"${ACL_DUMP_FILE}\" 2>/dev/null";
			fi;
			if [ ${DRYRUN} -eq 1 ]; then
				echo "[DRYRUN] Would get ACL for folder '${folder}'";
			else
				# start with an empty dump file
				: > "${ACL_DUMP_FILE}";
				echo "[#] Getting ACL for folder '${folder}' into '${ACL_DUMP_FILE}'";
				"${GETACL_COMMAND[@]}" >> "${ACL_DUMP_FILE}" 2>/dev/null || echo "[!] Failed to get ACL for folder '${folder}'";
			fi;
		done;
		# set IFS type for file
		IFS="#";
		FOLDERS+=("${ACL_DUMP_FOLDER}");
	fi;
	# main backup
	printf "${PRINTF_SUB_BLOCK}" "BACKUP" "$(date +'%F %T')" "${MODULE}";
	# show command
	if [ ${DEBUG} -eq 1 ]; then
		# strip all spaces in the options down to one
		( IFS=' '; echo "${COMMAND//+( )/ } ${FOLDERS_Q[*]}" );
	fi;
	# execute backup command
	if [ ${DRYRUN} -eq 0 ]; then
		# need to redirect std error to std out so all data is printed to the correct pipe
		# for the IFS="#" to work we need to replace options spaces with exactly ONE #
		echo "[#] Executing backup command: ${COMMAND}";
		# unquoted on purpose: IFS="#" splitting + glob expansion of include folders
		# shellcheck disable=SC2068,SC2086
		${COMMAND//+( )/#} ${FOLDERS[@]} 2>&1 || echo "[!] Borg backup aborted.";
	fi;
	# remove the temporary exclude file if it exists
	if [ -f "${TMP_EXCLUDE_FILE}" ]; then
		rm -f "${TMP_EXCLUDE_FILE}";
	fi;
	if [ ${DO_ACL_BACKUP} -eq 1 ] && [ -d "${ACL_DUMP_FOLDER}" ]; then
		rm -rf "${ACL_DUMP_FOLDER}";
	fi;
else
	echo "[! $(date +'%F %T')] No folders where set for the backup";
	. "${DIR}/borg.backup.functions.close.sh" 1;
	exit 1;
fi;

# clean up, always verbose, but only if we do not run one time tag
if [ -z "${ONE_TIME_TAG}" ]; then
	printf "${PRINTF_SUB_BLOCK}" "PRUNE" "$(date +'%F %T')" "${MODULE}";
	# build command
	COMMAND="${BORG_COMMAND} prune ${OPT_REMOTE} -v --list ${OPT_PROGRESS} ${DRY_RUN_STATS} -P ${BACKUP_SET_PREFIX} ${KEEP_OPTIONS[*]} ${REPOSITORY}";
	echo "Prune repository with keep${KEEP_INFO:1}";
	if [ ${DEBUG} -eq 1 ]; then
		_COMMAND="${COMMAND//#/ }";
		echo "${_COMMAND//+( )/ }";
	fi;
	# for the IFS="#" to work we need to replace options spaces with exactly ONE #
	${COMMAND//+( )/#} 2>&1 || echo "[!] Borg prune aborted";
	# if this is borg version >1.2 we need to run compact after prune
	. "${DIR}/borg.backup.functions.compact.sh" "auto";
	# check in auto mode
	. "${DIR}/borg.backup.functions.check.sh" "auto";
else
	echo "[#] No prune with tagged backup";
fi;

. "${DIR}/borg.backup.functions.close.sh";

# __END__
