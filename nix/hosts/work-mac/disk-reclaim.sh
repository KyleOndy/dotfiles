#!/usr/bin/env bash
set -euo pipefail

# Usage: disk-reclaim [report|quick|sessions]
#   report    (default) sizes of the places this mac fills up. Changes nothing.
#   quick     drops what a rebuild or re-download restores, then prints the gain.
#   sessions  which alamode sessions hold nothing of their own. Changes nothing.
# What needs judgment (worktrees, ticket clones, alamode sessions, VMs) is the
# disk-reclaim skill's job, not this script's.

readonly DATA_VOLUME=/System/Volumes/Data
TMP=$(getconf DARWIN_USER_TEMP_DIR)
readonly TMP="${TMP%/}"
readonly ALAMODE_STATE="${HOME}/.local/state/alamode"
readonly ALAMODE_ROOTS="${ALAMODE_STATE}/gcroots"
# Holds ~/work's history from before the 2026-10-27 rewrite.
readonly WORK_PREREWRITE="${HOME}/.local/state/work-prerewrite-2026-10-27.git"
readonly HM_CURRENT="${HOME}/.local/state/home-manager/gcroots/current-home"
readonly ENVTEST_BIN='/bin/k8s/[^/]+/(etcd|kube-apiserver)$'

free_kib() { df -k "$DATA_VOLUME" | awk 'NR==2 {print $4}'; }

# Prints "<GiB> <path>" largest first. du counts an APFS clone in full each
# time, so a worktree or VM cloned from another reads larger than it frees.
sizes() {
	{ du -xsk "$@" 2>/dev/null || true; } | sort -rn |
		awk '{k=$1; $1=""; printf "%7.1fG %s\n", k/1048576, substr($0,2)}' |
		sed "s#${HOME}#~#"
}

# Envtest servers whose test process is gone: launchd (pid 1) adopted them.
orphan_envtest_pids() {
	ps -Ao pid=,ppid=,command= | awk -v re="$ENVTEST_BIN" '$2==1 && $3 ~ re {print $1}'
}

# alamode pins each deployment's store paths and leaves older ones for a
# human to prune (pin_store_roots in nix/pkgs/alamode-runtime/session.py).
# Stale means outside the current system and home closures.
stale_alamode_roots() {
	[[ -d $ALAMODE_ROOTS ]] || return 0
	local current
	current=$(mktemp)
	{
		nix-store -qR /run/current-system
		nix-store -qR "$HM_CURRENT"
	} | sort -u >"$current"
	local link
	for link in "$ALAMODE_ROOTS"/*; do
		[[ -L $link ]] || continue
		grep -qxF "$(readlink "$link")" "$current" || echo "$link"
	done
	rm -f "$current"
}

# alamode holds a session's launch.lock for as long as the session runs.
session_running() { [[ -e $1/launch.lock ]] && ! flock -n "$1/launch.lock" true; }

any_session_running() {
	local record
	for record in "$ALAMODE_STATE"/records/*; do
		if session_running "$record"; then return 0; fi
	done
	return 1
}

# Every commit a session's storage names: branches, tags, stashes and HEADs.
# Read as text, see session_verdict. The session may replace any of these
# files with a symlink, so only regular files count.
session_tips() {
	local common=$1
	{
		find "$common/refs" "$common/packed-refs" "$common/HEAD" -type f -exec cat {} +
		find "$common/worktrees" -type f -name HEAD -not -path '*/logs/*' -exec cat {} +
		find "$common/logs/refs/stash" -type f -exec awk '{print $2}' {} +
	} 2>/dev/null | sed -nE 's/^([0-9a-f]{40})( .*)?$/\1/p' | sort -u
}

# True when a branch, remote-tracking branch or tag of repo reaches the
# commit. refs/alamode/peek does not count, quitting the session deletes it.
reaches() {
	[[ -n $(git -C "$1" for-each-ref --count=1 --contains "$2" refs/heads refs/remotes refs/tags 2>/dev/null) ]]
}

# Prints "clear" or "keep: <reason>". The session's agent can write its git
# config, and git opened there would run its hooks, filters and fsmonitor as
# the user. So refs are read as text, and objects and files only through a
# scratch repository that has none of that config.
session_verdict() {
	local ws=$1 record="${ALAMODE_STATE}/records/${1##*/}"
	local manifest="${record}/manifest.json" source snapshot common git_dir
	local -a tips
	if [[ ! -f $manifest || -L $ws/worktree ]]; then
		echo "keep: no manifest, or its worktree is a symlink"
		return
	fi
	if session_running "$record"; then
		echo "keep: running"
		return
	fi
	if [[ $(jq -r '.coordinator.role // ""' "$manifest") == child ]]; then
		echo "keep: coordinator child, its source is no checkout of yours"
		return
	fi
	source=$(jq -r '.workspace.source // ""' "$manifest")
	snapshot=$(jq -r '.workspace.snapshot_commit // ""' "$manifest")
	common=$(jq -r '.workspace.common_dir // ""' "$manifest")
	git_dir=$(jq -r '.workspace.git_dir // ""' "$manifest")
	if [[ -z $source || ! -d $source ]]; then
		echo "keep: no source checkout to hold its commits"
		return
	fi
	if [[ $common != "$ws"/* || $git_dir != "$ws"/* || -e $common/reftable ]]; then
		echo "keep: storage layout not recognized"
		return
	fi

	mapfile -t tips < <(session_tips "$common")
	local tip
	for tip in "${tips[@]}"; do
		# The launch snapshot, which is the checkout's files at launch.
		[[ $tip != "$snapshot" ]] || continue
		reaches "$source" "$tip" || { [[ -d $WORK_PREREWRITE ]] && reaches "$WORK_PREREWRITE" "$tip"; } || {
			echo "keep: ${tip:0:12} is on no branch or tag of ${source}"
			return
		}
	done

	local head="" scratch dirty
	if [[ -f $git_dir/HEAD && ! -L $git_dir/HEAD ]]; then head=$(head -n 1 "$git_dir/HEAD"); fi
	if [[ $head =~ ^ref:\ (refs/[A-Za-z0-9._/-]+)$ && $head != *..* ]]; then
		local ref=${BASH_REMATCH[1]}
		if [[ -f $common/$ref && ! -L $common/$ref ]]; then
			head=$(head -n 1 "$common/$ref")
		else
			head=$(sed -nE "s#^([0-9a-f]{40}) ${ref}\$#\1#p" "$common/packed-refs" 2>/dev/null)
		fi
	fi
	if [[ ! $head =~ ^[0-9a-f]{40}$ ]]; then
		echo "keep: no commit at HEAD"
		return
	fi
	scratch=$(mktemp -d)
	if dirty=$(
		export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
		export GIT_ALTERNATE_OBJECT_DIRECTORIES="$common/objects"
		git init -q "$scratch" &&
			git --git-dir="$scratch/.git" update-ref --no-deref HEAD "$head" &&
			git --git-dir="$scratch/.git" read-tree HEAD &&
			git --git-dir="$scratch/.git" --work-tree="$ws/worktree" \
				status --porcelain --untracked-files=all --ignore-submodules=all 2>/dev/null |
			# A missing file is either protected and never copied in, or
			# deleted, and its content is in HEAD.
			sed '/^ D /d'
	) && [[ -z $dirty ]]; then
		echo clear
	else
		echo "keep: files differ from its HEAD, or cannot be compared"
	fi
	rm -rf "$scratch"
}

sessions() {
	local ws
	for ws in "$ALAMODE_STATE"/workspaces/*; do
		if [[ -d $ws && ! -L $ws ]]; then
			printf '%s\t%s\t%s\n' "${ws##*/}" "$(du -xsh "$ws" 2>/dev/null | cut -f1)" "$(session_verdict "$ws")"
		fi
	done
}

# Worktree directories whose gitdir is missing. A .direnv inside one roots
# store paths, and without the gitdir git cannot show its uncommitted work.
orphan_worktrees() {
	local gitfile gitdir
	while IFS= read -r gitfile; do
		gitdir=$(sed -n 's/^gitdir: //p' "$gitfile")
		[[ $gitdir == /* ]] || gitdir="$(dirname "$gitfile")/${gitdir}"
		if [[ ! -d $gitdir ]]; then dirname "$gitfile"; fi
	done < <(find "${HOME}/src" -mindepth 3 -maxdepth 5 -name .git -type f 2>/dev/null)
}

# Worktrees whose upstream branch was deleted, usually a merged PR. As of the
# last fetch.
gone_worktrees() {
	local bare wt branch
	for bare in "${HOME}"/src/*/*/.bare; do
		[[ -d $bare ]] || continue
		git -C "$bare" worktree list --porcelain |
			awk '/^worktree /{w=substr($0,10)} /^branch /{print w"\t"substr($0,8)}' |
			while IFS=$'\t' read -r wt branch; do
				if [[ $(git -C "$bare" for-each-ref --format='%(upstream:track)' "$branch") == "[gone]" ]]; then
					echo "${wt/#${HOME}/\~}"
				fi
			done
	done
}

report() {
	echo "== free"
	df -h "$DATA_VOLUME" | awk 'NR==2 {print $4" free of "$2}'
	diskutil info /nix | awk -F': *' '/Volume Used Space/ {sub(/ \(.*/, "", $2); print "nix store: "$2}'

	echo "== hotspots"
	local -a paths=(
		"${HOME}"/.local/share/alamode-builder/tart/vms/*
		"${HOME}/.local/share/alamode-builder/tart/cache"
		"${HOME}/.local/state/alamode/workspaces"
		"${HOME}/.local/state/alamode/records"
		"${HOME}"/.lima/forge*
		"${HOME}/.colima"
		"${HOME}"/src/*/*
		"${HOME}/Library/Caches/go-build"
		"${HOME}/go/pkg/mod"
		"${HOME}/.pulumi/plugins"
		"${HOME}/.cache/uv"
		"${HOME}/.cache/huggingface"
		"${HOME}/.kube/cache"
		"${HOME}/.claude/projects"
		"$TMP"
	)
	sizes "${paths[@]}" | awk '$1+0 >= 0.5'

	echo "== ticket clones (~/work/tickets/*/repos, gitignored)"
	sizes "${HOME}"/work/tickets/*/repos | awk 'NR <= 10'

	echo "== counts"
	echo "orphaned envtest processes: $(orphan_envtest_pids | wc -l | tr -d ' ')"
	echo "envtest temp dirs: $(find "$TMP" -maxdepth 1 -name 'k8s_test_framework_*' | wc -l | tr -d ' ')"
	echo "stale alamode gcroots: $(stale_alamode_roots | wc -l | tr -d ' ')"
	echo "nix system generations: $(find /nix/var/nix/profiles -maxdepth 1 -name 'system-*-link' | wc -l | tr -d ' ')"

	echo "== orphaned worktree dirs"
	orphan_worktrees | sed "s#${HOME}#~#"
	echo "== worktrees with a deleted upstream branch"
	gone_worktrees
}

quick() {
	local before
	before=$(free_kib)

	# Each step runs on its own, so one that fails leaves the rest to free disk.
	if command -v go >/dev/null; then go clean -cache || echo "go clean failed" >&2; fi
	if command -v golangci-lint >/dev/null; then golangci-lint cache clean || echo "golangci-lint cache clean failed" >&2; fi
	# A running uv holds the cache lock. 10 s, uv waits 5 min by default.
	if command -v uv >/dev/null; then UV_LOCK_TIMEOUT=10 uv cache prune --quiet || echo "uv cache prune failed" >&2; fi
	# Base images colima downloaded to create its VM.
	rm -rf "${HOME}/Library/Caches/colima" || echo "colima cache removal failed" >&2

	local -a pids
	mapfile -t pids < <(orphan_envtest_pids)
	if ((${#pids[@]})); then
		kill "${pids[@]}" 2>/dev/null || true
		sleep 5
		# A kube-apiserver whose etcd is gone can hang in shutdown on SIGTERM.
		mapfile -t pids < <(orphan_envtest_pids)
		if ((${#pids[@]})); then kill -9 "${pids[@]}" 2>/dev/null || true; fi
	fi
	# A dir named in a live process's arguments belongs to a running test, and
	# a starting test makes its dir before any process names it. Matched with
	# [[ ]] because grep's here-string needs a temp file, which a full disk
	# refuses, and a failed match would read as dead.
	local live dir
	live=$(ps -Ao command=)
	while IFS= read -r -d "" dir; do
		[[ $live == *"$dir"* ]] || rm -rf "$dir" || echo "could not remove ${dir}" >&2
	done < <(find "$TMP" -maxdepth 1 -type d -name 'k8s_test_framework_*' -mmin +60 -print0)

	local -a stale
	mapfile -t stale < <(stale_alamode_roots)
	local link busy=0
	# A running session pins more store paths than its processes name.
	if any_session_running; then busy=1; fi
	for link in "${stale[@]}"; do
		if [[ $live == *"$(readlink "$link")"* ]]; then
			busy=1
			break
		fi
	done
	if ((busy)); then
		echo "kept stale alamode gcroots: a session or process may use one"
	elif ((${#stale[@]})); then
		rm -f "${stale[@]}"
		echo "removed ${#stale[@]} stale alamode gcroots"
	fi
	nix-collect-garbage 2>&1 | tail -2 || echo "nix-collect-garbage failed"

	local after
	after=$(free_kib)
	awk -v a="$after" -v b="$before" 'BEGIN {printf "freed %.1fG, %.1fG free\n", (a-b)/1048576, a/1048576}'
}

case "${1:-report}" in
report) report ;;
quick) quick ;;
sessions) sessions ;;
*)
	echo "usage: disk-reclaim [report|quick|sessions]" >&2
	exit 2
	;;
esac
