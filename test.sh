#!/bin/sh
# Checks mgit against git, command by command, in a temporary directory. Builds ./mgit first unless MGIT names a binary
# to test; MGIT_PORTABLE may name a build with the portable SHA-1 rounds (section 34). Needs /usr/bin/git and
# /usr/bin/git-upload-pack, a C23 compiler as cc, and GNU coreutils, findutils and sed. ssh and curl are replaced by
# stand-ins (sections 27 and 29) that serve repositories in the temporary directory and refuse every other host. Prints
# one FAIL line per failed check, then "pass N  fail M"; exits 1 if any check failed.
set -u
here=$(cd "$(dirname "$0")" && pwd)
# mathkit's headers mgit builds with (mk_zlib.h, mk_sha.h): MATHKIT if set, else the include folder of a mathkit clone
# beside this folder, else a folder beside it holding the headers themselves
if [ -n "${MATHKIT:-}" ]; then mk=$MATHKIT
elif [ -f "$here/../mathkit/include/mk_zlib.h" ]; then mk=$here/../mathkit/include
else mk=$here/../mathkit
fi
GIT=/usr/bin/git
if [ -z "${MGIT:-}" ]; then
	cc -std=c23 -O2 -ffp-contract=off -I"$mk" -Wall -Wextra -o "$here/mgit" "$here"/src/*.c || exit 1
	MGIT=$here/mgit
fi
tmp=$(mktemp -d "${TMPDIR:-/tmp}/mgit-test.XXXXXX") || exit 1
trap 'rm -rf "$tmp"' EXIT

export HOME="$tmp/fakehome" XDG_CONFIG_HOME="$tmp/fakehome/.config"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
# git 2.55 repacks in the background after commits; that races the fixtures' own gc and repack
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=maintenance.auto GIT_CONFIG_VALUE_0=false
export GIT_AUTHOR_NAME='A U Thor' GIT_AUTHOR_EMAIL=author@example.com
export GIT_COMMITTER_NAME='C O Mitter' GIT_COMMITTER_EMAIL=committer@example.com
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY
mkdir -p "$tmp/fakehome"
cd "$tmp" || exit 1

pass=0 fail=0
# ok LABEL counts a passing check; bad MESSAGE counts a failing check or a fixture step that failed, and prints it.
# MGIT_TEST_ROWS=1 also prints each passing row, so two runs can be compared row by row.
ok() { pass=$((pass + 1)); [ -z "${MGIT_TEST_ROWS:-}" ] || printf 'PASS %s\n' "${1:-}"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s\n' "$*"; }
# same LABEL WANT GOT, same_files LABEL WANT_FILE GOT_FILE, fails LABEL CMD... (CMD must fail). WANT, and WANT_FILE's
# content, must be non-empty, so two failing commands never count as agreeing.
same() { if [ -n "$2" ] && [ "$2" = "$3" ]; then ok "$1"; else bad "$1: want [$2] got [$3]"; fi; }
same_files() { if [ -s "$2" ] && cmp -s "$2" "$3"; then ok "$1"; else bad "$1"; diff "$2" "$3" | head -10; fi; }
fails() { name=$1; shift; if "$@" >/dev/null 2>&1; then bad "$name: expected failure"; else ok "$name"; fi; }
mg() { timeout 60 "$MGIT" "$@"; }
in_mg() { (cd "$1" && shift && mg "$@"); }
in_git() { (cd "$1" && shift && "$GIT" "$@"); }
objpath() { printf '%s/.git/objects/%s/%s' "$1" "$(printf %s "$2" | cut -c1-2)" "$(printf %s "$2" | cut -c3-)"; }

test_regressions() {
export GIT_AUTHOR_DATE='1790000000 +0000' GIT_COMMITTER_DATE='1790000000 +0000'
# Config grammar regressions found by the differential test against git.
config_case() {
	label=$1 key=$2 text=$3
	r=$tmp/config-grammar-$label
	mkdir -p "$r"
	$GIT init -q -b main "$r" || { bad "config $label fixture"; return; }
	printf '%b' "$text" > "$r/.git/config"
	gr=0 mr=0
	$GIT -C "$r" config --local --get "$key" > "$tmp/config-want" 2>/dev/null || gr=$?
	mg -C "$r" config --local --get "$key" > "$tmp/config-got" 2>/dev/null || mr=$?
	if [ "$gr" = "$mr" ] && cmp -s "$tmp/config-want" "$tmp/config-got"; then
		ok "config $label"
	else
		bad "config $label: expected rc $gr got $mr, output in $tmp/config-{want,got}"
	fi
}
config_case boolean x.b '[x]\n b\n'
config_case tabsub x.S.b '[x\t"S"]\n b = y\n'
config_case continuation x.b '[x]\n b = a\\\n b\n'
config_case headerline x.b '[x] b = y\n'
config_case oldsub x.s.b '[x.S]\n b = y\n'
config_case invalidescape x.b '[x]\n b = "\\q"\n'
config_case missing x.c '[x]\n b = y\n'
config_case quoted x.b '[x]\n b = a"  "b\n'
config_case escaped x.b '[x]\n b = a\\n\\t\\b\n'
config_case crlf x.b '[x]\r\n b = y\r\n'
config_case duplicate x.b '[x]\n b = one\n b = two\n'
config_case empty x.b '[x]\n b =\n'
config_case continuedquote x.b '[x]\n b = "a\\\n b"\n'
config_case crlfcontinuation x.b '[x]\r\n b=a\\\r\n b\r\n'
config_case dottedquoted x.y.z.b '[x.y "z"]\n b=y\n'
config_case bom x.b '\0357\0273\0277[x]\n b=y\n'
config_case embeddednul x.b '[x]\n b=y\n\000x'
config_case trailingescape x.b '[x]\n b=a\\'
longkey=$(printf '%0130d' 0)
config_case longkey "x.k$longkey" "[x]\n k$longkey=y\n"
config_case sectionless x.b 'b=y\n'
config_case emptyfile x.b ''
config_case unclosedquote x.b '[x]\n b="a\n'
config_case badheader x.b '[x\n b=y\n'
# Transport regressions found by the same test. All sources are local bare fixtures; no pushes.
export GIT_AUTHOR_NAME=Fixture GIT_AUTHOR_EMAIL=fixture@example.com GIT_COMMITTER_NAME=Fixture GIT_COMMITTER_EMAIL=fixture@example.com
export GIT_AUTHOR_DATE='1790000000 +0000' GIT_COMMITTER_DATE='1790000000 +0000'
t58=$tmp/transport058
mkdir -p "$t58"
t58_bare() { "$GIT" init -q --bare -b main "$1"; }
t58_empty() { "$GIT" -C "$1" mktree < /dev/null; }
t58_commit() { printf '%s\n' "$2" | "$GIT" -C "$1" commit-tree "$3"; }

# One commit, one empty tree, no branch or tag reaching HEAD.
t58_bare "$t58/orphan.git"
t58_tree=$(t58_empty "$t58/orphan.git")
t58_one=$(t58_commit "$t58/orphan.git" One "$t58_tree")
"$GIT" -C "$t58/orphan.git" update-ref --no-deref HEAD "$t58_one"
"$GIT" clone -q "$t58/orphan.git" "$t58/orphan-g" >"$t58/orphan-g.out" 2>&1 && t58_gs=0 || t58_gs=$?
mg clone "$t58/orphan.git" "$t58/orphan-m" >"$t58/orphan-m.out" 2>&1 && t58_ms=0 || t58_ms=$?
same '058 clone detached HEAD not reached by a ref' "$t58_gs $t58_one" "$t58_ms $(in_git "$t58/orphan-m" rev-parse HEAD 2>/dev/null || :)"

# One commit in the remote; the receiving branch has a different unborn name.
t58_bare "$t58/path.git"
t58_tree=$(t58_empty "$t58/path.git")
t58_one=$(t58_commit "$t58/path.git" One "$t58_tree")
"$GIT" -C "$t58/path.git" update-ref refs/heads/main "$t58_one"
"$GIT" init -q -b custom "$t58/path-g"
cp -a "$t58/path-g" "$t58/path-m"
in_git "$t58/path-g" pull --ff-only "$t58/path.git" >"$t58/path-g.out" 2>&1 && t58_gs=0 || t58_gs=$?
in_mg "$t58/path-m" pull "$t58/path.git" >"$t58/path-m.out" 2>&1 && t58_ms=0 || t58_ms=$?
same '058 pull local path defaults to remote HEAD' "$t58_gs $t58_one" "$t58_ms $(in_git "$t58/path-m" rev-parse --verify HEAD 2>/dev/null || :)"

# Two empty commits; rejection of an overwritten tag must leave the branch where it was.
t58_bare "$t58/reject.git"
t58_tree=$(t58_empty "$t58/reject.git")
t58_one=$(t58_commit "$t58/reject.git" One "$t58_tree")
t58_two=$(printf 'Two\n' | "$GIT" -C "$t58/reject.git" commit-tree "$t58_tree" -p "$t58_one")
"$GIT" -C "$t58/reject.git" update-ref refs/heads/main "$t58_one"
"$GIT" -C "$t58/reject.git" update-ref refs/tags/v1.0.0 "$t58_one"
"$GIT" clone -q "$t58/reject.git" "$t58/reject-g" 2>/dev/null
"$GIT" -C "$t58/reject-g" config remote.origin.tagOpt --tags
cp -a "$t58/reject-g" "$t58/reject-m"
"$GIT" -C "$t58/reject.git" update-ref refs/heads/main "$t58_two"
"$GIT" -C "$t58/reject.git" update-ref refs/tags/v1.0.0 "$t58_two"
in_git "$t58/reject-g" pull --ff-only >"$t58/reject-g.out" 2>&1 && t58_gs=0 || t58_gs=$?
in_mg "$t58/reject-m" pull >"$t58/reject-m.out" 2>&1 && t58_ms=0 || t58_ms=$?
same '058 failed fetch leaves pull branch unchanged' "$t58_gs $(in_git "$t58/reject-g" rev-parse HEAD)" "$t58_ms $(in_git "$t58/reject-m" rev-parse HEAD)"

# Two one-byte blobs and one tag; a + tag refspec permits replacing the old tag.
t58_bare "$t58/force.git"
t58_one=$(printf a | "$GIT" -C "$t58/force.git" hash-object -w --stdin)
t58_two=$(printf b | "$GIT" -C "$t58/force.git" hash-object -w --stdin)
"$GIT" -C "$t58/force.git" update-ref refs/tags/v1.0.0 "$t58_one"
"$GIT" clone -q "$t58/force.git" "$t58/force-g" 2>/dev/null
"$GIT" -C "$t58/force-g" config --add remote.origin.fetch '+refs/tags/*:refs/tags/*'
cp -a "$t58/force-g" "$t58/force-m"
"$GIT" -C "$t58/force.git" update-ref refs/tags/v1.0.0 "$t58_two"
in_git "$t58/force-g" fetch --tags >"$t58/force-g.out" 2>&1 && t58_gs=0 || t58_gs=$?
in_mg "$t58/force-m" fetch >"$t58/force-m.out" 2>&1 && t58_ms=0 || t58_ms=$?
same '058 fetch honors forced tag refspec' "$t58_gs $(in_git "$t58/force-g" rev-parse v1.0.0)" "$t58_ms $(in_git "$t58/force-m" rev-parse v1.0.0)"

# Empty source; clone still records the unborn branch's upstream.
"$GIT" init -q --bare -b unborn "$t58/empty.git"
"$GIT" clone -q "$t58/empty.git" "$t58/empty-g" 2>/dev/null
mg clone "$t58/empty.git" "$t58/empty-m" >"$t58/empty-m.out" 2>&1 || bad '058 empty clone setup'
same '058 empty clone configures upstream' "$(in_git "$t58/empty-g" config --get branch.unborn.remote) $(in_git "$t58/empty-g" config --get branch.unborn.merge)" "$(in_mg "$t58/empty-m" config --get branch.unborn.remote || :) $(in_mg "$t58/empty-m" config --get branch.unborn.merge || :)"

# One commit and one branch, fetched through two distinct destination mappings.
t58_bare "$t58/maps.git"
t58_tree=$(t58_empty "$t58/maps.git")
t58_one=$(t58_commit "$t58/maps.git" One "$t58_tree")
"$GIT" -C "$t58/maps.git" update-ref refs/heads/main "$t58_one"
"$GIT" init -q -b main "$t58/maps-g"
"$GIT" -C "$t58/maps-g" remote add origin "$t58/maps.git"
"$GIT" -C "$t58/maps-g" config --add remote.origin.fetch '+refs/heads/*:refs/remotes/second/*'
cp -a "$t58/maps-g" "$t58/maps-m"
in_git "$t58/maps-g" fetch --tags >"$t58/maps-g.out" 2>&1 && t58_gs=0 || t58_gs=$?
in_mg "$t58/maps-m" fetch >"$t58/maps-m.out" 2>&1 && t58_ms=0 || t58_ms=$?
same '058 fetch applies every matching refspec' "$t58_gs $(in_git "$t58/maps-g" rev-parse refs/remotes/second/main)" "$t58_ms $(in_git "$t58/maps-m" rev-parse --verify refs/remotes/second/main 2>/dev/null || :)"

# One commit retained locally after its remote branch is deleted.
t58_bare "$t58/missing.git"
t58_tree=$(t58_empty "$t58/missing.git")
t58_one=$(t58_commit "$t58/missing.git" One "$t58_tree")
"$GIT" -C "$t58/missing.git" update-ref refs/heads/main "$t58_one"
"$GIT" clone -q "$t58/missing.git" "$t58/missing-g" 2>/dev/null
cp -a "$t58/missing-g" "$t58/missing-m"
"$GIT" -C "$t58/missing.git" update-ref -d refs/heads/main
in_git "$t58/missing-g" pull --ff-only >"$t58/missing-g.out" 2>&1 && t58_gs=0 || t58_gs=$?
in_mg "$t58/missing-m" pull >"$t58/missing-m.out" 2>&1 && t58_ms=0 || t58_ms=$?
same '058 pull refuses stale tracking ref after upstream deletion' "$t58_gs $(in_git "$t58/missing-g" rev-parse HEAD)" "$t58_ms $(in_git "$t58/missing-m" rev-parse HEAD)"
# Distinct sources cannot share a destination, including already-current refs and equal object IDs.
for t58_case in different-id same-id; do
	t58_c=$tmp/transport058/collision-$t58_case
	mkdir -p "$t58_c"
	"$GIT" init -q --bare -b main "$t58_c/source.git"
	t58_tree=$("$GIT" -C "$t58_c/source.git" mktree < /dev/null)
	t58_one=$(printf 'One\n' | "$GIT" -C "$t58_c/source.git" commit-tree "$t58_tree")
	if [ "$t58_case" = different-id ]; then
		t58_two=$(printf 'Two\n' | "$GIT" -C "$t58_c/source.git" commit-tree "$t58_tree" -p "$t58_one")
	else
		t58_two=$t58_one
	fi
	"$GIT" -C "$t58_c/source.git" update-ref refs/heads/a "$t58_one"
	"$GIT" -C "$t58_c/source.git" update-ref refs/heads/b "$t58_two"
	"$GIT" init -q -b main "$t58_c/g"
	"$GIT" -C "$t58_c/g" remote add origin "$t58_c/source.git"
	"$GIT" -C "$t58_c/g" config --replace-all remote.origin.fetch '+refs/heads/a:refs/remotes/origin/x'
	"$GIT" -C "$t58_c/g" fetch -q origin
	"$GIT" -C "$t58_c/g" config --add remote.origin.fetch '+refs/heads/b:refs/remotes/origin/x'
	cp -a "$t58_c/g" "$t58_c/m"
	in_git "$t58_c/g" fetch --tags >"$t58_c/g.out" 2>&1 && t58_gs=0 || t58_gs=$?
	in_mg "$t58_c/m" fetch >"$t58_c/m.out" 2>&1 && t58_ms=0 || t58_ms=$?
	same "058 fetch rejects colliding destinations $t58_case" "$t58_gs $(in_git "$t58_c/g" rev-parse refs/remotes/origin/x)" "$t58_ms $(in_git "$t58_c/m" rev-parse refs/remotes/origin/x)"
done
}
if [ "${MGIT_TEST_REGRESSIONS_ONLY:-}" = 1 ]; then
    test_regressions
    printf 'pass %d  fail %d\n' "$pass" "$fail"
    exit $((fail > 0))
fi
# 1. blob ids
f=$tmp/files
mkdir -p "$f"
: > "$f/empty"
printf 'hello\n' > "$f/hello"
printf 'a\000b\377\n' > "$f/binary"
head -c 70000 /dev/urandom > "$f/random70k"
seq 1 200000 > "$f/seq"
for x in empty hello binary random70k seq; do
	same "hash-object $x" "$($GIT hash-object "$f/$x")" "$(mg hash-object "$f/$x")"
done
same "hash-object --stdin" "$(printf abc | $GIT hash-object --stdin)" "$(printf abc | mg hash-object --stdin)"

# 2. tree ids for the same working tree
fx=$tmp/fixture
mkdir -p "$fx/foo" "$fx/bin" "$fx/empty" "$fx/nested-empty/sub" "$fx/deep/a/b/c"
cd "$fx" || exit 1
printf 'alpha\n' > a.txt
printf 'dot\n' > foo.c    # sorts before directory foo, because '.' < '/'
printf 'dash\n' > foo-bar
printf 'in dir\n' > foo/x
printf 'zero\n' > foo0    # sorts after directory foo, because '/' < '0'
printf 'space\n' > 'sp ace.txt'
printf 'utf8\n' > 'uni-é.txt'
printf 'tab\n' > "$(printf 'tab\tname')"
printf 'q\n' > 'quote"back\slash'
printf '#!/bin/sh\necho hi\n' > bin/run.sh
chmod 755 bin/run.sh
ln -s a.txt link
ln -s nowhere dangling
printf 'deep\n' > deep/a/b/c/d.txt
printf 'hidden\n' > .hidden
printf 'make\n' > Makefile # byte order puts uppercase before lowercase: Makefile < a.txt
printf 'main\n' > main.c
printf 'Z\n' > Zeta
cp "$f/random70k" big.bin
cd "$tmp" || exit 1

m=$tmp/m g=$tmp/g
cp -a "$fx" "$m"
cp -a "$fx" "$g"
mg init "$m" >/dev/null || bad "mgit init"
$GIT init -q -b main "$g"
same "write-tree" "$(in_git "$g" add -A && in_git "$g" write-tree)" "$(in_mg "$m" write-tree)"

# 3. commit ids: the same changes committed by both tools must give identical commits
commit_both() {
	in_mg "$m" commit "$@" >/dev/null || bad "mgit commit $*"
	{ in_git "$g" add -A && in_git "$g" commit -q "$@"; } || bad "git commit $*"
	same "commit $*" "$(in_git "$g" rev-parse HEAD)" "$(in_mg "$m" rev-parse HEAD)"
}
both() { (cd "$m" && eval "$1") && (cd "$g" && eval "$1"); }

export GIT_AUTHOR_DATE='1790000000 +0200' GIT_COMMITTER_DATE='1790000100 -0530'
commit_both -m first
both 'printf "more\n" >> a.txt && rm foo0 link && ln -s foo.c link && printf "new\n" > foo/new && chmod 644 bin/run.sh'
export GIT_AUTHOR_DATE='1791028800 +0000' GIT_COMMITTER_DATE='1791028800 +0000'  # single-digit day
commit_both -m 'second subject' -m "$(printf 'body one\na\tb')"
both 'printf "3\n" > three'
export GIT_AUTHOR_DATE='@1791032400 +1345' GIT_COMMITTER_DATE='1791032400 -1100'
commit_both -m "$(printf '\n\n  indented subject   \n\t\n\n\nlast line  \n\n')"
in_mg "$m" commit -m again >/dev/null 2>&1
same "unchanged tree: commit exits 1" 1 $?

# 4. git reads what mgit wrote
out=$(in_git "$m" fsck --strict --no-dangling 2>&1)
st=$?
if [ $st -eq 0 ] && [ -z "$out" ]; then ok; else bad "git fsck --strict on mgit repo ($st): $out"; fi
in_git "$m" log > "$tmp/want.log"
in_mg "$m" log > "$tmp/got.log"
same_files "log output matches git log" "$tmp/want.log" "$tmp/got.log"
same "log shows 3 commits" 3 "$(grep -c '^commit ' "$tmp/got.log")"
in_git "$m" cat-file blob HEAD:big.bin > "$tmp/big"
same_files "git reads a two-block stored object" "$fx/big.bin" "$tmp/big"

# 5. mgit reads what git wrote (real zlib, several compression levels)
for lvl in 0 1 9; do
	seq "$lvl" 150000 > "$f/seq$lvl"
	$GIT -C "$g" -c core.looseCompression=$lvl hash-object -w "$f/seq$lvl" >/dev/null
done
head -c 100000 /dev/urandom > "$f/rnd"
$GIT -C "$g" -c core.looseCompression=9 hash-object -w "$f/rnd" >/dev/null
[ -z "$(ls "$g/.git/objects/pack")" ] || bad "git repo has packfiles, so the loose-object comparison is void"
in_git "$g" cat-file --batch-all-objects --batch-check='%(objectname)' > "$tmp/objects"
n=0
while read -r o; do
	n=$((n + 1))
	in_git "$g" cat-file -p "$o" > "$tmp/want" || bad "git cat-file -p $o"
	if in_mg "$g" cat-file -p "$o" > "$tmp/got" && cmp -s "$tmp/want" "$tmp/got"; then ok; else bad "cat-file -p $o"; fi
	same "cat-file -t $o" "$(in_git "$g" cat-file -t "$o")" "$(in_mg "$g" cat-file -t "$o")"
done < "$tmp/objects"
if [ "$n" -ge 30 ]; then ok; else bad "only $n git objects compared"; fi

# 6. revisions and branches
short=$(in_git "$m" rev-parse --short=7 HEAD~1)
for r in HEAD HEAD~1 HEAD^ HEAD~2 HEAD^1 HEAD~0 HEAD^0 HEAD~1^ main refs/heads/main "$short"; do
	same "rev-parse $r" "$(in_git "$m" rev-parse "$r")" "$(in_mg "$m" rev-parse "$r")"
done
fails "rev-parse past the root commit" in_mg "$m" rev-parse HEAD~3
fails "rev-parse unknown name" in_mg "$m" rev-parse nosuch
fails "rev-parse path escape" in_mg "$m" rev-parse ../../etc/passwd
in_mg "$m" branch feature HEAD~1 || bad "branch feature HEAD~1"
in_mg "$m" branch topic/nested || bad "branch topic/nested"
same "branch start point" "$(in_git "$m" rev-parse HEAD~1)" "$(in_git "$m" rev-parse feature)"
same "branch at HEAD" "$(in_git "$m" rev-parse HEAD)" "$(in_git "$m" rev-parse topic/nested)"
fails "branch that already exists" in_mg "$m" branch feature
for name in 'bad..name' '-x' 'a b' 'x.lock' '.dot' 'end/' 'a@{b' 'HEAD'; do
	fails "branch name '$name' rejected" in_mg "$m" branch "$name"
done
same "only valid refs created" 3 "$(in_git "$m" for-each-ref | wc -l)"
in_git "$m" branch > "$tmp/want"
in_mg "$m" branch > "$tmp/got"
same_files "branch list" "$tmp/want" "$tmp/got"

# 7. packed-refs, as left behind by git gc or git pack-refs
in_git "$m" pack-refs --all
[ ! -e "$m/.git/refs/heads/main" ] || bad "pack-refs left main loose, so the packed-refs test is void"
same "rev-parse packed main" "$(in_git "$m" rev-parse main)" "$(in_mg "$m" rev-parse main)"
in_git "$m" branch > "$tmp/want"
in_mg "$m" branch > "$tmp/got"
same_files "branch list from packed-refs" "$tmp/want" "$tmp/got"
prev=$(in_git "$m" rev-parse HEAD)
printf 'four\n' > "$m/four"
export GIT_AUTHOR_DATE='1791036000 +0200' GIT_COMMITTER_DATE='1791036000 +0200'
in_mg "$m" commit -m 'fourth, onto a packed ref' >/dev/null || bad "commit onto packed ref"
same "parent is the packed tip" "$prev" "$(in_git "$m" rev-parse HEAD~1)"
same "git sees the new tip" "$(in_mg "$m" rev-parse HEAD)" "$(in_git "$m" rev-parse main)"

# 8. a held ref lock stops the update
before=$(in_git "$m" rev-parse main)
mkdir -p "$m/.git/refs/heads"
: > "$m/.git/refs/heads/main.lock"
printf 'five\n' > "$m/five"
fails "commit while the ref is locked" in_mg "$m" commit -m locked
same "locked ref unchanged" "$before" "$(in_git "$m" rev-parse main)"
rm -f "$m/.git/refs/heads/main.lock" "$m/five"

# 9. corrupt objects are refused (git fsck confirms each copy really is corrupt)
a=$(in_git "$m" rev-parse HEAD:a.txt)
b=$(in_git "$m" rev-parse HEAD:foo.c)
for kind in flip swap truncate; do
	c=$tmp/c-$kind
	cp -a "$m" "$c"
	p=$(objpath "$c" "$a")
	chmod u+w "$p"
	case $kind in
	flip) printf Z | dd of="$p" bs=1 seek=$(($(stat -c %s "$p") - 5)) conv=notrunc 2>/dev/null ;;
	swap) cp -f "$(objpath "$c" "$b")" "$p" ;;
	truncate) truncate -s 10 "$p" ;;
	esac
	fails "git fsck sees the $kind corruption" in_git "$c" fsck
	fails "mgit refuses the $kind object" in_mg "$c" cat-file -p "$a"
done

# The command must succeed and print nothing.
quiet() { name=$1; shift; out=$("$@" 2>&1); st=$?; if [ $st -eq 0 ] && [ -z "$out" ]; then ok "$name"; else bad "$name ($st): $(printf %s "$out" | head -5)"; fi; }
tab=$(printf '\t')
clean='nothing to commit, working tree clean'

# 10. git trusts the index mgit writes, and mgit reads the index git writes
# diff-files runs first: git status refreshes the index and would hide bad stat data
quiet "git diff-files accepts mgit's stat data" in_git "$m" diff-files
quiet "git status clean after an mgit commit" in_git "$m" status --porcelain
quiet "mgit's index equals HEAD" in_git "$m" diff-index --cached HEAD
same "mgit reads git's index" "$clean" "$(in_mg "$g" status | tail -n 1)"

# 11. status, diff and commit agree with git add -A, including ignore rules
v=$tmp/v2
mkdir -p "$v/src"
cd "$v" || exit 1
{
	printf '#include <stdio.h>\n\nstatic int helper(int x)\n{\n'
	for i in 1 2 3 4 5 6 7 8 9 10 11 12; do printf '\tint v%d = x + %d;\n' $i $i; done
	printf '\treturn x;\n}\n\nint main(void)\n{\n'
	for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do printf '\tprintf("line %d\\n");\n' $i; done
	printf '\treturn helper(0);\n}\n'
} > src/code.c
printf 'one\ntwo\nthree\n' > notes.txt
printf 'a\nb' > tail.txt
printf 'echo mode\n' > mode.sh
printf 'echo both\n' > both.sh
printf 'bye\n' > gone.txt
printf 'swap me\n' > swap
printf 'bin\000ary\n' > bin.dat
printf 'space\n' > 'sp ace.txt'
printf 'utf8\n' > 'uni-é.txt'
printf 'log\n' > tracked.log
ln -s notes.txt link
cd "$tmp" || exit 1
v2_changes() {
	# helper: changes 7 lines apart (two hunks); main: 6 lines apart (one hunk), git's merge boundary
	sed -i 's/int v3 = x + 3;/int v3 = x * 3;/; s/int v11 = x + 11;/int v11 = x * 11;/; s/printf("line 9\\n");/printf("line nine\\n");/' src/code.c
	awk '{ print } /line 15\\n/ { print "\tprintf(\"inserted\\n\");" }' src/code.c > src/code.new && mv src/code.new src/code.c
	printf 'four' >> notes.txt
	printf '\n' >> tail.txt
	chmod 755 mode.sh both.sh
	printf 'echo more\n' >> both.sh
	rm gone.txt link swap
	ln -s src/code.c link
	ln -s notes.txt swap
	: > empty-new
	printf 'bin\000ary2\n' > bin.dat
	printf 'new\000bin\n' > newbin
	printf 'space two\n' >> 'sp ace.txt'
	printf 'utf8 two\n' >> 'uni-é.txt'
	printf '*.o\n/build/\n!keep.o\ndocs/**/draft.md\n*.log\ncache/\n' > .gitignore
	mkdir -p cache sub
	printf 'c\n' > cache/x
	printf 'c\n' > sub/cache
	printf 'x\n' > x.o
	printf 'k\n' > keep.o
	mkdir -p build sub/deeper docs/a/b
	printf 'b\n' > build/out
	printf 'd\n' > docs/draft.md
	printf 'd\n' > docs/a/b/draft.md
	printf 'r\n' > docs/readme.md
	printf 'local.txt\n' > sub/.gitignore
	printf 'l\n' > sub/local.txt
	printf 'l\n' > sub/deeper/local.txt
	printf 'k\n' > sub/keep.txt
	printf 'more log\n' >> tracked.log
	printf 'o\n' > other.log
	printf 's\n' > secret.txt
	printf 'w\n' > x.swp
}
m=$tmp/s g=$tmp/t # the first pair of repositories is finished; commit_both and both act on these from here on
cp -a "$v" "$m"
cp -a "$v" "$g"
mg init "$m" >/dev/null || bad "mgit init"
$GIT init -q -b main "$g"
mkdir -p "$m/.git/info" "$XDG_CONFIG_HOME/git"
printf 'secret.txt\n' > "$m/.git/info/exclude"
printf 'secret.txt\n' >> "$g/.git/info/exclude"
printf '*.swp\n' > "$XDG_CONFIG_HOME/git/ignore"
export GIT_AUTHOR_DATE='1791100000 +0100' GIT_COMMITTER_DATE='1791100000 +0100'
commit_both -m 'v2 base'
both v2_changes
in_git "$g" add -A
in_git "$g" diff --cached --name-status --no-renames HEAD > "$tmp/want"
in_mg "$m" status | tail -n +2 > "$tmp/got"
same_files "status matches git add -A" "$tmp/want" "$tmp/got"
same "status header" "On branch main" "$(in_mg "$m" status | head -n 1)"
for p in x.o build/out docs/draft.md docs/a/b/draft.md sub/local.txt sub/deeper/local.txt other.log secret.txt x.swp cache/x; do
	if grep -q "$tab$p\$" "$tmp/got"; then bad "status lists ignored $p"; else ok; fi
done
for p in keep.o sub/keep.txt docs/readme.md tracked.log .gitignore sub/.gitignore sub/cache; do
	if grep -q "$tab$p\$" "$tmp/got"; then ok; else bad "status misses $p"; fi
done
in_git "$g" diff --cached --no-renames HEAD > "$tmp/want"
in_mg "$m" diff > "$tmp/got"
same_files "diff matches git diff" "$tmp/want" "$tmp/got"
commit_both -m 'v2 changes'
quiet "git diff-files clean after the second commit" in_git "$m" diff-files
quiet "git status clean after the second commit" in_git "$m" status --porcelain
same "mgit status clean after the second commit" "$clean" "$(in_mg "$m" status | tail -n 1)"

# 12. diffs are minimal (against an LCS computed in awk) and reverse cleanly with git apply -R
# lcs_cost OLD NEW: the least number of - and + lines any patch from OLD to NEW can have, n + m - 2 * LCS, from the
# textbook dynamic programme kept in one row (L[j] is the LCS of the lines so far of OLD and the first j of NEW)
lcs_cost() {
	awk 'NR == FNR { a[++n] = $0; next } { b[++m] = $0 }
	END {
		for (j = 0; j <= m; j++) L[j] = 0
		for (i = 1; i <= n; i++) {
			x = a[i]; d = 0
			for (j = 1; j <= m; j++) {
				u = L[j]
				L[j] = x == b[j] ? d + 1 : (u > L[j - 1] ? u : L[j - 1])
				d = u
			}
		}
		print n + m - 2 * L[m]
	}' "$1" "$2"
}
for seed in 1 2 3; do
	awk -v s=$seed 'BEGIN { srand(s); for (i = 0; i < 300; i++) print substr("aabbc", int(rand() * 5) + 1, 1) }' > "$m/rep$seed.txt"
done
in_mg "$m" commit -m 'repetitive files' >/dev/null || bad "commit repetitive files"
for seed in 1 2 3; do
	cp "$m/rep$seed.txt" "$tmp/old$seed"
	awk -v s=$((seed + 10)) 'BEGIN { srand(s) } { r = rand(); if (r < 0.1) next; print; if (r > 0.9) print substr("abcd", int(rand() * 4) + 1, 1) }' \
		"$tmp/old$seed" > "$m/rep$seed.txt"
done
rm "$m/notes.txt" "$m/link"
printf 'was a link\n' > "$m/link"
printf 'n\n' > "$m/fresh.txt"
chmod 644 "$m/both.sh"
in_mg "$m" diff > "$tmp/patch"
for seed in 1 2 3; do
	got=$(awk -v f="a/rep$seed.txt" '$1 == "diff" { on = $3 == f; next } on && /^[-+]/ && !/^(---|\+\+\+) / { c++ } END { print c + 0 }' "$tmp/patch")
	same "rep$seed.txt diff is minimal" "$(lcs_cost "$tmp/old$seed" "$m/rep$seed.txt")" "$got"
done
r=$tmp/random
mkdir -p "$r/repo"
mg init "$r/repo" >/dev/null
bad_min=0 bad_rev=0 i=0
while [ $i -lt 300 ] && [ $((bad_min + bad_rev)) -eq 0 ]; do
	i=$((i + 1))
	awk -v s=$i 'BEGIN { srand(s); n = int(rand() * 60) + 1; for (k = 0; k < n; k++) print substr("aab", int(rand() * 3) + 1, 1) }' > "$r/repo/f"
	in_mg "$r/repo" commit -m base >/dev/null 2>&1
	cp "$r/repo/f" "$r/old"
	awk -v s=$((i + 100000)) 'BEGIN { srand(s) } { x = rand(); if (x < 0.3) next; print; if (x > 0.7) print substr("abc", int(rand() * 3) + 1, 1) } END { if (rand() < 0.5) print "a" }' "$r/old" > "$r/repo/f"
	[ -s "$r/repo/f" ] || echo a > "$r/repo/f"
	cp "$r/repo/f" "$r/new"
	in_mg "$r/repo" diff > "$r/p"
	got=$(awk '/^[-+]/ && !/^(---|\+\+\+) / { c++ } END { print c + 0 }' "$r/p")
	[ "$got" = "$(lcs_cost "$r/old" "$r/new")" ] || bad_min=$((bad_min + 1))
	if [ -s "$r/p" ]; then (cd "$r/repo" && $GIT apply -R "$r/p") 2>/dev/null; fi
	cmp -s "$r/repo/f" "$r/old" || bad_rev=$((bad_rev + 1))
	cp "$r/new" "$r/repo/f"
done
same "random diffs are minimal (stops at the first bad case of 300)" 0 "$bad_min"
same "random diffs reverse with git apply -R" 0 "$bad_rev"
cp -a "$m" "$tmp/rt"
(cd "$tmp/rt" && $GIT apply -R "$tmp/patch") || bad "git apply -R of mgit's patch"
same "the patch reverses to HEAD" "$clean" "$(in_mg "$tmp/rt" status | tail -n 1)"
in_mg "$m" commit -m 'edits' >/dev/null || bad "commit edits"

# 13. checkout
c1=$(in_mg "$m" rev-parse HEAD)
in_mg "$m" branch side || bad "branch side"
printf 'main only\n' > "$m/main-only.txt"
rm "$m/tail.txt"
printf 'changed\n' >> "$m/src/code.c"
mkdir "$m/fd"
printf 'inner\n' > "$m/fd/inner"
in_mg "$m" commit -m 'main moves on' >/dev/null || bad "commit on main"
in_mg "$m" checkout side >/dev/null || bad "checkout side"
same "HEAD follows side" refs/heads/side "$(in_git "$m" symbolic-ref HEAD)"
same "side is at the branch point" "$c1" "$(in_git "$m" rev-parse HEAD)"
quiet "git diff-files clean on side" in_git "$m" diff-files
quiet "git status clean on side" in_git "$m" status --porcelain
if [ ! -e "$m/main-only.txt" ] && [ -f "$m/tail.txt" ] && [ ! -e "$m/fd" ]; then ok; else bad "side's files not in place"; fi
printf 'fd is a file here\n' > "$m/fd"
printf 'side\n' > "$m/side-only.txt"
in_mg "$m" commit -m 'side work' >/dev/null || bad "commit on side"
in_mg "$m" checkout main >/dev/null || bad "checkout main (file fd becomes directory fd/)"
if [ -f "$m/fd/inner" ] && [ ! -e "$m/side-only.txt" ]; then ok; else bad "main's files not in place"; fi
quiet "git status clean on main" in_git "$m" status --porcelain
in_mg "$m" checkout side >/dev/null || bad "checkout side (directory fd/ becomes file fd)"
if [ -f "$m/fd" ]; then ok; else bad "fd is not a file on side"; fi
in_mg "$m" checkout main >/dev/null || bad "checkout main again"
printf 'local edit\n' >> "$m/sp ace.txt"
in_mg "$m" checkout side >/dev/null || bad "checkout with an unrelated local change"
same "an unrelated local change is carried over" "M${tab}sp ace.txt" "$(in_mg "$m" status | tail -n +2)"
in_mg "$m" checkout main >/dev/null || bad "checkout main with the local change"
in_git "$m" checkout -q -- 'sp ace.txt'
printf 'mine\n' >> "$m/src/code.c"
before=$(cksum < "$m/src/code.c")
fails "checkout refuses to overwrite a local change" in_mg "$m" checkout side
same "HEAD unchanged after the refusal" refs/heads/main "$(in_git "$m" symbolic-ref HEAD)"
same "the local change is kept" "$before" "$(cksum < "$m/src/code.c")"
in_git "$m" checkout -q -- src/code.c
printf 'in the way\n' > "$m/side-only.txt"
fails "checkout refuses to overwrite an untracked file" in_mg "$m" checkout side
same "the untracked file is kept" "in the way" "$(cat "$m/side-only.txt")"
rm "$m/side-only.txt"
mkdir "$m/sl"
printf 'x\n' > "$m/sl/x"
in_mg "$m" commit -m 'add sl/x' >/dev/null || bad "commit sl/x"
in_mg "$m" checkout side >/dev/null || bad "checkout side before the symlink test"
mkdir "$tmp/outside"
ln -s "$tmp/outside" "$m/sl"
fails "checkout refuses to write through a symlinked directory" in_mg "$m" checkout main
same "the refused checkout changed nothing" "A${tab}sl" "$(in_mg "$m" status | tail -n +2)"
if [ -z "$(ls -A "$tmp/outside")" ]; then ok; else bad "checkout wrote outside the working tree"; fi
rm "$m/sl"
in_mg "$m" checkout main >/dev/null || bad "checkout main after the symlink test"
in_mg "$m" checkout HEAD~1 >/dev/null || bad "detached checkout"
same "detached at main~1" "$(in_git "$m" rev-parse main~1)" "$(in_git "$m" rev-parse HEAD)"
fails "HEAD is detached" in_git "$m" symbolic-ref -q HEAD
quiet "git status clean when detached" in_git "$m" status --porcelain
in_mg "$m" checkout main >/dev/null || bad "checkout main after detaching"

# 14. push and pull, fast-forward only
b=$tmp/bare.git
$GIT init -q --bare -b main "$b"
in_mg "$m" push "$b" main >/dev/null || bad "push to a bare repository"
same "the bare repository has main" "$(in_mg "$m" rev-parse main)" "$($GIT -C "$b" rev-parse main)"
quiet "git fsck on the pushed repository" $GIT -C "$b" fsck --strict --no-dangling
mg init "$tmp/c" >/dev/null || bad "mgit init c"
in_mg "$tmp/c" pull "$b" main >/dev/null || bad "pull into an empty repository"
same "pull checked out main" "$(in_mg "$m" rev-parse main)" "$(in_mg "$tmp/c" rev-parse HEAD)"
quiet "git diff-files clean after the pull" in_git "$tmp/c" diff-files
quiet "git status clean after the pull" in_git "$tmp/c" status --porcelain
quiet "index equals HEAD after the pull" in_git "$tmp/c" diff-index --cached HEAD
same "mgit status clean after the pull" "$clean" "$(in_mg "$tmp/c" status | tail -n 1)"
printf 'more\n' >> "$m/fresh.txt"
in_mg "$m" commit -m 'for the push' >/dev/null || bad "commit for the push"
in_mg "$m" push "$b" >/dev/null || bad "fast-forward push"
in_mg "$tmp/c" pull "$b" >/dev/null || bad "fast-forward pull"
same "pull fast-forwarded" "$(in_mg "$m" rev-parse main)" "$(in_mg "$tmp/c" rev-parse HEAD)"
same "pulled content" "$(cat "$m/fresh.txt")" "$(cat "$tmp/c/fresh.txt")"
printf 'c side\n' > "$tmp/c/c-only.txt"
in_mg "$tmp/c" commit -m 'c diverges' >/dev/null || bad "commit in c"
printf 'm side\n' > "$m/m-only.txt"
in_mg "$m" commit -m 'm diverges' >/dev/null || bad "commit in m"
in_mg "$m" push "$b" >/dev/null || bad "push m's divergent commit"
before=$($GIT -C "$b" rev-parse main)
fails "non-fast-forward push rejected" in_mg "$tmp/c" push "$b"
same "bare repository unchanged by the rejected push" "$before" "$($GIT -C "$b" rev-parse main)"
fails "pull refuses diverged history" in_mg "$tmp/c" pull "$b"
case $(in_mg "$tmp/c" push "$m" main 2>&1) in
*"checked out"*) ok ;;
*) bad "push to a checked-out branch was not refused as such" ;;
esac
mg init "$tmp/d" >/dev/null || bad "mgit init d"
in_mg "$tmp/d" pull "$b" >/dev/null || bad "pull into d"
printf 'm again\n' >> "$m/m-only.txt"
in_mg "$m" commit -m 'm again' >/dev/null || bad "commit m again"
in_mg "$m" push "$b" >/dev/null || bad "push m again"
printf 'd edit\n' >> "$tmp/d/m-only.txt"
fails "pull refuses to overwrite a local change" in_mg "$tmp/d" pull "$b"
same "the local change survives the refused pull" "d edit" "$(tail -n 1 "$tmp/d/m-only.txt")"

# 15. repositories git has packed: OFS_DELTA (gc), REF_DELTA (repack without offsets), and a clone from a bundle
pk=$tmp/packsrc
mkdir -p "$pk"
$GIT init -q -b main "$pk"
seq 1 30000 > "$pk/big.txt" # over 64 KiB, so deltas carry copy instructions of the 0x10000 default size
printf 'bin\000ary\n' > "$pk/bin.dat"
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
	sed -i "${i}s/.*/changed $i/" "$pk/big.txt"
	printf 'line %d\n' $i >> "$pk/small.txt"
	[ $i -eq 8 ] && $GIT -C "$pk" branch side
	$GIT -C "$pk" add -A
	$GIT -C "$pk" commit -q -m "commit $i"
done
$GIT -C "$pk" checkout -q side
printf 'side\n' > "$pk/side.txt"
$GIT -C "$pk" add -A
$GIT -C "$pk" commit -q -m 'side work'
$GIT -C "$pk" checkout -q main
$GIT -C "$pk" merge -q --no-ff -m 'merge side' side
$GIT -C "$pk" tag -a -m 'a tag' v1 HEAD~2
# Counts the pack entries of a type (6 OFS_DELTA, 7 REF_DELTA) from each entry's first byte.
pack_types() {
	p=$(ls "$1"/.git/objects/pack/*.pack)
	$GIT verify-pack -v "${p%.pack}.idx" | awk '$2 ~ /^(commit|tree|blob|tag)$/ { print $5 }' |
		while read -r off; do echo $(( ($(od -An -tu1 -j "$off" -N1 "$p") >> 4) & 7 )); done | grep -c "^$2\$"
}
cp -a "$pk" "$tmp/ofs"
$GIT -C "$tmp/ofs" gc -q --aggressive
cp -a "$pk" "$tmp/ref"
$GIT -C "$tmp/ref" -c repack.useDeltaBaseOffset=false repack -q -a -d -f
$GIT -C "$pk" bundle create -q "$tmp/all.bundle" --all
$GIT clone -q "$tmp/all.bundle" "$tmp/cloned"
# several packs and a multi-pack-index, the layout git's own maintenance leaves
cp -a "$pk" "$tmp/multi"
$GIT -C "$tmp/multi" repack -q -d
$GIT -C "$tmp/multi" checkout -q -b extra
printf 'more\n' >> "$tmp/multi/small.txt"
$GIT -C "$tmp/multi" commit -q -am 'after the first pack'
$GIT -C "$tmp/multi" checkout -q main
$GIT -C "$tmp/multi" repack -q -d
$GIT -C "$tmp/multi" multi-pack-index write
same "multi: two packs" 2 "$(ls "$tmp/multi"/.git/objects/pack/*.pack | wc -l)"
for v in ofs ref cloned multi; do
	same "$v: every object packed" "count: 0" "$($GIT -C "$tmp/$v" count-objects -v | grep '^count:')"
done
if [ "$(pack_types "$tmp/ofs" 6)" -gt 0 ]; then ok; else bad "gc made no OFS_DELTA entries, so that test is void"; fi
if [ "$(pack_types "$tmp/ref" 7)" -gt 0 ]; then ok; else bad "repack made no REF_DELTA entries, so that test is void"; fi
for v in ofs ref cloned multi; do
	r=$tmp/$v
	n=0 badn=0
	for o in $(in_git "$r" cat-file --batch-all-objects --batch-check='%(objectname)'); do
		n=$((n + 1))
		in_git "$r" cat-file -p "$o" > "$tmp/want"
		if ! in_mg "$r" cat-file -p "$o" > "$tmp/got" 2>&1 || ! cmp -s "$tmp/want" "$tmp/got" ||
			[ "$(in_git "$r" cat-file -t "$o")" != "$(in_mg "$r" cat-file -t "$o")" ]; then
			badn=$((badn + 1))
		fi
	done
	same "$v: all $n packed objects read as git reads them" 0 "$badn"
	if [ "$n" -ge 60 ]; then ok; else bad "$v: only $n objects"; fi
	in_git "$r" log > "$tmp/want"
	in_mg "$r" log > "$tmp/got"
	same_files "$v: log matches git log (every parent, newest first)" "$tmp/want" "$tmp/got"
	in_git "$r" log --first-parent > "$tmp/want"
	in_mg "$r" log --first-parent > "$tmp/got"
	same_files "$v: log --first-parent matches git's" "$tmp/want" "$tmp/got"
	short=$(in_git "$r" rev-parse --short=7 HEAD~4)
	for rev in HEAD HEAD^2 v1 "$short"; do
		same "$v: rev-parse $rev" "$(in_git "$r" rev-parse "$rev")" "$(in_mg "$r" rev-parse "$rev")"
	done
	same "$v: status on git's checkout" "$clean" "$(in_mg "$r" status | tail -n 1)"
	in_mg "$r" cat-file -e "$(in_git "$r" rev-parse HEAD~5)"
	same "$v: cat-file -e finds a packed object" 0 $?
done
in_git "$tmp/cloned" branch > "$tmp/want"
in_mg "$tmp/cloned" branch > "$tmp/got"
same_files "cloned: branch list" "$tmp/want" "$tmp/got"

# 16. writing on top of packs: checkout, commit, pull out of and push from a packed repository
r=$tmp/cloned
in_git "$r" branch -q side origin/side
in_mg "$r" checkout side >/dev/null || bad "checkout side in a packed clone"
quiet "packed: git diff-files clean on side" in_git "$r" diff-files
quiet "packed: git status clean on side" in_git "$r" status --porcelain
in_mg "$r" checkout main >/dev/null || bad "checkout main in a packed clone"
printf 'mgit was here\n' >> "$r/small.txt"
in_mg "$r" commit -m 'loose on top of a pack' >/dev/null || bad "commit in a packed clone"
out=$(in_git "$r" fsck --strict --no-dangling 2>&1)
if [ $? -eq 0 ] && [ -z "$out" ]; then ok; else bad "packed: git fsck after an mgit commit: $out"; fi
mg init "$tmp/fresh" >/dev/null || bad "mgit init fresh"
in_mg "$tmp/fresh" pull "$tmp/ofs" main >/dev/null || bad "pull out of a packed repository"
same "pull from packs checked out main" "$(in_git "$tmp/ofs" rev-parse main)" "$(in_mg "$tmp/fresh" rev-parse HEAD)"
out=$(in_git "$tmp/fresh" fsck --strict --no-dangling 2>&1)
if [ $? -eq 0 ] && [ -z "$out" ]; then ok; else bad "fsck after pulling from packs: $out"; fi
$GIT init -q --bare "$tmp/bare2.git"
in_mg "$r" push "$tmp/bare2.git" main >/dev/null || bad "push from a packed clone"
quiet "fsck of a repository pushed from packs" $GIT -C "$tmp/bare2.git" fsck --strict --no-dangling
$GIT -C "$tmp/ofs" worktree add -q "$tmp/wt" side 2>/dev/null
in_git "$tmp/ofs" branch > "$tmp/want"
in_mg "$tmp/ofs" branch > "$tmp/got"
same_files "branch marks a branch checked out in a linked worktree" "$tmp/want" "$tmp/got"
if grep -q '^+ side$' "$tmp/got"; then ok; else bad "no worktree branch in the fixture"; fi
# far more delta bases than the 256 cache slots, all read by one checkout
mr=$tmp/many
$GIT init -q -b main "$mr"
awk -v d="$mr" 'BEGIN { for (i = 0; i < 600; i++) { f = d "/f" i; for (j = 0; j < 20; j++) print "file " i " line " j > f; close(f) } }'
$GIT -C "$mr" add -A
$GIT -C "$mr" commit -q -m 'many files'
awk -v d="$mr" 'BEGIN { for (i = 0; i < 600; i++) { f = d "/f" i; for (j = 0; j < 20; j++) print (j == 10 ? "edited " i : "file " i " line " j) > f; close(f) } }'
$GIT -C "$mr" commit -q -am 'many edits'
$GIT -C "$mr" gc -q --aggressive || bad "gc of the many-files repository"
p=$(ls "$mr"/.git/objects/pack/*.pack)
deltas=$($GIT verify-pack -v "${p%.pack}.idx" | awk 'NF == 7' | wc -l)
if [ "$deltas" -ge 512 ]; then ok; else bad "only $deltas deltas, too few to share cache slots"; fi
in_mg "$mr" checkout HEAD~1 >/dev/null || bad "checkout of 600 deltified files"
mkdir "$tmp/many-want"
$GIT -C "$mr" archive HEAD | tar -xmf - -C "$tmp/many-want"
if diff -r --exclude=.git "$tmp/many-want" "$mr" >/dev/null; then ok; else bad "files rebuilt from deltas differ from git archive"; fi
in_mg "$mr" checkout main >/dev/null || bad "checkout main of 600 files"

# 17. corrupt packs are refused (git fsck confirms each copy is corrupt)
p=$(ls "$tmp/ofs"/.git/objects/pack/*.pack)
$GIT verify-pack -v "${p%.pack}.idx" > "$tmp/vp"
plain=$(awk 'NF == 5 && $2 == "blob" { print $1; exit }' "$tmp/vp")
deltified=$(awk 'NF == 7 && $2 == "blob" { print $1; exit }' "$tmp/vp")
base=$(awk -v d="$deltified" '$1 == d { print $7 }' "$tmp/vp")
for kind in plain base; do
	c=$tmp/pc-$kind
	cp -a "$tmp/ofs" "$c"
	cp_pack=$(ls "$c"/.git/objects/pack/*.pack)
	chmod u+w "$cp_pack"
	if [ $kind = plain ]; then target=$plain read_id=$plain; else target=$base read_id=$deltified; fi
	set -- $(awk -v t="$target" '$1 == t { print $5, $4 }' "$tmp/vp")
	printf '\377' | dd of="$cp_pack" bs=1 seek=$(($1 + $2 - 3)) conv=notrunc 2>/dev/null
	fails "git fsck sees the corrupt $kind entry" in_git "$c" fsck
	fails "mgit refuses an object whose $kind entry is corrupt" in_mg "$c" cat-file -p "$read_id"
done
# an index entry pointing at another blob: the data inflates cleanly, so only the object hash can tell
c=$tmp/pc-idx
cp -a "$tmp/ofs" "$c"
idx=$(ls "$c"/.git/objects/pack/*.idx)
chmod u+w "$idx"
$GIT -C "$c" show-index < "$idx" > "$tmp/si"
other=$(awk -v p="$plain" 'NF == 5 && $2 == "blob" && $1 != p { print $1; exit }' "$tmp/vp")
k=$(awk -v p="$plain" '$2 == p { print NR - 1 }' "$tmp/si")
off=$(awk -v o="$other" '$2 == o { print $1 }' "$tmp/si")
printf "$(printf '\\%03o\\%03o\\%03o\\%03o' $((off >> 24 & 255)) $((off >> 16 & 255)) $((off >> 8 & 255)) $((off & 255)))" |
	dd of="$idx" bs=1 seek=$((8 + 1024 + $(wc -l < "$tmp/si") * 24 + 4 * k)) conv=notrunc 2>/dev/null
fails "git fsck sees the redirected index entry" in_git "$c" fsck
fails "mgit refuses a packed object whose content has another id" in_mg "$c" cat-file -p "$plain"

# 18. commit -- PATH...: HEAD's tree with the named paths as the working tree has them, everything else left alone
m=$tmp/pm g=$tmp/pg # commit_both and both act on these from here on
mkdir -p "$m/keep/sub" "$m/other"
cd "$m" || exit 1
printf 'a\n' > keep/a.txt
printf 'b\n' > keep/sub/b.txt
printf 'gone\n' > keep/gone.txt
printf 'gone2\n' > keep/sub/gone2.txt
printf '*.tmp\n' > keep/.gitignore
printf 'top\n' > top.txt
mkdir keep-out # shares a prefix with keep but is not inside it
printf 'ko\n' > keep-out/x.txt
printf 'c\n' > other/c.txt
printf 'd\n' > other/d.txt
printf 'notes\n' > notes.md
printf 'a file for now\n' > fd
printf 'echo\n' > mode.sh
cd "$tmp" || exit 1
cp -a "$m" "$g"
mg init "$m" >/dev/null || bad "mgit init pm"
$GIT init -q -b main "$g"
export GIT_AUTHOR_DATE='1792000000 +0000' GIT_COMMITTER_DATE='1792000000 +0000'
commit_both -m 'v4 base'
both 'printf "a2\n" >> keep/a.txt && rm keep/gone.txt keep/sub/gone2.txt && printf "new\n" > keep/new.txt && printf "t\n" > keep/x.tmp && chmod 755 keep/sub/b.txt && printf "top2\n" >> top.txt && rm other/c.txt && printf "n\n" > other/new.txt && printf "notes2\n" >> notes.md && rm fd && mkdir fd && printf "inner\n" > fd/inner && chmod 755 mode.sh && printf "ko2\n" >> keep-out/x.txt'
export GIT_AUTHOR_DATE='1792000100 +0000' GIT_COMMITTER_DATE='1792000200 +0000'
au='P A Thor <pa@example.com>'
out=$(in_mg "$m" commit -q --author "$au" -m 'named paths' -- keep notes.md fd/inner 2>&1) || bad "mgit commit -- keep notes.md fd/inner"
{ in_git "$g" add -- keep notes.md fd/inner && in_git "$g" commit -q --author "$au" -m 'named paths' -- keep notes.md fd/inner; } || bad "git commit -- keep notes.md fd/inner"
same "path-limited commit: the commit git makes" "$(in_git "$g" rev-parse HEAD)" "$(in_mg "$m" rev-parse HEAD)"
same "path-limited commit: --author sets the author, not the committer" "P A Thor <pa@example.com> C O Mitter" "$(in_git "$m" log -1 --format='%an <%ae> %cn')"
[ -z "$out" ] && ok "commit -q prints nothing" || bad "commit -q printed: $out"
out=$(in_git "$m" fsck --strict --no-dangling 2>&1)
if [ $? -eq 0 ] && [ -z "$out" ]; then ok "git fsck --strict accepts a path-limited commit"; else bad "git fsck after a path-limited commit: $out"; fi
in_git "$g" diff-files --name-status > "$tmp/want"
in_git "$m" diff-files --name-status > "$tmp/got"
same_files "path-limited commit: git diff-files sees what it sees after git's (index updated for the named paths only)" "$tmp/want" "$tmp/got"
in_git "$g" status --porcelain > "$tmp/want"
in_git "$m" status --porcelain > "$tmp/got"
same_files "path-limited commit: git status as after git's" "$tmp/want" "$tmp/got"
same "path-limited commit: the other changes stay uncommitted" " D other/c.txt| M keep-out/x.txt| M mode.sh| M top.txt|?? other/new.txt" "$(LC_ALL=C sort "$tmp/got" | paste -sd'|' -)"
fails "path-limited commit: a deletion in a named directory is recorded" in_git "$m" cat-file -e HEAD:keep/gone.txt
fails "path-limited commit: a deletion in a named directory's subdirectory is recorded" in_git "$m" cat-file -e HEAD:keep/sub/gone2.txt
same "path-limited commit: a new file in a named directory is added" "new" "$(in_git "$m" show HEAD:keep/new.txt)"
fails "path-limited commit: an ignored file in a named directory stays out" in_git "$m" cat-file -e HEAD:keep/x.tmp
same "path-limited commit: a mode change in a named directory is recorded" 100755 "$(in_git "$m" ls-tree HEAD keep/sub/b.txt | cut -c1-6)"
same "path-limited commit: a changed file outside the paths keeps HEAD's content" "$(in_git "$m" rev-parse HEAD~1:top.txt)" "$(in_git "$m" rev-parse HEAD:top.txt)"
same "path-limited commit: a deleted file outside the paths stays in the tree" "$(in_git "$m" rev-parse HEAD~1:other/c.txt)" "$(in_git "$m" rev-parse HEAD:other/c.txt)"
same "path-limited commit: a file replaced by a directory, as git add replaces it" "tree inner" "$(in_git "$m" cat-file -t HEAD:fd) $(in_git "$m" show HEAD:fd/inner)"
same "mgit status lists what the path-limited commit left" "M${tab}keep-out/x.txt|M${tab}mode.sh|D${tab}other/c.txt|A${tab}other/new.txt|M${tab}top.txt" \
	"$(in_mg "$m" status | tail -n +2 | paste -sd'|' -)"
before=$(in_mg "$m" rev-parse HEAD)
in_mg "$m" commit -m again -- keep notes.md >/dev/null 2>&1
same "commit of unchanged paths exits 1 while other paths changed" 1 $?
fails "commit naming a path that matches nothing is refused whole" in_mg "$m" commit -m x -- top.txt nosuch
printf 'w\n' > "$m/w*"
fails "commit of a path with a wildcard is refused, even where a file has that name" in_mg "$m" commit -m x -- 'w*'
rm -f "$m/w*"
fails "commit of a path outside the working tree is refused" in_mg "$m" commit -m x -- ../top.txt
fails "--author without <email> is refused" in_mg "$m" commit --author nobody -m x -- top.txt
same "refused commits leave HEAD alone" "$before" "$(in_mg "$m" rev-parse HEAD)"
export GIT_AUTHOR_DATE='1792000300 +0000' GIT_COMMITTER_DATE='1792000300 +0000'
(cd "$m/other" && mg commit -q -m 'from a subdirectory' -- c.txt ../top.txt) || bad "mgit commit from other/"
(cd "$g/other" && $GIT add -- c.txt ../top.txt && $GIT commit -q -m 'from a subdirectory' -- c.txt ../top.txt) || bad "git commit from other/"
same "paths are read from the current directory, .. included" "$(in_git "$g" rev-parse HEAD)" "$(in_mg "$m" rev-parse HEAD)"
in_git "$g" status --porcelain > "$tmp/want"
in_git "$m" status --porcelain > "$tmp/got"
same_files "git status after the commit from a subdirectory" "$tmp/want" "$tmp/got"
export GIT_AUTHOR_DATE='1792000400 +0000' GIT_COMMITTER_DATE='1792000400 +0000'
commit_both -m 'the rest, all paths'
quiet "git status clean after the whole-tree commit" in_git "$m" status --porcelain

# 19. diff --quiet, --name-only and --stat: git add then git diff --cached, as a script checking staged changes does,
# on the same trees
diff_cases() {
	sed -i 's/^a2$/a3/' keep/a.txt
	rm keep/sub/b.txt
	printf 'n2\n' >> other/new.txt
	seq 1 300 > keep/sub/long-numbers-file-name-to-push-the-graph.txt
	mkdir -p very/long/directory/name/that/goes/on/and/on
	seq 1 40 > very/long/directory/name/that/goes/on/and/on/numbers-file-with-a-long-name.txt
	printf 'bin\000ary\n' > keep/bin.dat
	printf 'mode\000only\n' > keep/bin2.dat
	printf 'q\n' > 'keep/uni-é.txt'
	: > keep/empty
	chmod 644 mode.sh
	rm notes.md
	ln -s top.txt notes.md
}
both diff_cases
export GIT_AUTHOR_DATE='1792000500 +0000' GIT_COMMITTER_DATE='1792000500 +0000'
commit_both -m 'diff base'
diff_more() {
	seq 1 3 300 > keep/sub/long-numbers-file-name-to-push-the-graph.txt
	seq 5 44 > very/long/directory/name/that/goes/on/and/on/numbers-file-with-a-long-name.txt
	printf 'bin\000ary, longer\n' > keep/bin.dat
	printf 'new\000bin\n' > keep/newbin
	printf 'q2\n' >> 'keep/uni-é.txt'
	rm keep/empty
	chmod 755 mode.sh keep/bin2.dat
	rm notes.md
	printf 'notes again\n' > notes.md
	printf 'top3\n' >> top.txt
	printf 'u\n' > untracked.txt
}
both diff_more
unset COLUMNS
for spec in "" "keep very" "keep/sub/long-numbers-file-name-to-push-the-graph.txt" mode.sh; do
	in_git "$g" add -A -- $spec
	in_git "$g" diff --cached --name-only -- $spec > "$tmp/want"
	in_mg "$m" diff --name-only -- $spec > "$tmp/got"
	same_files "diff --name-only as git's, paths [$spec]" "$tmp/want" "$tmp/got"
	in_git "$g" diff --cached --stat -- $spec > "$tmp/want"
	in_mg "$m" diff --stat -- $spec > "$tmp/got"
	same_files "diff --stat as git's, paths [$spec]" "$tmp/want" "$tmp/got"
	in_git "$g" diff --cached --no-renames -- $spec > "$tmp/want"
	in_mg "$m" diff -- $spec > "$tmp/got"
	same_files "diff patch as git's, paths [$spec]" "$tmp/want" "$tmp/got"
	in_git "$g" diff --cached --quiet -- $spec
	want=$?
	in_mg "$m" diff --quiet -- $spec > "$tmp/got"
	same "diff --quiet exit status as git's, paths [$spec]" "$want" "$?"
	[ -s "$tmp/got" ] && bad "diff --quiet printed something" || ok "diff --quiet prints nothing, paths [$spec]"
	in_git "$g" reset -q
done
same "diff --stat names the binary files, one changed only in mode" 3 "$(in_mg "$m" diff --stat | grep -c -E '[|] +Bin( |$)')"
for cols in 40 50 200; do
	in_git "$g" add -A
	COLUMNS=$cols in_git "$g" diff --cached --stat > "$tmp/want"
	COLUMNS=$cols in_mg "$m" diff --stat > "$tmp/got"
	same_files "diff --stat as git's at COLUMNS=$cols" "$tmp/want" "$tmp/got"
	in_git "$g" reset -q
done
in_mg "$m" diff --quiet -- fd
same "diff --quiet exits 0 for unchanged paths" 0 $?
in_mg "$m" diff --stat -- fd > "$tmp/got"
[ -s "$tmp/got" ] && bad "diff --stat of unchanged paths printed something" || ok "diff --stat of unchanged paths prints nothing"
fails "diff takes one of --quiet, --name-only, --stat" in_mg "$m" diff --stat --name-only
both 'mv very/long/directory/name/that/goes/on/and/on/numbers-file-with-a-long-name.txt moved.txt'
in_git "$g" add -A
in_git "$g" diff --cached --no-renames --stat > "$tmp/want"
in_git "$g" reset -q
in_mg "$m" diff --stat > "$tmp/got"
same_files "no rename detection: a moved file is a deletion and an addition, as git's --no-renames" "$tmp/want" "$tmp/got"
export GIT_AUTHOR_DATE='1792000600 +0000' GIT_COMMITTER_DATE='1792000600 +0000'
commit_both -m 'diff cases'
in_mg "$m" diff --quiet
same "diff --quiet exits 0 on a clean tree" 0 $?
# commit writes git's reflog lines, so HEAD@{n} and HEAD@{<time>} read mgit's commits
grep -v "	reset: moving to HEAD$" "$g/.git/logs/HEAD" > "$tmp/want" # the git side's own resets in section 19
same_files "reflog of HEAD as git writes it, over the commits of sections 18 and 19" "$tmp/want" "$m/.git/logs/HEAD"
same_files "reflog of the branch as git writes it" "$g/.git/logs/refs/heads/main" "$m/.git/logs/refs/heads/main"
same "the reflog has one line per commit of sections 18 and 19" 6 "$(wc -l < "$m/.git/logs/HEAD")"
same "HEAD@{2} through mgit's reflog" "$(in_git "$m" rev-parse HEAD~2)" "$(in_git "$m" rev-parse 'HEAD@{2}')"
same "HEAD@{<time>} through mgit's reflog, as through git's" "$(in_git "$g" rev-parse 'HEAD@{1792000450}')" "$(in_git "$m" rev-parse 'HEAD@{1792000450}')"
for t in mg git; do
	$GIT init -q -b main "$tmp/nolog-$t"
	$GIT -C "$tmp/nolog-$t" config core.logAllRefUpdates false
	printf 'x\n' > "$tmp/nolog-$t/f"
done
in_mg "$tmp/nolog-mg" commit -q -m x || bad "mgit commit with logAllRefUpdates false"
(cd "$tmp/nolog-git" && $GIT add -A && $GIT commit -q -m x) || bad "git commit with logAllRefUpdates false"
same "core.logAllRefUpdates=false: no reflog made, as git" "absent absent" \
	"$([ -e "$tmp/nolog-git/.git/logs/HEAD" ] && echo present || echo absent) $([ -e "$tmp/nolog-mg/.git/logs/HEAD" ] && echo present || echo absent)"

# 20. rev-parse --short: git's length, which grows with the packed object count, and unique prefixes
same "rev-parse --short HEAD" "$(in_git "$m" rev-parse --short HEAD)" "$(in_mg "$m" rev-parse --short HEAD)"
same "rev-parse --short=12 HEAD~1" "$(in_git "$m" rev-parse --short=12 HEAD~1)" "$(in_mg "$m" rev-parse --short=12 HEAD~1)"
same "rev-parse --short=2 is held at 4" "$(in_git "$m" rev-parse --short=2 HEAD)" "$(in_mg "$m" rev-parse --short=2 HEAD)"
fails "rev-parse --short takes one revision" in_mg "$m" rev-parse --short HEAD HEAD~1
bigp=$tmp/bigpack bigl=$tmp/bigloose
$GIT init -q -b main "$bigp"
awk 'BEGIN { for (i = 1; i <= 17000; i++) { s = "blob " i "\n"; printf "blob\nmark :%d\ndata %d\n%s", i, length(s), s }
	printf "commit refs/heads/main\ncommitter C <c@d> 1792000000 +0000\ndata 4\nbig\nM 100644 :1 f\n" }' | $GIT -C "$bigp" fast-import --quiet
same "17000 objects: all packed" "count: 0" "$($GIT -C "$bigp" count-objects -v | grep '^count:')"
want=$(in_git "$bigp" rev-parse --short HEAD)
same "rev-parse --short over 2^14 packed objects" "$want" "$(in_mg "$bigp" rev-parse --short HEAD)"
same "git abbreviates to 8 over 2^14 packed objects (so the row above can fail)" 8 "${#want}"
$GIT init -q -b main "$bigl"
$GIT -C "$bigl" unpack-objects -q < "$(ls "$bigp"/.git/objects/pack/*.pack)"
$GIT -C "$bigl" update-ref refs/heads/main "$(in_git "$bigp" rev-parse HEAD)"
same "17000 objects: all loose (17000 blobs, a tree, a commit)" "count: 17002" "$($GIT -C "$bigl" count-objects -v | grep '^count:')"
same "rev-parse --short over 17000 loose objects (git counts only packed ones)" "$(in_git "$bigl" rev-parse --short HEAD)" "$(in_mg "$bigl" rev-parse --short HEAD)"
pair=$(in_git "$bigp" cat-file --batch-all-objects --batch-check='%(objectname)' | awk '{ p = substr($1, 1, 5) } p == last { print $1; exit } { last = p }')
same "rev-parse --short=4 of an object sharing 5 digits" "$(in_git "$bigp" rev-parse --short=4 "$pair")" "$(in_mg "$bigp" rev-parse --short=4 "$pair")"
[ "${#pair}" = 40 ] && ok "a 5-digit collision exists among 17000 objects" || bad "no 5-digit collision found, so the row above is void"

# 21. an object a pack already holds is not written again as a loose copy when mgit re-hashes its file
pr=$tmp/packed-rehash
$GIT init -q -b main "$pr"
for i in 1 2 3 4 5; do printf 'file %d\n' $i > "$pr/f$i"; done
$GIT -C "$pr" add -A && $GIT -C "$pr" commit -q -m base && $GIT -C "$pr" gc -q
same "packed-rehash: every object packed" "count: 0" "$($GIT -C "$pr" count-objects -v | grep '^count:')"
for i in 1 2 3 4 5; do cp -p "$pr/f$i" "$pr/f$i.tmp" && mv -f "$pr/f$i.tmp" "$pr/f$i"; done # new inodes: no stat data vouches
printf 'changed\n' >> "$pr/f1"
in_mg "$pr" commit -q -m 'one change' || bad "mgit commit in packed-rehash"
same "a commit over re-hashed packed files writes only its new blob, tree and commit" "count: 3" "$($GIT -C "$pr" count-objects -v | grep '^count:')"

# 22. identities as git writes them (ident.c): crud trimmed, delimiters dropped, empty and missing values, $EMAIL
idn=0
# CONF (both: user.name and user.email; name: user.name only; role: also author.name) LABEL [commit options]; the
# identity comes from the variables the caller exports, after idreset
ident_case() {
	conf=$1 label=$2
	shift 2
	idn=$((idn + 1))
	im=$tmp/ident$idn-mg ig=$tmp/ident$idn-git
	for r in "$im" "$ig"; do
		$GIT init -q -b main "$r"
		$GIT -C "$r" config user.name 'Conf Name'
		[ "$conf" = name ] || $GIT -C "$r" config user.email conf@example.org
		[ "$conf" != role ] || $GIT -C "$r" config author.name 'Role Author'
		printf 'x\n' > "$r/f"
	done
	(cd "$im" && mg commit -q "$@" -m m) >/dev/null 2>&1
	(cd "$ig" && $GIT add -A && $GIT commit -q "$@" -m m) >/dev/null 2>&1
	if $GIT -C "$ig" rev-parse -q --verify HEAD >/dev/null; then
		same "identity: $label" "$($GIT -C "$ig" rev-parse HEAD)" "$($GIT -C "$im" rev-parse -q --verify HEAD)"
	else
		same "identity: $label (git refuses)" "refused" "$($GIT -C "$im" rev-parse -q --verify HEAD >/dev/null && echo committed || echo refused)"
	fi
}
idreset() { unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL EMAIL; }
export GIT_AUTHOR_DATE='1792000700 +0000' GIT_COMMITTER_DATE='1792000700 -0130'
idreset; export GIT_AUTHOR_NAME='  .Ann; ' GIT_AUTHOR_EMAIL=' <ann@example.org>, '; ident_case both "crud trimmed from a name and an email"
idreset; export GIT_AUTHOR_NAME='A<b>c' GIT_COMMITTER_NAME="$(printf 'Ne\nwline')"; ident_case both "<, > and a newline dropped from inside a name"
idreset; export GIT_AUTHOR_NAME='"J. R. Doe Jr."' GIT_AUTHOR_EMAIL="'j@example.org'"; ident_case both "quotes trimmed, dots kept"
idreset; export GIT_COMMITTER_EMAIL=' <c@example.org> ' GIT_COMMITTER_NAME='Zoë Ñandú'; ident_case both "a UTF-8 committer name, crud around its email"
idreset; ident_case both "--author with blanks around it" --author '  Bo Dee   <bo@example.org>  '
idreset; ident_case both "--author with an empty email" --author 'Cy <>'
idreset; ident_case both "--author with crud in both parts" --author ', Di; <;di@example.org;>'
idreset; export GIT_AUTHOR_NAME=; ident_case both "GIT_AUTHOR_NAME set but empty"
idreset; export GIT_AUTHOR_EMAIL=; ident_case both "GIT_AUTHOR_EMAIL set but empty"
idreset; export GIT_AUTHOR_NAME=' ;; '; ident_case both "a name of crud only"
idreset; ident_case role "author.name for the author only"
idreset; export EMAIL=env@example.org; ident_case name "no user.email: \$EMAIL"
idreset; ident_case name "no user.email and no \$EMAIL (git's own guess is refused on a host without a domain)"
idreset; export GIT_AUTHOR_NAME='A U Thor' GIT_AUTHOR_EMAIL=author@example.com GIT_COMMITTER_NAME='C O Mitter' GIT_COMMITTER_EMAIL=committer@example.com

# 23. objects are deflated with Huffman coding, and git (zlib) reads every one back
z=$tmp/z zf=$tmp/zfiles
mg init "$z" >/dev/null || bad "mgit init z"
mkdir -p "$zf"
: > "$zf/empty"
printf a > "$zf/one"
head -c 1000000 /dev/zero > "$zf/zeros"
head -c 70000 /dev/urandom > "$zf/random"
seq 1 200000 > "$zf/seq"
yes 'abcabcabd' | head -c 300000 > "$zf/pattern"
head -c 40000 /dev/urandom > "$tmp/r1"
head -c 40000 /dev/urandom > "$tmp/r2"
cat "$tmp/r1" "$tmp/r2" "$tmp/r1" "$tmp/r1" "$tmp/r2" > "$zf/far" # repeats beyond the 32 KiB window and inside it
{ head -c 258 /dev/zero; printf x; head -c 259 /dev/zero; printf y; head -c 516 /dev/zero; } > "$zf/runs" # the 258-byte match limit
cat "$here"/src/*.c > "$zf/source"
awk 'BEGIN { srand(7); for (i = 0; i < 200000; i++) printf "%c", 65 + int(rand() * rand() * 26) }' > "$zf/skewed"
cp "$MGIT" "$zf/program" # an ELF program: its Huffman codes need the 15-bit limit
zg=$tmp/zg
$GIT init -q "$zg"
msize=0 gsize=0
for x in empty one zeros random seq pattern far runs source skewed program; do
	id=$(in_mg "$z" hash-object -w "$zf/$x")
	same "git reads mgit's deflate: $x" "$(cksum < "$zf/$x")" "$(in_git "$z" cat-file blob "$id" > "$tmp/zout" && cksum < "$tmp/zout")"
	same "mgit reads its own deflate: $x" "$(cksum < "$zf/$x")" "$(in_mg "$z" cat-file blob "$id" > "$tmp/zout" && cksum < "$tmp/zout")"
	$GIT -C "$zg" -c core.looseCompression=9 hash-object -w "$zf/$x" >/dev/null
	msize=$((msize + $(stat -c %s "$(objpath "$z" "$id")"))) gsize=$((gsize + $(stat -c %s "$(objpath "$zg" "$id")")))
done
out=$(in_git "$z" fsck --strict --no-dangling 2>&1)
if [ $? -eq 0 ] && [ -z "$(printf '%s\n' "$out" | grep -v '^notice: No default references')" ]; then ok "git fsck --strict on mgit's deflated objects"; else bad "git fsck on deflated objects: $out"; fi
id=$(in_mg "$z" hash-object "$zf/seq")
if [ "$(stat -c %s "$(objpath "$z" "$id")")" -lt $(($(stat -c %s "$zf/seq") * 2 / 5)) ]; then ok "loose objects are deflated: the seq file in under 40 %"; else bad "the seq object is $(stat -c %s "$(objpath "$z" "$id")") bytes"; fi
if [ $((msize * 100)) -le $((gsize * 102)) ]; then ok "deflate within 2 % of zlib -9 over the inputs"; else bad "deflate: mgit $msize bytes, zlib -9 $gsize"; fi
id=$(in_mg "$z" hash-object "$zf/random")
if [ "$(stat -c %s "$(objpath "$z" "$id")")" -le 70064 ]; then ok "an incompressible file is stored: 70 KB of random bytes in at most 64 bytes more"; else bad "the random object is $(stat -c %s "$(objpath "$z" "$id")") bytes"; fi
id=$(in_mg "$z" hash-object "$zf/source")
a=$(stat -c %s "$(objpath "$z" "$id")") b=$(stat -c %s "$(objpath "$zg" "$id")")
if [ $((a * 100)) -le $((b * 101)) ]; then ok "deflate within 1 % of zlib -9 on mgit's own C source"; else bad "deflate on the source: mgit $a bytes, zlib -9 $b"; fi

# 24. gc: one pack and idx v2 of the loose objects the refs reach; git verify-pack, index-pack, fsck and clone accept
# them
pg=$tmp/gc
mg init "$pg" >/dev/null || bad "mgit init gc"
mkdir -p "$pg/d/e"
seq 1 30000 > "$pg/big.txt"
printf 'bin\000ary\n' > "$pg/bin.dat"
printf 'deep\n' > "$pg/d/e/f"
ln -s big.txt "$pg/link"
printf '#!/bin/sh\n' > "$pg/run.sh"
chmod 755 "$pg/run.sh"
for i in 1 2 3 4 5; do
	sed -i "${i}s/.*/changed $i/" "$pg/big.txt"
	printf 'line %d\n' $i >> "$pg/d/e/f"
	in_mg "$pg" commit -q -m "gc commit $i" || bad "gc fixture commit $i"
done
in_mg "$pg" branch side HEAD~2
in_mg "$pg" tag -a -m 'a release' v1.0.0 HEAD~1
in_mg "$pg" tag light HEAD~3
reach=$(in_git "$pg" rev-list --objects --all | wc -l)
in_mg "$pg" gc >/dev/null || bad "mgit gc"
same "gc: one pack" 1 "$(ls "$pg"/.git/objects/pack/*.pack 2>/dev/null | wc -l)"
same "gc: no loose object left (all were reachable)" "count: 0" "$(in_git "$pg" count-objects -v | grep '^count:')"
same "gc: the pack holds every reachable object" "in-pack: $reach" "$(in_git "$pg" count-objects -v | grep '^in-pack:')"
p=$(ls "$pg"/.git/objects/pack/*.pack)
if $GIT verify-pack -v "${p%.pack}.idx" > "$tmp/vp5" 2>&1; then ok "gc: git verify-pack accepts mgit's pack and idx"; else bad "gc: git verify-pack: $(tail -n 3 "$tmp/vp5")"; fi
same "gc: every entry whole (no deltas)" "non delta: $reach objects" "$(grep '^non delta' "$tmp/vp5")"
mkdir -p "$tmp/rebuilt"
cp "$p" "$tmp/rebuilt/x.pack"
name=$($GIT index-pack -o "$tmp/rebuilt/x.idx" "$tmp/rebuilt/x.pack" 2>/dev/null)
same_files "gc: git index-pack rebuilds mgit's idx byte for byte" "${p%.pack}.idx" "$tmp/rebuilt/x.idx"
same "gc: the pack is named by its checksum, as git names packs" "pack-$name.pack" "$(basename "$p")"
quiet "gc: git fsck --strict after gc" in_git "$pg" fsck --strict --no-dangling
n=0 badn=0
for o in $(in_git "$pg" cat-file --batch-all-objects --batch-check='%(objectname)'); do
	n=$((n + 1))
	in_git "$pg" cat-file -p "$o" > "$tmp/want"
	if ! in_mg "$pg" cat-file -p "$o" > "$tmp/got" 2>&1 || ! cmp -s "$tmp/want" "$tmp/got"; then badn=$((badn + 1)); fi
done
same "gc: mgit reads every object back from its pack" "$reach 0" "$n $badn"
in_git "$pg" log > "$tmp/want"
in_mg "$pg" log > "$tmp/got"
same_files "gc: log after gc matches git log" "$tmp/want" "$tmp/got"
same "gc: mgit status clean after gc" "$clean" "$(in_mg "$pg" status | tail -n 1)"
quiet "gc: git status clean after gc" in_git "$pg" status --porcelain
$GIT clone -q --no-local "$pg" "$tmp/gc-clone" 2>/dev/null || bad "git clone of an mgit-packed repository"
same "gc: git clone of the packed repository: HEAD" "$(in_git "$pg" rev-parse HEAD)" "$(in_git "$tmp/gc-clone" rev-parse HEAD)"
same "gc: git clone of the packed repository: tags" "$(in_git "$pg" show-ref --tags)" "$(in_git "$tmp/gc-clone" show-ref --tags)"
if diff -r --exclude=.git "$pg" "$tmp/gc-clone" >/dev/null; then ok "gc: the clone's files are the repository's"; else bad "gc: the clone's files differ"; fi
same "gc: nothing loose: no new pack" "nothing to pack: no loose object is reachable" "$(in_mg "$pg" gc)"
orphan=$(printf 'nobody points here\n' | in_mg "$pg" hash-object -w --stdin)
printf 'six\n' > "$pg/six"
in_mg "$pg" commit -q -m 'after the pack' || bad "commit after gc"
in_mg "$pg" gc >/dev/null || bad "second gc"
same "gc: a second pack for what came after the first" 2 "$(ls "$pg"/.git/objects/pack/*.pack | wc -l)"
same "gc: the second pack holds the 3 new objects" "in-pack: $((reach + 3))" "$(in_git "$pg" count-objects -v | grep '^in-pack:')"
if [ -f "$(objpath "$pg" "$orphan")" ]; then ok "gc: an unreachable loose object is left alone"; else bad "gc removed an unreachable loose object"; fi
quiet "gc: git fsck --strict after the second gc" in_git "$pg" fsck --strict --no-dangling
printf 'seven\n' > "$pg/seven"
in_mg "$pg" commit -q -m seven || bad "commit seven"
before=$(in_git "$pg" count-objects -v | grep '^count:')
chmod 555 "$pg/.git/objects/pack"
fails "gc: refused when the pack cannot be written" in_mg "$pg" gc
chmod 755 "$pg/.git/objects/pack"
same "gc: the refused gc kept every loose object" "$before" "$(in_git "$pg" count-objects -v | grep '^count:')"
quiet "gc: the repository is whole after the refused gc" in_git "$pg" fsck --strict --no-dangling
cp -a "$pg" "$tmp/gc-twin"
in_mg "$tmp/gc-twin" gc >/dev/null || bad "gc in the twin"
newidx=none
for q in "$tmp/gc-twin"/.git/objects/pack/*.idx; do [ -e "$pg/.git/objects/pack/${q##*/}" ] || newidx=${q##*/}; done
mkdir "$pg/.git/objects/pack/$newidx" # the same objects make the same pack, so its idx name is known: a directory there blocks it
fails "gc: refused when its idx cannot take its place" in_mg "$pg" gc
rmdir "$pg/.git/objects/pack/$newidx"
same "gc: refused after writing its pack, it kept every loose object" "$before" "$(in_git "$pg" count-objects -v | grep '^count:')"
same "gc: and it left no pack without an idx" "garbage: 0" "$(in_git "$pg" count-objects -v | grep '^garbage:')"
quiet "gc: the repository is whole after that refusal" in_git "$pg" fsck --strict --no-dangling
before=$(in_git "$tmp/cloned" count-objects -v | awk '$1 == "count:" { c = $2 } $1 == "in-pack:" { p = $2 } END { print "in-pack: " c + p }')
in_mg "$tmp/cloned" gc >/dev/null || bad "gc on a clone git packed"
same "gc on top of git's pack: each loose object packed once, the packed ones left" "$before" "$(in_git "$tmp/cloned" count-objects -v | grep '^in-pack:')"
same "gc on top of git's pack: nothing loose left" "count: 0" "$(in_git "$tmp/cloned" count-objects -v | grep '^count:')"
quiet "gc on top of git's pack: git fsck --strict" in_git "$tmp/cloned" fsck --strict --no-dangling

# 25. tags: lightweight and annotated, the same objects git tag writes
tg=$tmp/tg tgg=$tmp/tgg
mg init "$tg" >/dev/null || bad "mgit init tg"
$GIT init -q -b main "$tgg"
for i in 1 2; do
	printf '%d\n' $i > "$tg/a"
	printf '%d\n' $i > "$tgg/a"
	in_mg "$tg" commit -q -m "tagged $i"
	(cd "$tgg" && $GIT add -A && $GIT commit -q -m "tagged $i")
done
same "tag: the same commits on both sides" "$(in_git "$tgg" rev-parse HEAD)" "$(in_git "$tg" rev-parse HEAD)"
tag_both() {
	label=$1 name=$2
	shift 2
	in_mg "$tg" tag "$@" >/dev/null 2>&1
	in_git "$tgg" tag "$@" >/dev/null 2>&1
	same "tag: $label" "$($GIT -C "$tgg" rev-parse -q --verify "refs/tags/$name")" "$($GIT -C "$tg" rev-parse -q --verify "refs/tags/$name")"
}
tag_both "lightweight at HEAD" v0.1.0 v0.1.0
tag_both "lightweight at HEAD~1" v0.0.9 v0.0.9 HEAD~1
tag_both "annotated with -a -m" v1.0.0 -a -m 'Release 1.0.0' v1.0.0
tag_both "-m alone annotates" v1.0.1 -m 'one more' v1.0.1
tag_both "two -m paragraphs" v1.0.2 -m first -m second v1.0.2
tag_both "comment lines and blank runs cleaned as git tag cleans them" v1.0.3 -m "$(printf 'subj\n# comment\n  \n\n\nbody  \n#x')" v1.0.3
tag_both "an empty message" v1.0.4 -m '' v1.0.4
tag_both "a tag of a tag" v1.0.5 -a -m nested v1.0.5 v1.0.0
tag_both "annotated at HEAD~1" v1.0.6 -m old v1.0.6 HEAD~1
in_git "$tgg" tag > "$tmp/want"
in_mg "$tg" tag > "$tmp/got"
same_files "tag: the list as git tag lists it" "$tmp/want" "$tmp/got"
tag_both "-a after -m" v1.0.7 -m 'late flag' -a v1.0.7
tag_both "-a between two -m: a blank line between the paragraphs" v1.0.8 -m first -a -m second v1.0.8
before=$(in_git "$tg" rev-parse v1.0.0)
fails "tag: an existing name is refused" in_mg "$tg" tag v1.0.0 HEAD~1
same "tag: the refused tag is unchanged" "$before" "$(in_git "$tg" rev-parse v1.0.0)"
fails "tag: an invalid name is refused" in_mg "$tg" tag 'bad..name'
fails "tag: -a without a message is refused" in_mg "$tg" tag -a v2.0.0
quiet "tag: git fsck --strict accepts mgit's tags" in_git "$tg" fsck --strict --no-dangling

# 26. remotes: the config git writes and reads
rmr=$tmp/rm rgr=$tmp/rg
mg init "$rmr" >/dev/null || bad "mgit init rm"
$GIT init -q "$rgr"
cp "$rmr/.git/config" "$rgr/.git/config"
remote_both() {
	in_mg "$rmr" remote add "$1" "$2" >/dev/null 2>&1
	m_st=$?
	in_git "$rgr" remote add "$1" "$2" >/dev/null 2>&1
	same "remote add: $3" "exit $?" "exit $m_st"
}
remote_both origin ssh://host.example/repo.git "an ssh url"
remote_both odd 'h:a b#c;d' "a url with a space, # and ;"
remote_both esc 'x\y"z' "a url with a backslash and a quote"
remote_both lead ' lead' "a url starting with a space"
remote_both origin elsewhere "an existing remote, refused with git's exit 3"
remote_both 'bad name' x "an invalid name, refused"
same_files "remote add: the config file git writes, byte for byte" "$rgr/.git/config" "$rmr/.git/config"
same "remote: git reads back the odd url" 'h:a b#c;d' "$(in_git "$rmr" config remote.odd.url)"
in_git "$rgr" config remote.odd.pushurl 'p:q'
cp "$rgr/.git/config" "$rmr/.git/config"
in_git "$rgr" remote > "$tmp/want"
in_mg "$rmr" remote > "$tmp/got"
same_files "remote: the names, sorted as git remote lists them" "$tmp/want" "$tmp/got"
in_git "$rgr" remote -v > "$tmp/want"
in_mg "$rmr" remote -v > "$tmp/got"
same_files "remote -v as git shows it, pushurl included" "$tmp/want" "$tmp/got"

# 27. push over ssh to git-receive-pack, against a bare repository here. The harness's ssh runs the command on this
# machine for the host "standin" and refuses every other host, so nothing can leave.
fb=$tmp/fakebin
mkdir -p "$fb" "$XDG_CONFIG_HOME/mgit"
cat > "$fb/ssh" <<'EOF'
#!/bin/sh
[ "$1" = -p ] && shift 2
case $1 in standin | someone@standin) ;; *) echo "test ssh: refusing host $1" >&2; exit 255 ;; esac
printf '%s\n' "$2" >> "${0%/*}/commands"
exec sh -c "$2"
EOF
chmod 755 "$fb/ssh"
export PATH="$fb:$PATH"
# The suite's rules: the shipped ones, plus private rules of the kind a site adds for its own paths, addresses, host
# names, session names and stores, with generic stand-ins that section 28 plants
testconf=$tmp/check-test.conf
{ cat "$here/check.conf"; cat <<'EOF'; } > "$testconf"

# test only
private /(home|Users)/
private [~]/
private \b10\.[0-9]+\.[0-9]+\.[0-9]+\b
private \b(hostA|hostB)\b
private \bsession-[a-z]+\b
private \bprivate-store\b
EOF
cp "$testconf" "$XDG_CONFIG_HOME/mgit/check.conf"
ps_=$tmp/ps bare=$tmp/remote.git
mg init "$ps_" >/dev/null || bad "mgit init ps"
$GIT init -q --bare -b main "$bare"
$GIT -C "$bare" config receive.fsckObjects true # git fsck checks every object it receives, as GitHub does
printf 'hello\n' > "$ps_/README"
mkdir -p "$ps_/src"
seq 1 5000 > "$ps_/src/data.txt"
in_mg "$ps_" commit -q -m 'Start' -m 'The first commit.' || bad "push fixture commit"
in_mg "$ps_" remote add origin "standin:$bare"
out=$(in_mg "$ps_" push 2>&1)
same "push: a new branch" "$(in_mg "$ps_" rev-parse main)" "$($GIT -C "$bare" rev-parse -q --verify main)"
case $out in *"[new branch]"*"main -> main"*) ok "push: reports the new branch" ;; *) bad "push output: $out" ;; esac
grep -qxF "git-receive-pack '$bare'" "$fb/commands" && ok "push: runs git-receive-pack 'PATH' on the far side" || bad "push ran: $(cat "$fb/commands")"
same "push: the remote-tracking ref follows" "$(in_mg "$ps_" rev-parse main)" "$(in_git "$ps_" rev-parse -q --verify refs/remotes/origin/main)"
printf 'more\n' >> "$ps_/README"
in_mg "$ps_" commit -q -m 'More' || bad "push fixture commit 2"
before=$($GIT -C "$bare" rev-parse main)
out=$(in_mg "$ps_" push --dry-run 2>&1)
same "push --dry-run sends nothing" "$before" "$($GIT -C "$bare" rev-parse main)"
case $out in *"would send 3 objects"*) ok "push --dry-run says what it would send" ;; *) bad "push --dry-run: $out" ;; esac
in_mg "$ps_" push >/dev/null 2>&1 || bad "fast-forward push"
same "push: a fast-forward" "$(in_mg "$ps_" rev-parse main)" "$($GIT -C "$bare" rev-parse main)"
same "push: up to date sends nothing" "Everything up to date" "$(in_mg "$ps_" push 2>&1 | tail -n 1)"
fails "push: a force refspec is refused" in_mg "$ps_" push origin +main
in_mg "$ps_" tag -a -m 'Version 1.0.0' v1.0.0
in_mg "$ps_" tag v1.0.1 HEAD~1
in_mg "$ps_" push origin v1.0.0 v1.0.1 >/dev/null 2>&1 || bad "push two tags"
same "push: an annotated tag by name" "$(in_git "$ps_" rev-parse v1.0.0)" "$($GIT -C "$bare" rev-parse -q --verify refs/tags/v1.0.0)"
same "push: a lightweight tag by name" "$(in_git "$ps_" rev-parse v1.0.1)" "$($GIT -C "$bare" rev-parse -q --verify refs/tags/v1.0.1)"
in_mg "$ps_" tag v1.0.2 HEAD
$GIT -C "$bare" tag v1.0.2 main~1
before=$($GIT -C "$bare" for-each-ref)
fails "push: an existing tag is never moved" in_mg "$ps_" push origin v1.0.2
same "push: the refused tag is unchanged there" "$before" "$($GIT -C "$bare" for-each-ref)"
in_mg "$ps_" branch old HEAD~1
before=$($GIT -C "$bare" rev-parse main)
case $(in_mg "$ps_" push origin old:main 2>&1) in *"[rejected]"*"old -> main (non-fast-forward)"*) ok "push: a non-fast-forward is refused" ;; *) bad "push of an older commit was not refused as a non-fast-forward" ;; esac
same "push: the refused branch is unchanged there" "$before" "$($GIT -C "$bare" rev-parse main)"
$GIT clone -q "$bare" "$tmp/other" 2>/dev/null
printf 'other side\n' > "$tmp/other/other.txt"
(cd "$tmp/other" && $GIT add -A && $GIT commit -q -m 'Other side' && $GIT push -q origin main) 2>/dev/null || bad "git push from the other clone"
printf 'mine\n' > "$ps_/mine.txt"
in_mg "$ps_" commit -q -m 'Mine' || bad "push fixture commit 3"
before=$($GIT -C "$bare" rev-parse main)
case $(in_mg "$ps_" push 2>&1) in *"fetch first"*) ok "push: a remote tip this side lacks is refused (fetch first)" ;; *) bad "push over an unknown remote tip was not refused as fetch first" ;; esac
same "push: the far side keeps the other clone's commit" "$before" "$($GIT -C "$bare" rev-parse main)"
in_mg "$ps_" branch side HEAD~1
in_mg "$ps_" checkout side >/dev/null 2>&1
printf 'side\n' > "$ps_/side.txt"
in_mg "$ps_" commit -q -m 'Side work' || bad "push fixture side commit"
$GIT -C "$bare" config receive.unpackLimit 1 # the far side keeps the pack (index-pack) instead of unpacking it
fails "push: a branch other than main is refused by the shipped rules" in_mg "$ps_" push origin side
same "push: the refused branch was not created" absent "$($GIT -C "$bare" rev-parse -q --verify side || echo absent)"
printf 'branch ^(main|side)$\n' >> "$XDG_CONFIG_HOME/mgit/check.conf"
in_mg "$ps_" push origin side >/dev/null 2>&1 || bad "push of side once the rules allow it"
same "push: the rules are read again on every run" "$(in_mg "$ps_" rev-parse side)" "$($GIT -C "$bare" rev-parse -q --verify side)"
same "push: the far side kept the pack (index-pack)" 1 "$(ls "$bare"/objects/pack/*.pack 2>/dev/null | wc -l)"
$GIT clone -q "$bare" "$tmp/back" 2>/dev/null && $GIT -C "$tmp/back" checkout -q side 2>/dev/null
same "push: git clone of the far side: the side branch" "$(in_mg "$ps_" rev-parse side)" "$(in_git "$tmp/back" rev-parse HEAD)"
if diff -r --exclude=.git "$ps_" "$tmp/back" >/dev/null; then ok "push: the clone's files are this side's"; else bad "push: the cloned files differ"; fi
printf 'token = "%s"\n' abcdef0123456789 > "$ps_/settings.ini"
in_mg "$ps_" commit -q -m 'Settings' || bad "push fixture secret commit"
before=$($GIT -C "$bare" for-each-ref)
out=$(in_mg "$ps_" push origin side 2>&1)
st=$?
same "push: the check refuses a secret" "1 refused" "$([ $st -ne 0 ] && echo 1) $(case $out in *"FAIL secret"*settings.ini:1*"nothing was sent"*) echo refused ;; esac)"
same "push: nothing reached the far side" "$before" "$($GIT -C "$bare" for-each-ref)"
case $(in_mg "$ps_" push https://host.example/x.git side 2>&1; echo " exit $?") in *"mgit pushes over ssh or to a path"*" exit 128") ok "push: an https url is refused" ;; *) bad "push to an https url was not refused as such" ;; esac
case $(in_mg "$ps_" push github.com:someone/x.git main 2>&1; echo " exit $?") in *"test ssh: refusing host github.com"*" exit 128") ok "push: the harness refuses any host but the stand-in" ;; *) bad "the harness let a push through to another host" ;; esac
in_mg "$ps_" remote add here "$tmp/plain.git"
$GIT init -q --bare "$tmp/plain.git"
in_mg "$ps_" push here main >/dev/null 2>&1 || bad "push to a remote whose url is a local path"
same "push: a remote with a local path takes the local push" "$(in_mg "$ps_" rev-parse main)" "$($GIT -C "$tmp/plain.git" rev-parse -q --verify main)"

# 28. the pre-push check alone: a clean repository passes, each rule fails on one planted hit
ck=$tmp/ck
mkdir -p "$ck"
sed -e 's/^warn-size .*/warn-size 2000/' -e 's/^max-size .*/max-size 5000/' "$testconf" > "$XDG_CONFIG_HOME/mgit/check.conf"
mg init "$ck/clean" >/dev/null
printf 'int main(void) { return 0; }\n' > "$ck/clean/main.c"
printf '*.o\n' > "$ck/clean/.gitignore"
in_mg "$ck/clean" commit -q -m 'Add main' -m 'A body.'
in_mg "$ck/clean" tag -a -m 'First release' v1.0.0
out=$(in_mg "$ck/clean" check 2>&1)
st=$?
same "check: a clean repository passes" "0 PASS" "$st $(printf '%s\n' "$out" | sed -n 's/^check: \(PASS\) .*/\1/p')"
# plant NAME RULE WHERE CMDS: a copy of the clean repository with CMDS run in it must fail with RULE at WHERE
plant() {
	label=$1 rule=$2 where=$3
	rm -rf "$ck/p"
	cp -a "$ck/clean" "$ck/p"
	(cd "$ck/p" && eval "$4") >/dev/null 2>&1
	out=$(in_mg "$ck/p" check 2>&1)
	st=$?
	hit=$(printf '%s\n' "$out" | grep -F "$rule" | grep -cF "$where")
	if [ $st -eq 1 ] && [ "$hit" -ge 1 ] && [ "$(printf '%s\n' "$out" | grep -c '^FAIL')" -eq "$hit" ]; then ok "check fails: $label"; else bad "check: $label ($st): $(printf '%s\n' "$out" | head -5)"; fi
}
c='mgit_commit() { "$MGIT" commit -q "$@"; }'
plant "an author with no email" identity "has no email" "$c; printf x > f; mgit_commit --author 'Cy <>' -m Subject"
plant "a second message line that is not blank" message "line 2 is not blank" "$c; printf x > f; mgit_commit -m \"\$(printf 'Subject\nno blank')\""
plant "a committed file a .gitignore ignores" ignored "debug.log:" "$c; printf x > debug.log; mgit_commit -m Log; printf '*.log\n' >> .gitignore; mgit_commit -m Ignore"
plant "a file over max-size" "FAIL size" "big.bin:" "$c; head -c 6000 /dev/zero > big.bin; mgit_commit -m Big"
plant "a private key" "secret:" "id_ed25519:1:" "$c; printf -- '-----BEGIN OPENSSH PRIVATE %s-----\nAAAA\n' KEY > id_ed25519; mgit_commit -m Key"
plant "an AWS key id" "secret:" "aws.txt:1:" "$c; printf 'id AKIA%s\n' IOSFODNN7EXAMPLE > aws.txt; mgit_commit -m Aws"
plant "a GitHub token" "secret:" "gh.txt:1:" "$c; printf 'ghp_%s\n' 0123456789abcdefghijklmnopqrstuvwxyzAB > gh.txt; mgit_commit -m Token"
plant "a password in code" "secret:" "conf.ini:2:" "$c; printf '[db]\npassword = \"hunter2hunter2\"\n' > conf.ini; mgit_commit -m Conf"
plant "a key in capitals, under (?i)" "secret:" "k.env:1:" "$c; printf 'API_KEY: \"abcdefgh123\"\n' > k.env; mgit_commit -m Key"
plant "a password in a url" "secret:" "u.txt:1:" "$c; printf 'https://bob:s3cretpw%shost.example/x\n' @ > u.txt; mgit_commit -m Url"
plant "an absolute home path" "private:" "n.txt:1:" "$c; printf 'see /Users/someone/x\n' > n.txt; mgit_commit -m Path"
plant "a path under the home directory, written with a tilde" "private:" "n.txt:1:" "$c; printf 'cd %s/scratch\n' '~' > n.txt; mgit_commit -m Path"
plant "a LAN address" "private:" "n.txt:1:" "$c; printf 'at 10.1.2.3\n' > n.txt; mgit_commit -m Lan"
plant "a host name" "private:" "n.txt:1:" "$c; printf 'built on hostA\n' > n.txt; mgit_commit -m Host"
plant "a session name" "private:" "n.txt:1:" "$c; printf 'ask session-a\n' > n.txt; mgit_commit -m Session"
plant "a private store's name" "private:" "n.txt:1:" "$c; printf 'never read private-store\n' > n.txt; mgit_commit -m Store"
plant "an email address" "private:" "n.txt:1:" "$c; printf 'mail bob%smail.example.net\n' @ > n.txt; mgit_commit -m Mail"
plant "an email address in the author" "private:" "commit" "$c; printf x > f; mgit_commit --author 'Bob <bob'@'mail.example.net>' -m Mail"
plant "a host name in a commit message" "private:" "message:3:" "$c; printf x > f; mgit_commit -m Subject -m 'Tested on hostB.'"
plant "a host name in a file name" "private:" "hostA-notes.txt:" "$c; printf x > hostA-notes.txt; mgit_commit -m Name"
plant "CR LF line endings" crlf "win.txt:1:" "$c; printf 'a\r\nb\r\n' > win.txt; mgit_commit -m Crlf"
plant "a branch other than main" branch "refs/heads/feature" "$c; \"\$MGIT\" branch feature; \"\$MGIT\" checkout feature"
plant "a tag that is not vX.Y.Z" "FAIL tag" "refs/tags/release-1" "$c; \"\$MGIT\" tag release-1"
plant "a tagger with no name" identity "has no name" "id=\$(printf 'object %s\\ntype commit\\ntag v2.0.0\\ntagger <t@example.com> 1 +0000\\n\\nRelease\\n' \$(\$GIT rev-parse HEAD) | \$GIT hash-object -t tag -w --literally --stdin) && \$GIT update-ref refs/tags/v2.0.0 \$id"
rm -rf "$ck/p"
cp -a "$ck/clean" "$ck/p"
head -c 3000 /dev/zero > "$ck/p/warn.bin"
in_mg "$ck/p" commit -q -m Warn
out=$(in_mg "$ck/p" check 2>&1)
same "check: a file over warn-size warns and passes" "0 1" "$? $(printf '%s\n' "$out" | grep -c '^WARN size *warn.bin:')"
printf 'see /Users/someone/x\n' > "$ck/p/n.txt"
in_mg "$ck/p" commit -q -m Path
fails "check: the planted path fails before it is allowed" in_mg "$ck/p" check
printf 'allow ^n\\.txt:1: /Users/$\n' >> "$XDG_CONFIG_HOME/mgit/check.conf"
quiet_ok=$(in_mg "$ck/p" check >/dev/null 2>&1; echo $?)
same "check: an allow rule takes the hit away, read on the next run" 0 "$quiet_ok"
printf 'mail x%sy.example.org at /Users/z\n' @ > "$ck/p/m.txt"
in_mg "$ck/p" commit -q -m Two
printf 'allow (?i)@y\\.example\\.org$\n' >> "$XDG_CONFIG_HOME/mgit/check.conf"
same "check: an allow rule covers only the match it names" "1 1" "$(in_mg "$ck/p" check > "$tmp/ck.out" 2>&1; echo $?) $(grep -c '^FAIL private:[0-9]* *m.txt:1:' "$tmp/ck.out")"
printf 'secret ([unclosed\n' >> "$XDG_CONFIG_HOME/mgit/check.conf"
fails "check: a broken pattern fails the check" in_mg "$ck/clean" check
{ cat "$testconf"; printf 'colour blue\n'; } > "$XDG_CONFIG_HOME/mgit/check.conf"
fails "check: an unknown rule fails the check" in_mg "$ck/clean" check
rm -f "$XDG_CONFIG_HOME/mgit/check.conf"
out=$(in_mg "$ck/clean" check 2>&1)
if [ -f /usr/local/share/mgit/check.conf ]; then
	case $out in *"rules /usr/local/share/mgit/check.conf"*) ok "check: with no settings file of its own, the shipped one" ;; *) bad "check without settings: $out" ;; esac
else
	case $out in *"no settings file"*) ok "check: with no settings file of its own, the shipped one" ;; *) bad "check without settings: $out" ;; esac
fi

# 29. clone from a path, over ssh (git-upload-pack through the harness's ssh) and over https (the harness's curl,
# which serves https://standin/PATH through git-upload-pack --stateless-rpc and refuses every other host), each held
# against git clone of the same repository: refs, HEAD, log, the index, files, modes, symlinks; git fsck on each.
cat > "$fb/git-upload-pack" <<'EOF'
#!/bin/sh
# git's upload-pack, with what the client sends it appended to upload-in
tee -a "${0%/*}/upload-in" | /usr/bin/git-upload-pack "$@"
EOF
cat > "$fb/curl" <<'EOF'
#!/bin/sh
# test curl: serves https://standin/PATH from the repository at PATH through git-upload-pack (smart HTTP, protocol v0),
# answers four other hosts as a private, a dumb, a moved and a broken server would, and refuses every other host
printf '%s\n' "$*" >> "${0%/*}/curl-args"
url= post=0
for a; do case $a in http://* | https://*) url=$a ;; --data-binary) post=1 ;; esac; done
case $url in
https://standin/*) ;;
https://private/*) printf 'HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm="x"\r\nContent-Type: text/plain\r\n\r\nno\n'; exit 0 ;;
https://dumb/*) printf 'HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n0123456789abcdef0123456789abcdef01234567\trefs/heads/main\n'; exit 0 ;;
https://moved/*) printf 'HTTP/1.1 301 Moved Permanently\r\nLocation: https://standin/elsewhere.git/info/refs?service=git-upload-pack\r\nContent-Length: 0\r\n\r\n'; exit 0 ;;
https://broken/*) exit 7 ;;
*) echo "test curl: refusing $url" >&2; exit 6 ;;
esac
path=${url#https://standin}
case $path in
*/info/refs\?service=git-upload-pack)
	printf 'HTTP/1.1 200 OK\r\nContent-Type: application/x-git-upload-pack-advertisement\r\n\r\n001e# service=git-upload-pack\n0000'
	exec "${0%/*}/git-upload-pack" --stateless-rpc --http-backend-info-refs "${path%/info/refs*}" ;;
*/git-upload-pack)
	[ $post = 1 ] || exit 2
	printf 'HTTP/1.1 200 OK\r\nContent-Type: application/x-git-upload-pack-result\r\n\r\n'
	exec "${0%/*}/git-upload-pack" --stateless-rpc "${path%/git-upload-pack}" ;;
esac
exit 2
EOF
# the harness's ssh again, with one more host: "canned" answers with the file canned, whatever it is sent
cat > "$fb/ssh" <<'EOF'
#!/bin/sh
[ "$1" = -p ] && shift 2
case $1 in
standin | someone@standin) ;;
canned) cat "${0%/*}/canned"; exec cat > /dev/null ;;
*) echo "test ssh: refusing host $1" >&2; exit 255 ;;
esac
printf '%s\n' "$2" >> "${0%/*}/commands"
exec sh -c "$2"
EOF
chmod 755 "$fb/git-upload-pack" "$fb/curl" "$fb/ssh"
: > "$fb/upload-in"
: > "$fb/curl-args"
at() { export GIT_AUTHOR_DATE="$1 +0000" GIT_COMMITTER_DATE="$1 +0000"; }
cs=$tmp/clonesrc cb=$tmp/clone-bare.git gref=$tmp/clone-git
$GIT init -q -b main "$cs"
(
	cd "$cs" || exit 1
	n=0
	at 1800000000
	seq 1 4000 > data.txt
	printf '#!/bin/sh\necho run\n' > run.sh
	chmod 755 run.sh
	ln -s data.txt link
	mkdir -p dir/nested
	printf 'deep\n' > dir/nested/file
	printf 'version https://git-lfs.github.com/spec/v1\noid sha256:4d7a214614ab2935c943f9e0ff69d22eadbb8f32b1258daaa5e2ca24d17e2393\nsize 12345\n' > big.bin
	printf '*.bin filter=lfs diff=lfs merge=lfs -text\n*.bat eol=crlf\n' > .gitattributes
	printf '[submodule "sub"]\n\tpath = sub\n\turl = https://host.example/sub.git\n' > .gitmodules
	mkdir sub # where the submodule would be cloned; git takes a missing directory for a deleted submodule
	$GIT add -A && $GIT update-index --add --cacheinfo "160000,$($GIT -C "$m" rev-parse HEAD),sub" && $GIT commit -q -m Start
	while [ $n -lt 80 ]; do
		n=$((n + 1))
		at $((1800000000 + 60 * n))
		seq "$n" 4000 >> data.txt
		$GIT commit -q -a -m "Step $n"
	done
	$GIT tag -a -m 'Version 1.0.0' v1.0.0 HEAD~3
	$GIT tag light HEAD~5
	$GIT checkout -q -b side HEAD~10
	at 1800006000
	printf 'side\n' > side.txt
	$GIT add -A && $GIT commit -q -m Side
	$GIT checkout -q main
	at 1800006100
	$GIT merge -q --no-edit side
) || bad "clone source fixture"
$GIT clone -q --bare "$cs" "$cb" 2>/dev/null
$GIT -C "$cb" gc -q --aggressive
same "clone source: the bare copy is one pack with deltas" "1 yes" "$(ls "$cb"/objects/pack/*.pack | wc -l) $($GIT verify-pack -v "$cb"/objects/pack/*.idx | grep -q '^chain length' && echo yes)"
$GIT clone -q "$cb" "$gref" 2>/dev/null
listing() { (cd "$1" && find . -path ./.git -prune -o -printf '%y %m %p %l\n' | sort && find . -path ./.git -prune -o -type f -print | sort | xargs sha256sum); }
refs_of() { $GIT -C "$1" for-each-ref --format='%(objectname) %(refname)'; }
clone_cmp() {
	label=$1 d=$2
	quiet "clone $label: git fsck --strict on the clone" $GIT -C "$d" fsck --strict --no-dangling
	same "clone $label: refs as git clone's" "$(refs_of "$gref")" "$(refs_of "$d")"
	same "clone $label: HEAD as git clone's" "$($GIT -C "$gref" symbolic-ref HEAD) $($GIT -C "$gref" rev-parse HEAD)" "$($GIT -C "$d" symbolic-ref HEAD) $($GIT -C "$d" rev-parse HEAD)"
	same "clone $label: origin/HEAD as git clone's" "$($GIT -C "$gref" symbolic-ref refs/remotes/origin/HEAD)" "$($GIT -C "$d" symbolic-ref refs/remotes/origin/HEAD 2>&1)"
	same "clone $label: the whole history as git clone's" "$($GIT -C "$gref" log --all --format='%H %P %T %s')" "$($GIT -C "$d" log --all --format='%H %P %T %s')"
	same "clone $label: mgit log as git log" "$(in_git "$gref" log)" "$(in_mg "$d" log)"
	same "clone $label: mgit log --first-parent as git's" "$(in_git "$gref" log --first-parent)" "$(in_mg "$d" log --first-parent)"
	same "clone $label: files, modes and symlinks as git clone's" "$(listing "$gref")" "$(listing "$d")"
	same "clone $label: the index as git clone's" "$($GIT -C "$gref" ls-files -s)" "$($GIT -C "$d" ls-files -s)"
	same "clone $label: git status clean" "clean" "$(out=$($GIT -C "$d" status --porcelain) && [ -z "$out" ] && echo clean)"
	same "clone $label: mgit status clean" "$clean" "$(in_mg "$d" status | tail -n 1)"
	same "clone $label: remote origin and branch main's upstream" "$3 origin refs/heads/main" "$($GIT -C "$d" config remote.origin.url) $($GIT -C "$d" config branch.main.remote) $($GIT -C "$d" config branch.main.merge)"
}
cout=$(cd "$tmp" && mg clone "$cb" clone-path 2>&1)
same "clone path: exit 0" 0 $?
clone_cmp path "$tmp/clone-path" "$(cd "$cb" && pwd -P)"
case $cout in *"notice: 1 submodule not fetched"*": sub"*) ok "clone: a notice names the submodule not fetched" ;; *) bad "clone submodule notice: $cout" ;; esac
case $cout in *"notice: 1 file is a Git LFS pointer, left as it is"*": big.bin"*) ok "clone: a notice names the LFS pointer left as it is" ;; *) bad "clone LFS notice: $cout" ;; esac
case $cout in *"notice: .gitattributes asks for filter=lfs (.gitattributes:1), eol=crlf (.gitattributes:2)"*) ok "clone: a notice names the filter and eol attributes not applied" ;; *) bad "clone attributes notice: $cout" ;; esac
mkdir -p "$tmp/guess" && (cd "$tmp/guess" && mg clone "standin:$cb/" >/dev/null 2>&1 && mg clone "https://standin$cb" x/y/ >/dev/null 2>&1)
same "clone: the directory is named as git names it, and made with its parents" "clone-bare $($GIT -C "$cb" rev-parse main)" "$(ls "$tmp/guess" | head -n 1) $(in_git "$tmp/guess/x/y" rev-parse HEAD)"
mkdir "$tmp/clone-ssh"
mg clone "standin:$cb" "$tmp/clone-ssh" > /dev/null 2>&1
same "clone ssh: exit 0 (into an empty directory that was there)" 0 $?
grep -qxF "git-upload-pack '$cb'" "$fb/commands" && ok "clone ssh: runs git-upload-pack 'PATH' on the far side" || bad "clone ssh ran: $(tail -n 2 "$fb/commands")"
clone_cmp ssh "$tmp/clone-ssh" "standin:$cb"
mg clone "https://standin$cb" "$tmp/clone-https" > /dev/null 2>&1
same "clone https: exit 0" 0 $?
clone_cmp https "$tmp/clone-https" "https://standin$cb"
case $(head -n 1 "$fb/curl-args") in "-q --silent --show-error "*" --user-agent mgit/"*" https://standin$cb/info/refs?service=git-upload-pack") ok "clone https: curl runs with -q (no .curlrc) and no credentials" ;; *) bad "curl was run as: $(head -n 1 "$fb/curl-args")" ;; esac
grep -c -e ' -u ' -e ' --user ' -e '--netrc' -e ' -n ' -e 'Authorization' -e '--oauth2' -e ' -K ' -e '--config ' "$fb/curl-args" > "$tmp/credhits"
same "clone https: no credential option reaches curl (in each of its runs)" "yes 0" "$([ -s "$fb/curl-args" ] && echo yes) $(cat "$tmp/credhits")"
same "clone ssh: the pack came in deltas and stays one pack" "1 yes" "$(ls "$tmp"/clone-ssh/.git/objects/pack/*.pack | wc -l) $($GIT verify-pack -v "$tmp"/clone-ssh/.git/objects/pack/*.idx | grep -q '^chain length' && echo yes)"
$GIT -C "$tmp/clone-ssh" verify-pack "$tmp"/clone-ssh/.git/objects/pack/*.idx >/dev/null 2>&1 && ok "clone ssh: git verify-pack accepts the idx mgit wrote" || bad "git verify-pack refused the clone's idx"
cp "$(ls "$tmp"/clone-ssh/.git/objects/pack/*.pack)" "$tmp/re.pack"
$GIT index-pack -o "$tmp/re.idx" "$tmp/re.pack" >/dev/null 2>&1
same_files "clone ssh: the idx is byte for byte the one git index-pack writes for the same pack" "$tmp/re.idx" "$(ls "$tmp"/clone-ssh/.git/objects/pack/*.idx)"
cp "$(ls "$tmp"/clone-https/.git/objects/pack/*.pack)" "$tmp/re.pack"
$GIT index-pack -o "$tmp/re.idx" "$tmp/re.pack" >/dev/null 2>&1
same_files "clone https: the idx is byte for byte the one git index-pack writes for the same pack" "$tmp/re.idx" "$(ls "$tmp"/clone-https/.git/objects/pack/*.idx)"

# 30. fetch: new commits, a new branch, a force-moved branch and a new tag, against git fetch --tags in git's clone
(
	cd "$cs" || exit 1
	at 1800010000
	printf 'more\n' >> data.txt
	$GIT commit -q -a -m 'More'
	at 1800010100
	printf 'feature\n' > feature.txt
	$GIT checkout -q -b feature
	$GIT add -A && $GIT commit -q -m Feature
	$GIT checkout -q side
	$GIT reset -q --hard HEAD~1
	at 1800010200
	printf 'side again\n' > side.txt
	$GIT add -A && $GIT commit -q -m 'Side again'
	$GIT checkout -q main
	$GIT tag -a -m 'Version 1.1.0' v1.1.0
	$GIT -C "$cb" fetch -q --force "$cs" +main:main +feature:feature +side:side refs/tags/v1.1.0:refs/tags/v1.1.0
) 2>/dev/null || bad "fetch fixture"
$GIT -C "$gref" fetch -q --tags origin 2>/dev/null
for t in path ssh https; do
	d=$tmp/clone-$t
	refs_of "$d" | cut -d' ' -f1 > "$tmp/old-$t"
	ls "$d"/.git/objects/pack/*.idx > "$tmp/packs-$t"
	fout=$(in_mg "$d" fetch 2>&1)
	same "fetch $t: exit 0" 0 $?
	same "fetch $t: refs as git fetch --tags's" "$(refs_of "$gref")" "$(refs_of "$d")"
	quiet "fetch $t: git fsck --strict" $GIT -C "$d" fsck --strict --no-dangling
	new=$(ls "$d"/.git/objects/pack/*.idx | grep -vxF -f "$tmp/packs-$t")
	want=$($GIT -C "$cb" rev-list --objects --all --not $(cat "$tmp/old-$t") | wc -l)
	same "fetch $t: one new pack with only what the clone lacked ($want objects)" "1 $want" "$(printf '%s\n' "$new" | grep -c .) $($GIT show-index < "$new" | wc -l)"
	case $fout in *"[new branch]"*"feature -> origin/feature"*) ok "fetch $t: reports the new branch" ;; *) bad "fetch $t output: $fout" ;; esac
	case $fout in *"+ "*"side -> origin/side  (forced update)"*) ok "fetch $t: a forced update of a tracking ref, as the + in its fetch line allows" ;; *) bad "fetch $t forced: $fout" ;; esac
	case $fout in *"[new tag]"*"v1.1.0 -> v1.1.0"*) ok "fetch $t: reports the new tag" ;; *) bad "fetch $t tag: $fout" ;; esac
	out=$(in_mg "$d" fetch 2>&1)
	same "fetch $t: a second fetch finds nothing and says nothing" "0 [] 1" "$? [$out] $(ls "$d"/.git/objects/pack/*.idx | grep -vxF -f "$tmp/packs-$t" | grep -c .)"
done
(cd "$cs" && $GIT tag -f light HEAD~2 && $GIT -C "$cb" fetch -q --force "$cs" +refs/tags/light:refs/tags/light) >/dev/null 2>&1
before=$(refs_of "$tmp/clone-ssh")
out=$(in_mg "$tmp/clone-ssh" fetch 2>&1)
st=$?
case "$st $out" in "1 "*"! [rejected]"*"light -> light  (would clobber existing tag)"*) ok "fetch: a tag that moved there is refused here (would clobber), exit 1" ;; *) bad "fetch tag clobber ($st): $out" ;; esac
same "fetch: the refused tag is unchanged here" "$before" "$(refs_of "$tmp/clone-ssh")"
$GIT -C "$tmp/clone-ssh" tag -d light >/dev/null
ls "$tmp"/clone-ssh/.git/objects/pack/*.idx > "$tmp/packs-ssh"
: > "$fb/upload-in"
fout=$(in_mg "$tmp/clone-ssh" fetch 2>&1)
st=$?
same "fetch: a tag at a commit here already: the ref moves, no want is sent, no pack comes" "0 $($GIT -C "$cb" rev-parse light) 0 0" "$st $(in_git "$tmp/clone-ssh" rev-parse light) $(grep -c 'want ' "$fb/upload-in") $(ls "$tmp"/clone-ssh/.git/objects/pack/*.idx | grep -vxF -f "$tmp/packs-ssh" | grep -c .)"
$GIT -C "$tmp/clone-path" config remote.origin.fetch 'refs/heads/*:refs/remotes/origin/*'
(cd "$cs" && $GIT checkout -q side && $GIT reset -q --hard HEAD~1 && at 1800010300 && printf 'side 3\n' > side.txt && $GIT add -A && $GIT commit -q -m 'Side 3' && $GIT checkout -q main && $GIT -C "$cb" fetch -q --force "$cs" +side:side) >/dev/null 2>&1
before=$(in_git "$tmp/clone-path" rev-parse origin/side)
out=$(in_mg "$tmp/clone-path" fetch 2>&1)
st=$?
case "$st $out" in "1 "*"! [rejected]"*"side -> origin/side  (non-fast-forward)"*) ok "fetch: without + in the fetch line a non-fast-forward is refused" ;; *) bad "fetch non-ff ($st): $out" ;; esac
same "fetch: the refused tracking ref is unchanged" "$before" "$(in_git "$tmp/clone-path" rev-parse origin/side)"
same "fetch: an unknown remote is refused" "128 1" "$(in_mg "$tmp/clone-path" fetch nosuch > "$tmp/out" 2>&1; echo $?) $(grep -c 'no remote named nosuch' "$tmp/out")"

# 31. negotiation: 40 commits of local work newer than anything the remote has, then a fetch of 2 new commits. The haves
# go newest first in rounds of 32; the second round meets commits the remote has, so 64 haves are sent, not all 122.
ng=$tmp/clone-neg
mg clone "standin:$cb" "$ng" > /dev/null 2>&1 || bad "negotiation clone"
(
	cd "$ng" || exit 1
	"$MGIT" branch local && "$MGIT" checkout local >/dev/null || exit 1
	n=0
	while [ $n -lt 40 ]; do
		n=$((n + 1))
		at $((1800100000 + n))
		printf '%s\n' "$n" >> local.txt
		"$MGIT" commit -q -m "Local $n" || exit 1
	done
	"$MGIT" checkout main >/dev/null
) || bad "negotiation fixture"
(cd "$cs" && for k in 1 2; do at $((1800200000 + k)) && printf 'new %s\n' "$k" >> data.txt && $GIT commit -q -a -m "New $k"; done && $GIT -C "$cb" fetch -q "$cs" main:main) >/dev/null 2>&1
old=$(refs_of "$ng" | cut -d' ' -f1)
ls "$ng"/.git/objects/pack/*.idx > "$tmp/packs-neg"
: > "$fb/upload-in"
in_mg "$ng" fetch > /dev/null 2>&1 || bad "negotiation fetch"
same "fetch: haves stop with the round that meets a common commit (64 sent, not every commit here)" 64 "$(grep -ac 'have [0-9a-f]\{40\}' "$fb/upload-in")"
new=$(ls "$ng"/.git/objects/pack/*.idx | grep -vxF -f "$tmp/packs-neg")
same "fetch: after the negotiation the pack holds only the 2 new commits' objects" "6 6" "$($GIT -C "$ng" rev-list --objects origin/main --not $old | wc -l) $($GIT show-index < "$new" | wc -l)"
same "fetch: the new commits arrived" "$($GIT -C "$cb" rev-parse main)" "$(in_git "$ng" rev-parse origin/main)"
mg clone "https://standin$cb" "$tmp/neg-https" > /dev/null 2>&1 || bad "negotiation https clone"
(cd "$tmp/neg-https" && "$MGIT" branch local && "$MGIT" checkout local >/dev/null && n=0 && while [ $n -lt 40 ]; do n=$((n + 1)); at $((1800300000 + n)); printf '%s\n' "$n" >> local.txt; "$MGIT" commit -q -m "Local $n"; done && "$MGIT" checkout main >/dev/null) || bad "https negotiation fixture"
(cd "$cs" && at 1800400000 && printf 'newer\n' >> data.txt && $GIT commit -q -a -m Newer && $GIT -C "$cb" fetch -q "$cs" main:main) >/dev/null 2>&1
old=$(refs_of "$tmp/neg-https" | cut -d' ' -f1)
ls "$tmp"/neg-https/.git/objects/pack/*.idx > "$tmp/packs-neg"
: > "$fb/curl-args"
in_mg "$tmp/neg-https" fetch > /dev/null 2>&1 || bad "https negotiation fetch"
same "fetch https: two rounds of haves, then the request with done (3 POSTs)" 3 "$(grep -c -e '--data-binary' "$fb/curl-args")"
new=$(ls "$tmp"/neg-https/.git/objects/pack/*.idx | grep -vxF -f "$tmp/packs-neg")
same "fetch https: the pack holds only the new commit's objects" "3 3" "$($GIT -C "$tmp/neg-https" rev-list --objects origin/main --not $old | wc -l) $($GIT show-index < "$new" | wc -l)"

# 32. pull: fetch, then fast-forward only
c=$tmp/clone-ssh
out=$(in_mg "$c" pull 2>&1)
same "pull: fast-forwards the branch to origin's" "$($GIT -C "$cb" rev-parse main)" "$(in_git "$c" rev-parse HEAD)"
case $out in *"Fast-forward"*) ok "pull: says Fast-forward" ;; *) bad "pull output: $out" ;; esac
same "pull: the files are the remote's" "$($GIT -C "$cb" show main:data.txt | sha256sum)" "$(sha256sum < "$c/data.txt")"
same "pull: git status clean after it" "clean" "$(out=$($GIT -C "$c" status --porcelain) && [ -z "$out" ] && echo clean)"
same "pull: up to date the second time" "Already up to date." "$(in_mg "$c" pull 2>/dev/null | tail -n 1)"
printf 'mine\n' > "$c/mine.txt"
in_mg "$c" commit -q -m 'Mine' || bad "pull fixture commit"
(cd "$cs" && at 1800500000 && printf 'theirs\n' >> data.txt && $GIT commit -q -a -m Theirs && $GIT -C "$cb" fetch -q "$cs" main:main) >/dev/null 2>&1
before=$(in_git "$c" rev-parse HEAD)
out=$(in_mg "$c" pull 2>&1)
st=$?
case "$st $out" in "128 "*"not a fast-forward"*"mgit pulls fast-forwards only"*) ok "pull: refuses diverged history, saying it pulls fast-forwards only" ;; *) bad "pull diverged ($st): $out" ;; esac
same "pull: the refused pull leaves HEAD and the files" "$before mine" "$(in_git "$c" rev-parse HEAD) $(cat "$c/mine.txt")"
same "pull: the refused pull still fetched" "$($GIT -C "$cb" rev-parse main)" "$(in_git "$c" rev-parse origin/main)"
$GIT -C "$tmp/clone-https" tag -d light >/dev/null
out=$(in_mg "$tmp/clone-https" pull 2>&1)
same "pull https: fast-forwards" "$($GIT -C "$cb" rev-parse main)" "$(in_git "$tmp/clone-https" rev-parse HEAD)"
in_mg "$tmp/clone-https" checkout "$(in_git "$tmp/clone-https" rev-parse HEAD)" >/dev/null 2>&1
same "pull: refused on a detached HEAD" "128 1" "$(in_mg "$tmp/clone-https" pull > "$tmp/out" 2>&1; echo $?) $(grep -c 'HEAD is detached' "$tmp/out")"
$GIT init -q --bare -b main "$tmp/empty.git"
out=$(cd "$tmp" && mg clone "$tmp/empty.git" empty-clone 2>&1)
same "clone: an empty repository: exit 0, a warning, HEAD on main" "0 1 refs/heads/main" "$? $(printf '%s\n' "$out" | grep -c 'empty repository') $($GIT -C "$tmp/empty-clone" symbolic-ref HEAD)"
$GIT -C "$tmp/empty.git" fetch -q "$cs" main:main >/dev/null 2>&1
in_mg "$tmp/empty-clone" pull >/dev/null 2>&1
same "pull: into the clone of an empty repository checks out its first branch" "$($GIT -C "$cs" rev-parse main) clean" "$(in_git "$tmp/empty-clone" rev-parse HEAD) $(out=$($GIT -C "$tmp/empty-clone" status --porcelain) && [ -z "$out" ] && echo clean)"

# 33. refusals: SHA-256 repositories, credentials, other schemes, servers that are not smart HTTP, an occupied
# directory; and packs that are wrong in each way a far side could send them (the canned host), none of which may
# leave a clone or move a ref.
s2w=$tmp/s256w s2=$tmp/s256.git
$GIT init -q --object-format=sha256 -b main "$s2w" && printf 'x\n' > "$s2w/x" && $GIT -C "$s2w" add -A && $GIT -C "$s2w" commit -q -m x
$GIT clone -q --bare "$s2w" "$s2" 2>/dev/null
for t in path ssh https; do
	case $t in path) u=$s2 ;; ssh) u=standin:$s2 ;; https) u=https://standin$s2 ;; esac
	out=$(cd "$tmp" && mg clone "$u" s256-clone 2>&1)
	st=$?
	same "clone $t refuses a SHA-256 repository, leaving nothing" "128 1 absent" "$st $(printf '%s\n' "$out" | grep -c 'sha256 object names; mgit works with SHA-1 repositories only') $([ -e "$tmp/s256-clone" ] || echo absent)"
done
lines=$(wc -l < "$fb/curl-args")
out=$(cd "$tmp" && mg clone https://bob:pw@standin/x.git cred-clone 2>&1)
same "clone refuses an https url with a user name or password, and runs no curl" "128 1 $lines absent" "$? $(printf '%s\n' "$out" | grep -c 'anonymously only') $(wc -l < "$fb/curl-args") $([ -e "$tmp/cred-clone" ] || echo absent)"
case $(cd "$tmp" && mg clone git://standin/x.git 2>&1; echo " exit $?") in *"not git://"*" exit 128") ok "clone refuses git:// (ssh, https or a path only)" ;; *) bad "git:// was not refused" ;; esac
case $(cd "$tmp" && mg clone https://private/x.git 2>&1; echo " exit $?") in *"HTTP 401"*"anonymously only"*" exit 128") ok "clone: a server asking for credentials (401) is refused as such" ;; *) bad "401 was not refused as such" ;; esac
case $(cd "$tmp" && mg clone https://dumb/x.git 2>&1; echo " exit $?") in *"not a smart git http server"*" exit 128") ok "clone: a dumb http server is refused" ;; *) bad "a dumb http server was not refused" ;; esac
case $(cd "$tmp" && mg clone https://moved/x.git 2>&1; echo " exit $?") in *"HTTP 301"*"moved to https://standin/elsewhere.git"*" exit 128") ok "clone: a redirect is named, not followed" ;; *) bad "a redirect was not refused as such" ;; esac
case $(cd "$tmp" && mg clone https://broken/x.git 2>&1; echo " exit $?") in *"curl ended badly (exit 7)"*" exit 128") ok "clone: curl's own failure is reported with its exit status" ;; *) bad "a failing curl was not reported" ;; esac
mkdir -p "$tmp/occupied" && printf 'keep\n' > "$tmp/occupied/keep"
out=$(cd "$tmp" && mg clone "$cb" occupied 2>&1)
same "clone refuses a directory that is not empty, and leaves it" "128 1 keep" "$? $(printf '%s\n' "$out" | grep -c 'already exists and is not an empty directory') $(ls "$tmp/occupied")"
case $(cd "$tmp" && mg clone github.com:someone/x.git 2>&1; echo " exit $?") in *"test ssh: refusing host github.com"*" exit 128") ok "clone: the harness refuses any ssh host but its own" ;; *) bad "the harness let a clone through to another host" ;; esac
# canned PACKFILE: the bare source's advertisement (as git-upload-pack gives it), NAK, then PACKFILE in side-band-64k
canned() {
	printf 0000 | /usr/bin/git-upload-pack "$cb" > "$fb/canned"
	printf '0008NAK\n' >> "$fb/canned"
	rm -rf "$tmp/sb" && mkdir "$tmp/sb" && split -b 65000 "$1" "$tmp/sb/x"
	for ch in "$tmp"/sb/x*; do printf '%04x\001' $(($(wc -c < "$ch") + 5)); cat "$ch"; done >> "$fb/canned"
	printf 0000 >> "$fb/canned"
}
refused() {
	label=$1 why=$2
	out=$(cd "$tmp" && mg clone canned:x canned-clone 2>&1)
	st=$?
	same "clone refuses $label, leaving nothing" "128 1 absent" "$st $(printf '%s\n' "$out" | grep -c "$why") $([ -e "$tmp/canned-clone" ] || echo absent)"
}
$GIT -C "$cb" pack-objects -q --revs --all --stdout --delta-base-offset < /dev/null > "$tmp/good.pack"
canned "$tmp/good.pack"
out=$(cd "$tmp" && mg clone canned:x canned-clone 2>&1)
st=$?
same "clone canned: the canned answer itself is good" "0 $($GIT -C "$cb" rev-parse main)" "$st $(in_git "$tmp/canned-clone" rev-parse HEAD)"
rm -rf "$tmp/canned-clone"
head -c -1 "$tmp/good.pack" > "$tmp/bad.pack"
if [ "$(tail -c 1 "$tmp/good.pack" | od -An -tx1 | tr -d ' ')" = 00 ]; then printf '\001'; else printf '\000'; fi >> "$tmp/bad.pack"
canned "$tmp/bad.pack"
refused "a pack whose SHA-1 trailer does not match" "SHA-1 trailer does not match"
head -c 2000 "$tmp/good.pack" > "$tmp/bad.pack"
canned "$tmp/bad.pack"
refused "a pack cut short" "the pack that came is refused"
$GIT -C "$cb" rev-list --all | $GIT -C "$cb" pack-objects -q --stdout > "$tmp/bad.pack"
canned "$tmp/bad.pack"
refused "a pack of commits without their trees" "lacks object"
$GIT -C "$m" pack-objects -q --revs --all --stdout < /dev/null > "$tmp/bad.pack"
canned "$tmp/bad.pack"
refused "a pack of some other repository's objects" "lacks object"
$GIT -C "$cb" pack-objects -q --revs --all --stdout --no-reuse-delta < /dev/null > "$tmp/ref.pack"
same "clone canned: the second pack has deltas (written without --delta-base-offset: REF_DELTA)" yes "$($GIT index-pack -o "$tmp/ref.idx" "$tmp/ref.pack" >/dev/null 2>&1 && $GIT verify-pack -v "$tmp/ref.idx" | grep -q '^chain length' && echo yes)"
canned "$tmp/ref.pack"
out=$(cd "$tmp" && mg clone canned:x canned-ref 2>&1)
st=$?
same "clone: a pack of REF_DELTA entries is indexed and checked" "0 $($GIT -C "$cb" rev-parse main)" "$st $(in_git "$tmp/canned-ref" rev-parse HEAD)"
quiet "clone: git fsck --strict on the REF_DELTA clone" $GIT -C "$tmp/canned-ref" fsck --strict --no-dangling

# 34. checkout's notices and its remote-tracking branches, the check before ssh, binary files, long runs of NULs, files
# over max-size, host names in context, deltas and side-band on push, check's warnings for what GitHub accepts without
# its content (LFS pointers, submodule entries), and the portable SHA-1 rounds
v1=$tmp/v601 vsrc=$tmp/v601/src.git
mkdir -p "$v1"
cat > "$v1/rules.conf" <<'EOF'
max-size 104857600
branch ^(main|side|lfs|series)$
tag ^v[0-9]+\.[0-9]+\.[0-9]+$
secret \bAKIA[0-9A-Z]{16}\b
private \b(hostA|hostB)\b
private (?i)\b[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}\b
allow (?i)@example\.(com|org|net)\b
EOF
cp "$v1/rules.conf" "$XDG_CONFIG_HOME/mgit/check.conf"
$GIT init -q -b main "$v1/w"
(
	cd "$v1/w" || exit 1
	at 1800900000
	printf 'plain\n' > a.txt
	$GIT add -A && $GIT commit -q -m Start
	$GIT checkout -q -b lfs
	printf 'version https://git-lfs.github.com/spec/v1\noid sha256:4d7a214614ab2935c943f9e0ff69d22eadbb8f32b1258daaa5e2ca24d17e2393\nsize 12345\n' > model.bin
	printf '*.bin filter=lfs diff=lfs merge=lfs -text\n' > .gitattributes
	$GIT add -A && $GIT update-index --add --cacheinfo "160000,$($GIT rev-parse HEAD),mod" && $GIT commit -q -m 'LFS and a submodule'
	$GIT checkout -q -b side main
	printf 'side\n' > side.txt
	$GIT add -A && $GIT commit -q -m Side
	$GIT checkout -q main
) || bad "section 34's source fixture"
$GIT clone -q --bare "$v1/w" "$vsrc" 2>/dev/null
mg clone "standin:$vsrc" "$v1/c1" > /dev/null 2>&1 || bad "clone of section 34's source"
# checkout says what clone says about what it leaves as stored
in_mg "$v1/c1" branch lfs origin/lfs > /dev/null 2>&1
out=$(in_mg "$v1/c1" checkout lfs 2>&1)
case $out in *"notice: 1 submodule not fetched"*": mod"*) ok "checkout: a notice names the submodule not fetched" ;; *) bad "checkout submodule notice: $out" ;; esac
case $out in *"notice: 1 file is a Git LFS pointer, left as it is"*": model.bin"*) ok "checkout: a notice names the LFS pointer" ;; *) bad "checkout LFS notice: $out" ;; esac
case $out in *"notice: .gitattributes asks for filter=lfs (.gitattributes:1)"*) ok "checkout: a notice names the filter not applied" ;; *) bad "checkout attributes notice: $out" ;; esac
same "checkout: no notice where nothing new needs one" 0 "$(in_mg "$v1/c1" checkout main 2>&1 | grep -c 'notice:')"
# checkout of a branch that is only on the remote makes it, tracking the remote's, as git does
$GIT clone -q "$vsrc" "$v1/g2" 2>/dev/null
mg clone "standin:$vsrc" "$v1/c2" > /dev/null 2>&1
out=$(in_mg "$v1/c2" checkout side 2>&1)
st=$?
same "checkout of a remote's branch: git's two lines, exit 0" "0 branch 'side' set up to track 'origin/side'. Switched to a new branch 'side'" "$st $(printf '%s\n' "$out" | tr '\n' ' ' | sed 's/ $//')"
(cd "$v1/g2" && $GIT checkout -q side) 2>/dev/null
same "checkout of a remote's branch: HEAD and the branch as git's" "$($GIT -C "$v1/g2" symbolic-ref HEAD) $($GIT -C "$v1/g2" rev-parse side)" "$($GIT -C "$v1/c2" symbolic-ref HEAD) $($GIT -C "$v1/c2" rev-parse side)"
same "checkout of a remote's branch: its upstream as git sets it" "$($GIT -C "$v1/g2" config --get-regexp '^branch\.side\.')" "$($GIT -C "$v1/c2" config --get-regexp '^branch\.side\.')"
same "checkout of a remote's branch: the files as git's" "$(listing "$v1/g2")" "$(listing "$v1/c2")"
same "checkout of a remote's branch: git status clean" clean "$(out=$($GIT -C "$v1/c2" status --porcelain) && [ -z "$out" ] && echo clean)"
in_mg "$v1/c2" checkout main > /dev/null 2>&1
same "checkout of the branch made so: an ordinary switch the second time" "Switched to branch 'side'" "$(in_mg "$v1/c2" checkout side 2>&1)"
fails "checkout: a name no branch, revision or remote's branch has is still refused" in_mg "$v1/c2" checkout nosuch
in_mg "$v1/c2" remote add second "standin:$vsrc"
in_mg "$v1/c2" fetch second > /dev/null 2>&1
out=$(in_mg "$v1/c2" checkout lfs 2>&1)
case "$? $out" in "128 "*"more than one remote (origin, second)"*) ok "checkout: a branch two remotes have is refused, naming both" ;; *) bad "checkout with two remotes: $out" ;; esac
# push: the check runs before ssh starts, so a refused push never connects
mg init "$v1/p" > /dev/null
printf 'clean\n' > "$v1/p/a.txt"
in_mg "$v1/p" commit -q -m Start
$GIT init -q --bare -b main "$v1/p.git"
in_mg "$v1/p" remote add origin "standin:$v1/p.git"
in_mg "$v1/p" push > /dev/null 2>&1 || bad "first push of the check-before-ssh fixture"
printf 'key AKIA%s\n' ABCDEFGHIJKLMNOP > "$v1/p/creds.txt"
in_mg "$v1/p" commit -q -m Creds
lines=$(wc -l < "$fb/commands")
out=$(in_mg "$v1/p" push 2>&1)
same "push: refused by the check before ssh runs (the stand-in ssh never started)" "1 1 $lines" "$([ $? -ne 0 ] && echo 1) $(printf '%s\n' "$out" | grep -c 'FAIL secret') $(wc -l < "$fb/commands")"
# binary files get the size and name rules only; their bytes are not text
rm -rf "$v1/k" && mg init "$v1/k" > /dev/null
printf 'int x;\n' > "$v1/k/x.c"
in_mg "$v1/k" commit -q -m Start
printf 'ELF\000\001built on hostA, key AKIA%s\n' ABCDEFGHIJKLMNOP > "$v1/k/tool.bin"
in_mg "$v1/k" commit -q -m Binary
out=$(in_mg "$v1/k" check 2>&1)
same "check: a binary file's bytes are not read as text (a NUL in its first 8000 bytes)" "0 0" "$? $(printf '%s\n' "$out" | grep -c '^FAIL')"
printf 'built on hostA, key AKIA%s\n' ABCDEFGHIJKLMNOP > "$v1/k/tool.txt"
in_mg "$v1/k" commit -q -m Text
same "check: the same bytes as text still fail, both rules on the one line" "1 1" "$(in_mg "$v1/k" check > "$tmp/k.out" 2>&1; echo $?) $(grep -c '^FAIL secret:[0-9]*,private:[0-9]* *tool.txt:1:' "$tmp/k.out")"
rm -rf "$v1/k2" && mg init "$v1/k2" > /dev/null
printf 'a\000b' > "$v1/k2/hostA-image.bin"
in_mg "$v1/k2" commit -q -m Name
same "check: a binary file's name still goes through the private rules" "1 1" "$(in_mg "$v1/k2" check > "$tmp/k.out" 2>&1; echo $?) $(grep -c '^FAIL private:[0-9]* *hostA-image.bin:' "$tmp/k.out")"
# a file over max-size is refused for its size, and its text is not read
rm -rf "$v1/k3" && mg init "$v1/k3" > /dev/null
{ seq 1 2000; echo 'built on hostA'; } > "$v1/k3/big.txt"
in_mg "$v1/k3" commit -q -m Big
sed 's/^max-size .*/max-size 5000/' "$v1/rules.conf" > "$XDG_CONFIG_HOME/mgit/check.conf"
in_mg "$v1/k3" check > "$tmp/k.out" 2>&1
same "check: a file over max-size fails on its size alone, its text unread" "1 0" "$(grep -c '^FAIL size *big.txt:' "$tmp/k.out") $(grep -c '^FAIL private' "$tmp/k.out")"
# a long run of NULs in a text file costs no more than reading it, and what follows it is still checked
{ cat "$here/check.conf"; printf 'private \\b(hostA|hostB)\\b\n'; } > "$XDG_CONFIG_HOME/mgit/check.conf"
rm -rf "$v1/k4" && mg init "$v1/k4" > /dev/null
{ seq 1 2000; head -c 40000000 /dev/zero; printf '\nbuilt on hostA\n'; } > "$v1/k4/log.txt"
in_mg "$v1/k4" commit -q -m Log
out=$(cd "$v1/k4" && timeout 10 "$MGIT" check 2>&1)
same "check: 40 MB of NULs in a text file, then a host name, under the shipped rules: found, within 10 s" "1 1" "$? $(printf '%s\n' "$out" | grep -c '^FAIL private:[0-9]* *log.txt:2002:')"
# host names in context: a rule made of whole words passes a numbered series (b00 ... b30) and catches the name in
# text. These rows test the rule as a settings file writes it; the plain \b form, the negative control, fails on the
# series.
rm -rf "$v1/k5" && mg init "$v1/k5" > /dev/null
n=0
while [ $n -le 30 ]; do mkdir -p "$v1/k5/files/b$(printf %02d $n)" && printf '%d\n' $n > "$v1/k5/files/b$(printf %02d $n)/f.txt"; n=$((n + 1)); done
printf 'see files/b26/f.txt and run-b26.log\n' > "$v1/k5/notes.txt"
in_mg "$v1/k5" commit -q -m Series
printf 'branch ^main$\nprivate \\b(b26)\\b\n' > "$XDG_CONFIG_HOME/mgit/check.conf"
same "check: the plain host rule \\b(b26)\\b trips on a numbered series (the control): the path, then the note" "1 2" "$(in_mg "$v1/k5" check > "$tmp/k.out" 2>&1; echo $?) $(grep -c '^FAIL private' "$tmp/k.out")"
cat > "$XDG_CONFIG_HOME/mgit/check.conf" <<'EOF'
branch ^main$
private (^|[^[:alnum:]_./-])(b26)($|[^[:alnum:]_/-]|[.]($|[^[:alnum:]_]))
private \b(b26)/(b26)\b
EOF
same "check: the host rule in context passes the numbered series" "0" "$(in_mg "$v1/k5" check > "$tmp/k.out" 2>&1; echo $?)"
for line in 'built on b26' 'ssh b26 make' '(b26)' 'b26: done' "b26's disk" 'tested on b26.' 'mail jo@b26' 'b26/b26 both'; do
	rm -rf "$v1/k6" && mg init "$v1/k6" > /dev/null
	printf '%s\n' "$line" > "$v1/k6/notes.txt"
	in_mg "$v1/k6" commit -q -m Note
	same "check: the host rule in context catches: $line" "1 1" "$(in_mg "$v1/k6" check > "$tmp/k.out" 2>&1; echo $?) $(grep -c '^FAIL private[:,0-9a-z]* *notes.txt:1:' "$tmp/k.out")"
done
# GitHub accepts an LFS pointer with no LFS object and a submodule entry with no commits of its own: check warns
cp "$v1/rules.conf" "$XDG_CONFIG_HOME/mgit/check.conf"
out=$(in_mg "$v1/c1" check lfs 2>&1)
same "check: an LFS pointer and a submodule entry are warnings, and the check passes" "0 1 1" "$? $(printf '%s\n' "$out" | grep -c '^WARN lfs *model.bin: a Git LFS pointer') $(printf '%s\n' "$out" | grep -c '^WARN submodule *mod: a submodule entry')"
# push sends deltas: on objects in the same pack, and on what the far side has (a thin pack, as git push sends)
rm -rf "$v1/d" "$v1/d.git"
mg init "$v1/d" > /dev/null
$GIT init -q --bare -b main "$v1/d.git"
$GIT -C "$v1/d.git" config receive.unpackLimit 1 # the far side keeps each pack (index-pack --fix-thin)
seq 1 40000 > "$v1/d/data.txt"
in_mg "$v1/d" commit -q -m Start
in_mg "$v1/d" remote add origin "standin:$v1/d.git"
in_mg "$v1/d" push origin main > /dev/null 2>&1 || bad "delta fixture first push"
for k in 1 2 3 4 5 6; do
	awk -v k=$k '$0 == k * 5000 { print "changed " k; next } { print }' "$v1/d/data.txt" > "$v1/d/data.new" && mv "$v1/d/data.new" "$v1/d/data.txt"
	in_mg "$v1/d" commit -q -m "Change $k"
done
mkdir -p "$v1/cnt"
cat > "$v1/cnt/ssh" <<'EOF'
#!/bin/sh
# the harness's ssh, keeping what it is sent in sent
[ "$1" = -p ] && shift 2
case $1 in standin) ;; *) echo "test ssh: refusing host $1" >&2; exit 255 ;; esac
tee "${0%/*}/sent" | sh -c "$2"
EOF
chmod 755 "$v1/cnt/ssh"
(cd "$v1/d" && PATH="$v1/cnt:$PATH" timeout 60 "$MGIT" push origin main) > "$tmp/d.out" 2>&1 || bad "delta push: $(cat "$tmp/d.out")"
whole=$($GIT -C "$v1/d" rev-list --objects main~6..main | $GIT -C "$v1/d" pack-objects -q --stdout --window=0 --depth=0 | wc -c)
same "push: 6 versions of a 230 KB file sent in under 10 % of the bytes they take whole" yes "$([ "$(wc -c < "$v1/cnt/sent")" -lt $((whole / 10)) ] && echo yes)"
newest=$(ls -t "$v1"/d.git/objects/pack/*.idx | head -n 1)
same "push: the far side's pack holds the 6 versions as deltas" 6 "$($GIT verify-pack -v "$newest" | awk '$2 == "blob" && NF >= 7' | wc -l)"
case $(cat "$tmp/d.out") in *"Total 18 (delta "*) ok "push: says how many objects and deltas it sent" ;; *) bad "push summary: $(cat "$tmp/d.out")" ;; esac
same "push: no progress from the far side when stderr is no terminal (quiet), as git" 0 "$(grep -c 'Resolving deltas' "$tmp/d.out")"
printf 'one more\n' >> "$v1/d/data.txt"
in_mg "$v1/d" commit -q -m 'One more'
(cd "$v1/d" && PATH="$v1/cnt:$PATH" timeout 60 "$MGIT" push origin main) > "$tmp/d.out" 2>&1 || bad "thin push: $(cat "$tmp/d.out")"
newest=$(ls -t "$v1"/d.git/objects/pack/*.idx | head -n 1)
same "push: one more version goes as a delta on the far side's copy (thin), under 2 KB in all" "1 yes" "$($GIT verify-pack -v "$newest" | awk '$2 == "blob" && NF >= 7' | wc -l) $([ "$(wc -c < "$v1/cnt/sent")" -lt 2048 ] && echo yes)"
quiet "push: git fsck --strict on the far side after the delta pushes" $GIT -C "$v1/d.git" fsck --strict --no-dangling
$GIT clone -q "$v1/d.git" "$v1/dback" 2>/dev/null
same_files "push: git clone of the far side has the file as here" "$v1/d/data.txt" "$v1/dback/data.txt"
mg clone "standin:$v1/d.git" "$v1/dm" > /dev/null 2>&1
same_files "push: and so does mgit clone of it" "$v1/d/data.txt" "$v1/dm/data.txt"
# side-band on push: what the far side's hooks say comes back as remote: lines, and a hook's refusal is reported
mkdir -p "$v1/d.git/hooks"
printf '#!/bin/sh\necho "hook says hello" >&2\n' > "$v1/d.git/hooks/post-receive"
chmod 755 "$v1/d.git/hooks/post-receive"
printf 'again\n' >> "$v1/d/data.txt"
in_mg "$v1/d" commit -q -m Again
out=$(in_mg "$v1/d" push origin main 2>&1)
same "push: a hook's message comes back as a remote: line (side-band-64k)" "0 1" "$? $(printf '%s\n' "$out" | grep -cx 'remote: hook says hello')"
printf '#!/bin/sh\necho "no pushes today" >&2\nexit 1\n' > "$v1/d.git/hooks/pre-receive"
chmod 755 "$v1/d.git/hooks/pre-receive"
printf 'refused\n' >> "$v1/d/data.txt"
in_mg "$v1/d" commit -q -m Refused
before=$($GIT -C "$v1/d.git" rev-parse main)
out=$(in_mg "$v1/d" push origin main 2>&1)
same "push: a refusing hook: its remote: line, [remote rejected], exit 1, the branch unchanged" "1 1 1 $before" "$? $(printf '%s\n' "$out" | grep -cx 'remote: no pushes today') $(printf '%s\n' "$out" | grep -c '\[remote rejected\] main -> main (pre-receive hook declined)') $($GIT -C "$v1/d.git" rev-parse main)"
rm -f "$v1/d.git/hooks/pre-receive" "$v1/d.git/hooks/post-receive"
# the portable SHA-1 rounds (machines without the x86 SHA instructions) give git's ids too
if [ -n "${MGIT_PORTABLE:-}" ] || cc -std=c23 -O2 -ffp-contract=off -I"$mk" -DMK_SHA_PORTABLE -o "$tmp/mgit-portable" "$here"/src/*.c 2>/dev/null; then
	pm=${MGIT_PORTABLE:-$tmp/mgit-portable}
	for x in empty hello binary random70k seq; do
		same "portable SHA-1: hash-object $x" "$($GIT hash-object "$f/$x")" "$("$pm" hash-object "$f/$x")"
	done
else
	bad "the portable build did not compile"
fi

# 35. -C; log over every parent (--all, --first-parent, -<n>, --since and --until, --format, --stat, paths); diff
# between two revisions; ls-files; config --get. Each against git, whose diffs are taken with --no-renames.
h=$tmp/h610
$GIT init -q -b main "$h"
hc() { GIT_AUTHOR_DATE="$1 -0500" GIT_COMMITTER_DATE="$1 +0000" $GIT -C "$h" commit -q --allow-empty -m "$2"; }
hadd() { $GIT -C "$h" add -A; }
printf 'a1\n' > "$h/a"
mkdir -p "$h/d"
printf 'x\n' > "$h/d/x"
printf '#!/bin/sh\n' > "$h/run.sh"
printf 'file\n' > "$h/swap"
hadd
hc 1790000000 "$(printf 'root\n\nbody of root')"
$GIT -C "$h" checkout -q -b side
printf 's1\n' > "$h/s"
hadd
hc 1790000200 "$(printf 'side one\nsecond line of the subject  \n\nbody')"
$GIT -C "$h" checkout -q main
printf 'a2\n' >> "$h/a"
hadd
hc 1790000100 main1
$GIT -C "$h" tag -a -m 'annotated' v1
hc 1790000300 empty
GIT_AUTHOR_DATE='1790000400 +0100' GIT_COMMITTER_DATE='1790000400 +0000' $GIT -C "$h" merge -q --no-ff -m 'merge side' side
rm "$h/d/x" "$h/swap"
ln -s a "$h/swap"
printf 'b\000in\n' > "$h/bin"
chmod 755 "$h/run.sh"
printf 'a3\n' >> "$h/a"
hadd
hc 1790000500 "$(printf '\n  main2 with\ttab  \n')"
$GIT -C "$h" checkout -q -b later v1
printf 'l\n' > "$h/l"
hadd
hc 1790000600 later
$GIT -C "$h" checkout -q main
$GIT -C "$h" update-ref refs/tags/treeref "$($GIT -C "$h" rev-parse 'HEAD^{tree}')"
$GIT -C "$h" update-ref refs/remotes/origin/main "$($GIT -C "$h" rev-parse side)"
$GIT -C "$h" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
$GIT -C "$h" pack-refs --all
$GIT -C "$h" branch loose later
same "-C: rev-parse HEAD in another directory" "$($GIT -C "$h" rev-parse HEAD)" "$(mg -C "$h" rev-parse HEAD)"
same "-C twice, the second relative to the first, and an empty one" "$($GIT -C "$tmp" -C h610 -C '' rev-parse HEAD)" "$(mg -C "$tmp" -C h610 -C '' rev-parse HEAD)"
lg() { # NAME ARGS...: git log and mgit log with the same arguments, compared whole
	name=$1; shift
	in_git "$h" log "$@" > "$tmp/want"
	in_mg "$h" log "$@" > "$tmp/got"
	same_files "log $name" "$tmp/want" "$tmp/got"
}
lg "over every parent, newest first"
lg "--first-parent" --first-parent
lg "--all (branches, an annotated tag, a ref to a tree, a symbolic remote ref, packed and loose)" --all
lg "--all --format with every placeholder, %% and one it does not know" --all --format='%H %h|%an|%ad|%s|%%|%q|%n.'
lg "--format=tformat:" --format='tformat:%h %s'
lg "two revisions" --format=%s later side
lg "-2" -2
lg "-n 3 --format" -n 3 --format=%s
lg "--max-count=1 --all" --max-count=1 --all --format=%H
lg "--stat over every parent (a root, a merge, an empty commit, a binary file, a mode change, a file turned symlink)" --stat --no-renames
lg "--stat --format" --stat --no-renames --format='%h %ad %s'
lg "-- a file" --format=%s -- a
lg "-- a file only the side branch changed (the merge is simplified away)" --format=%s -- s
lg "-- a directory, then deleted" --format=%s -- d
lg "-- two paths, --stat" --stat --no-renames --format=%s -- a bin
same "-- a path no commit touches: exit 0, no output" "rc=0 []" "$(out=$(in_mg "$h" log -- nothing-here); echo "rc=$? [$out]")"
lg "--all -- path" --all --format=%s -- l
lg "--since with --stat and paths, the walk cut at the first older commit on each line" --since=@1790000150 --stat --no-renames --format='%h %ad %s' -- a s bin
lg "--until over a merge" --until=@1790000350 --format=%s
lg "--since and --until together, --all" --all --since=@1790000150 --until=@1790000450 --format=%s
(cd "$h/d" 2>/dev/null) || mkdir -p "$h/d"
(cd "$h/d" && $GIT log --format=%s -- ../a) > "$tmp/want"
(cd "$h/d" && mg log --format=%s -- ../a) > "$tmp/got"
same_files "log -- ../a from a subdirectory" "$tmp/want" "$tmp/got"
in_mg "$bigp" log --format=%h > "$tmp/got"
same "log %h over 2^14 packed objects: 8 digits, as git's" "$(in_git "$bigp" log --format=%h)" "$(cat "$tmp/got")"
# --since and --until: for each form, git's own reading of it (rev-parse --since) is T; commits at T+1, T and T-1 (or
# 120 s either side for forms that move with the clock) must split the same way under both tools
dates() {
	for spec in '@1790000000' '1790000000' '2026-11-12 03:50' '2026-11-12 3:50:07' '2026-11-12T03:50:10' \
		'2026-11-12 03:50 +0000' '2026-11-12 03:50:00 -0530' '2026-11-12 03:50Z' '2026-11-12T03:50:00Z' \
		'2026-07-04 12:00' '2026-11-01 01:30' '2026-03-08 02:30'; do
		printf 'fixed|%s\n' "$spec"
	done
	for spec in '26 hours ago' '10 minutes ago' '30 seconds ago' '3 days ago' '2 weeks ago' '1 week ago' '1.hour.ago' \
		'now' 'yesterday' '2026-07-04' '2026-01-15'; do
		printf 'moving|%s\n' "$spec"
	done
}
dn=0
dates > "$tmp/dates"
while IFS='|' read -r kind spec; do
	dn=$((dn + 1))
	r=$tmp/dates$dn
	$GIT init -q -b main "$r"
	t=$($GIT -C "$r" rev-parse --since="$spec" | sed 's/^--max-age=//')
	if [ "$kind" = fixed ]; then set -- $((t - 1)) $t $((t + 1)); else set -- $((t - 120)) $((t + 120)); fi
	for ts in "$@"; do
		GIT_AUTHOR_DATE="$ts +0000" GIT_COMMITTER_DATE="$ts +0000" $GIT -C "$r" commit -q --allow-empty -m "at $ts"
	done
	same "log --since='$spec' (git reads $t)" "$(in_git "$r" log --since="$spec" --format=%s)" "$(in_mg "$r" log --since="$spec" --format=%s)"
	same "log --until='$spec'" "$(in_git "$r" log --until="$spec" --format=%s)" "$(in_mg "$r" log --until="$spec" --format=%s)"
done < "$tmp/dates"
same "the date rows ran" 23 "$dn"
r=$tmp/dates1
same "log --after and --before are --since and --until" "$(in_git "$r" log --after=@1790000000 --before=@1790000000 --format=%s)" "$(in_mg "$r" log --after=@1790000000 --before=@1790000000 --format=%s)"
same "log -1 --until=DATE --format=%h: the newest commit before a time (for HEAD@{...})" "$(in_git "$r" log -1 --until=@1790000000 --format=%h)" "$(in_mg "$r" log -1 --until=@1790000000 --format=%h)"
out=$(in_mg "$r" log --since=garbage 2>&1)
same "log --since=garbage is refused with the date named, where git would read it as now" "128 1" "$? $(printf '%s\n' "$out" | grep -c "cannot read the date 'garbage'")"
st=$(for d in @9223372036854775807 @9223372036854775808 '106751991167300 days ago' '106751991167301 days ago' 99999999999999999999; do
	in_mg "$r" log --since="$d" > /dev/null 2>&1; printf '%s ' $?; done)
same "log --since: dates up to 2^63-1 seconds are read, past it refused (@<seconds>, <n> days ago, a bare number)" "0 128 0 128 128 " "$st"
# diff between two revisions, against git diff --no-renames
dr() { # NAME ARGS...
	name=$1; shift
	in_git "$h" diff --no-renames "$@" > "$tmp/want"
	in_mg "$h" diff "$@" > "$tmp/got"
	same_files "diff $name" "$tmp/want" "$tmp/got"
}
dr "REV REV: a patch over additions, a deletion, a binary file, a mode change and a file turned symlink" main~1 main
dr "REV REV over a merge's second parent" side main
dr "REV REV --stat" main~3 main --stat
dr "--stat REV REV" --stat "$($GIT -C "$h" rev-list --max-parents=0 HEAD)" later
dr "--name-only REV REV" --name-only v1 main
dr "a tag and a branch" v1 later
dr "REV REV -- a path" main~3 main -- a
dr "REV REV --stat -- a directory and a file" main~4 main --stat -- d swap
dr "a tree's id against a commit" "$($GIT -C "$h" rev-parse 'v1^{tree}')" main
dr "newer to older (reversed)" main main~3
same "diff --quiet REV REV: exit 1 when they differ" 1 "$(in_mg "$h" diff --quiet main~1 main; echo $?)"
same "diff --quiet REV REV: exit 0 for the same tree (an empty commit and its parent)" "0 0" "$(in_mg "$h" diff --quiet main~2 main~3; echo $?) $(in_git "$h" diff --quiet main~2 main~3; echo $?)"
same "diff REV REV of the same tree prints nothing" "rc=0 []" "$(out=$(in_mg "$h" diff main~2 main~3); echo "rc=$? [$out]")"
in_git "$g" diff --no-renames "$($GIT -C "$g" rev-list --max-parents=0 HEAD | tail -n 1)" HEAD > "$tmp/want"
in_mg "$g" diff "$($GIT -C "$g" rev-list --max-parents=0 HEAD | tail -n 1)" HEAD > "$tmp/got"
same_files "diff root HEAD over the fixture's whole history (quoted names, symlinks, binaries)" "$tmp/want" "$tmp/got"
printf 'f changed\n' > "$bigp/f"
$GIT -C "$bigp" add f
$GIT -C "$bigp" commit -q -m 'big two'
dr2() { in_git "$bigp" diff --no-renames "$@" > "$tmp/want"; in_mg "$bigp" diff "$@" > "$tmp/got"; }
dr2 HEAD~1 HEAD
same_files "diff REV REV over 2^14 packed objects: the index line abbreviates to 8, as git's" "$tmp/want" "$tmp/got"
printf 'f changed again\n' > "$bigp/f"
in_git "$bigp" diff HEAD > "$tmp/want"
in_mg "$bigp" diff > "$tmp/got"
same_files "diff (HEAD to the working tree) over 2^14 packed objects: 8 digits too" "$tmp/want" "$tmp/got"
out=$(in_mg "$h" diff main 2>&1)
same "diff with one revision is refused (two, or none)" "128 1" "$? $(printf '%s\n' "$out" | grep -c 'takes two revisions')"
# mgit's diff on code-like files of 40 to 5000 lines edited at random, each pair committed. Many minimal patches
# exist for such edits and git's own may be longer (its cost limits) or grouped otherwise (its indent heuristic), so
# the patch is held to what must hold: it applies with git apply and git apply -R gives the old file back, and its
# - and + lines are as few as an LCS allows. Every minimal patch has the same counts, so --stat and log --stat are
# compared with git's --minimal output byte for byte, and --stat's counts with the patch's own.
xd=$tmp/xdiff
$GIT init -q -b main "$xd"
codegen() { # SEED LINES
	awk -v s="$1" -v n="$2" 'BEGIN { srand(s); for (i = 0; i < n; i++) { r = rand()
		if (r < 0.15) print ""; else if (r < 0.25) print "}"; else if (r < 0.33) print "\t}"
		else if (r < 0.48) printf "\tx%d = %d;\n", int(rand() * 50), int(rand() * 9)
		else if (r < 0.56) printf "int f%d(void)\n{\n", int(rand() * 40)
		else printf "\t\tcall(%d);\n", int(rand() * 30) } }'
}
codeedit() { # SEED RATE < old > new
	awk -v s="$1" -v p="$2" 'BEGIN { srand(s) } { r = rand()
		if (r < p) next
		if (r < 2 * p) { printf "\tx%d = %d;\n", int(rand() * 50), int(rand() * 9); next }
		print
		if (r > 1 - p) { if (rand() < 0.5) print ""; else printf "\t\tcall(%d);\n", int(rand() * 30) } }'
}
xn=0 xapply=0 xmin=0 xcount=0 xstat=0
for spec in 1,40,0.1 2,40,0.3 3,200,0.05 4,200,0.2 5,200,0.4 6,1500,0.02 7,1500,0.1 8,1500,0.3 9,4000,0.05 10,4000,0.15 \
	11,4000,0.3 12,600,0.1 13,600,0.25 14,90,0.15 15,90,0.35 16,3000,0.2 17,2500,0.12 18,800,0.08 19,120,0.5 20,5000,0.25; do
	seed=${spec%%,*} rate=${spec##*,} lines=${spec#*,}
	lines=${lines%%,*}
	codegen "$seed" "$lines" > "$xd/code.c"
	cp "$xd/code.c" "$tmp/xold"
	$GIT -C "$xd" add -A && $GIT -C "$xd" commit -q -m "base $seed"
	codeedit $((seed + 1000)) "$rate" < "$xd/code.c" > "$xd/code.c.new"
	mv "$xd/code.c.new" "$xd/code.c"
	cp "$xd/code.c" "$tmp/xnew"
	$GIT -C "$xd" add -A && $GIT -C "$xd" commit -q --allow-empty -m "edit $seed"
	xn=$((xn + 1))
	in_mg "$xd" diff HEAD~1 HEAD > "$tmp/got"
	mkdir -p "$tmp/xapply"
	cp "$tmp/xold" "$tmp/xapply/code.c"
	if (cd "$tmp/xapply" && $GIT apply "$tmp/got") 2>/dev/null && cmp -s "$tmp/xapply/code.c" "$tmp/xnew" &&
		(cd "$tmp/xapply" && $GIT apply -R "$tmp/got") 2>/dev/null && cmp -s "$tmp/xapply/code.c" "$tmp/xold"; then :
	else
		xapply=$((xapply + 1))
	fi
	pc=$(awk '/^[+]/ && !/^[+][+][+] / { a++ } /^-/ && !/^--- / { d++ } END { print a + 0, d + 0 }' "$tmp/got")
	[ "$(echo $pc | awk '{ print $1 + $2 }')" = "$(lcs_cost "$tmp/xold" "$tmp/xnew")" ] || xmin=$((xmin + 1))
	in_mg "$xd" diff --stat HEAD~1 HEAD > "$tmp/got"
	sc=$(awk '/ changed/ { a = d = 0; if (match($0, /[0-9]+ insertion/)) a = substr($0, RSTART, RLENGTH) + 0
		if (match($0, /[0-9]+ deletion/)) d = substr($0, RSTART, RLENGTH) + 0; print a, d }' "$tmp/got")
	[ "$sc" = "$pc" ] || xcount=$((xcount + 1))
	in_git "$xd" diff --no-renames --minimal --stat HEAD~1 HEAD > "$tmp/want"
	cmp -s "$tmp/want" "$tmp/got" || xstat=$((xstat + 1))
done
same "diff REV REV over $xn generated code edits: each patch applies with git apply, and git apply -R restores the old file" "0 of $xn" "$xapply of $xn"
same "diff REV REV over those edits: - and + lines as few as the LCS allows" "0 of $xn" "$xmin of $xn"
same "diff --stat REV REV over those edits: the counts are the patch's own" "0 of $xn" "$xcount of $xn"
same "diff --stat REV REV over those edits, as git diff --minimal --stat" "0 of $xn" "$xstat of $xn"
in_git "$xd" log --stat --no-renames --minimal > "$tmp/want"
in_mg "$xd" log --stat > "$tmp/got"
same_files "log --stat over those edits, as git log --stat --minimal" "$tmp/want" "$tmp/got"
# ls-files: the index's paths, quoted as git quotes them, or NUL-ended with -z; below the current directory
for repo in "$m" "$g" "$h"; do
	same "ls-files in ${repo##*/}" "$(in_git "$repo" ls-files)" "$(in_mg "$repo" ls-files)"
	in_git "$repo" ls-files -z > "$tmp/want"
	in_mg "$repo" ls-files -z > "$tmp/got"
	same_files "ls-files -z in ${repo##*/}" "$tmp/want" "$tmp/got"
done
sub=$(in_git "$m" ls-files | grep -v '^"' | grep / | head -n 1 | cut -d/ -f1)
same "ls-files from a subdirectory ($sub)" "$(cd "$m/$sub" && $GIT ls-files)" "$(cd "$m/$sub" && mg ls-files)"
same "ls-files names quoted (a tab, a quote, a backslash, UTF-8)" "$(in_git "$m" ls-files | grep -c '^"')" "$(in_mg "$m" ls-files | grep -c '^"')"
mg init "$tmp/noindex" > /dev/null
same "ls-files with no index: nothing, exit 0" "rc=0 []" "$(out=$(in_mg "$tmp/noindex" ls-files); echo "rc=$? [$out]")"
# config --get: the nearest file that sets it, the last value in it; subsections keep their case
ch=$tmp/cfghome
mkdir -p "$ch/.config/git" "$tmp/cfgrepo"
printf '[user]\n\tname = Global Name\n\temail = global@example.com\n[core]\n\teditor = "vim -x"  ; a comment\n[remote "origin"]\n\turl = https://example.com/a.git\n[Section "Sub.Dots"]\n\tKey = "a \\"quoted\\" value with \\\\ and \\t" # trailing\n[multi]\n\tv = one\n\tv = two\n' > "$ch/.gitconfig"
printf '[user]\n\tname = XDG Name\n[xdg]\n\tonly = yes\n' > "$ch/.config/git/config"
$GIT init -q -b main "$tmp/cfgrepo"
printf '[user]\n\temail = local@example.com\n' >> "$tmp/cfgrepo/.git/config"
cg() { (cd "$1" && shift && env -u GIT_CONFIG_GLOBAL HOME="$ch" XDG_CONFIG_HOME="$ch/.config" $GIT config "$@"; echo "rc=$?"); }
cm() { (cd "$1" && shift && env -u GIT_CONFIG_GLOBAL HOME="$ch" XDG_CONFIG_HOME="$ch/.config" timeout 60 "$MGIT" config "$@" 2>/dev/null; echo "rc=$?"); }
for args in '--get user.email' '--global --get user.email' '--local --get user.email' '--get user.name' \
	'--get USER.NAME' '--get xdg.only' '--get core.editor' '--get remote.origin.url' '--get section.Sub.Dots.key' \
	'--get multi.v' '--get nope.nope' '--get section.sub.dots.key' '--local --get user.name'; do
	same "config $args (in a repository)" "$(cg "$tmp/cfgrepo" $args)" "$(cm "$tmp/cfgrepo" $args)"
done
for args in '--get user.email' '--global --get user.email' '--get xdg.only' '--get nope.nope'; do
	same "config $args (outside any repository)" "$(cg "$ch" $args)" "$(cm "$ch" $args)"
done
same "config --local outside a repository is refused" "rc=128" "$(cm "$ch" --local --get user.email)"
same "config --get with no section is refused" "rc=128" "$(cm "$ch" --get user)"

# 36. apply_delta's bounds: a delta's stated result size is checked against what its instructions can give (at most
# 0xFFFFFF bytes each, a copy's three size bytes) before anything is allocated, and a result of 0 bytes leaves its
# buffer NUL-terminated. The first rows are a pack whose delta copies 0x40000 bytes in one 3-byte instruction, which
# git's own encoder never writes (it caps a copy at 0x10000) but git's reader takes, so a bound of 0x10000 per
# instruction would wrongly refuse it. The pack is built byte by byte (stored zlib blocks, so no compressor is needed),
# indexed by git, then read back by mgit.
hexb() { printf %s "$1" | sed 's/../\\x&/g' | { read -r s; printf "$s"; }; }   # hex string to bytes
be32() { printf '%08x' "$1"; }
adler() { od -An -v -tu1 "$1" | tr -s ' ' '\n' | awk 'BEGIN { a = 1 } NF { a = (a + $1) % 65521; b = (b + a) % 65521 } END { printf "%04x%04x", b, a }'; }
zstore() {	# zlib stream of file $1 as stored blocks of at most 65535 bytes, to stdout
	n=$(stat -c %s "$1"); off=0; printf '\x78\x01'
	while :; do
		l=$((n - off)); [ $l -gt 65535 ] && l=65535; last=0; [ $((off + l)) -eq $n ] && last=1
		hexb "$(printf '%02x%02x%02x%02x%02x' $last $((l & 255)) $((l >> 8)) $((~l & 255)) $((~l >> 8 & 255)))"
		tail -c +$((off + 1)) "$1" | head -c $l
		off=$((off + l)); [ $last = 1 ] && break
	done
	hexb "$(adler "$1")"
}
bigcopy_pack() {	# $1: the .pack to write. Base: "x" and 0x40000 zero bytes; the delta's one copy takes all but the "x".
	d=$(dirname "$1")
	{ printf x; head -c 262144 /dev/zero; } > "$d/base.raw"
	head -c 262144 /dev/zero > "$d/want.raw"
	hexb 818010808010c10104 > "$d/delta.raw"	# src 0x40001, dst 0x40000, copy off 1 size 0x040000 (one offset byte, the third size byte)
	{
		printf 'PACK'; hexb "$(be32 2)$(be32 2)"
		hexb b1808001; zstore "$d/base.raw"		# blob, size 0x40001
		e1=$(( 4 + $(zstore "$d/base.raw" | wc -c) ))	# entry 1's length: the OFS_DELTA distance
		hexb 69						# OFS_DELTA, delta size 9
		n=$e1; s=$(printf '%02x' $((n & 127))); while n=$((n >> 7)); [ $n -gt 0 ]; do n=$((n - 1)); s=$(printf '%02x' $((128 | (n & 127))))$s; done
		hexb "$s"; zstore "$d/delta.raw"
	} > "$1.body"
	{ cat "$1.body"; hexb "$(sha1sum "$1.body" | cut -c1-40)"; } > "$1"
	rm -f "$1.body"
}
r=$tmp/bigcopy
$GIT init -q "$r"
bigcopy_pack "$r/x.pack"
if (cd "$r" && $GIT index-pack -o .git/objects/pack/pack-x.idx x.pack >/dev/null && mv x.pack .git/objects/pack/pack-x.pack); then ok "git takes a delta with one 0x40000-byte copy"; else bad "git refuses the 0x40000-byte copy pack"; fi
id=$(cd "$r" && $GIT hash-object want.raw)
same "git reads the 0x40000-byte copy" "262144 $(sha1sum < "$r/want.raw")" "$(cd "$r" && $GIT cat-file blob $id > got.git; printf '%s %s' "$(stat -c %s got.git)" "$(sha1sum < got.git)")"
same "mgit reads the 0x40000-byte copy" "262144 $(sha1sum < "$r/want.raw")" "$(cd "$r" && timeout 60 "$MGIT" cat-file -p $id > got.mg; printf '%s %s' "$(stat -c %s got.mg)" "$(sha1sum < got.mg)")"
# a 9-byte delta (source 1 byte, no instructions) that claims 2^49 bytes is refused as a pack that does not rebuild,
# not met with "out of memory", and the clone leaves nothing
hb=$tmp/hugedst
mkdir -p "$hb"
printf x > "$hb/base.raw"
hexb 018080808080808001 > "$hb/delta.raw"	# src 1, dst 2^49 (eight varint bytes)
{
	printf 'PACK'; hexb "$(be32 2)$(be32 2)"
	hexb 31; zstore "$hb/base.raw"			# blob, size 1
	hexb 69						# OFS_DELTA, delta size 9
	hexb "$(printf '%02x' $((1 + $(zstore "$hb/base.raw" | wc -c))))"	# back to entry 1 (under 128 bytes: one byte)
	zstore "$hb/delta.raw"
} > "$hb/body"
{ cat "$hb/body"; hexb "$(sha1sum "$hb/body" | cut -c1-40)"; } > "$hb/huge.pack"
canned "$hb/huge.pack"
refused "a delta that claims 2^49 bytes" "1 deltas have no base in it that rebuilds"
# apply_delta is static, so this row builds a small driver around this tree's pack.c (the rest of the tree linked
# beside it); a reused buffer still holds its old bytes, so an unterminated 0-byte result would read as "stale"
cat > "$tmp/f1.c" <<'EOF'
#include "pack.c"

int main(void)
{
	static const unsigned char d[] = { 0, 0 };	/* source 0 bytes, result 0 bytes, no instructions */
	buf base = { 0 }, delta = { 0 }, out = { 0 };

	buf_add(&delta, d, sizeof d);
	buf_adds(&out, "stale");
	if (apply_delta(&base, &delta, &out))
		return 2;
	printf("%zu %d\n", out.len, out.p[0]);
	return 0;
}
EOF
set --
for s in "$here"/src/*.c; do
	case $s in */pack.c | */main.c) ;; *) set -- "$@" "$s" ;; esac
done
if cc -std=c23 -O2 -ffp-contract=off -I"$mk" -c -Dmain=mgit_main -o "$tmp/f1-main.o" "$here/src/main.c" 2>/dev/null &&
	cc -std=c23 -O2 -ffp-contract=off -I"$mk" -I"$here/src" -o "$tmp/f1" "$tmp/f1.c" "$tmp/f1-main.o" "$@" 2>/dev/null; then
	out=$("$tmp/f1")
	same "apply_delta: a result of 0 bytes leaves its buffer NUL-terminated" "0 0 0" "$out $?"
else
	bad "the apply_delta driver did not compile"
fi

# 37. chains and trees with no end: a delta cycle through REF_DELTA ids, chains at and past the limits, trees nested
# past git's own depth limit. The packs are written by a small driver linked with mgit's SHA-1, deflate and CRC-32.
cat > "$tmp/r1.c" <<'EOF'
#include "mgit.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

struct ent { unsigned char id[20]; uint64_t off; uint32_t crc; };
struct pk { buf b; struct ent *e; size_t n; };
static uint64_t claim;	/* when not 0, the size the next put states in its entry header instead of the real one */

static void be32(unsigned char *p, uint32_t v) { p[0] = v >> 24; p[1] = (v >> 16) & 255; p[2] = (v >> 8) & 255; p[3] = v & 255; }
static void pk_start(struct pk *p, size_t count)
{
	unsigned char h[12];

	memset(p, 0, sizeof *p);
	memcpy(h, "PACK", 4);
	be32(h + 4, 2);
	be32(h + 8, (uint32_t)count);
	buf_add(&p->b, h, 12);
	p->e = calloc(count + 1, sizeof *p->e);
}
/* type: 1-4 an object, 6 OFS_DELTA (back), 7 REF_DELTA (base). Returns the entry's offset. */
static uint64_t put(struct pk *p, const unsigned char id[20], int type, uint64_t back, const unsigned char base[20], const void *body, size_t len)
{
	uint64_t off = p->b.len;
	uint64_t s = claim ? claim : len;

	claim = 0;
	buf z = { 0 };

	buf_addc(&p->b, (int)(type << 4 | (s & 15) | (s > 15 ? 0x80 : 0)));
	for (s >>= 4; s; s >>= 7)
		buf_addc(&p->b, (int)((s & 127) | (s > 127 ? 0x80 : 0)));
	if (type == 6) {
		unsigned char o[12];
		int j = 11;

		o[j] = back & 127;
		while (back >>= 7)
			o[--j] = (unsigned char)(128 | (--back & 127));
		buf_add(&p->b, o + j, (size_t)(12 - j));
	} else if (type == 7) {
		buf_add(&p->b, base, 20);
	}
	zlib_compress(&z, body, len);
	buf_add(&p->b, z.p, z.len);
	buf_free(&z);
	memcpy(p->e[p->n].id, id, 20);
	p->e[p->n].off = off;
	p->e[p->n++].crc = mk_zlib_crc32(0, p->b.p + off, (size_t)(p->b.len - off));
	return off;
}
static int by_id(const void *a, const void *b) { return memcmp(((const struct ent *)a)->id, ((const struct ent *)b)->id, 20); }
static void sum(const void *d, size_t n, unsigned char out[20])
{
	mk_sha1_ctx c;

	mk_sha1_init(&c);
	mk_sha1_update(&c, d, n);
	mk_sha1_final(&c, out);
}
static void save(const char *dir, const char *name, const void *d, size_t n)
{
	buf path = { 0 };
	FILE *f;

	buf_printf(&path, "%s/%s", dir, name);
	f = fopen((char *)path.p, "wb");
	if (!f || fwrite(d, 1, n, f) != n || fclose(f))
		exit(3);
	buf_free(&path);
}
static void pk_end(struct pk *p, const char *dir, const char *stem)
{
	size_t n = p->n, xn = 1032 + n * 28 + 40, i;
	unsigned char *x = calloc(xn, 1), t[20];
	uint32_t fan[256] = { 0 };
	buf name = { 0 };

	sum(p->b.p, p->b.len, t);
	buf_add(&p->b, t, 20);
	qsort(p->e, n, sizeof *p->e, by_id);
	memcpy(x, "\377tOc", 4);
	be32(x + 4, 2);
	for (i = 0; i < n; i++)
		fan[p->e[i].id[0]]++;
	for (i = 0; i < 256; i++) {
		fan[i] += i ? fan[i - 1] : 0;
		be32(x + 8 + 4 * i, fan[i]);
	}
	for (i = 0; i < n; i++) {
		memcpy(x + 1032 + 20 * i, p->e[i].id, 20);
		be32(x + 1032 + 20 * n + 4 * i, p->e[i].crc);
		be32(x + 1032 + 24 * n + 4 * i, (uint32_t)p->e[i].off);
	}
	memcpy(x + xn - 40, t, 20);
	sum(x, xn - 20, x + xn - 20);
	buf_printf(&name, "pack-%s.pack", stem);
	save(dir, (char *)name.p, p->b.p, p->b.len);
	name.len = 0;
	buf_printf(&name, "pack-%s.idx", stem);
	save(dir, (char *)name.p, x, xn);
	buf_free(&name);
	free(x);
}
static size_t varint(unsigned char *o, size_t v)
{
	size_t k = 0;

	do {
		o[k++] = (unsigned char)((v & 127) | (v > 127 ? 128 : 0));
		v >>= 7;
	} while (v);
	return k;
}
/* A delta from any base of slen bytes to t: t's bytes as literal inserts. */
static size_t mkdelta(unsigned char *o, size_t slen, const char *t, size_t tlen)
{
	size_t k = varint(o, slen), i;

	k += varint(o + k, tlen);
	for (i = 0; i < tlen;) {
		size_t c = tlen - i > 127 ? 127 : tlen - i;

		o[k++] = (unsigned char)c;
		memcpy(o + k, t + i, c);
		k += c;
		i += c;
	}
	return k;
}
static void show(const unsigned char id[20])
{
	char hex[41];

	id_to_hex(id, hex);
	puts(hex);
}

int main(int argc, char **argv)
{
	const char *kind = argv[1], *dir = argv[2];
	long n = argc > 3 ? atol(argv[3]) : 0, i;
	unsigned char a[20], b[20], cur[20], prev[20], d[256];
	size_t dn = mkdelta(d, 5, "hello", 5);
	struct pk p, q;

	memset(a, 0xab, 20);
	memset(b, 0xcd, 20);
	if (!strcmp(kind, "self")) {		/* a REF_DELTA naming its own id */
		pk_start(&p, 1);
		put(&p, a, 7, 0, a, d, dn);
		pk_end(&p, dir, "self");
		show(a);
	} else if (!strcmp(kind, "two")) {	/* two naming each other */
		pk_start(&p, 2);
		put(&p, a, 7, 0, b, d, dn);
		put(&p, b, 7, 0, a, d, dn);
		pk_end(&p, dir, "two");
		show(a);
	} else if (!strcmp(kind, "mix")) {	/* an OFS_DELTA on a REF_DELTA that names the OFS_DELTA */
		uint64_t at;

		pk_start(&p, 2);
		at = put(&p, a, 7, 0, b, d, dn);
		put(&p, b, 6, p.b.len - at, NULL, d, dn);
		pk_end(&p, dir, "mix");
		show(b);
	} else if (!strcmp(kind, "xpack")) {	/* the same across two packs */
		pk_start(&p, 1);
		put(&p, a, 7, 0, b, d, dn);
		pk_end(&p, dir, "xa");
		pk_start(&q, 1);
		put(&q, b, 7, 0, a, d, dn);
		pk_end(&q, dir, "xb");
		show(a);
	} else if (!strcmp(kind, "badbase")) {	/* a base found by id whose bytes do not hash to that id */
		pk_start(&p, 2);
		put(&p, a, 3, 0, NULL, "hello", 5);
		object_hash(OBJ_BLOB, "world", 5, cur);
		dn = mkdelta(d, 5, "world", 5);
		put(&p, cur, 7, 0, a, d, dn);
		pk_end(&p, dir, "bad");
		show(cur);
	} else if (!strcmp(kind, "loosebase")) {	/* a base that is a loose object: "base\n" */
		object_hash(OBJ_BLOB, "base\n", 5, a);
		object_hash(OBJ_BLOB, "built", 5, cur);
		dn = mkdelta(d, 5, "built", 5);
		pk_start(&p, 1);
		put(&p, cur, 7, 0, a, d, dn);
		pk_end(&p, dir, "loose");
		show(cur);
	} else if (!strcmp(kind, "dup")) {	/* one object twice, the second a REF_DELTA on its own id; a tree and a commit */
		char c[256];
		unsigned char t[64];
		size_t tn, cn;
		char hex[41];

		object_hash(OBJ_BLOB, "hello", 5, a);
		pk_start(&p, 4);
		put(&p, a, 3, 0, NULL, "hello", 5);
		put(&p, a, 7, 0, a, d, dn);
		tn = 9;
		memcpy(t, "100644 f", 9);
		memcpy(t + tn, a, 20);
		tn += 20;
		object_hash(OBJ_TREE, t, tn, b);
		put(&p, b, 2, 0, NULL, t, tn);
		id_to_hex(b, hex);
		cn = (size_t)snprintf(c, sizeof c, "tree %s\nauthor A <a@example.com> 1800000000 +0000\ncommitter A <a@example.com> 1800000000 +0000\n\ndup\n", hex);
		object_hash(OBJ_COMMIT, c, cn, cur);
		put(&p, cur, 1, 0, NULL, c, cn);
		pk_end(&p, dir, "dup");
		show(cur);
	} else if (!strcmp(kind, "deeptree")) {	/* n trees, each holding the next; a file in the last; one commit */
		char c[256];
		unsigned char t[64];
		size_t tn, cn;
		char hex[41];

		pk_start(&p, (size_t)n + 2);
		object_hash(OBJ_BLOB, "deep\n", 5, prev);
		put(&p, prev, 3, 0, NULL, "deep\n", 5);
		for (i = 0; i < n; i++) {
			tn = i ? 8 : 9;
			memcpy(t, i ? "40000 d" : "100644 f", tn);
			memcpy(t + tn, prev, 20);
			tn += 20;
			object_hash(OBJ_TREE, t, tn, cur);
			put(&p, cur, 2, 0, NULL, t, tn);
			memcpy(prev, cur, 20);
		}
		id_to_hex(prev, hex);
		cn = (size_t)snprintf(c, sizeof c, "tree %s\nauthor A <a@example.com> 1800000000 +0000\ncommitter A <a@example.com> 1800000000 +0000\n\ndeep\n", hex);
		object_hash(OBJ_COMMIT, c, cn, cur);
		put(&p, cur, 1, 0, NULL, c, cn);
		pk_end(&p, dir, "deep");
		show(cur);
	} else if (!strcmp(kind, "claimblob") || !strcmp(kind, "claimpack")) {
		/* a blob of 64 MiB of zeros, deflated to about 64 KiB, whose entry header states 4 GiB */
		size_t zn = (size_t)64 << 20;
		unsigned char *zero = calloc(zn, 1);

		pk_start(&p, 1);
		claim = (uint64_t)1 << 32;
		put(&p, a, 3, 0, NULL, zero, zn);
		free(zero);
		pk_end(&p, dir, "claim");
		if (!strcmp(kind, "claimpack")) {	/* the pack alone, as a fetch receives it */
			buf path = { 0 };

			buf_printf(&path, "%s/pack-claim.idx", dir);
			unlink((char *)path.p);
		}
		show(a);
	} else if (!strcmp(kind, "index")) {	/* index the pack at dir as a fetch does, in the repository here */
		struct objlist out = { 0 };

		repo_find();
		pack_index(dir, &out);
	} else if (!strcmp(kind, "claimdelta")) {
		/* "hello", then an OFS_DELTA on it stating a 4 GiB result that its 300 copies of 5 bytes cannot give */
		unsigned char dd[700];
		size_t k = varint(dd, 5);
		uint64_t at;

		k += varint(dd + k, (size_t)1 << 32);
		for (i = 0; i < 300; i++) {
			dd[k++] = 0x90;	/* copy, one size byte, offset 0 */
			dd[k++] = 5;
		}
		pk_start(&p, 2);
		object_hash(OBJ_BLOB, "hello", 5, b);
		at = put(&p, b, 3, 0, NULL, "hello", 5);
		put(&p, a, 6, p.b.len - at, NULL, dd, k);
		pk_end(&p, dir, "claimd");
		show(a);
	} else {				/* a blob and n deltas on it, each on the last */
		int ofs = !strcmp(kind, "ofschain"), mix = !strcmp(kind, "mixchain"), x = !strcmp(kind, "xchain");
		char body[64];
		size_t plen, clen;
		uint64_t at = 0;

		pk_start(&p, x ? (size_t)n / 2 + 1 : (size_t)n + 1);
		if (x)
			pk_start(&q, (size_t)(n + 1) / 2);
		plen = (size_t)snprintf(body, sizeof body, "revision 0\n");
		object_hash(OBJ_BLOB, body, plen, prev);
		at = put(&p, prev, 3, 0, NULL, body, plen);
		for (i = 1; i <= n; i++) {
			clen = (size_t)snprintf(body, sizeof body, "revision %ld\n", i);
			object_hash(OBJ_BLOB, body, clen, cur);
			dn = mkdelta(d, plen, body, clen);
			if (x)
				put(i & 1 ? &q : &p, cur, 7, 0, prev, d, dn);
			else if (ofs || (mix && (i & 1)))
				at = put(&p, cur, 6, p.b.len - at, NULL, d, dn);
			else
				at = put(&p, cur, 7, 0, prev, d, dn);
			memcpy(prev, cur, 20);
			plen = clen;
		}
		pk_end(&p, dir, "chain");
		if (x)
			pk_end(&q, dir, "chain2");
		show(prev);
	}
	return 0;
}
EOF
if cc -std=c23 -O2 -ffp-contract=off -I"$mk" -I"$here/src" -o "$tmp/r1" "$tmp/r1.c" "$here/src/pack.c" "$tmp/f1-main.o" "$@" 2>"$tmp/r1.err"; then
	r1new() { r=$tmp/r1-$1; $GIT init -q -b main "$r"; }	# a fresh repository named $1, in $r
	said() { printf '%s %s' "$1" "$(printf '%s\n' "$2" | grep -c "$3")"; }	# status, and how many lines say what is wanted
	# a cycle is refused where it was found, whichever way it runs
	for kind in self two mix xpack; do
		r1new "$kind"
		id=$("$tmp/r1" $kind "$r/.git/objects/pack")
		out=$(in_mg "$r" cat-file -p "$id" 2>&1)
		same "a delta cycle ($kind) is refused, not followed until the stack runs out" "128 1" "$(said $? "$out" 'corrupt object')"
	done
	# chains of git's greatest length, on a stack far too small for one frame per delta
	for kind in refchain ofschain mixchain xchain; do
		r1new "$kind"
		id=$("$tmp/r1" $kind "$r/.git/objects/pack" 4095)
		same "$kind: 4095 deltas read on a 256 KiB stack" "revision 4095" \
			"$(cd "$r" && (ulimit -s 256; timeout 60 "$MGIT" cat-file blob "$id" 2>&1))"
		# git follows a REF_DELTA only within its own pack, so it can only be asked about the chains in one pack
		[ $kind = xchain ] || same "$kind: git reads the same 4095 deltas" "revision 4095" "$(in_git "$r" cat-file blob "$id")"
	done
	# the limit itself: 10000 deltas is the most mgit follows, through ids or offsets
	for kind in refchain ofschain xchain; do
		r1new "$kind-10000"
		id=$("$tmp/r1" $kind "$r/.git/objects/pack" 10000)
		same "$kind: 10000 deltas read" "revision 10000" "$(in_mg "$r" cat-file blob "$id" 2>&1)"
		r1new "$kind-10001"
		id=$("$tmp/r1" $kind "$r/.git/objects/pack" 10001)
		out=$(in_mg "$r" cat-file -p "$id" 2>&1)
		same "$kind: 10001 deltas are refused" "128 1" "$(said $? "$out" 'corrupt object')"
	done
	# a base reached by id is still held to that id, and is still found loose
	r1new badbase
	id=$("$tmp/r1" badbase "$r/.git/objects/pack")
	out=$(in_mg "$r" cat-file -p "$id" 2>&1)
	same "a base found by id must hash to that id" "128 1" "$(said $? "$out" 'hash mismatch')"
	r1new loosebase
	printf 'base\n' | in_git "$r" hash-object -w --stdin > /dev/null
	id=$("$tmp/r1" loosebase "$r/.git/objects/pack")
	same "a REF_DELTA on a loose base reads" "built" "$(in_mg "$r" cat-file -p "$id" 2>&1)"
	# canned_from REPO PACK: REPO's advertisement, NAK, then PACK, as canned does for the bare source
	canned_from() {
		printf 0000 | /usr/bin/git-upload-pack "$1" > "$fb/canned"
		printf '0008NAK\n' >> "$fb/canned"
		rm -rf "$tmp/sb" && mkdir "$tmp/sb" && split -b 65000 "$2" "$tmp/sb/x"
		for ch in "$tmp"/sb/x*; do printf '%04x\001' $(($(wc -c < "$ch") + 5)); cat "$ch"; done >> "$fb/canned"
		printf 0000 >> "$fb/canned"
	}
	# from a fetch: the one way a pack can bring a REF_DELTA on its own id is to hold that object twice
	r1new dup
	id=$("$tmp/r1" dup "$r/.git/objects/pack")
	in_git "$r" update-ref refs/heads/main "$id"
	canned_from "$r" "$r/.git/objects/pack/pack-dup.pack"
	refused "a pack holding an object twice, once as a delta on itself" "the pack that came is refused"
	# trees: git's limit is 2048 below the root, and mgit's is the same
	r1new deep2049
	id=$("$tmp/r1" deeptree "$r/.git/objects/pack" 2049)
	in_git "$r" update-ref refs/heads/main "$id"
	if in_git "$r" ls-tree -r main > /dev/null 2>&1; then ok "git reads trees 2048 below the root"; else bad "git refused trees 2048 below the root"; fi
	same "mgit reads trees 2048 below the root" "0 0" "$(out=$(in_mg "$r" log --stat -1 2>&1); said $? "$out" 'nested more than')"
	r1new deep2050
	id=$("$tmp/r1" deeptree "$r/.git/objects/pack" 2050)
	in_git "$r" update-ref refs/heads/main "$id"
	fails "git refuses trees 2049 below the root" in_git "$r" ls-tree -r main
	for cmd in "status" "log --stat -1" "check"; do
		out=$(in_mg "$r" $cmd 2>&1)
		same "$cmd refuses trees 2049 below the root" "128 1" "$(said $? "$out" 'nested more than 2048 deep')"
	done
	# far past any stack, by every way a tree is walked: here, from a path, and from a far side
	r1new deep100k
	id=$("$tmp/r1" deeptree "$r/.git/objects/pack" 100000)
	in_git "$r" update-ref refs/heads/main "$id"
	for cmd in "status" "log --stat -1" "check"; do
		out=$(in_mg "$r" $cmd 2>&1)
		same "$cmd refuses trees 100000 deep" "128 1" "$(said $? "$out" 'nested more than 2048 deep')"
	done
	out=$(cd "$tmp" && mg clone "$r" r1-path-clone 2>&1)
	same "clone from a path refuses trees 100000 deep, leaving nothing" "128 1 absent" "$(said $? "$out" 'nested more than 2048 deep') $([ -e "$tmp/r1-path-clone" ] || echo absent)"
	canned_from "$r" "$r/.git/objects/pack/pack-deep.pack"
	refused "trees 100000 deep from a far side" "nested more than 2048 deep"
	# a .gitignore line can be any length, and each wildcard in it costs the matcher a frame
	r1new wm
	awk 'BEGIN { for (i = 0; i < 1000000; i++) printf "**/"; print "x" }' > "$r/.gitignore"
	printf 'kept\n' > "$r/somefile"
	out=$(in_mg "$r" status 2>&1)
	same "status survives a .gitignore line of a million wildcards" "0 1" "$(said $? "$out" 'somefile')"
	# and past the limit the match gives up at once, rather than trying every other way through 5000 wildcards
	r1new wmlong
	awk 'BEGIN { for (i = 0; i < 5000; i++) printf "*a"; print "" }' > "$tmp/wm.pat"
	wb=$(in_git "$r" hash-object -w "$tmp/wm.pat")
	wn=$(awk 'BEGIN { for (i = 0; i < 5000; i++) printf "a" }')
	wt=$(printf '100644 blob %s\t.gitignore\n100644 blob %s\t%s\n' "$wb" "$wb" "$wn" | in_git "$r" mktree --missing)
	in_git "$r" update-ref refs/heads/main "$(in_git "$r" commit-tree -m wm "$wt")"
	in_mg "$r" check > /dev/null 2>&1
	st=$?
	case $st in 0 | 1) ok "check ends on 5000 wildcards against a long name" ;; *) bad "check on 5000 wildcards: status $st" ;; esac
else
	bad "the delta-chain driver did not compile"
	cat "$tmp/r1.err"
fi

# 38. hostile far sides through the canned host and crafted objects through git hash-object --literally, with git as
# the referee.
cp "$here/check.conf" "$XDG_CONFIG_HOME/mgit/check.conf"
r4=$tmp/v614
mkdir -p "$r4"
$GIT init -q -b main "$r4/src" && printf 'x\n' > "$r4/src/x" && $GIT -C "$r4/src" add -A && $GIT -C "$r4/src" commit -q -m Start
x4=$($GIT -C "$r4/src" rev-parse main)
echo main | $GIT -C "$r4/src" pack-objects -q --revs --stdout > "$r4/main.pack"
sb4() {	# PACK as side-band-64k band 1 packets and a flush
	rm -rf "$tmp/sb" && mkdir "$tmp/sb" && split -b 65000 "$1" "$tmp/sb/x"
	for ch in "$tmp"/sb/x*; do printf '%04x\001' $(($(wc -c < "$ch") + 5)); cat "$ch"; done
	printf 0000
}
advert4() {	# the canned answer: HEAD and main at the source's commit, symref=HEAD:$1 and a ref named $1 at the same id
	caps="multi_ack_detailed side-band-64k ofs-delta symref=HEAD:$1 agent=git/test" l1="$x4 HEAD" l2="$x4 $1" l3="$x4 refs/heads/main"
	printf '%04x%s\000%s\n' $((${#l1} + ${#caps} + 6)) "$l1" "$caps"
	printf '%04x%s\n%04x%s\n0000' $((${#l2} + 5)) "$l2" $((${#l3} + 5)) "$l3"
	printf '0008NAK\n'
	sb4 "$r4/main.pack"
}
# the far side's default branch is held to the ref name rules; a bad symref is passed over, as git does
mkdir -p "$r4/a"
(export LC_ALL=C; advert4 'refs/heads/../../../../evil') > "$fb/canned"
(cd "$r4/a" && mg clone canned:x c > /dev/null 2>&1)
same "clone: a symref to refs/heads/../../../../evil writes nothing outside the clone, which takes main" "0 absent refs/heads/main" \
	"$? $([ -e "$r4/a/evil" ] && echo present || echo absent) $($GIT -C "$r4/a/c" symbolic-ref HEAD 2>&1)"
(export LC_ALL=C; advert4 "refs/heads/a\"]
[core]
	fsmonitor=$r4/hook
#") > "$fb/canned"
(cd "$r4" && mg clone canned:x inj > /dev/null 2>&1)
same "clone: a default branch named with newlines puts nothing into .git/config" "0 unset main" \
	"$? $($GIT -C "$r4/inj" config --local core.fsmonitor > /dev/null 2>&1 && echo set || echo unset) $($GIT -C "$r4/inj" config branch.main.merge | cut -c12-)"
# a branch name holding '"' is escaped in [branch "..."], so git can read the config
$GIT init -q -b 'q"b' "$r4/qsrc" && printf 'x\n' > "$r4/qsrc/x" && $GIT -C "$r4/qsrc" add -A && $GIT -C "$r4/qsrc" commit -q -m Start
mg clone "$r4/qsrc" "$r4/q" > /dev/null 2>&1
same "clone: a default branch named q\"b gives a config git reads" "origin refs/heads/q\"b" \
	"$($GIT -C "$r4/q" config 'branch.q"b.remote' 2>&1) $($GIT -C "$r4/q" config 'branch.q"b.merge' 2>&1)"
# a NUL in a .gitattributes line is read past, so the scan moves on to the next line
$GIT init -q -b main "$r4/attr" && printf 'a\000\n' > "$r4/attr/.gitattributes" && $GIT -C "$r4/attr" add -A && $GIT -C "$r4/attr" commit -q -m Start
timeout 10 "$MGIT" clone "$r4/attr" "$r4/attr-c" > /dev/null 2>&1
same "clone: a NUL in .gitattributes is read past, not looped on" 0 $?
# a pack that fails the connectivity check is not kept, so a second fetch cannot take it for complete
$GIT clone -q --bare "$r4/src" "$r4/f.git" 2>/dev/null
mg clone "$r4/f.git" "$r4/f" > /dev/null 2>&1
$GIT -C "$r4/f" config remote.origin.url canned:x
(cd "$r4/src" && printf '2\n' > x && $GIT commit -q -a -m Two && $GIT push -q "$r4/f.git" main)
x4b=$($GIT -C "$r4/f.git" rev-parse main)
echo "$x4b" | $GIT -C "$r4/f.git" pack-objects -q --stdout > "$r4/commit-only.pack"
{ printf 0000 | /usr/bin/git-upload-pack "$r4/f.git"; printf '0008NAK\n0008NAK\n'; sb4 "$r4/commit-only.pack"; } > "$fb/canned"
packs=$(ls "$r4/f/.git/objects/pack" | wc -l)
(cd "$r4/f" && mg fetch > /dev/null 2>&1; mg fetch > /dev/null 2>&1)
same "fetch: a pack of a commit without its tree is not kept, and a second fetch moves no ref" "$packs 1" \
	"$(ls "$r4/f/.git/objects/pack" | wc -l) $($GIT -C "$r4/f" rev-parse -q --verify refs/remotes/origin/main > /dev/null && [ "$($GIT -C "$r4/f" rev-parse refs/remotes/origin/main)" != "$x4b" ] && echo 1)"
# a fetch line mapping onto the checked-out branch is refused, as git refuses it
$GIT -C "$r4/f" config remote.origin.url "$r4/f.git"
$GIT -C "$r4/f" config --replace-all remote.origin.fetch '+refs/heads/*:refs/heads/*'
(cd "$r4/f" && mg fetch > "$r4/head.out" 2>&1)
same "fetch: the checked-out branch is not moved under its working tree" "1 $x4" "$? $($GIT -C "$r4/f" rev-parse main)"
# an entry is inflated no further than the size it states: one declaring 10 bytes that inflates to 256 MiB
id=$(head -c 268435456 /dev/zero | $GIT -C "$r4/src" hash-object -w --stdin)
echo "$id" | $GIT -C "$r4/src" pack-objects -q --stdout > "$r4/big.pack"
n=$(stat -c %s "$r4/big.pack") h=1
while [ $(( $(od -An -tu1 -j $((11 + h)) -N1 "$r4/big.pack") & 128 )) != 0 ]; do h=$((h + 1)); done
{ head -c 12 "$r4/big.pack"; hexb 3a; tail -c +$((13 + h)) "$r4/big.pack" | head -c $((n - 32 - h)); } > "$r4/body"
{ cat "$r4/body"; hexb "$(sha1sum "$r4/body" | cut -c1-40)"; } > "$r4/bomb.pack"
{ printf 0000 | /usr/bin/git-upload-pack "$r4/f.git"; printf '0008NAK\n'; sb4 "$r4/bomb.pack"; } > "$fb/canned"
out=$(cd "$r4" && ulimit -v 400000 && timeout 60 "$MGIT" clone canned:x bomb 2>&1)
same "clone: an entry stating 10 bytes that inflates to 256 MiB is refused, under a 400 MB address-space limit" "128 1" \
	"$? $(printf '%s\n' "$out" | grep -c 'does not inflate to its stated size')"
# a commit's tree is its first line and its parents the lines right after it, as git reads them
$GIT init -q -b main "$r4/two"
printf 'tree A\n' > "$r4/two/f" && in_git "$r4/two" add -A && ta=$(in_git "$r4/two" write-tree)
printf 'tree B\n' > "$r4/two/f" && in_git "$r4/two" add -A && tb=$(in_git "$r4/two" write-tree)
c=$(printf 'tree %s\nauthor A <a@example.com> 1800000000 +0000\ncommitter A <a@example.com> 1800000000 +0000\ntree %s\n\nTwo trees\n' "$ta" "$tb" |
	in_git "$r4/two" hash-object -t commit -w --literally --stdin)
in_git "$r4/two" update-ref refs/heads/main "$c"
mg clone "$r4/two" "$r4/two-c" > /dev/null 2>&1
same "clone: a commit with a second tree line checks out the first, as git clone does" "tree A" "$(cat "$r4/two-c/f" 2>&1)"
p=$(printf 'tree %s\nauthor A <a@example.com> 1800000000 +0000\ncommitter A <a@example.com> 1800000000 +0000\nparent %s\n\nLate parent\n' "$ta" "$c" |
	in_git "$r4/two" hash-object -t commit -w --literally --stdin)
same "log: a parent line after the committer is no parent, as git reads it" "$(in_git "$r4/two" rev-list "$p")" "$(in_mg "$r4/two" log --format=%H "$p")"
# names git add refuses (.git in any case, and NTFS's git~1 and .git.) are skipped by commit, with a warning
mg init "$r4/dg" > /dev/null
for d in .GIT git~1 .git. .Git; do mkdir "$r4/dg/$d" && printf 'x\n' > "$r4/dg/$d/f"; done
printf 'r\n' > "$r4/dg/r"
out=$(in_mg "$r4/dg" commit -q -m Start 2>&1)
same "commit: .GIT, git~1, .git. and .Git are left out, each with a warning, and status still reads HEAD" "r 4 0" \
	"$(in_git "$r4/dg" ls-tree --name-only HEAD | tr '\n' ' ' | sed 's/ $//') $(printf '%s\n' "$out" | grep -c 'git refuses that name') $(in_mg "$r4/dg" status > /dev/null 2>&1; echo $?)"
# a tracked directory that gains its own .git keeps its tracked files, as git add -A keeps them
mg init "$r4/vd" > /dev/null && mkdir "$r4/vd/vendor" && printf 'v\n' > "$r4/vd/vendor/lib.c" && in_mg "$r4/vd" commit -q -m Start
$GIT init -q "$r4/vd/vendor" && printf 'v2\n' > "$r4/vd/vendor/lib.c"
in_mg "$r4/vd" commit -q -m Change > /dev/null 2>&1
same "commit: a tracked directory that gains a .git keeps its files" "v2" "$(in_git "$r4/vd" show HEAD:vendor/lib.c 2>&1)"
# commit refuses a sparse checkout's index and a merge in progress
$GIT init -q -b main "$r4/sp" && mkdir "$r4/sp/in" "$r4/sp/out" && printf 'a\n' > "$r4/sp/in/a" && printf 'b\n' > "$r4/sp/out/b"
(cd "$r4/sp" && $GIT add -A && $GIT commit -q -m Start && $GIT sparse-checkout set in && printf 'a2\n' > in/a)
before=$(in_git "$r4/sp" rev-parse HEAD)
out=$(in_mg "$r4/sp" commit -q -m Change 2>&1)
same "commit: an index with skip-worktree entries is refused, not taken as files deleted" "128 1 $before" \
	"$? $(printf '%s\n' "$out" | grep -c 'skip-worktree') $(in_git "$r4/sp" rev-parse HEAD)"
$GIT init -q -b main "$r4/mh" && printf '1\n2\n3\n' > "$r4/mh/f"
(cd "$r4/mh" && $GIT add -A && $GIT commit -q -m Start && $GIT checkout -q -b side && printf '1\n2\nside\n' > f && $GIT commit -q -a -m Side &&
	$GIT checkout -q main && printf 'main\n2\n3\n' > f && $GIT commit -q -a -m Main && $GIT merge -q --no-commit side) > /dev/null 2>&1
before=$(in_git "$r4/mh" rev-parse HEAD)
out=$(in_mg "$r4/mh" commit -q -m Merge 2>&1)
same "commit: a merge in progress (MERGE_HEAD) is refused" "128 1 $before" "$? $(printf '%s\n' "$out" | grep -c 'MERGE_HEAD exists') $(in_git "$r4/mh" rev-parse HEAD)"
# a lock is removed when the command dies holding it (the index write fails: a 1 KiB file-size limit)
mg init "$r4/lk" > /dev/null
i=0; while [ $i -lt 60 ]; do printf 'x' > "$r4/lk/file-with-a-long-name-$i"; i=$((i + 1)); done
(cd "$r4/lk" && trap '' XFSZ && ulimit -f 1 && timeout 60 "$MGIT" commit -q -m Start) > /dev/null 2>&1
same "commit: a failed index write leaves no index.lock" "128 0" "$? $(find "$r4/lk/.git" -name '*.lock' | wc -l)"
# check refuses a commit whose tree is not a tree, and judges only refs/tags/ as tags
mg init "$r4/ck" > /dev/null && printf 'x\n' > "$r4/ck/x" && in_mg "$r4/ck" commit -q -m Start
in_git "$r4/ck" update-ref refs/remotes/origin/main HEAD
same "check: a remote-tracking ref is no tag" 0 "$(in_mg "$r4/ck" check refs/remotes/origin/main > /dev/null 2>&1; echo $?)"
bl=$(printf '100644 x\00012345' | in_git "$r4/ck" hash-object -w --stdin)
c=$(printf 'tree %s\nauthor A <a@example.com> 1800000000 +0000\ncommitter A <a@example.com> 1800000000 +0000\n\nBlob as tree\n' "$bl" |
	in_git "$r4/ck" hash-object -t commit -w --literally --stdin)
in_git "$r4/ck" update-ref refs/heads/main "$c"
out=$(in_mg "$r4/ck" check 2>&1)
same "check: a commit whose tree is a blob is refused, not read as a tree" "128 1" "$? $(printf '%s\n' "$out" | grep -c 'expected a tree, found a blob')"
# the shipped allow rules are met by the address itself, not by a path that holds a placeholder domain
fn='notes@example.com'.txt; ad='real.person@'corp.io
mg init "$r4/al" > /dev/null && printf 'mail %s\n' "$ad" > "$r4/al/$fn" && in_mg "$r4/al" commit -q -m Start
same "check: a real address in a file named after an example address is refused by the shipped rules" "1 1" \
	"$(in_mg "$r4/al" check > "$r4/al.out" 2>&1; echo $?) $(grep -cF "$fn:1: mail $ad" "$r4/al.out")"
# what a far side says on band 2 reaches the terminal with its control characters shown as ^X, as git shows them
echo main | $GIT -C "$r4/src" pack-objects -q --revs --stdout > "$r4/esc.pack"
msg=$(printf '\002\033]0;x\007\033[2Jhello\n')
{ printf 0000 | /usr/bin/git-upload-pack "$r4/src"; printf '0008NAK\n'; printf '%04x%s' $((${#msg} + 4)) "$msg"; sb4 "$r4/esc.pack"; } > "$fb/canned"
(cd "$r4" && mg clone canned:x esc > "$r4/esc.out" 2>&1)
same "clone: band 2 text is shown with ^[ for ESC, no raw escape byte" "0 0 1" "$? $(tr -cd '\033' < "$r4/esc.out" | wc -c) $(grep -c '\^\[\[2Jhello' "$r4/esc.out")"
# curl takes a url as written (--globoff) and shows no proxy's CONNECT headers
: > "$fb/curl-args"
mg clone "https://standin$cb" "$r4/https" > /dev/null 2>&1
same "clone https: curl runs with --globoff and --suppress-connect-headers" "0 yes" \
	"$? $(awk '!/--globoff/ || !/--suppress-connect-headers/ { n++ } END { print NR && !n ? "yes" : "no" }' "$fb/curl-args")"
# a push to a path refuses a branch checked out in a linked worktree there, as git does
$GIT init -q -b main "$r4/wd" && printf '1\n' > "$r4/wd/f" && (cd "$r4/wd" && $GIT add -A && $GIT commit -q -m One && $GIT branch side && $GIT worktree add -q ../wt side) 2> /dev/null
mg clone "$r4/wd" "$r4/wc" > /dev/null 2>&1 && (cd "$r4/wc" && mg checkout side > /dev/null 2>&1 && printf '2\n' > f && mg commit -q -m Two)
before=$($GIT -C "$r4/wd" rev-parse side)
out=$(in_mg "$r4/wc" push "$r4/wd" side 2>&1)
same "push to a path: a branch checked out in a linked worktree there is refused" "128 1 $before" "$? $(printf '%s\n' "$out" | grep -c 'checked out there') $($GIT -C "$r4/wd" rev-parse side)"
# a tag of 0 bytes is refused as a tag, not read through a null buffer (a packed one inflates to none)
$GIT init -q -b main "$r4/et"
# the entry: a tag of 0 bytes, deflated as zlib deflates nothing (one fixed block holding only its end code)
{ printf 'PACK'; hexb "$(be32 2)$(be32 1)"; hexb 40789c030000000001; } > "$r4/et/body"
{ cat "$r4/et/body"; hexb "$(sha1sum "$r4/et/body" | cut -c1-40)"; } > "$r4/et/e.pack"
(cd "$r4/et" && $GIT index-pack -o .git/objects/pack/pack-e.idx e.pack > /dev/null && mv e.pack .git/objects/pack/pack-e.pack)
printf '%s\n' "$(printf 'tag 0\000' | sha1sum | cut -c1-40)" > "$r4/et/.git/refs/tags/t"
out=$(in_mg "$r4/et" rev-parse 't^0' 2>&1)
same "rev-parse: a packed tag of 0 bytes is refused, not read through a null pointer" "128 1" "$? $(printf '%s\n' "$out" | grep -c 'is a tag, not a commit')"

# 39. more hostile far sides and crafted objects: failed fetches that must leave the repository as it was, symrefs that
# name no branch, names git refuses, control bytes from elsewhere, linked worktrees, overlong time stamps, zero-padded
# tree modes, and inflate's back-references
r5=$tmp/v615
mkdir -p "$r5"
$GIT init -q -b main "$r5/src" && printf 'x\n' > "$r5/src/x" && $GIT -C "$r5/src" add -A && $GIT -C "$r5/src" commit -q -m Start
echo main | $GIT -C "$r5/src" pack-objects -q --revs --stdout > "$r5/main.pack"
{ printf 0000 | /usr/bin/git-upload-pack "$r5/src"; printf '0008NAK\n'; sb4 "$r5/main.pack"; } > "$fb/canned"
for d in c s z; do mg clone canned:x "$r5/$d" > /dev/null 2>&1 || bad "canned clone $d"; done	# s and z: the signal and 040000 rows' own
(cd "$r5/src" && printf '2\n' > x && $GIT commit -q -a -m Two)
c2=$($GIT -C "$r5/src" rev-parse main) t2=$($GIT -C "$r5/src" rev-parse main^{tree})
canned5() {	# the source's advert (main at c2), one round of haves and done, then PACK
	{ printf 0000 | /usr/bin/git-upload-pack "$r5/src"; printf '0008NAK\n0008NAK\n'; sb4 "$1"; } > "$fb/canned"
}
# the far side sends back the pack this repository holds; the failed fetch must leave that pack as it was
canned5 "$r5/main.pack"
packs=$(ls "$r5/c/.git/objects/pack" | tr '\n' ' ')
(cd "$r5/c" && mg fetch > /dev/null 2>&1)
same "fetch: a far side replaying the pack held here, with a tip that is not, leaves that pack and git fsck clean" "128 $packs clean" \
	"$? $(ls "$r5/c/.git/objects/pack" | tr '\n' ' ') $($GIT -C "$r5/c" fsck > /dev/null 2>&1 && echo clean)"
# a fetch interrupted in its connectivity check (held there by a FIFO at the tree's loose path, which
# is read first) removes the pack it received, as an exit does
printf '%s\n%s\n' "$c2" "$t2" | $GIT -C "$r5/src" pack-objects -q --stdout > "$r5/noblob.pack"
canned5 "$r5/noblob.pack"
fifo=$r5/s/.git/objects/$(echo "$t2" | cut -c1-2)/$(echo "$t2" | cut -c3-)
mkdir -p "${fifo%/*}" && mkfifo "$fifo"
n=$(ls "$r5/s/.git/objects/pack" | wc -l)
(cd "$r5/s" && exec "$MGIT" fetch) > /dev/null 2>&1 &
pid=$!
i=0; while [ $i -lt 100 ] && [ "$(ls "$r5/s/.git/objects/pack" | grep -c '^pack-')" -le "$n" ]; do sleep 0.1; i=$((i + 1)); done
sleep 0.3
kill -TERM $pid 2>/dev/null; wait $pid
rm -f "$fifo"
same "fetch: SIGTERM inside the connectivity check removes the pack that came" "$n" "$(ls "$r5/s/.git/objects/pack" | wc -l)"
# a HEAD symref that names no branch is passed over; the clone takes main at HEAD's id
x5=$($GIT -C "$r5/src" rev-parse main~1)
l1="$x5 HEAD" caps='multi_ack_detailed side-band-64k ofs-delta symref=HEAD:HEAD agent=git/test' l2="$x5 refs/heads/main"
{ printf '%04x%s\000%s\n' $((${#l1} + ${#caps} + 6)) "$l1" "$caps"; printf '%04x%s\n0000' $((${#l2} + 5)) "$l2"; printf '0008NAK\n'; sb4 "$r5/main.pack"; } > "$fb/canned"
mg clone canned:x "$r5/hh" > /dev/null 2>&1
same "clone: symref=HEAD:HEAD leaves HEAD on main, checked out" "0 refs/heads/main $x5" "$? $($GIT -C "$r5/hh" symbolic-ref HEAD 2>&1) $(in_mg "$r5/hh" rev-parse HEAD 2>&1)"
l1="0000000000000000000000000000000000000000 capabilities^{}" caps='report-status symref=HEAD:config agent=git/test'
printf '%04x%s\000%s\n0000' $((${#l1} + ${#caps} + 6)) "$l1" "$caps" > "$fb/canned"
mg clone canned:x "$r5/hc" > /dev/null 2>&1
same "clone: an empty repository whose symref is HEAD:config leaves HEAD on main" "0 refs/heads/main" "$? $($GIT -C "$r5/hc" symbolic-ref HEAD 2>&1)"
# checkout refuses the names commit leaves out; commit also leaves out .git:x, a\.git and a .gitmodules symlink
$GIT init -q -b main "$r5/dg"
bc=$(printf '[core]\n' | in_git "$r5/dg" hash-object -w --stdin)
st=$({ printf '100644 config\000'; hexb "$bc"; } | in_git "$r5/dg" hash-object -t tree -w --literally --stdin)
rt=$({ printf '40000 git~1\000'; hexb "$st"; } | in_git "$r5/dg" hash-object -t tree -w --literally --stdin)
in_git "$r5/dg" update-ref refs/heads/main "$(in_git "$r5/dg" commit-tree -m 'git~1' "$rt")"
out=$(cd "$r5" && mg clone "$r5/dg" dgc 2>&1)
same "clone: a tree entry named git~1 is refused, as git clone refuses it, leaving nothing" "128 1 absent" \
	"$? $(printf '%s\n' "$out" | grep -c 'unsafe path: git~1') $([ -e "$r5/dgc" ] && echo present || echo absent)"
mg init "$r5/dn" > /dev/null && printf 'k\n' > "$r5/dn/keep"
mkdir "$r5/dn/.git:x" && printf 'f\n' > "$r5/dn/.git:x/f" && printf 'f\n' > "$r5/dn/a\\.git" && ln -s keep "$r5/dn/.gitmodules"
out=$(in_mg "$r5/dn" commit -q -m Start 2>&1)
same "commit: .git:x, a\\.git and a .gitmodules symlink are left out, each with a warning" "keep 3" \
	"$(in_git "$r5/dn" ls-tree --name-only HEAD | tr '\n' ' ' | sed 's/ $//') $(printf '%s\n' "$out" | grep -c 'git refuses that name')"
# control bytes from elsewhere shown as ^X: a push's ng reason, a clone's notice, check's FAIL line
mg init "$r5/pw" > /dev/null && printf 'x\n' > "$r5/pw/x" && in_mg "$r5/pw" commit -q -m Start
l1="0000000000000000000000000000000000000000 capabilities^{}" caps='report-status side-band-64k agent=git/test'
rep=$(printf '000eunpack ok\n'; ng=$(printf 'ng refs/heads/main \033[2Jno\n'); printf '%04x%s' $((${#ng} + 4)) "$ng"; printf 0000)
{ printf '%04x%s\000%s\n0000' $((${#l1} + ${#caps} + 6)) "$l1" "$caps"; printf '%04x\001%s0000' $((${#rep} + 5)) "$rep"; } > "$fb/canned"
in_mg "$r5/pw" push canned:x main > "$r5/pw.out" 2>&1
$GIT init -q -b main "$r5/ga" && printf '* filter=\033[2J\n' > "$r5/ga/.gitattributes" && in_git "$r5/ga" add -A && in_git "$r5/ga" commit -q -m Start
mg clone "$r5/ga" "$r5/gac" > "$r5/ga.out" 2>&1
$GIT init -q -b main "$r5/cp" && printf 'key AKIA%s\n' ABCDEFGHIJKLMNOP > "$r5/cp/$(printf 'n\033[2J.txt')" && in_git "$r5/cp" add -A && in_git "$r5/cp" commit -q -m Start
in_mg "$r5/cp" check > "$r5/cp.out" 2>&1
same "push report, clone notice and check FAIL line show ESC as ^[, with no raw ESC" "0 1 1 1" \
	"$(cat "$r5/pw.out" "$r5/ga.out" "$r5/cp.out" | tr -cd '\033' | wc -c) $(grep -c 'main (^\[\[2Jno)' "$r5/pw.out") $(grep -c 'filter=^\[\[2J' "$r5/ga.out") $(grep -c 'n^\[\[2J.txt:1:' "$r5/cp.out")"
# fetch refuses a branch checked out in a linked worktree, as git does
$GIT clone -q "$r5/src" "$r5/lw" 2>/dev/null
(cd "$r5/lw" && $GIT branch -q side main~1 && $GIT worktree add -q ../lw-wt side) 2>/dev/null
$GIT -C "$r5/lw" config --replace-all remote.origin.fetch '+refs/heads/*:refs/heads/*'
(cd "$r5/src" && $GIT branch -q -f side main)
before=$($GIT -C "$r5/lw" rev-parse side)
(cd "$r5/lw" && mg fetch > /dev/null 2>&1)
same "fetch: a branch checked out in a linked worktree is not moved" "1 $before" "$? $($GIT -C "$r5/lw" rev-parse side)"
# a 23-digit time stamp is shown as git shows it, not read past an overflow
t5=$(in_git "$r5/src" rev-parse main^{tree})
co=$(printf 'tree %s\nauthor A <a@example.com> 99999999999999999999999 +0100\ncommitter A <a@example.com> 99999999999999999999999 +0100\n\nLong\n' "$t5" |
	in_git "$r5/src" hash-object -t commit -w --literally --stdin)
same "log: a 23-digit time stamp shows as git shows it" "$(in_git "$r5/src" log -1 --format=%ad "$co")" "$(in_mg "$r5/src" log -1 --format=%ad "$co" 2>&1)"
# a zero-padded 040000 subtree is a tree to the connectivity walk and to check, as to git and checkout
bz=$(printf 'key AKIA%s\n' ABCDEFGHIJKLMNOP | in_git "$r5/src" hash-object -w --stdin)
tz=$({ printf '100644 f\000'; hexb "$bz"; } | in_git "$r5/src" hash-object -t tree -w --literally --stdin)
rz=$({ printf '040000 d\000'; hexb "$tz"; } | in_git "$r5/src" hash-object -t tree -w --literally --stdin)
cz=$(in_git "$r5/src" commit-tree -m 'Zero-padded subtree' "$rz")
in_git "$r5/src" update-ref refs/heads/main "$cz"
$GIT -C "$r5/src" branch -q -D side	# the linked-worktree row's branch: only main is to be fetched here
printf '%s\n%s\n%s\n' "$cz" "$rz" "$tz" | $GIT -C "$r5/src" pack-objects -q --stdout > "$r5/zp.pack"
canned5 "$r5/zp.pack"
$GIT -C "$r5/z" config remote.origin.url canned:x
out=$(cd "$r5/z" && mg fetch 2>&1)
same "fetch: a 040000 subtree without its blob is refused, and no ref moves" "128 1" \
	"$? $(printf '%s\n' "$out" | grep -c "lacks object $bz")"
$GIT clone -q --no-checkout "$r5/src" "$r5/zc" 2>/dev/null
out=$(in_mg "$r5/zc" check 2>&1)
same "check: a secret in a 040000 subtree is found" "1 1" "$? $(printf '%s\n' "$out" | grep -c 'FAIL secret.*d/f:1:')"
# a stream may not reach back past its own start into bytes the buffer held before it
cat > "$tmp/z5.c" <<'EOF'
#include "mgit.h"
#include <stdio.h>

int main(void)
{
	static const unsigned char z[] = { 0x78, 0x01, 0x03, 0x02, 0x00, 0x02, 0x55, 0x01, 0x2a };	/* length 3, distance 1; adler32 of "ccc" */
	buf out = { 0 };
	size_t used;

	buf_adds(&out, "abc");
	printf("%d %zu\n", zlib_inflate_prefix(&out, z, sizeof z, SIZE_MAX, &used), out.len);
	return 0;
}
EOF
set --
for s in "$here"/src/*.c; do
	case $s in */main.c) ;; *) set -- "$@" "$s" ;; esac
done
if cc -std=c23 -O2 -ffp-contract=off -I"$mk" -I"$here/src" -o "$tmp/z5" "$tmp/z5.c" "$tmp/f1-main.o" "$@" 2>/dev/null; then
	same "inflate: a back-reference past the stream's own start is refused (zlib: invalid distance too far back)" "-1 3" "$("$tmp/z5")"
else
	bad "the inflate driver did not compile"
fi

# 40. commands cut short part-way, with nothing half-done left behind: a ref the far side's report leaves out, the far
# side's ssh failing, a wait that fails, held locks, writes that fail (a 1 KiB file-size limit) and SIGTERM at each step
# of a fetch, a checkout and gc (a driver that wraps rename, fsync and unlink); then symlinks under refs/, a NUL in a
# commit header, NTFS short names of .gitmodules, a signal while a removal slot changes, and the usage text
r6=$tmp/s40
mkdir -p "$r6"
same "usage: the push line says what a push to a path does" "129 1" \
	"$(mg > /dev/null 2> "$r6/usage"; echo $?) $(grep -c 'to a local path: one branch, fast-forward, no check' "$r6/usage")"
# canned_report REPORT: an empty repository's advertisement, then REPORT (pkt-lines) in one side-band packet
canned_report() {
	l1="0000000000000000000000000000000000000000 capabilities^{}" caps='report-status side-band-64k agent=git/test'
	{ printf '%04x%s\000%s\n0000' $((${#l1} + ${#caps} + 6)) "$l1" "$caps"; printf '%04x\001%s0000' $((${#1} + 5)) "$1"; } > "$fb/canned"
}
mg init "$r6/pu" > /dev/null && printf 'x\n' > "$r6/pu/x" && in_mg "$r6/pu" commit -q -m Start
canned_report "$(printf '000eunpack ok\n0000')"
out=$(in_mg "$r6/pu" push canned:x main 2>&1)
same "push: a ref the far side's report leaves out is a failure, as git takes it" "1 1" \
	"$? $(printf '%s\n' "$out" | grep -c '! \[remote failure\] *main -> main (remote failed to report status)')"
# a far side whose ssh exits 3 (host exit3) or is killed by signal 9 (host sig9) after an answer that took the ref
mkdir -p "$r6/bin"
printf '#!/bin/sh\ncat "%s/canned"; cat > /dev/null\n[ "$1" = sig9 ] && kill -9 $$\nexit 3\n' "$fb" > "$r6/bin/ssh"
chmod 755 "$r6/bin/ssh"
canned_report "$(ok=$(printf 'ok refs/heads/main'); printf '000eunpack ok\n%04x%s0000' $((${#ok} + 4)) "$ok")"
out=$(PATH="$r6/bin:$PATH" && cd "$r6/pu" && mg push exit3:x main 2>&1)
st=$?
out2=$(PATH="$r6/bin:$PATH" && cd "$r6/pu" && mg push sig9:x main 2>&1)
same "push: the far side's ssh failing is said as its exit status or its signal" "1 1 1 1" \
	"$st $(printf '%s\n' "$out" | grep -c 'ssh ended badly (exit 3)') $? $(printf '%s\n' "$out2" | grep -c 'ssh ended badly (signal 9)')"
cat > "$r6/cf.c" <<'EOF'
#define _DEFAULT_SOURCE
#include "mgit.h"
#include <sys/wait.h>
#include <unistd.h>

int main(void)
{
	pid_t pid = fork();

	if (!pid)
		_exit(0);
	waitpid(pid, NULL, 0);
	child_finish(pid, -1, "ssh");	/* a child already waited for: its waitpid fails */
	return 0;
}
EOF
if cc -std=c23 -O2 -ffp-contract=off -I"$mk" -I"$here/src" -o "$r6/cf" "$r6/cf.c" "$tmp/f1-main.o" "$@" 2>/dev/null; then
	out=$("$r6/cf" 2>&1)
	same "child_finish: a wait that fails is said as such, with no wait status read" "128 1" \
		"$? $(printf '%s\n' "$out" | grep -c '^mgit: cannot wait for ssh: No child processes$')"
else
	bad "the wait driver did not compile"
fi
# a NUL in a header: the message after it is still read and scanned
t6=$(in_git "$r6/pu" rev-parse HEAD^{tree})
c6=$(printf 'tree %s\nauthor A <a@example.com> 1800000000 +0000\ncommitter A <a@example.com> 1800000000 +0000\nx-note a\000b\n\nSubject\n\nkey AKIA%s\n' \
	"$t6" ABCDEFGHIJKLMNOP | in_git "$r6/pu" hash-object -t commit -w --literally --stdin)
out=$(in_mg "$r6/pu" check "$c6" 2>&1)
same "check: a NUL in a commit header leaves its message read and scanned" "1 1 0" \
	"$? $(printf '%s\n' "$out" | grep -c '^FAIL secret.*message:3:') $(printf '%s\n' "$out" | grep -c 'no subject line')"
# symlinks under refs/heads: two to their own directory, which a walk that follows them branches on forever
mg init "$r6/sl" > /dev/null && printf 'x\n' > "$r6/sl/x" && in_mg "$r6/sl" commit -q -m Start
ln -s . "$r6/sl/.git/refs/heads/a" && ln -s . "$r6/sl/.git/refs/heads/b"
out=$(cd "$r6/sl" && timeout 10 "$MGIT" branch 2>&1)
same "branch: symlinks under refs/heads are passed over" "0 * main" "$? $out"
(cd "$r6" && timeout 10 "$MGIT" clone "$r6/sl" slc > /dev/null 2>&1)
same "clone from a path whose refs/heads holds symlinks takes its one branch" "0 refs/remotes/origin/HEAD refs/remotes/origin/main" \
	"$? $(in_git "$r6/slc" for-each-ref --format='%(refname)' refs/remotes | tr '\n' ' ' | sed 's/ $//')"
# NTFS short names of .gitmodules: refused for a symlink by clone, as git refuses them, and left out by commit
$GIT init -q -b main "$r6/gm"
bl=$(printf 'keep' | in_git "$r6/gm" hash-object -w --stdin)
st=
for nm in 'GITMOD~1' 'gitmod~4' 'GitMod~2 .' 'gitmod~5'; do
	tr6=$({ printf '120000 %s\000' "$nm"; hexb "$bl"; } | in_git "$r6/gm" hash-object -t tree -w --literally --stdin)
	in_git "$r6/gm" update-ref refs/heads/main "$(in_git "$r6/gm" commit-tree -m Link "$tr6")"
	rm -rf "$r6/gmg" "$r6/gmc"
	$GIT clone -q "$r6/gm" "$r6/gmg" > /dev/null 2>&1 && gs=0 || gs=1
	mg clone "$r6/gm" "$r6/gmc" > /dev/null 2>&1 && ms=0 || ms=1
	st="$st$gs$ms "
done
same "clone: a symlink named gitmod~1 to ~4 (any case, then dots and spaces) is refused where git refuses it" "11 11 11 00 " "$st"
mg init "$r6/gl" > /dev/null && printf 'k\n' > "$r6/gl/keep" && ln -s keep "$r6/gl/GITMOD~1"
out=$(in_mg "$r6/gl" commit -q -m Start 2>&1)
same "commit: a symlink named GITMOD~1 is left out with a warning" "keep 1" \
	"$(in_git "$r6/gl" ls-tree --name-only HEAD | tr '\n' ' ' | sed 's/ $//') $(printf '%s\n' "$out" | grep -c 'git refuses that name')"
# held locks: checkout and pull lock the refs they move before the files change
mg init "$r6/co" > /dev/null && printf 'main\n' > "$r6/co/f" && in_mg "$r6/co" commit -q -m Start && in_mg "$r6/co" branch other
in_mg "$r6/co" checkout other > /dev/null && printf 'other\n' > "$r6/co/f" && in_mg "$r6/co" commit -q -m Other && in_mg "$r6/co" checkout main > /dev/null
idx=$(sha256sum < "$r6/co/.git/index")
: > "$r6/co/.git/HEAD.lock"
in_mg "$r6/co" checkout other > /dev/null 2>&1
same "checkout: a held HEAD.lock refuses the switch before the files, the index or HEAD change, and the lock stays" \
	"128 main refs/heads/main $idx present" \
	"$? $(cat "$r6/co/f") $(in_git "$r6/co" symbolic-ref HEAD) $(sha256sum < "$r6/co/.git/index") $([ -e "$r6/co/.git/HEAD.lock" ] && echo present)"
rm -f "$r6/co/.git/HEAD.lock"
in_mg "$r6/co" remote add origin "$r6/nowhere"
in_git "$r6/co" update-ref refs/remotes/origin/feat "$(in_git "$r6/co" rev-parse other)"
: > "$r6/co/.git/refs/heads/feat.lock"
in_mg "$r6/co" checkout feat > /dev/null 2>&1
same "checkout of a branch only origin has: a held lock on it refuses the switch before anything changes" \
	"128 main refs/heads/main absent unset" \
	"$? $(cat "$r6/co/f") $(in_git "$r6/co" symbolic-ref HEAD) $(in_git "$r6/co" rev-parse -q --verify refs/heads/feat || echo absent) $(in_git "$r6/co" config branch.feat.remote || echo unset)"
rm -f "$r6/co/.git/refs/heads/feat.lock"
mg init "$r6/fs" > /dev/null && printf 'a\n' > "$r6/fs/a" && in_mg "$r6/fs" commit -q -m Start
mg clone "$r6/fs" "$r6/fc0" > /dev/null 2>&1
printf 'b\n' > "$r6/fs/b" && in_mg "$r6/fs" commit -q -m Second
cp -a "$r6/fc0" "$r6/pf"
before=$(in_git "$r6/pf" rev-parse main)
: > "$r6/pf/.git/refs/heads/main.lock"
in_mg "$r6/pf" pull > /dev/null 2>&1
same "pull: a held lock on the branch refuses the fast-forward before the files change" "128 absent $before" \
	"$? $([ -e "$r6/pf/b" ] && echo present || echo absent) $(in_git "$r6/pf" rev-parse main)"
# writes that fail under a 1 KiB file-size limit: a fetch's pack fits and its idx does not; a checkout's file does not
cp -a "$r6/fc0" "$r6/fz"
(cd "$r6/fz" && trap '' XFSZ && ulimit -f 1 && timeout 60 "$MGIT" fetch) > /dev/null 2>&1
same "fetch: an idx write that fails leaves nothing of the pack that came" "128 2" "$? $(ls "$r6/fz/.git/objects/pack" | wc -l)"
mg init "$r6/cw" > /dev/null && printf 'small\n' > "$r6/cw/f" && in_mg "$r6/cw" commit -q -m Start && in_mg "$r6/cw" branch big
in_mg "$r6/cw" checkout big > /dev/null && head -c 4096 /dev/zero | tr '\0' x > "$r6/cw/f" && in_mg "$r6/cw" commit -q -m Big && in_mg "$r6/cw" checkout main > /dev/null
(cd "$r6/cw" && trap '' XFSZ && ulimit -f 1 && timeout 60 "$MGIT" checkout big) > /dev/null 2>&1
same "checkout: a file write that fails leaves no temporary file beside it" "128 small 0" "$? $(cat "$r6/cw/f") $(ls -A "$r6/cw" | grep -c '^\.mgit-')"
# SIGTERM at chosen steps, and a pack changed under gc, through mgit with rename, fsync and unlink wrapped
cat > "$r6/wrap.c" <<'EOF'
#define _DEFAULT_SOURCE
#include "mgit.h"

#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

int mgit_main(int argc, char **argv);

/*
 * mgit with rename, fsync and unlink wrapped. KILL_RENAME: SIGTERM at the rename of a path holding it. KILL_FSYNC:
 * SIGTERM at the fsync of a file whose path holds it. CORRUPT_PACK: one byte of a pack changed once its idx is renamed
 * into place. SHOW_MAPPED: each unlink of a file this process has mapped is reported, and the number of pack files
 * mapped is printed when the command returns. SHOW_GIT_DIR: the git directory is printed then.
 */
static int holds(const char *path, const char *var)
{
	const char *v = getenv(var);

	return v && *v && strstr(path, v);
}

/* the lines of /proc/self/maps naming path (part: holding it anywhere) */
static int maps(const char *path, int part)
{
	char line[8192];
	size_t n = strlen(path);
	int count = 0;
	FILE *f = fopen("/proc/self/maps", "r");

	while (f && fgets(line, sizeof line, f)) {
		char *p = strstr(line, path);

		count += p && (part || !strcmp(p + n, "\n"));
	}
	if (f)
		fclose(f);
	return count;
}

int rename(const char *from, const char *to)
{
	size_t n = strlen(to);
	int r;

	if (holds(from, "KILL_RENAME"))
		raise(SIGTERM);
	r = renameat(AT_FDCWD, from, AT_FDCWD, to);
	if (!r && getenv("CORRUPT_PACK") && n > 4 && !strcmp(to + n - 4, ".idx")) {
		char pack[4096];
		unsigned char c;
		int fd;

		snprintf(pack, sizeof pack, "%.*s.pack", (int)(n - 4), to);
		chmod(pack, 0644);
		fd = open(pack, O_RDWR);
		if (fd < 0 || pread(fd, &c, 1, 12) != 1 || (c ^= 0xff, pwrite(fd, &c, 1, 12) != 1))
			fputs("wrap: the pack could not be changed\n", stderr);
		if (fd >= 0)
			close(fd);
	}
	return r;
}

int fsync(int fd)
{
	char link[64], path[4096];
	ssize_t n;

	snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
	n = readlink(link, path, sizeof path - 1);
	path[n < 0 ? 0 : n] = 0;
	if (holds(path, "KILL_FSYNC"))
		raise(SIGTERM);
	return (int)syscall(SYS_fsync, fd);
}

int unlink(const char *path)
{
	if (getenv("SHOW_MAPPED") && maps(path, 0))
		fprintf(stderr, "wrap: unlinked while mapped: %s\n", path);
	return unlinkat(AT_FDCWD, path, 0);
}

int main(int argc, char **argv)
{
	int r = mgit_main(argc, argv);

	if (getenv("SHOW_MAPPED"))
		printf("%d mapped\n", maps("/objects/pack/", 1));
	if (getenv("SHOW_GIT_DIR"))
		printf("%s\n", git_dir);
	return r;
}
EOF
if cc -std=c23 -O2 -ffp-contract=off -I"$mk" -I"$here/src" -o "$r6/wrap" "$r6/wrap.c" "$tmp/f1-main.o" "$@" 2>/dev/null; then
	st=
	for at in KILL_FSYNC=tmp_idx_ KILL_RENAME=tmp_pack_ KILL_RENAME=tmp_idx_; do
		rm -rf "$r6/fk" && cp -a "$r6/fc0" "$r6/fk"
		{ (cd "$r6/fk" && env "$at" "$r6/wrap" fetch); } > /dev/null 2>&1	# braces: the shell's own "Terminated" too
		st="$st$? $(ls "$r6/fk/.git/objects/pack" | wc -l) "
	done
	same "fetch: SIGTERM as the idx is written, at the pack's rename or at the idx's rename leaves nothing of the pack" \
		"143 2 143 2 143 2 " "$st"
	{ (cd "$r6/cw" && KILL_RENAME=.mgit- "$r6/wrap" checkout big); } > /dev/null 2>&1
	same "checkout: SIGTERM at a file's rename leaves no temporary file and no HEAD.lock" "143 small 0 absent" \
		"$? $(cat "$r6/cw/f") $(ls -A "$r6/cw" | grep -c '^\.mgit-') $([ -e "$r6/cw/.git/HEAD.lock" ] && echo present || echo absent)"
	mg init "$r6/gc" > /dev/null && printf 'g\n' > "$r6/gc/g" && in_mg "$r6/gc" commit -q -m Start
	cp -a "$r6/gc" "$r6/gc2"
	out=$(cd "$r6/gc" && CORRUPT_PACK=1 SHOW_MAPPED=1 "$r6/wrap" gc 2>&1)
	same "gc: a pack that does not read back is unmapped before it is removed, and the loose objects stay" "128 1 0 0 3" \
		"$? $(printf '%s\n' "$out" | grep -c 'did not read back right') $(printf '%s\n' "$out" | grep -c 'unlinked while mapped') $(ls "$r6/gc/.git/objects/pack" | wc -l) $(find "$r6/gc/.git/objects" -path '*/objects/??/*' -type f | wc -l)"
	out=$(cd "$r6/gc2" && SHOW_MAPPED=1 "$r6/wrap" gc -q 2>&1)
	same "gc: the pack read back after it is written is unmapped then" "0 0 mapped" "$? $out"
	mg init "$r6/pl" > /dev/null && printf 'x\n' > "$r6/pl/x" && in_mg "$r6/pl" commit -q -m Start
	$GIT init -q --bare "$r6/pl.git" && in_mg "$r6/pl" push "$r6/pl.git" main > /dev/null 2>&1
	out=$(cd "$r6/pl" && SHOW_GIT_DIR=1 "$r6/wrap" push "$r6/pl.git" main 2>&1)
	same "push to a path already up to date: the git directory is this repository's when it returns" \
		"Everything up to date $r6/pl/.git" "$(printf '%s\n' "$out" | tr '\n' ' ' | sed 's/ $//')"
else
	bad "the wrapping driver did not compile"
fi
# a removal slot moved between two long names as fast as it goes, under SIGTERM at a thousand moments: the handler
# removes the old name or the new one, never a name made of part of each
cat > "$r6/slot.c" <<'EOF'
#define _DEFAULT_SOURCE
#include "mgit.h"
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define L 250

/* dir/ then j bytes of first and L - j of rest */
static void name(char *out, const char *dir, int j, char first, char rest)
{
	int n = snprintf(out, 1024, "%s/", dir), i;

	for (i = 0; i < L; i++)
		out[n + i] = i < j ? first : rest;
	out[n + L] = 0;
}

static void touch(const char *path)
{
	FILE *f = fopen(path, "w");

	if (f)
		fclose(f);
}

/* argv[1] an empty directory, argv[2] the number of kills; prints how many kills removed a mixed name */
int main(int argc, char **argv)
{
	static char a[1024], b[1024], m[1024];
	int k, j, wrong = 0, kills = argc > 2 ? atoi(argv[2]) : 1000;

	name(a, argv[1], 0, 'b', 'a');
	name(b, argv[1], 0, 'a', 'b');
	for (k = 0; k < kills; k++) {
		struct timespec ts = { 0, 200000 + (k * 7919) % 300000 };
		pid_t pid;
		int lost = 0;

		touch(a);
		touch(b);
		for (j = 1; j < L; j++) {
			name(m, argv[1], j, 'b', 'a');
			touch(m);
			name(m, argv[1], j, 'a', 'b');
			touch(m);
		}
		if (!(pid = fork()))
			for (;;) {
				remove_if_killed(DOOM_PACK, a);
				remove_if_killed(DOOM_PACK, b);
			}
		nanosleep(&ts, NULL);
		kill(pid, SIGTERM);
		waitpid(pid, NULL, 0);
		for (j = 1; j < L; j++) {
			name(m, argv[1], j, 'b', 'a');
			lost += access(m, F_OK) != 0;
			name(m, argv[1], j, 'a', 'b');
			lost += access(m, F_OK) != 0;
		}
		wrong += lost > 0;
	}
	printf("%d\n", wrong);
	return 0;
}
EOF
if cc -std=c23 -O2 -ffp-contract=off -I"$mk" -I"$here/src" -o "$r6/slot" "$r6/slot.c" "$tmp/f1-main.o" "$@" 2>/dev/null; then
	mkdir -p "$r6/slots"
	same "a signal while a removal slot changes never removes a name made of the old one and the new (1000 kills)" 0 \
		"$("$r6/slot" "$r6/slots" 1000)"
else
	bad "the removal slot driver did not compile"
fi
# 41. hostile trees at checkout, each case checked out at least twice in a row: a symlink to a folder outside and then a
# file under its name, a chain of relative symlinks that leads out, a folder that turns into a symlink and back, one
# tree naming a symlink and a file under it, a symlinked .gitmodules, entries named ".." and "../z", names with
# backslashes. Nothing may be written outside the work tree; where git checks a tree out too, mgit leaves its files.
r7=$tmp/s41
mkdir -p "$r7/out" "$r7/up"
# hrepo DIR: a new repository that the other h* helpers write to; htree reads "MODE NAME ID" lines in git's tree order
hrepo() { h=$1; $GIT init -q -b main "$h"; x=$(hblob 'x
'); ta=$(printf '100644 x %s\n' "$x" | htree); }
hblob() { printf '%s' "$1" | in_git "$h" hash-object -w --stdin; }
htree() { while read -r m n i; do printf '%s %s\000' "$m" "$n"; hexb "$i"; done | in_git "$h" hash-object -t tree -w --literally --stdin; }
hbranch() { in_git "$h" update-ref "refs/heads/$1" "$(in_git "$h" commit-tree -m "$1" "$2")"; }
# what landed outside the work trees (in out/, or in up/ beside up/w and up/w2), and each checkout's exit status in turn
outside() { o=$({ ls -A "$r7/out"; ls -A "$r7/up" | grep -vx -e w -e w2; } | tr '\n' ' '); printf '%s' "${o:-none}"; }
cks() { for b in "$@"; do in_mg "$h" checkout "$b" > /dev/null 2>&1; printf '%s ' $?; done; }
# git's checkout of the same branch, in a copy without a work tree: its exit status and the names it leaves
gitco() { rm -rf "$h-git"; $GIT clone -q --no-checkout "$h" "$h-git" 2> /dev/null; in_git "$h-git" checkout -q "$1" > /dev/null 2>&1; printf '%s' $?; }
names() { ls -A "$1" | grep -vx '\.git' | LC_ALL=C sort | tr '\n' ' '; }
hrepo "$r7/a"
hbranch link "$(printf '120000 a %s\n' "$(hblob "$r7/out")" | htree)"
hbranch dir "$(printf '40000 a %s\n' "$ta" | htree)"
st=$(cks link dir)
k1=$([ -f "$h/a/x" ] && [ ! -L "$h/a" ] && echo folder)
same "checkout: a symlink a to a folder outside, then a/x: x lands in a folder a here, then a is the symlink again" \
	"0 0 0 folder link none" "$st$(cks link)$k1 $([ -L "$h/a" ] && echo link) $(outside)"
hrepo "$r7/up/w"
s=$(hblob .) e=$(hblob s/..)
hbranch s1 "$(printf '120000 s %s\n' "$s" | htree)"
hbranch s2 "$(printf '120000 e %s\n120000 s %s\n' "$e" "$s" | htree)"
hbranch s3 "$(printf '40000 e %s\n120000 s %s\n' "$ta" "$s" | htree)"
same "checkout: s -> ., then e -> s/.., then e/x, then e -> s/.. again: x stays in the work tree, e ends a symlink" \
	"0 0 0 0 link none" "$(cks s1 s2 s3 s2)$([ -L "$h/e" ] && echo link) $(outside)"
hbranch dup "$(printf '120000 e %s\n40000 e %s\n120000 s %s\n' "$e" "$ta" "$s" | htree)"
same "checkout: one tree naming a symlink e and a file e/x is refused, twice, changing nothing" \
	"128 128 refs/heads/s2 link none" "$(cks dup dup)$(in_git "$h" symbolic-ref HEAD) $([ -L "$h/e" ] && echo link) $(outside)"
hrepo "$r7/b"
hbranch dup "$(printf '120000 a %s\n40000 a %s\n' "$(hblob "$r7/out")" "$ta" | htree)"
same "checkout into an empty work tree: a tree naming a symlink a to a folder outside and a file a/x is refused, writing nothing" \
	"128 128 none" "$(cks dup dup)$(names "$h")$(outside)"
hrepo "$r7/c"
hbranch d1 "$(printf '40000 d %s\n' "$ta" | htree)"
hbranch d2 "$(printf '120000 d %s\n' "$(hblob "$r7/out")" | htree)"
same "checkout: a folder d, then d as a symlink to a folder outside, then the folder again: d/x lands here" \
	"0 0 0 folder none" "$(cks d1 d2 d1)$([ -f "$h/d/x" ] && [ ! -L "$h/d" ] && echo folder) $(outside)"
hrepo "$r7/g"
hbranch gm "$(printf '120000 .gitmodules %s\n100644 f %s\n' "$(hblob x)" "$x" | htree)"
gs=$(gitco gm)
same "checkout: a symlinked .gitmodules is refused, twice, as git refuses it, writing nothing" "128 128 git-refuses none" \
	"$(cks gm gm)$([ "$gs" != 0 ] && echo git-refuses) $(names "$h")$(outside)"
hrepo "$r7/up/w2"
hbranch dotdot "$(printf '100644 .. %s\n' "$x" | htree)"
hbranch slash "$(printf '100644 ../z %s\n' "$x" | htree)"
same "checkout: entries named .. and ../z are refused, each twice, writing nothing" "128 128 128 128 none" \
	"$(cks dotdot dotdot slash slash)$(names "$h")$(outside)"
hrepo "$r7/f"
hbranch bs "$(printf '100644 ..\\x %s\n100644 a\\..\\..\\y %s\n100644 a\\b %s\n' "$x" "$x" "$x" | htree)"
gs=$(gitco bs)
same "checkout: names with backslashes are files of those names here, as git leaves them, nothing outside" \
	"0 0 $gs $(names "$h-git")none" "$(cks bs bs)$gs $(names "$h")$(outside)"
hbranch bg "$(printf '100644 x\\.git %s\n' "$x" | htree)"
gs=$(gitco bg)
same "checkout: an entry named x\\.git (NTFS reads x/.git) is refused, twice, as git refuses it" "128 128 git-refuses" \
	"$(cks bg bg)$([ "$gs" != 0 ] && echo git-refuses)"

# 42. sizes claimed from elsewhere, each refused before memory is taken for it, under a 64 MiB address-space limit: a
# pack entry of about 64 KiB whose header states 4 GiB, read and indexed as a fetch indexes it, and a delta stating a
# 4 GiB result that its instructions cannot give
if [ -x "$tmp/r1" ]; then
	r1new claimblob
	id=$("$tmp/r1" claimblob "$r/.git/objects/pack")
	out=$(cd "$r" && ulimit -v 65536 && timeout 10 "$MGIT" cat-file -p "$id" 2>&1)
	same "a pack entry of 64 KiB stating 4 GiB is refused as corrupt, in 64 MiB of address space" "128 1" "$(said $? "$out" 'corrupt object')"
	r1new claimpack
	"$tmp/r1" claimpack "$r/.git/objects/pack" > /dev/null && mv "$r/.git/objects/pack/pack-claim.pack" "$r/.git/objects/pack/tmp_pack_claim"
	out=$(cd "$r" && ulimit -v 65536 && timeout 10 "$tmp/r1" index "$r/.git/objects/pack/tmp_pack_claim" 2>&1)
	same "indexing a received pack: an entry of 64 KiB stating 4 GiB is refused before it is inflated, the pack removed" \
		"128 1 absent" "$(said $? "$out" 'states a size its bytes cannot hold') $(ls "$r/.git/objects/pack" | grep -c . | sed 's/^0$/absent/')"
	r1new claimdelta
	id=$("$tmp/r1" claimdelta "$r/.git/objects/pack")
	out=$(cd "$r" && ulimit -v 65536 && timeout 10 "$MGIT" cat-file -p "$id" 2>&1)
	same "a delta stating a 4 GiB result that its 300 copies of 5 bytes cannot give is refused as corrupt, in 64 MiB" \
		"128 1" "$(said $? "$out" 'corrupt object')"
else
	bad "section 42 needs the delta-chain driver"
fi

# 43. C1 controls from elsewhere (U+0080-U+009F, which some terminals act on as CSI, OSC and the like) and bytes that
# are not UTF-8, shown as \xHH: in a push's ng reason and the far side's band-2 text, a fetched branch's name, a clone's
# notice and check's FAIL line. Valid UTF-8 is shown as it is.
r8=$tmp/s43
mkdir -p "$r8"
csi=$(printf '\302\233') osc=$(printf '\302\235') bare=$(printf '\233') eacute=$(printf '\303\251')
blen() { printf %s "$1" | wc -c; }
mg init "$r8/pw" > /dev/null && printf 'x\n' > "$r8/pw/x" && in_mg "$r8/pw" commit -q -m Start
l1="0000000000000000000000000000000000000000 capabilities^{}" caps='report-status side-band-64k agent=git/test'
ng="ng refs/heads/main ${csi}2Jno${bare}x$eacute
"
rep=$(printf '000eunpack ok\n'; printf '%04x%s' $(($(blen "$ng") + 4)) "$ng"; printf 0000)
say2="hi ${osc}0;t$(printf '\007') ${bare} $eacute
"
{ printf '%04x%s\000%s\n0000' $((${#l1} + ${#caps} + 6)) "$l1" "$caps"
  printf '%04x\002%s' $(($(blen "$say2") + 5)) "$say2"
  printf '%04x\001%s0000' $(($(blen "$rep") + 5)) "$rep"; } > "$fb/canned"
in_mg "$r8/pw" push canned:x main > "$r8/pw.out" 2>&1
$GIT init -q -b main "$r8/src" && printf 'x\n' > "$r8/src/x" && in_git "$r8/src" add -A && in_git "$r8/src" commit -q -m Start
(cd "$r8" && mg clone src dst > /dev/null 2>&1)
in_git "$r8/src" branch "b${csi}x$eacute"
(cd "$r8/dst" && mg fetch > "$r8/fetch.out" 2>&1)
$GIT init -q -b main "$r8/ga" && printf '* filter=%s2J\n' "$csi" > "$r8/ga/.gitattributes" && in_git "$r8/ga" add -A && in_git "$r8/ga" commit -q -m Start
mg clone "$r8/ga" "$r8/gac" > "$r8/ga.out" 2>&1
$GIT init -q -b main "$r8/cp" && printf 'key AKIA%s\n' ABCDEFGHIJKLMNOP > "$r8/cp/n${csi}2J.txt" && in_git "$r8/cp" add -A && in_git "$r8/cp" commit -q -m Start
in_mg "$r8/cp" check > "$r8/cp.out" 2>&1
c1=$(cat "$r8/pw.out" "$r8/fetch.out" "$r8/ga.out" "$r8/cp.out" | LC_ALL=C tr -cd '\200\201\202\203\204\205\206\207\210\211\212\213\214\215\216\217\220\221\222\223\224\225\226\227\230\231\232\233\234\235\236\237' | wc -c)
same "push report and band 2, a fetched branch, a clone notice and a check FAIL line show C1 and non-UTF-8 bytes as \\xHH" \
	"0 1 1 1 1 1" "$c1 $(grep -c -F "main (\\xc2\\x9b2Jno\\x9bx$eacute)" "$r8/pw.out") $(grep -c -F "remote: hi \\xc2\\x9d0;t^G \\x9b $eacute" "$r8/pw.out") $(grep -c -F "b\\xc2\\x9bx$eacute -> origin/b\\xc2\\x9bx$eacute" "$r8/fetch.out") $(grep -c -F 'filter=\xc2\x9b2J' "$r8/ga.out") $(grep -c -F 'n\xc2\x9b2J.txt:1:' "$r8/cp.out")"
test_regressions
printf 'pass %d  fail %d\n' "$pass" "$fail"
exit $((fail > 0))
