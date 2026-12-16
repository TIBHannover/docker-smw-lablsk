#!/usr/bin/env bash
# Shows which pinned dependencies have a newer upstream version, like "npm outdated".
#
# The source of truth is the repository itself: context/Dockerfile (install
# helpers, FROM) and docker-compose.yml (image:). No registry is consulted.
#
# Usage: dev-helpers/outdated.sh [--all] [--upstream] [--json] [--jobs N] [--no-compat]
#   --all        also list dependencies that are up to date
#   --upstream   show the newest upstream version, even if it needs a newer
#                MediaWiki (default: only what can be installed on this line)
#   --json       machine-readable output instead of the table
#   --jobs       parallel lookups (default 8)
#   --no-compat  skip the MediaWiki compatibility check (fewer API calls)
# Needs: bash, gh, jq, curl, GNU sort, and a GitHub token in GH_TOKEN
# (the Makefile target sets it).
# Exit codes: 0 = done, 2 = at least one lookup failed (see the ERROR rows).
#
# A pinned hash that is not on that branch (taken from another branch, e.g. master) is marked
# "pin not on branch, N only in the pin": "+N commits" then counts across two lines of history.
#
# "Latest" is the highest tag of the same notation (or the commits a pinned
# hash is behind its branch) that declares support for the MediaWiki of this
# image (requires.MediaWiki in extension.json / skin.json at that tag or
# commit). If the newest upstream version needs a newer MediaWiki, the newest
# one that still fits is shown; if there is none, the entry is left out and
# counted in the footer. With --upstream the table shows the newest upstream
# version and, below it, what it means for this MediaWiki. Dependencies whose
# compatibility cannot be judged (no declaration, not on GitHub) stay in the
# list. The check is what the project DECLARES: an API removed without a
# version bump is not detected.

set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
DOCKERFILE=$ROOT/context/Dockerfile
COMPOSE=$ROOT/docker-compose.yml

SHOW_ALL=0
UPSTREAM=0
JSON=0
JOBS=8
COMPAT=1
while [ $# -gt 0 ]; do
	case $1 in
		--all) SHOW_ALL=1 ;;
		--upstream) UPSTREAM=1 ;;
		--json) JSON=1 ;;
		--jobs) JOBS=${2:?--jobs needs a number}; shift ;;
		--no-compat) COMPAT=0 ;;
		-h | --help) sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
		*) echo "unknown option: $1" >&2; exit 1 ;;
	esac
	shift
done

# ---- preflight: fail early, before any long run ----
for tool in gh jq curl sort xargs; do
	command -v "$tool" > /dev/null || { echo "missing tool: $tool" >&2; exit 1; }
done
[ -f "$DOCKERFILE" ] || { echo "not found: $DOCKERFILE" >&2; exit 1; }
[ -n "${GH_TOKEN:-}" ] || { echo "GH_TOKEN is not set (use 'make outdated')" >&2; exit 1; }
export GH_TOKEN
gh api rate_limit --jq '.resources.core.remaining' > /dev/null 2>&1 \
	|| { echo "GitHub API rejects the token in GH_TOKEN" >&2; exit 1; }

ARG_VALUE() { sed -nE "s/^ARG $1=(.*)$/\1/p" "$DOCKERFILE" | head -n1; }
# The MediaWiki of the image: the repositories name it differently
MW_CORE=""
for arg in MEDIAWIKI_CORE_VERSION MEDIAWIKI_VERSION OPENRESEARCH_STACK_VERSION OPENRESEARCH_STACK; do
	MW_CORE=$(ARG_VALUE "$arg")
	[ -n "$MW_CORE" ] && break
done
MW_MINOR=$(printf '%s' "$MW_CORE" | sed -nE 's/^1\.([0-9]+)\..*/\1/p')
[ -n "$MW_MINOR" ] || { echo "cannot read the MediaWiki version (ARG ..._VERSION) from the Dockerfile" >&2; exit 1; }
WMF_BRANCH=REL1_$MW_MINOR
MW_VER=$(printf '%s' "$MW_CORE" | sed -E 's/^([0-9]+\.[0-9]+\.[0-9]+).*/\1/')

# Images whose tags are bound to a line: only the first N numeric components may
# differ from the current tag (mediawiki-core 1.43.x must not offer 1.47.x; mysql 8.4 is the LTS line and must not
# offer the 9.x or 26.x tags).
declare -A LINE_PIN=(
	[ghcr.io/gesinn-it/mediawiki-core]=2
	[gesinn/mediawiki]=2
	[mysql]=2
)

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# ---- parse: one item per line, fields separated by TAB ----
# type  name  current  source
ITEMS=$TMP/items.tsv
: > "$ITEMS"

active_lines() { grep -vE '^[[:space:]]*#' "$1"; }

# install helpers: <helper>.sh args... (commented-out lines are dropped first)
HELPERS='get-github-extension|get-private-github-extension|get-gitlab-extension|get-extension|composer-require'
active_lines "$DOCKERFILE" \
	| grep -E "(^|[[:space:]])($HELPERS)\.sh[[:space:]]" \
	| while IFS= read -r line; do
		helper=$(printf '%s' "$line" | sed -nE "s/.*(^|[[:space:]])($HELPERS)\.sh[[:space:]].*/\2/p")
		args=$(printf '%s' "$line" \
			| sed -E "s/.*(^|[[:space:]])${helper}\.sh[[:space:]]+//; s/[[:space:]]*(&&.*|\\\\)?[[:space:]]*\$//")
		# xargs splits like a shell, so 'dev-master#x as 1.0' stays one argument
		mapfile -t a < <(printf '%s\n' "$args" | xargs -n1 printf '%s\n')
		case $helper in
			get-github-extension)
				printf 'github\t%s\t%s\t%s\n' "${a[0]}" "${a[1]:-}" "${a[2]:-wikimedia/mediawiki-extensions-${a[0]}}" ;;
			get-private-github-extension)
				printf 'github\t%s\t%s\t%s\n' "${a[0]}" "${a[1]:-}" "${a[2]:-gesinn-it/${a[0]}}" ;;
			get-gitlab-extension) printf 'gitlab\t%s\t%s\t%s\n' "${a[0]}" "${a[1]:-}" "${a[2]:-}" ;;
			get-extension) printf 'url\t%s\t-\t%s\n' "${a[0]}" "${a[1]:-}" ;;
			composer-require) printf 'composer\t%s\t%s\t%s\n' "${a[0]}" "${a[1]:-}" "packagist" ;;
		esac
	done >> "$ITEMS"

# images: FROM lines of the Dockerfile (ARG defaults resolved) and compose services
resolve_args() {
	local s=$1 name val
	while [[ $s =~ \$\{([A-Za-z_]+)\} ]]; do
		name=${BASH_REMATCH[1]}
		val=$(ARG_VALUE "$name")
		s=${s//\$\{$name\}/$val}
	done
	printf '%s' "$s"
}

add_image() { # file-label image-ref
	local ref=$2 name tag
	ref=${ref%%[[:space:]]*}
	case $ref in
		'' | '*'* | *scratch*) return ;;
	esac
	if [[ $ref == *\$\{* && $1 == compose ]]; then
		# ${VAR:-default}: judge the default, keep the variable visible
		ref=$(printf '%s' "$ref" | sed -E 's/\$\{[A-Za-z_]+:-([^}]*)\}/\1/')
		[[ $ref == *\$\{* ]] && { printf 'image\t%s\t%s\t%s\n' "$ref" '?' "$1 (variable)" >> "$ITEMS"; return; }
	fi
	name=${ref%:*}
	tag=${ref##*:}
	[ "$name" = "$ref" ] && tag=latest
	printf 'image\t%s\t%s\t%s\n' "$name" "$tag" "$1" >> "$ITEMS"
}

while IFS= read -r line; do
	ref=$(printf '%s' "$line" | sed -E 's/^FROM[[:space:]]+(--[^[:space:]]+[[:space:]]+)*//')
	add_image Dockerfile "$(resolve_args "$ref")"
done < <(active_lines "$DOCKERFILE" | grep -E '^FROM[[:space:]]')

if [ -f "$COMPOSE" ]; then
	while IFS= read -r line; do
		ref=$(printf '%s' "$line" \
			| sed -E 's/^[[:space:]]*(-[[:space:]]+)?(image:[[:space:]]*)?//; s/^&[^[:space:]]+[[:space:]]+//' \
			| tr -d "\"'")
		# the wiki image built from this repository has no upstream
		[[ $ref == *semantic-core:test* || $ref == *WIKI_IMAGE* ]] && continue
		add_image compose "$ref"
	done < <(active_lines "$COMPOSE" | grep -E '^[[:space:]]*image:')
fi

COUNT=$(wc -l < "$ITEMS")
[ "$COUNT" -gt 0 ] || { echo "found nothing to check; parser broken?" >&2; exit 1; }

# ---- version helpers ----
norm() { printf '%s' "${1#v}"; }

# highest of the stdin lines; "-" sorts before the release (1.0.0-beta < 1.0.0)
highest() { sed 's/-/~/' | sort -V | tail -n1 | sed 's/~/-/'; }

# major / minor / patch / other, from two normalized versions
bump_kind() {
	local c=$1 l=$2 i
	local -a ca la
	IFS='.-' read -r -a ca <<< "$c"
	IFS='.-' read -r -a la <<< "$l"
	for i in 0 1 2; do
		[ "${ca[i]:-0}" = "${la[i]:-0}" ] && continue
		case $i in 0) echo major ;; 1) echo minor ;; 2) echo patch ;; esac
		return
	done
	echo other
}

# keep only candidates written like the current tag: same prefix and suffix, any
# number of dotted components (3.7 and 3.7.1 are alike). A pre-release current
# only sees its own kind of pre-release, a stable current sees no pre-releases.
# number of dots in the version part (a pre-release suffix is ignored)
dots() { norm "$1" | sed -E 's/-.*//' | tr -cd . | wc -c; }

shape_of() { printf '%s' "$1" | sed -E 's/[0-9]+(\.[0-9]+)*/V/'; }

filter_like() { # current [pin] [same-length] ; candidates on stdin
	local cur=$1 pin=${2:-0} same_len=${3:-0} shape n t first cur_first
	shape=$(shape_of "$cur")
	cur_first=$(norm "$cur" | sed -E 's/^([0-9]+).*/\1/')
	while IFS= read -r t; do
		[ "$(shape_of "$t")" = "$shape" ] || continue
		if [ "$same_len" -eq 1 ]; then
			# image tags: 24 stays among majors, 24.22.3 among full versions
			[ "$(dots "$t")" = "$(dots "$cur")" ] || continue
		fi
		# tags that carry a PHP version (1.43.12-php8.3-2026...) stay on the PHP of the current one
		if [[ $cur == *-php* ]]; then
			[ "$(printf '%s' "$t" | sed -nE 's/.*-(php[0-9.]+)-.*/\1/p')" = \
				"$(printf '%s' "$cur" | sed -nE 's/.*-(php[0-9.]+)-.*/\1/p')" ] || continue
		fi
		# calendar versions (2019.5.9) are not a successor of 5.9.4
		first=$(norm "$t" | sed -E 's/^([0-9]+).*/\1/')
		if [ "${first:-0}" -ge 1900 ] && [ "${cur_first:-0}" -lt 1900 ]; then continue; fi
		if [ "$pin" -gt 0 ]; then
			# same first $pin numeric components as the current tag
			n=$(norm "$cur" | cut -d. -f1-"$pin")
			[ "$(norm "$t" | cut -d. -f1-"$pin")" = "$n" ] || continue
		fi
		printf '%s\n' "$t"
	done
}

http() {
	curl --fail --silent --show-error --location --retry 3 --retry-all-errors \
		--connect-timeout 10 --max-time 60 "$@"
}

# ---- compatibility with the MediaWiki of this image ----
# jq has no semver: ">= 1.39", "^1.43", "~1.43.0", "1.43.*", "<1.44", ranges with
# spaces or commas, and "||" alternatives, evaluated against one version.
read -r -d '' JQ_SEMVER <<'JQEOF' || true
def nums: [scan("[0-9]+") | tonumber];
def pad: (. + [0, 0, 0]) | .[0:3];
def one($v; $t):
	($t | capture("^(?<op>>=|<=|>|<|==|=|\\^|~|!=)?(?<ver>.*)$")) as $m
	| ($m.ver | sub("^v"; "")) as $vs
	| if ($vs | test("[*x]")) then
		($vs | nums) as $p | ($v[0:($p | length)] == $p)
	  else
		($vs | nums) as $n | ($m.op // "=") as $op
		| if $op == ">=" then ($v | pad) >= ($n | pad)
		  elif $op == ">" then ($v | pad) > ($n | pad)
		  elif $op == "<=" then ($v | pad) <= ($n | pad)
		  elif $op == "<" then ($v | pad) < ($n | pad)
		  elif $op == "!=" then ($v | pad) != ($n | pad)
		  elif $op == "^" then (($v | pad) >= ($n | pad)) and (($v | pad) < [$n[0] + 1, 0, 0])
		  elif $op == "~" then
			(($v | pad) >= ($n | pad))
			and (($v | pad) < (if ($n | length) >= 3 then [$n[0], $n[1] + 1, 0] else [$n[0] + 1, 0, 0] end))
		  else ($v | pad) == ($n | pad)
		  end
	  end;
def satisfies($c; $mw):
	($mw | nums) as $v
	| $c | gsub("(?<o>[<>=!^~]+)\\s+"; "\(.o)") | split("||")
	| map(split("[ ,]+"; null) | map(select(length > 0)) | all(.[]; one($v; .)))
	| any;
JQEOF

# manifest_req repo ref: prints "REQ <constraint>", "NOREQ" or "NOFILE"
manifest_req() {
	local repo=$1 ref=$2 r f json c
	local -a refs
	if [[ $ref =~ ^[0-9a-f]{40}$ ]]; then refs=("$ref"); else refs=("$ref" "v$ref" "${ref#v}"); fi
	for r in "${refs[@]}"; do
		for f in extension.json skin.json; do
			json=$(gh api -H 'Accept: application/vnd.github.raw' \
				"repos/$repo/contents/$f?ref=$r" 2> /dev/null) || continue
			c=$(printf '%s' "$json" | jq -r '.requires.MediaWiki // empty' 2> /dev/null)
			if [ -n "$c" ]; then echo "REQ $c"; else echo NOREQ; fi
			return
		done
	done
	echo NOFILE
}

# mw_ok repo ref: return 0 = declares support, 1 = does not, 2 = unknown.
# REQ_TEXT carries the constraint (or the reason it is unknown).
mw_ok() {
	local r rc
	r=$(manifest_req "$1" "$2")
	case $r in
		NOFILE) REQ_TEXT="no extension.json"; return 2 ;;
		NOREQ) REQ_TEXT="no requires.MediaWiki"; return 2 ;;
	esac
	REQ_TEXT=${r#REQ }
	jq -e -n --arg c "$REQ_TEXT" --arg v "$MW_VER" "$JQ_SEMVER"' satisfies($c; $v)' > /dev/null 2>&1
	rc=$?
	[ "$rc" -le 1 ] && return "$rc"
	REQ_TEXT="$REQ_TEXT (cannot parse)"
	return 2
}

is_newer() { # a b: a is a strictly higher version than b
	[ "$(norm "$1")" != "$(norm "$2")" ] \
		&& [ "$(printf '%s\n%s\n' "$(norm "$2")" "$(norm "$1")" | highest)" = "$(norm "$1")" ]
}

# compat_tags repo current latest candidates: the newest tag that still fits
compat_tags() {
	local repo=$1 cur=$2 latest=$3 cands=$4 t n=0 rc latest_req
	mw_ok "$repo" "$latest"; rc=$?; latest_req=$REQ_TEXT
	case $rc in
		0) echo "ok"; return ;;
		2) echo "unknown ($latest_req)"; return ;;
	esac
	while IFS= read -r t; do
		[ -n "$t" ] || continue
		[ "$t" = "$latest" ] && continue
		is_newer "$t" "$cur" || continue
		n=$((n + 1))
		[ "$n" -le 15 ] || break
		mw_ok "$repo" "$t" && { echo "last ok: $t ($latest needs $latest_req)"; return; }
	done < <(printf '%s\n' "$cands" | sed 's/-/~/' | sort -rV | sed 's/~/-/')
	echo "no newer version fits ($latest needs $latest_req)"
}

# compat_hash repo branch: for a REL branch the answer is by definition; for a
# default branch, walk the changes of extension.json back to the last commit
# before the requirement rose above this MediaWiki.
compat_hash() {
	local repo=$1 branch=$2 rc head_req sha parent prev_parent="" commits
	[ "$branch" = "$WMF_BRANCH" ] && { echo "ok (branch $branch)"; return; }
	mw_ok "$repo" "$branch"; rc=$?; head_req=$REQ_TEXT
	case $rc in
		0) echo "ok (HEAD of $branch)"; return ;;
		2) echo "unknown ($head_req)"; return ;;
	esac
	commits=$(gh api "repos/$repo/commits?sha=$branch&path=extension.json&per_page=30" \
		--jq '.[] | [.sha, (.parents[0].sha // "")] | @tsv' 2>&1) \
		|| { echo "unknown (commit list failed)"; return; }
	while IFS=$'\t' read -r sha parent; do
		if mw_ok "$repo" "$sha"; then
			sha=${prev_parent:-$sha}
			echo "last ok: $sha (HEAD needs $head_req)"
			return
		fi
		prev_parent=$parent
	done <<< "$commits"
	echo "none in the last 30 changes (HEAD needs $head_req)"
}

# ---- lookups: print "latest<TAB>kind[<TAB>compat]" or "ERROR: ..." ----
lookup_github() { # current repo
	local cur=$1 repo=$2 tags latest branch cmp head label
	if [[ $cur =~ ^[0-9a-f]{40}$ ]]; then
		if [[ $repo == wikimedia/* ]] && gh api "repos/$repo/branches/$WMF_BRANCH" > /dev/null 2>&1; then
			branch=$WMF_BRANCH
		else
			branch=$(gh api "repos/$repo" --jq .default_branch 2>&1) || { echo "ERROR: $repo: $branch"; return; }
		fi
		cmp=$(gh api "repos/$repo/compare/$cur...$branch" --jq '[.status, .ahead_by, .behind_by] | @tsv' 2>&1) \
			|| { echo "ERROR: compare $repo: ${cmp//$'\n'/ }"; return; }
		IFS=$'\t' read -r status ahead behind <<< "$cmp"
		if [ "$status" = identical ] || { [ "$ahead" = 0 ] && [ "${behind:-0}" = 0 ]; }; then
			printf '%s\t%s\n' "-" current
		else
			# The pin is not an ancestor of the branch (status diverged or behind): it was taken from another branch,
			# so "+N commits" counts across two lines of history. Say so, and name the commits only the pin has.
			label=$branch
			[ "${behind:-0}" -gt 0 ] && label="$branch; pin not on branch, $behind only in the pin"
			# Latest is the full commit of the branch head, ready to paste into the Dockerfile
			head=$(gh api -H 'Accept: application/vnd.github.sha' "repos/$repo/commits/$branch" 2>&1) \
				|| { echo "ERROR: head of $repo $branch: ${head//$'\n'/ }"; return; }
			if [ "$COMPAT" -eq 1 ]; then
				printf '%s\t+%s commits (%s)\t%s\n' "$head" "$ahead" "$label" "$(compat_hash "$repo" "$branch")"
			else
				printf '%s\t+%s commits (%s)\n' "$head" "$ahead" "$label"
			fi
		fi
		return
	fi
	tags=$(gh api --paginate "repos/$repo/tags?per_page=100" --jq '.[].name' 2>&1) \
		|| { echo "ERROR: tags $repo: ${tags//$'\n'/ }"; return; }
	latest=$(printf '%s\n' "$tags" | filter_like "$cur" | highest)
	if [ -z "$latest" ]; then
		printf '%s\t%s\n' "-" "no tags like $cur"
		return
	fi
	with_compat "$(finish_version "$cur" "$latest")" "$repo" "$cur" "$latest" \
		"$(printf '%s\n' "$tags" | filter_like "$cur")"
}

# with_compat result repo current latest candidates: append the compat field to
# a "latest<TAB>kind" result when there is something newer to judge
with_compat() {
	if [ "$COMPAT" -eq 1 ] && [ "${1%%$'\t'*}" != "-" ]; then
		printf '%s\t%s\n' "$1" "$(compat_tags "$2" "$3" "$4" "$5")"
	else
		printf '%s\n' "$1"
	fi
}

lookup_composer() { # current package
	local cur=$1 pkg=$2 vers latest
	if [[ $cur == *' as '* || $cur == dev-* || $cur == *'#'* ]]; then
		printf '%s\t%s\n' "-" "pinned commit"
		return
	fi
	local js repo res
	js=$(http "https://repo.packagist.org/p2/$pkg.json" 2>&1) \
		|| { echo "ERROR: packagist $pkg: ${js//$'\n'/ }"; return; }
	vers=$(printf '%s' "$js" | jq -r --arg p "$pkg" '.packages[$p][].version' 2>&1) \
		|| { echo "ERROR: packagist $pkg: ${vers//$'\n'/ }"; return; }
	latest=$(printf '%s\n' "$vers" | filter_like "$cur" | highest)
	[ -n "$latest" ] || { printf '%s\t%s\n' "-" "no versions like $cur"; return; }
	res=$(finish_version "$cur" "$latest")
	repo=$(printf '%s' "$js" | jq -r --arg p "$pkg" '.packages[$p][0].source.url // empty' \
		| sed -E 's#\.git$##' | sed -nE 's#.*github\.com[:/]([^/]+/[^/]+)$#\1#p' | head -n1)
	if [ -z "$repo" ]; then
		[ "${res%%$'\t'*}" != "-" ] && [ "$COMPAT" -eq 1 ] && res+=$'\t'"unknown (source not on GitHub)"
		printf '%s\n' "$res"
		return
	fi
	with_compat "$res" "$repo" "$cur" "$latest" "$(printf '%s\n' "$vers" | filter_like "$cur")"
}

finish_version() { # current latest
	if [ "$(norm "$1")" = "$(norm "$2")" ]; then
		printf '%s\t%s\n' "-" current
	elif [ "$(printf '%s\n%s\n' "$(norm "$1")" "$(norm "$2")" | highest)" = "$(norm "$1")" ]; then
		printf '%s\t%s\n' "-" "current (newer than upstream list)"
	else
		printf '%s\t%s\n' "$2" "$(bump_kind "$(norm "$1")" "$(norm "$2")")"
	fi
}

lookup_image() { # name current
	local name=$1 cur=$2 path tags pin token latest
	case $cur in latest | '?') printf '%s\t%s\n' "-" "unpinned"; return ;; esac
	pin=${LINE_PIN[$name]:-0}
	case $name in
		ghcr.io/*)
			path=${name#ghcr.io/}
			token=$(printf '%s' "$GH_TOKEN" | base64 -w0)
			tags=$(http -H "Authorization: Bearer $token" "https://ghcr.io/v2/$path/tags/list?n=1000" \
				| jq -r '.tags[]' 2>&1) \
				|| { echo "ERROR: ghcr $path: ${tags//$'\n'/ }"; return; }
			;;
		*.*/*) printf '%s\t%s\n' "-" "registry not supported"; return ;;
		*)
			path=$name
			[[ $path == */* ]] || path=library/$path
			# a popular image has thousands of tags (variants per release): follow up to 5 pages
			tags=""
			url="https://hub.docker.com/v2/repositories/$path/tags?page_size=100&ordering=last_updated"
			for _ in 1 2 3 4 5; do
				page=$(http "$url") || { echo "ERROR: dockerhub $path: ${page//$'\n'/ }"; return; }
				tags+=$(printf '%s' "$page" | jq -r '.results[].name')$'\n'
				url=$(printf '%s' "$page" | jq -r '.next // empty')
				[ -n "$url" ] || break
			done
			;;
	esac
	latest=$(printf '%s\n' "$tags" | filter_like "$cur" "$pin" 1 | highest)
	[ -n "$latest" ] || { printf '%s\t%s\n' "-" "no tags like $cur"; return; }
	finish_version "$cur" "$latest"
}

check_item() { # type name current source
	local type=$1 name=$2 cur=$3 src=$4
	case $type in
		github) [ -n "$cur" ] && lookup_github "$cur" "$src" || echo "ERROR: no ref" ;;
		composer) [ -n "$cur" ] && lookup_composer "$cur" "$name" || echo "ERROR: no version" ;;
		image) lookup_image "$name" "$cur" ;;
		url) printf '%s\t%s\n' "-" "tarball URL, no version source" ;;
		gitlab) printf '%s\t%s\n' "-" "gitlab, not supported" ;;
	esac
}

# ---- run the lookups in parallel; each writes its own result file ----
i=0
while IFS=$'\t' read -r type name cur src; do
	i=$((i + 1))
	while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do wait -n; done
	( check_item "$type" "$name" "$cur" "$src" > "$TMP/r.$i" 2>&1 ) &
done < "$ITEMS"
wait

# ---- collect ----
# Groups, in output order. The number only fixes the order and is stripped again.
group_of() { # type name source
	case $1:$2:$3 in
		image:*mediawiki-core:* | image:gesinn/mediawiki:*) echo "1 Base image" ;;
		image:*:Dockerfile) echo "6 Build images" ;;
		image:*) echo "5 Services (docker-compose)" ;;
		*:*[Ss]kin*:*) echo "3 Skins" ;;
		composer:*) echo "4 Composer packages" ;;
		*) echo "2 Extensions" ;;
	esac
}

ROWS=$TMP/rows.tsv
: > "$ROWS"
i=0
while IFS=$'\t' read -r type name cur src; do
	i=$((i + 1))
	res=$(head -n1 "$TMP/r.$i" 2> /dev/null)
	[ -n "$res" ] || res="ERROR: no result"
	if [[ $res == ERROR:* ]]; then
		latest='-' note=${res#ERROR: } compat='-' status=error
	else
		IFS=$'\t' read -r latest note compat <<< "$res"
		compat=${compat:--}
		case $note in
			current* | unpinned | pinned* | no\ * | tarball* | gitlab* | registry*) status=ok ;;
			*) status=outdated ;;
		esac
	fi
	# What can be installed on this line: "raw" = judged by the upstream version
	# (compatible, or not judgeable), "fit" = an older version fits, "none" = nothing newer fits
	fit=$latest fit_note=$note fit_state=raw
	if [ "$status" = outdated ]; then
		case $compat in
			"last ok: "*)
				fit=${compat#last ok: }; fit=${fit%% *}
				if [[ $cur =~ ^[0-9a-f]{40}$ ]]; then
					ahead=$(gh api "repos/$src/compare/$cur...$fit" --jq .ahead_by 2> /dev/null)
					if [ "${ahead:-}" = 0 ]; then fit_state=none; else fit_note="+${ahead:-?} commits (compatible)"; fit_state=fit; fi
				else
					fit_note=$(bump_kind "$(norm "$cur")" "$(norm "$fit")"); fit_state=fit
				fi
				;;
			"no newer version fits"* | "none in the last"*) fit='-' fit_note='-' fit_state=none ;;
		esac
	fi
	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$status" "$(group_of "$type" "$name" "$src")" \
		"$type" "$name" "$cur" "$latest" "$note" "$src" "$compat" "$fit" "$fit_note" "$fit_state" >> "$ROWS"
done < "$ITEMS"

N_OUT=$(grep -c '^outdated' "$ROWS")
N_HIDDEN=$(awk -F'\t' '$1 == "outdated" && $12 == "none"' "$ROWS" | wc -l)
[ "$UPSTREAM" -eq 1 ] && N_HIDDEN=0
N_OUT=$((N_OUT - N_HIDDEN))
N_ERR=$(grep -c '^error' "$ROWS")

if [ "$JSON" -eq 1 ]; then
	# latest = newest upstream, latest_compatible = newest that fits this MediaWiki
	# (null: nothing newer fits). Both are always present; only the table filters.
	jq -R -s -c --argjson all "$SHOW_ALL" '
		split("\n") | map(select(length > 0) | split("\t")
		| {status: .[0], group: (.[1] | sub("^[0-9] "; "")), type: .[2], name: .[3], current: .[4],
		   latest: .[5], note: .[6], source: .[7], compat: .[8],
		   latest_compatible: (if .[0] != "outdated" or .[11] == "none" then null else .[9] end),
		   note_compatible: (if .[0] != "outdated" or .[11] == "none" then null else .[10] end)})
		| map(select($all == 1 or .status != "ok"))' "$ROWS"
else
	# Two lines per dependency: what changed, then (dimmed) what it means here.
	# One awk pass measures all rows first, so the columns line up across groups.
	COLOR=0
	[ -t 1 ] && [ -z "${NO_COLOR:-}" ] && COLOR=1
	awk -F'\t' -v all="$SHOW_ALL" -v up="$UPSTREAM" '
			function shortc(c,   h) {
				# a full commit in "last ok: <sha> (...)" is shortened for display
				if (match(c, /[0-9a-f]+ \(/) && RLENGTH == 42) { h = substr(c, RSTART, 40); sub(h, substr(h, 1, 12), c) }
				return c
			}
			$1 == "ok" && all != 1 { next }
			$1 == "outdated" && $12 == "none" && up != 1 { next }
			up != 1 && $1 == "outdated" && $12 == "fit" {
				# show what can be installed; keep the newer upstream as a hint
				c = $9; sub(/^last ok: [^ ]+ /, "", c)
				printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", $2, $4, $5, $10, $11, "ok " c, $8
				next
			}
			{ printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\n", $2, $4, $5, $6, $7, shortc($9), $8 }' "$ROWS" \
		| sort -t$'\t' -k1,1 -k2,2f -s \
		| awk -F'\t' -v color="$COLOR" -v mw="$MW_VER" '
			function short(h) { return (length(h) == 40 && h ~ /^[0-9a-f]+$/) ? substr(h, 1, 12) : h }
			function paint(code, text) { return color ? sprintf("%c[%sm%s%c[0m", 27, code, text, 27) : text }
			function pad(text, width) { return sprintf("%-" width "s", text) }
			{
				n++; g[n] = $1; name[n] = $2; cur[n] = short($3); lat[n] = $4; kind[n] = $5; compat[n] = $6; src[n] = $7
				if (length(name[n]) > wn) wn = length(name[n])
				if (length(cur[n]) > wc) wc = length(cur[n])
				if (length(lat[n]) > wl) wl = length(lat[n])
			}
			END {
				for (i = 1; i <= n; i++) {
					if (g[i] != last) {
						gname = g[i]; sub(/^[0-9] /, "", gname)
						printf "\n%s\n", paint("1", gname); last = g[i]
					}
					code = "2"
					if (kind[i] == "major") code = "31"
					else if (kind[i] == "minor") code = "33"
					else if (kind[i] == "patch") code = "32"
					else if (kind[i] ~ /^\+/) code = "36"
					printf "  %s  %s  ->  %s  %s\n", pad(name[i], wn), pad(cur[i], wc), pad(lat[i], wl), \
						paint(code, kind[i])
					line = src[i]
					if (compat[i] != "-") {
						c = compat[i]
						ccode = (c ~ /^ok/) ? "32" : (c ~ /^unknown/) ? "2" : "33"
						line = "MW " mw ": " paint(ccode, c) "  " paint("2", "·  " src[i])
					} else line = paint("2", src[i])
					printf "  %s  %s\n", pad("", wn), line
				}
			}'
	echo
	echo "Checked $COUNT dependencies (MediaWiki line $MW_CORE, WMF branch $WMF_BRANCH):" \
		"$N_OUT outdated, $N_ERR lookup errors."
	if [ "$COMPAT" -eq 1 ] && [ "$UPSTREAM" -eq 0 ]; then
		echo "Latest = highest tag of the same notation / commits behind the branch that admits MW $MW_VER."
		[ "$N_HIDDEN" -eq 0 ] || echo "$N_HIDDEN more have a newer upstream version that needs a newer MediaWiki (see --upstream)."
		echo "It is a declaration only: 'ok' means 'does not ask for a newer MediaWiki', not 'tested'."
	elif [ "$COMPAT" -eq 1 ]; then
		echo "Latest = highest upstream tag of the same notation / commits behind the branch."
		echo "COMPAT = requires.MediaWiki of that version admits MW $MW_VER, else the newest version/commit that does."
		echo "It is a declaration only: 'ok' means 'does not ask for a newer MediaWiki', not 'tested'."
	else
		echo "Latest = highest tag of the same notation / commits behind the branch."
		echo "MW compatibility was not checked (--no-compat)."
	fi
fi

[ "$N_ERR" -eq 0 ] || exit 2
