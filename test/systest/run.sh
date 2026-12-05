#!/bin/bash
# mgit's system test: a synthetic repository of about 260 MB and 280 commits, made by synth (one fixed seed, so the
# same bytes and the same commit ids on every run), pushed with mgit, cloned again with mgit and with git, and compared
# with the repository the commits were made in; then rounds that add commits, push them, clone again, and fetch and
# pull them into the previous round's clones.
#
#   run.sh build     work/ from nothing: each scenario of synth a commit or a series on main, tags, merges made with
#                    git and fast-forwarded in by mgit, a file over 50 MiB, README.md
#   run.sh push      the first push of main and the tags, fresh clones, every comparison
#   run.sh delta | rename | tag | edit
#                    a round that adds commits: the push, fresh clones, every comparison, then mgit fetch and pull
#                    into the previous round's clones
#   run.sh refuse    pushes the pre-push check must refuse, each refused before anything is sent
#   run.sh negctl    each comparison the rounds rely on, shown failing on a broken copy of the last round's clone
#   run.sh verify    the comparisons again on the last round's clones as they are now
#   run.sh all       build, push, delta, rename, tag, edit, refuse and negctl in turn
#
# Settings, from the environment:
#   SYSTEST_DIR           where everything is written (default: systest-work in the current directory); "all"
#                         needs about 3 GB
#   SYSTEST_REMOTE        the repository to push to: "local" (the default), a bare repository in SYSTEST_DIR served
#                         by a stand-in ssh, so nothing leaves the machine; or an ssh url (host:path or
#                         user@host:path) of an empty repository that takes the branch main and vX.Y.Z tags
#   SYSTEST_REMOTE_HTTPS  the same repository over https, for two more clones a round (mgit's and git's); optional
#   MGIT                  the mgit to test (default: built from this tree's src/ into SYSTEST_DIR)
#   MATHKIT               the folder holding mathkit's mk_zlib.h and mk_sha.h, for building mgit (default: as test.sh
#                         finds them)
#   SYNTH                 the generator (default: built from synth.c into SYSTEST_DIR)
#   GIT_AUTHOR_NAME, GIT_AUTHOR_EMAIL, GIT_COMMITTER_NAME, GIT_COMMITTER_EMAIL
#                         who makes every commit and tag (default: a fixed synthetic identity)
#
# Commit n is dated 2026-01-01 00:00 UTC + n minutes (the counter in SYSTEST_DIR/clock). Each step's results go to
# rounds/NN-NAME/ and results.tsv; a step exits 1 if any of its checks failed. Needs bash, git (with git-upload-pack
# and git-receive-pack), a C23 compiler as cc, GNU coreutils, findutils, grep, sed and awk; curl for https.
set -u
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
if [ -z "${MATHKIT:-}" ]; then
	if [ -f "$root/../mathkit/include/mk_zlib.h" ]; then MATHKIT=$root/../mathkit/include; else MATHKIT=$root/../mathkit; fi
fi
P=${SYSTEST_DIR:-$PWD/systest-work}
mkdir -p "$P" && P=$(cd "$P" && pwd) || exit 1
case $P in *[[:space:]:\'\"\\]*) echo "run.sh: SYSTEST_DIR must not hold blanks, quotes, backslashes or colons: $P" >&2; exit 2 ;; esac
REMOTE=${SYSTEST_REMOTE:-local}
HTTPS=${SYSTEST_REMOTE_HTTPS:-}
if [ "$REMOTE" = local ]; then
	URL=standin:$P/remote.git
	SYSTEST_SSH=
else
	URL=$REMOTE
	SYSTEST_SSH=$(command -v ssh) || { echo "run.sh: no ssh on PATH" >&2; exit 2; }
fi
CLONES="m g"
[ -n "$HTTPS" ] && CLONES="m g mh gh"
export SYSTEST_SSH SSHCOUNT=/dev/null GIT_TERMINAL_PROMPT=0
export PATH=$P/bin:$PATH LC_ALL=C GIT_PAGER=cat PAGER=cat TZ=UTC GIT_MERGE_AUTOEDIT=no
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME=${GIT_AUTHOR_NAME:-mgit systest} GIT_AUTHOR_EMAIL=${GIT_AUTHOR_EMAIL:-systest@example.com}
export GIT_COMMITTER_NAME=${GIT_COMMITTER_NAME:-$GIT_AUTHOR_NAME} GIT_COMMITTER_EMAIL=${GIT_COMMITTER_EMAIL:-$GIT_AUTHOR_EMAIL}
BASE=1767225600
CLOCK=$P/clock
LOG=$P/logs/run.log
TSV=$P/results.tsv

log() { printf '%s %s\n' "$(date +%T)" "$*" | tee -a "$LOG" >&2; }
die() { log "FAILED: $*"; exit 1; }
secs() { awk -v a="$1" -v b="$2" 'BEGIN { printf "%.2f", b - a }'; }

# the generator, mgit, the rules mgit checks pushes with (this tree's check.conf, not your own) and the ssh wrapper
tools() {
	mkdir -p "$P/bin" "$P/conf/mgit" "$P/logs" "$P/rounds" || exit 1
	[ -f "$TSV" ] || printf 'round\tstep\tresult\tobjects\tsent_bytes\trecv_bytes\tseconds\tnote\n' > "$TSV"
	if [ -z "${SYNTH:-}" ]; then
		SYNTH=$P/synth
		if [ ! -x "$SYNTH" ] || [ "$here/synth.c" -nt "$SYNTH" ]; then
			cc -std=c23 -O2 -ffp-contract=off -Wall -Wextra -o "$SYNTH" "$here/synth.c" || die "building synth"
		fi
	fi
	if [ -z "${MGIT:-}" ]; then
		MGIT=$P/mgit
		if [ ! -x "$MGIT" ] || [ -n "$(find "$root/src" -newer "$MGIT" -print -quit)" ]; then
			cc -std=c23 -O2 -ffp-contract=off -Wall -Wextra -I"$MATHKIT" -o "$MGIT" "$root"/src/*.c || die "building mgit"
		fi
	fi
	export SYNTH MGIT
	cp "$root/check.conf" "$P/conf/mgit/check.conf" || die "copying check.conf"
	cat > "$P/bin/ssh.new" <<'EOF'
#!/bin/bash
# ssh as the system test sees it: counts the protocol bytes each way into $SSHCOUNT ("sent N", "recv N"). The host
# "standin" runs the command on this machine; any other host goes to the real ssh in $SYSTEST_SSH, if there is one.
log=${SSHCOUNT:-/dev/null}
args=("$@")
while [ $# -gt 0 ]; do
	case $1 in
	-o | -p | -l | -i | -F) shift 2 ;;
	-[46]) shift ;;
	*) break ;;
	esac
done
if [ "${1:-}" = standin ]; then
	shift
	"$SYNTH" relay "$log" sent | sh -c "$*" | "$SYNTH" relay "$log" recv
elif [ -n "${SYSTEST_SSH:-}" ]; then
	"$SYNTH" relay "$log" sent | "$SYSTEST_SSH" "${args[@]}" | "$SYNTH" relay "$log" recv
else
	echo "systest ssh: refusing host ${1:-}: the remote is local" >&2
	exit 255
fi
st=("${PIPESTATUS[@]}")
exit "${st[1]}"
EOF
	chmod 755 "$P/bin/ssh.new" && mv -f "$P/bin/ssh.new" "$P/bin/ssh" || die "writing the ssh wrapper"
}

mg() { XDG_CONFIG_HOME=$P/conf "$MGIT" "$@"; }

# tick: the next commit's date in GIT_AUTHOR_DATE and GIT_COMMITTER_DATE; T is its unix time
tick() {
	local n
	n=$(cat "$CLOCK" 2> /dev/null || echo 0)
	n=$((n + 1))
	echo "$n" > "$CLOCK"
	T=$((BASE + 60 * n))
	export GIT_AUTHOR_DATE="$T +0000" GIT_COMMITTER_DATE="$T +0000"
}

# commit_scenario NAME [limit]: each step of NAME written into work/NAME and committed by mgit (with "limit", only
# NAME's paths are given to mgit commit)
commit_scenario() {
	local sc=$1 lim=${2:-} n k msg t0
	n=$("$SYNTH" steps "$sc")
	cd "$P/work" || die "cd work"
	t0=$(date +%s.%N)
	for ((k = 1; k <= n; k++)); do
		rm -rf "$sc"
		"$SYNTH" tree "$sc" "$k" "$sc" || die "synth $sc $k"
		msg="scenario: $sc"
		[ "$n" -gt 1 ] && msg="$sc step $k of $n"
		tick
		if [ -n "$lim" ]; then
			mg commit -q -m "$msg" -- "$sc"
		else
			mg commit -q -m "$msg"
		fi || die "mgit commit at $sc step $k"
		[ "$sc" = history ] && history_tags "$k"
	done
	log "$sc: $n commits in $(secs "$t0" "$(date +%s.%N)") s"
}

history_tags() {
	local tt=$((T + 30))
	case $1 in
	50 | 100 | 150 | 200)
		mg tag "v9001.1.$(($1 / 50))" || die "tag" ;;
	25 | 75 | 125 | 175)
		GIT_COMMITTER_DATE="$tt +0000" mg tag -a -m "annotated tag at history step $1" "v9001.2.$((($1 + 25) / 50))" || die "tag" ;;
	210)
		GIT_COMMITTER_DATE="$tt +0000" mg tag -a -m "annotated tag at history step 210" \
			-m "A second paragraph, after the blank line." v9001.2.5 || die "tag" ;;
	esac
}

side_repo() {
	if [ ! -d "$P/side" ]; then
		git clone -q "$P/work" "$P/side" || die "git clone side"
	fi
	cd "$P/side" || die "cd side"
	git checkout -q main && git pull -q --ff-only || die "side pull"
}

side_merge() {
	local base
	base=$(git rev-parse HEAD)
	git checkout -q -b side-a "$base" && mkdir -p merge && "$SYNTH" tree merge-a 1 merge/a && git add merge/a &&
		tick && git commit -q -m "merge: side a" || return 1
	git checkout -q -b side-b "$base" && mkdir -p merge && "$SYNTH" tree merge-b 1 merge/b && git add merge/b &&
		tick && git commit -q -m "merge: side b" || return 1
	git checkout -q -b side-c "$base" && mkdir -p merge && "$SYNTH" tree merge-a 1 merge/c && git add merge/c &&
		tick && git commit -q -m "merge: side c" || return 1
	git checkout -q main && tick && git merge -q --no-ff -m "merge: side a into main (two parents)" side-a &&
		tick && git merge -q --no-ff -m "merge: sides b and c into main (octopus, three parents)" side-b side-c
}

side_notice() {
	local sub
	"$SYNTH" tree notice 1 notice || return 1
	sub=$(printf 'a synthetic submodule commit\n' | git hash-object --stdin)
	printf '[submodule "notice/sub"]\n\tpath = notice/sub\n\turl = https://example.invalid/sub.git\n' > .gitmodules
	git add .gitmodules notice/model.bin notice/.gitattributes notice/plain.dat &&
		git update-index --add --cacheinfo "160000,$sub,notice/sub" && mkdir -p notice/sub &&
		tick && git commit -q -m "scenario: notice (a submodule entry, an LFS pointer, attribute filters)"
}

# git_side NAME: commits made with git in side/, then fast-forwarded into work/ by mgit pull from that path
git_side() {
	side_repo
	"side_$1" || die "side_$1"
	cd "$P/work" || die "cd work"
	mg pull "$P/side" main > "$P/logs/pull-side-$1.out" 2> "$P/logs/pull-side-$1.err" || die "mgit pull from side ($1)"
	[ "$(git -C "$P/work" rev-parse main)" = "$(git -C "$P/side" rev-parse main)" ] || die "work main is not side main after $1"
	log "side $1: work main = side main $(git -C "$P/work" rev-parse --short main)"
}

build() {
	local t0
	[ -e "$P/work" ] && die "$P/work exists: move it aside first"
	[ -e "$P/side" ] && die "$P/side exists: move it aside first"
	rm -f "$CLOCK"
	t0=$(date +%s.%N)
	log "== build with $("$MGIT" --version)"
	mg init "$P/work" > /dev/null || die "mgit init"
	commit_scenario start
	commit_scenario many
	commit_scenario names
	commit_scenario empty
	commit_scenario links
	commit_scenario binary
	commit_scenario delta limit
	commit_scenario history limit
	git_side merge
	git_side notice
	commit_scenario big50 limit
	cd "$P/work" || die "cd work"
	cp "$here/README.md" README.md && tick && mg commit -q -m "readme: what this repository tests" -- README.md ||
		die "README commit"
	git fsck --strict > "$P/logs/fsck-work.txt" 2>&1 || die "git fsck --strict of work/: $P/logs/fsck-work.txt"
	log "build done: $(cat "$CLOCK") commits, main $(git rev-parse main), $(secs "$t0" "$(date +%s.%N)") s"
}

# ---- the rounds ----

row() { printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$ROUND" "$@" >> "$TSV"; }

# timed LABEL CMD...: CMD's output in $R/LABEL.out and .err; sets RC, T (seconds), SENT and RECV (ssh protocol bytes)
timed() {
	local label=$1 t0 t1
	shift
	export SSHCOUNT=$R/$label.bytes
	: > "$SSHCOUNT"
	t0=$(date +%s.%N)
	"$@" > "$R/$label.out" 2> "$R/$label.err"
	RC=$?
	t1=$(date +%s.%N)
	export SSHCOUNT=/dev/null
	T=$(secs "$t0" "$t1")
	SENT=$(awk '$1 == "sent" { s += $2 } END { print s + 0 }' "$R/$label.bytes")
	RECV=$(awk '$1 == "recv" { s += $2 } END { print s + 0 }' "$R/$label.bytes")
	log "$label: rc=$RC ${T} s, ssh sent $SENT, received $RECV"
}

word() { [ "$1" = 0 ] && echo ok || echo "FAIL(rc=$1)"; }
objcount() { git -C "$1" count-objects -v 2> /dev/null | awk '$1 == "count:" || $1 == "in-pack:" { s += $2 } END { print s + 0 }'; }
packbytes() { du -cb "$1"/.git/objects/pack/*.pack 2> /dev/null | tail -1 | cut -f1; }
remote_refs() { git ls-remote "$URL" | sort -k2 > "$1"; }

refs_as_remote() {
	git -C "$1" for-each-ref --format='%(objectname) %(refname) %(*objectname)' |
		awk '$2 ~ /^refs\/remotes\/origin\// && $2 != "refs/remotes/origin/HEAD" { sub("^refs/remotes/origin/", "refs/heads/", $2); print $1 "\t" $2 }
		     $2 ~ /^refs\/tags\// { print $1 "\t" $2; if ($3 != "") print $3 "\t" $2 "^{}" }' | sort -k2
}
refs_all() { git -C "$1" for-each-ref --format='%(objectname) %(refname)' | grep -v ' refs/remotes/origin/HEAD$'; }
gitlog() { git -C "$1" log --all --topo-order --format='%H %T %P%n  %an <%ae> %at %cn <%ce> %ct%n  %B'; }

CHECKS=0 FAILS=0 FAILED=
check() {
	CHECKS=$((CHECKS + 1))
	if [ "$2" = 0 ]; then
		echo "ok    $1" >> "$R/verify.txt"
	else
		FAILS=$((FAILS + 1))
		FAILED="$FAILED $1"
		echo "FAIL  $1" >> "$R/verify.txt"
	fi
}
same() { cmp -s "$2" "$3"; local r=$?; [ $r = 0 ] || diff "$2" "$3" 2>&1 | head -40 > "$R/diff-$1.txt"; check "$1" $r; }
clean_status() { # clean_status LABEL DIR
	git -C "$2" status --porcelain > "$R/status-git-$1.txt" 2>&1
	[ ! -s "$R/status-git-$1.txt" ]
	check "status-git-$1" $?
	(cd "$2" && mg status > "$R/status-mgit-$1.txt" 2>&1)
	grep -q '^nothing to commit, working tree clean$' "$R/status-mgit-$1.txt"
	check "status-mgit-$1" $?
	git -C "$2" fsck --strict > "$R/fsck-$1.txt" 2>&1
	check "fsck-strict-$1" $?
}

# begin NAME: the round's directory rounds/NN-NAME, NN one more than the last round's
begin() {
	local n
	n=$(find "$P/rounds" -mindepth 1 -maxdepth 1 -type d -name '[0-9][0-9]-*' | wc -l)
	ROUND=$(printf '%02d-%s' "$n" "$1")
	R=$P/rounds/$ROUND
	CR=$R
	mkdir "$R" || die "mkdir $R"
	: > "$R/verify.txt"
	log "== round $ROUND (remote $URL)"
}

finish() {
	row verify "$([ $FAILS = 0 ] && echo ok || echo FAIL)" - - - - "$((CHECKS - FAILS)) of $CHECKS checks pass${FAILED:+; failed:$FAILED}"
	log "verify: $((CHECKS - FAILS)) of $CHECKS pass${FAILED:+; failed:$FAILED}"
	[ "${1:-}" = nolast ] || echo "$ROUND" > "$P/rounds/LAST"
	[ $FAILS = 0 ]
}

last_round() {
	[ -f "$P/rounds/LAST" ] || die "no round has run yet"
	echo "$P/rounds/$(cat "$P/rounds/LAST")"
}

# push_round REFSPEC...: the dry run, the push, and the remote's refs before and after
push_round() {
	local objs spec want have r
	cd "$P/work" || die "cd work"
	remote_refs "$R/remote.before"
	timed dryrun mg push --dry-run origin "$@"
	objs=$(sed -n 's/^would send \([0-9]*\) object.*/\1/p' "$R/dryrun.out" "$R/dryrun.err" | head -1)
	remote_refs "$R/remote.dry"
	same remote-unchanged-by-dry-run "$R/remote.before" "$R/remote.dry"
	[ "$SENT" = 4 ]
	check dry-run-sent-only-a-flush $?
	row dry-run "$(word $RC)" "${objs:-?}" "$SENT" "$RECV" "$T" "$(grep -h -m1 '^push: ' "$R/dryrun.out" "$R/dryrun.err" | cut -d';' -f1)"
	if [ "$RC" != 0 ]; then
		check dry-run-rc "$RC"
		row verify FAIL - - - - "stopped after the dry run"
		die "the dry run failed: no push"
	fi
	timed push mg push origin "$@"
	row push "$(word $RC)" "${objs:-?}" "$SENT" "$RECV" "$T" "$(grep -c '^remote:' "$R/push.err") remote: lines; $(tail -1 "$R/push.out" | cut -c1-80)"
	check push-rc $RC
	remote_refs "$R/remote.after"
	if [ -n "$HTTPS" ]; then
		git ls-remote "$HTTPS" | sort -k2 > "$R/remote-https.after"
		same remote-refs-ssh-equal-https "$R/remote.after" "$R/remote-https.after"
	fi
	if [ "$REMOTE" = local ]; then
		git -C "$P/remote.git" fsck --strict > "$R/fsck-remote.txt" 2>&1
		check fsck-strict-remote $?
	fi
	r=0
	for spec in "$@"; do
		case $spec in
		v*) want=$(git rev-parse "refs/tags/$spec") have=$(awk -v r="refs/tags/$spec" '$2 == r { print $1 }' "$R/remote.after") ;;
		*) want=$(git rev-parse "refs/heads/${spec##*:}") have=$(awk -v r="refs/heads/${spec##*:}" '$2 == r { print $1 }' "$R/remote.after") ;;
		esac
		[ "$want" = "$have" ] || { r=1; log "remote $spec is $have, want $want"; }
	done
	check remote-has-pushed-refs $r
	awk '$2 != "HEAD" && $2 != "refs/heads/main" && $2 !~ /^refs\/tags\/v[0-9]+\.[0-9]+\.[0-9]+(\^\{\})?$/' "$R/remote.after" > "$R/remote-other.txt"
	[ ! -s "$R/remote-other.txt" ]
	check remote-has-only-main-and-vXYZ-tags $?
}

# fresh clones: m (mgit, ssh), g (git, ssh), and with SYSTEST_REMOTE_HTTPS mh (mgit, https), gh (git, https)
fresh_clones() {
	local c
	cd "$R" || die "cd $R"
	timed mclone mg clone "$URL" "$R/m"
	row mgit-clone-ssh "$(word $RC)" "$(objcount "$R/m")" "$SENT" "$RECV" "$T" "pack $(packbytes "$R/m") bytes; $(grep -c -i 'notice' "$R/mclone.err") notice lines"
	check mgit-clone-ssh-rc $RC
	timed gclone git clone -q "$URL" "$R/g"
	row git-clone-ssh "$(word $RC)" "$(objcount "$R/g")" "$SENT" "$RECV" "$T" "pack $(packbytes "$R/g") bytes"
	check git-clone-ssh-rc $RC
	if [ -n "$HTTPS" ]; then
		timed mhclone mg clone "$HTTPS" "$R/mh"
		row mgit-clone-https "$(word $RC)" "$(objcount "$R/mh")" - - "$T" "pack $(packbytes "$R/mh") bytes; $(grep -c -i 'notice' "$R/mhclone.err") notice lines"
		check mgit-clone-https-rc $RC
		timed ghclone git clone -q "$HTTPS" "$R/gh"
		row git-clone-https "$(word $RC)" "$(objcount "$R/gh")" - - "$T" "pack $(packbytes "$R/gh") bytes"
		check git-clone-https-rc $RC
	fi
	for c in mclone ${HTTPS:+mhclone}; do
		grep -q 'submodule' "$R/$c.err" && grep -q 'LFS pointer' "$R/$c.err" && grep -q 'filter=lfs' "$R/$c.err" &&
			grep -q 'filter=synthfilter' "$R/$c.err"
		check "$c-prints-the-notices" $?
	done
}

# every comparison, of the clones in $CR with work/ and with the remote's refs in $CR/remote.after
verify_clones() {
	local c
	"$SYNTH" manifest "$P/work" > "$R/work.manifest"
	gitlog "$P/work" > "$R/gitlog-work.txt"
	sort "$R/gitlog-work.txt" > "$R/gitlog-work.sorted"
	grep -v '	HEAD$' "$CR/remote.after" | sort -k2 > "$R/remote.cmp"
	for c in $CLONES; do
		"$SYNTH" manifest "$CR/$c" > "$R/$c.manifest"
		same "files-$c" "$R/work.manifest" "$R/$c.manifest"
		refs_as_remote "$CR/$c" > "$R/refs-$c.remote"
		same "refs-$c-match-remote" "$R/remote.cmp" "$R/refs-$c.remote"
		refs_all "$CR/$c" > "$R/refs-$c.all"
		gitlog "$CR/$c" > "$R/gitlog-$c.txt"
		sort "$R/gitlog-$c.txt" > "$R/gitlog-$c.sorted"
		same "log-all-$c-equal-work" "$R/gitlog-work.sorted" "$R/gitlog-$c.sorted"
		(cd "$CR/$c" && mg log --first-parent main > "$R/mlog-$c.txt" 2>&1)
		git -C "$CR/$c" log --first-parent --no-decorate main > "$R/glog-$c.txt" 2>&1
		same "mgit-log-first-parent-equals-git-$c" "$R/glog-$c.txt" "$R/mlog-$c.txt"
		(cd "$CR/$c" && mg log main > "$R/mlog-all-parents-$c.txt" 2>&1)
		git -C "$CR/$c" log --no-decorate main > "$R/glog-all-parents-$c.txt" 2>&1
		same "mgit-log-equals-git-log-$c" "$R/glog-all-parents-$c.txt" "$R/mlog-all-parents-$c.txt"
		(cd "$CR/$c" && mg tag > "$R/mtag-$c.txt" 2>&1)
		git -C "$CR/$c" tag > "$R/gtag-$c.txt"
		same "mgit-tag-equals-git-tag-$c" "$R/gtag-$c.txt" "$R/mtag-$c.txt"
		[ "$(git -C "$CR/$c" rev-parse HEAD)" = "$(git -C "$P/work" rev-parse HEAD)" ]
		check "head-$c" $?
		[ -d "$CR/$c/notice/sub" ] && [ -z "$(ls -A "$CR/$c/notice/sub")" ]
		check "submodule-empty-dir-$c" $?
		cmp -s "$CR/$c/notice/model.bin" "$P/work/notice/model.bin"
		check "lfs-pointer-as-stored-$c" $?
		clean_status "$c" "$CR/$c"
	done
	for c in $CLONES; do
		[ "$c" = m ] && continue
		same "refs-$c-equal-m" "$R/refs-m.all" "$R/refs-$c.all"
		same "log-all-$c-equal-m" "$R/gitlog-m.txt" "$R/gitlog-$c.txt"
	done
}

# mgit fetch, then pull, of this round into the previous round's clones
incremental() {
	local Q c before after new
	Q=$(last_round)
	for c in $CLONES; do
		cd "$Q/$c" || { check "inc-$c-exists" 1; continue; }
		before=$(objcount "$Q/$c")
		timed "inc-$c-fetch" mg fetch
		after=$(objcount "$Q/$c")
		row "fetch-into-prev-$c" "$(word $RC)" "$((after - before))" "$SENT" "$RECV" "$T" "into $(basename "$Q")/$c"
		check "inc-$c-fetch-rc" $RC
		timed "inc-$c-pull" mg pull
		new=$(objcount "$Q/$c")
		row "pull-into-prev-$c" "$(word $RC)" "$((new - after))" "$SENT" "$RECV" "$T" "$(head -1 "$R/inc-$c-pull.out" | cut -c1-60)"
		check "inc-$c-pull-rc" $RC
		"$SYNTH" manifest "$Q/$c" > "$R/inc-$c.manifest"
		same "inc-files-$c-equal-fresh" "$R/m.manifest" "$R/inc-$c.manifest"
		refs_all "$Q/$c" > "$R/inc-refs-$c.all"
		same "inc-refs-$c-equal-fresh-$c" "$R/refs-$c.all" "$R/inc-refs-$c.all"
		gitlog "$Q/$c" > "$R/inc-gitlog-$c.txt"
		same "inc-log-$c-equal-fresh" "$R/gitlog-m.txt" "$R/inc-gitlog-$c.txt"
		clean_status "inc-$c" "$Q/$c"
	done
}

first_push() {
	[ -d "$P/work" ] || die "no work/: run build first"
	if [ "$REMOTE" = local ]; then
		[ -e "$P/remote.git" ] && die "$P/remote.git exists: move it aside first"
		git init -q --bare -b main "$P/remote.git" || die "git init remote.git"
	fi
	begin push
	cd "$P/work" || die "cd work"
	git config --get remote.origin.url > /dev/null || mg remote add origin "$URL" || die "remote add"
	push_round main $(git tag)
	grep -q '^WARN size' "$R/dryrun.out" "$R/dryrun.err"
	check big50-check-warns-and-push-goes-on $?
	fresh_clones
	verify_clones
	finish
}

# after a round's commits are made in work/: push main and the tags named, fresh clones, comparisons, and the
# incremental fetch and pull into the previous round's clones
round_tail() {
	push_round main "$@"
	fresh_clones
	verify_clones
	incremental
	finish
}

# the delta series continued: steps 52 to 61 of the 1 MiB text
round_delta() {
	local k t0
	begin delta
	cd "$P/work" || die "cd work"
	t0=$(date +%s.%N)
	for ((k = 1; k <= 10; k++)); do
		rm -rf delta && "$SYNTH" tree delta-more "$k" delta || die "synth delta-more $k"
		tick && mg commit -q -m "delta step $((51 + k)) of 61" -- delta || die "commit delta $k"
	done
	row commit ok - - - "$(secs "$t0" "$(date +%s.%N)")" "10 mgit commit -- delta (steps 52-61)"
	round_tail
}

# a rename wave: 1000 files moved, no new blobs
round_rename() {
	local t0
	begin rename
	cd "$P/work" || die "cd work"
	t0=$(date +%s.%N)
	mkdir -p many/renamed && mv many/files/dir0[0-9] many/renamed/ || die "mv"
	tick && mg commit -q -m "rename wave: many/files/dir00 to dir09 moved to many/renamed/" -- many || die "commit rename"
	row commit ok - - - "$(secs "$t0" "$(date +%s.%N)")" "1 mgit commit -- many (1000 files renamed)"
	round_tail
}

# a commit that turns files into directories and back, and two new tags on it
round_tag() {
	local t0
	begin tag
	cd "$P/work" || die "cd work"
	t0=$(date +%s.%N)
	rm -rf empty && "$SYNTH" tree empty 2 empty || die "synth empty 2"
	tick && mg commit -q -m "empty: step 2 again, after the first push" -- empty || die "commit"
	GIT_COMMITTER_DATE="$((T + 30)) +0000" mg tag -a -m "annotated tag after the first push" v9001.3.0 || die "tag"
	mg tag v9001.3.1 || die "tag"
	row commit ok - - - "$(secs "$t0" "$(date +%s.%N)")" "1 mgit commit -- empty, tags v9001.3.0 (annotated), v9001.3.1"
	round_tail v9001.3.0 v9001.3.1
}

# ten one-line edits to the 1 MiB text, so the push can carry deltas against the blob the remote already has
round_edit() {
	local k t0
	begin edit
	cd "$P/work" || die "cd work"
	t0=$(date +%s.%N)
	for ((k = 1; k <= 10; k++)); do
		awk -v k="$k" 'NR == 1500 * k { print "line " NR " edited, step " k " of 10"; next } { print }' \
			delta/text-1M.txt > delta/.edit && mv delta/.edit delta/text-1M.txt || die "edit $k"
		tick && mg commit -q -m "edit step $k of 10: one line of the 1 MiB text" -- delta || die "commit edit $k"
	done
	row commit ok - - - "$(secs "$t0" "$(date +%s.%N)")" "10 mgit commit -- delta (one line each)"
	round_tail
}

# refusals: each push must be refused before anything is sent (at most the flush "0000") and leave the remote as it
# was (git ls-remote before and after); all in a throwaway clone, refuse/
refuse_case() { # refuse_case NAME EXPECT PUSH-ARGS...
	local name=$1 expect=$2
	shift 2
	cd "$P/refuse" || die "cd refuse"
	remote_refs "$R/$name.before"
	timed "refuse-$name" mg push origin "$@"
	remote_refs "$R/$name.after"
	[ "$RC" != 0 ]
	check "refuse-$name-exit-nonzero" $?
	grep -q -E -- "$expect" "$R/refuse-$name.out" "$R/refuse-$name.err"
	check "refuse-$name-says-why" $?
	same "refuse-$name-remote-unchanged" "$R/$name.before" "$R/$name.after"
	[ "${SENT:-0}" -le 4 ]
	check "refuse-$name-sent-at-most-a-flush" $?
	row "refuse-$name" "$([ "$RC" != 0 ] && echo refused || echo NOT-REFUSED)" - "$SENT" "$RECV" "$T" \
		"$(grep -h -m1 -E -- "$expect" "$R/refuse-$name.out" "$R/refuse-$name.err" | cut -c1-120)"
}

planted() { # planted KIND MESSAGE: branch case-KIND off origin/main, the planted file committed on it
	cd "$P/refuse" || die "cd refuse"
	mg branch "case-$1" origin/main > /dev/null && mg checkout "case-$1" > /dev/null && mkdir -p refused &&
		"$SYNTH" plant "$1" refused && mg commit -q -m "$2" || die "plant $1"
}

back() { cd "$P/refuse" && mg checkout main > /dev/null || die "checkout main"; }

refuse_round() {
	[ -e "$P/refuse" ] && die "$P/refuse exists: move it aside first"
	begin refuse
	export GIT_AUTHOR_DATE="$((BASE + 60 * 9100)) +0000" GIT_COMMITTER_DATE="$((BASE + 60 * 9100)) +0000"
	mg clone "$URL" "$P/refuse" > "$R/clone.out" 2>&1 || die "refuse clone"
	planted big "refuse: a file over 100 MiB"
	refuse_case big '^FAIL size' case-big:main
	back
	planted crlf "refuse: CR LF line endings in a text file"
	refuse_case crlf '^FAIL crlf' case-crlf:main
	back
	planted secret "refuse: a planted key id"
	refuse_case secret '^FAIL secret' case-secret:main
	back
	planted email "refuse: a planted email address"
	refuse_case email '^FAIL private' case-email:main
	back
	mg branch systest origin/main > /dev/null || die "branch systest"
	refuse_case branch '^FAIL branch' systest
	mg tag -a -m "refuse: a tag not shaped vX.Y.Z" v9001.3 origin/main || die "tag v9001.3"
	refuse_case tag '^FAIL tag' v9001.3
	mg branch nonff origin/main~1 > /dev/null && mg checkout nonff > /dev/null && mkdir -p refused &&
		printf 'not a fast-forward\n' > refused/nonff.txt && mg commit -q -m "refuse: not a fast-forward" || die "nonff"
	refuse_case nonff 'non-fast-forward' nonff:main
	back
	finish nolast
}

# negative controls: each comparison the rounds rely on, shown failing on a deliberately broken copy of a clone
caught() { # caught NAME CMD...: CMD must exit non-zero
	local name=$1
	shift
	if "$@" > /dev/null 2>&1; then
		echo "MISSED $name" >> "$R/verify.txt"
		FAILS=$((FAILS + 1))
		FAILED="$FAILED $name"
	else
		echo "caught $name" >> "$R/verify.txt"
	fi
	CHECKS=$((CHECKS + 1))
}

negctl_round() {
	local src m
	src=$(last_round)
	begin negctl
	m=$R/m
	cp -a "$src/m" "$m" || die "copy"
	man_same() { "$SYNTH" manifest "$m" > "$R/x.manifest" && cmp -s "$src/m.manifest" "$R/x.manifest"; }
	man_same
	check "the-untouched-copy-matches-its-round" $?
	chmod -x "$m/links/exec/always"
	caught exec-bit-cleared man_same
	chmod +x "$m/links/exec/always"
	printf 'x' >> "$m/links/target.txt"
	caught one-byte-appended man_same
	caught git-status-sees-the-byte test -z "$(git -C "$m" status --porcelain)"
	caught mgit-status-sees-the-byte sh -c "cd '$m' && XDG_CONFIG_HOME='$P/conf' '$MGIT' status | grep -q '^nothing to commit, working tree clean\$'"
	git -C "$m" checkout -q -- links/target.txt
	mkdir "$m/stray-empty-dir"
	caught stray-empty-directory man_same
	rmdir "$m/stray-empty-dir"
	ln -sfn dir "$m/links/rel"
	caught symlink-retargeted man_same
	ln -sfn target.txt "$m/links/rel"
	git -C "$m" tag negctl-extra-tag
	caught extra-ref sh -c "git -C '$m' for-each-ref --format='%(objectname) %(refname)' | grep -v ' refs/remotes/origin/HEAD\$' | cmp -s - '$src/refs-m.all'"
	git -C "$m" tag -d negctl-extra-tag > /dev/null
	caught log-compare-on-another-rev sh -c "cd '$m' && XDG_CONFIG_HOME='$P/conf' '$MGIT' log --first-parent v9001.1.1 | cmp -s - '$src/glog-m.txt'"
	caught log-all-sees-a-dropped-commit sh -c "sed 1,3d '$src/gitlog-m.txt' | sort | cmp -s - '$src/gitlog-work.sorted'"
	mkdir -p "$m/.git/objects/ff" && printf 'not an object' > "$m/.git/objects/ff/0000000000000000000000000000000000000f"
	caught fsck-strict-corrupt-object git -C "$m" fsck --strict
	rm -f "$m/.git/objects/ff/0000000000000000000000000000000000000f"
	caught remote-refs-cmp-after-a-push cmp -s "$src/remote.before" "$src/remote.after"
	man_same
	check "the-copy-matches-again-after-every-break-was-undone" $?
	finish nolast
}

# the comparisons again, on the last round's clones as they are now (nothing is pushed or cloned)
verify_round() {
	local Q
	Q=$(last_round)
	begin verify
	CR=$Q
	verify_clones
	finish nolast
}

tools
case ${1:-} in
build) build ;;
push) first_push ;;
delta) round_delta ;;
rename) round_rename ;;
tag) round_tag ;;
edit) round_edit ;;
refuse) refuse_round ;;
negctl) negctl_round ;;
verify) verify_round ;;
all)
	rc=0
	"$0" build || exit 1
	"$0" push || exit 1
	for s in delta rename tag edit refuse negctl; do
		"$0" "$s" || rc=1
	done
	exit $rc ;;
*)
	echo "usage: run.sh build | push | delta | rename | tag | edit | refuse | negctl | verify | all" >&2
	exit 2 ;;
esac
