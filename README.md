# mgit

mgit is a small subset of git written in C23, with no library beyond the C library (glibc). It reads and writes
git's own repository format (SHA-1 objects, loose and packed, the index, refs, packed-refs, the reflog, config), so
a repository mgit makes is an ordinary git repository and git can take over at any point; mgit reads what git
writes in the same way. It covers one person's work on one branch at a time, and moving that work to and from a
server over ssh, https or a local path, for which it runs `ssh` and `curl` as child processes. This README describes
mgit 6.2.3; `mgit --version` prints a build's version.

## What it is and isn't

mgit does, as git does them: init, status, diff, commit, log, branches, checkout of a branch or commit, lightweight
and annotated tags, remotes, clone, fetch, fast-forward pull, fast-forward push over ssh, gc into one pack, and the
plumbing to look at objects (rev-parse, write-tree, hash-object, cat-file, ls-files, config --get). Object ids
come out as git's for the same input; patches and diffstats are in git's format, from mgit's own minimal diff.

It is not a replacement for git: there is no staging area, no merge, no rebase, no force push, no rename detection
and no server side. Every `mgit push` over ssh first runs a pre-push check on what it would send (see below).

## Building

mgit's SHA-1, zlib, CRC-32 and UTF-8 decoding come from three headers of
[mathkit](https://github.com/jgstewart92/mathkit) 1.35.0, `mk_sha.h`, `mk_zlib.h` and `mk_text.h` (C only, nothing to
link). Clone mathkit beside this folder, then build:

    git clone https://github.com/jgstewart92/mathkit ../mathkit && git -C ../mathkit checkout -q v1.35.0
    cc -std=c23 -O2 -ffp-contract=off -Wall -Wextra -I../mathkit/include -o mgit src/*.c

- `-I../mathkit/include`: where those headers are. `test.sh` looks there too, or in the folder `MATHKIT` names.
- `-std=c23`: the code is C23 and uses GCC's extensions (`__attribute__`, `__builtin_cpu_supports`, x86
  intrinsics); the compiler must accept `-std=c23`. `-ffp-contract=off` changes nothing (mgit does no floating-point
  arithmetic); it is there so the line is the one the test suite builds with.
- Linux with glibc: the check's rules use glibc's regular expressions (`\b` among them), and the code uses
  `st_mtim`, `tm_gmtoff`, `mmap` and `mkstemp`.
- On x86-64, SHA-1 uses the processor's SHA instructions where it has them; `-DMK_SHA_PORTABLE` leaves them out.
- Where the shipped `check.conf` is read from is set at build time, `/usr/local/share/mgit/check.conf` by default:

      cc -std=c23 -O2 -ffp-contract=off -I../mathkit/include -DMGIT_CHECK_DEFAULT='"/usr/share/mgit/check.conf"' \
          -o mgit src/*.c

To install, copy `mgit` to a directory on your `PATH` and `check.conf` to that path.

A short session:

    mgit init demo && cd demo
    printf 'hello\n' > a.txt
    mgit commit -m 'First commit'
    mgit remote add origin ssh://host.example/srv/git/demo.git
    mgit push origin main

## Commands

`mgit [-C <dir>] <command> [<args>]`; `mgit` with no arguments prints this list. `-C <dir>` runs as if started in
that directory, as git's does.

    init [<dir>]                       create an empty repository (branch main)
    status                             changes since HEAD (what commit would record)
    diff [--quiet | --name-only | --stat] [<rev> <rev>] [-- <path>...]
                                       those changes, or one revision's to another's, as a patch, names,
                                       a diffstat, or exit 1 if any
    commit -m <msg> [-m <msg>...] [--author 'Name <email>'] [-q] [-- <path>...]
                                       snapshot every file not ignored, plus tracked files; with paths,
                                       only those (deletions in them included), the rest as in HEAD
    log [--all] [--first-parent] [-<n>] [--since=<date>] [--until=<date>] [--format=<fmt>] [--stat]
        [<rev>...] [-- <path>...]      history, newest first (%H %h %an %ad %s %n in <fmt>)
    ls-files [-z]                      the files the index tracks
    config [--global | --local] --get <name>
                                       one setting from the files mgit reads (exit 1 if unset)
    branch [<name> [<start>]]          list or create branches
    checkout (<branch> | <commit>)     switch, keeping local changes the switch does not touch
    tag [-a] [-m <msg>...] <name> [<rev>]
                                       a tag (annotated with -a or -m); with no name, list them
    remote [-v] | remote add <name> <url>
                                       list the remotes, or add one
    push [--dry-run] [<remote> [<refspec>...]]
                                       over ssh (git-receive-pack), after the pre-push check: fast-forward
                                       branches and add tags there; to a local path: one branch, fast-forward, no check
    check [<rev>]                      the pre-push check alone
    clone <url> [<dir>]                a repository over ssh, https (anonymously) or from a path, with
                                       its remote origin, its tags and its default branch checked out
    fetch [<remote>]                   new commits and tags from a remote (origin by default)
    pull [<remote> [<branch>]]         fetch, then fast-forward the current branch to its upstream
    pull <dir> [<branch>]              fast-forward the current branch from another repository
    gc [-q]                            pack the loose objects the refs reach into one pack
    rev-parse [--short[=<n>]] <rev>... print object ids (<ref>, <hex>, ~N, ^N), or one abbreviated
    write-tree                         store the working tree, print its tree id
    hash-object [-w] (--stdin | <file>...)
    cat-file (-t | -s | -e | -p | <type>) <object>
    --version

How they behave where it matters:

- `commit` records every file that is not ignored, as `git add -A` followed by `git commit` would; with paths, only
  those paths, and the rest as in HEAD. Ignore rules are git's: `.gitignore` in every directory,
  `.git/info/exclude` and `core.excludesFile`.
- Identities follow git's rules: `GIT_AUTHOR_*` and `GIT_COMMITTER_*`, then `author.*`, `committer.*` and `user.*`
  in the config files, then `$EMAIL`, trimmed as git trims them. `GIT_AUTHOR_DATE` and `GIT_COMMITTER_DATE` take
  only the form `[@]<unix-seconds> <+hhmm>`.
- Config is read from the repository's config, the home directory's `.gitconfig` and `$XDG_CONFIG_HOME/git/config`;
  there is no system file and no includes. `config --get` never writes.
- `log` walks every parent newest first (or `--first-parent`) and simplifies by paths as git does. `--since` and
  `--until` take `@<seconds>`, `<n> <unit>s ago`, `now`, `yesterday` and `YYYY-MM-DD [HH:MM[:SS]] [zone]`; other
  forms are refused, where git would read them as now, and so are dates past 2^63 - 1 seconds.
- `diff` is mgit's own minimal diff: Myers' O(ND) algorithm in its linear-space form, so a patch has the fewest -
  and + lines any patch can have, and then each run of changed lines is moved as far down as it can go. git's
  patches are not always minimal and git places changes by its own heuristics, so where several minimal patches exist
  mgit's can group lines differently from git's; where only one exists, as for a single changed block, it is git's.
  Everything around the lines is git's: the headers, three lines of context, the default function name in hunk
  headers, binary files as git decides them (a NUL in the first 8000 bytes). Every minimal patch has the same counts,
  so a diffstat is git's whenever git's diff is minimal too (always with `git diff --minimal`). The width is
  `COLUMNS`, the terminal's, or 80, as git's. There is no rename detection, as with git's `--no-renames`.
- `checkout` of a branch only a remote has makes it, tracking the remote's.
- Objects are compressed with mgit's own deflate. Packs are read by mgit's own code (idx v2, pack v2 and v3, offset
  and reference deltas, any number of packs) and written by it: `gc` writes a pack v2 and its idx v2; `push` streams
  a pack with deltas, on objects in the same pack and on the far side's copies at the same paths (a thin pack, as
  git push sends); `fetch` checks every object of the pack it receives and writes its idx.
- `push` runs `ssh HOST git-receive-pack 'PATH'`, so a host alias in your ssh config works as it does for git; what
  the far side's hooks say comes back as `remote:` lines (side-band-64k). `clone` and `fetch` run `git-upload-pack`
  over ssh, or `curl` for https (smart HTTP, anonymous only); a local path needs neither.

## The pre-push check

Every `mgit push` over ssh first checks what it would send, before it connects, and sends nothing if any rule fails;
`mgit check [<rev>]` runs the same check alone, on the current branch and every tag (or on one revision) with all
their history, as a first push would send them. A push to a path on this machine (a plain path, `file://`, or a
remote whose url is one) is not checked: it copies objects between two repositories here, so run `mgit check` first
when that path is a share whose contents leave the machines you trust.

The rules are in a plain text file read again on every run: `$XDG_CONFIG_HOME/mgit/check.conf`
(`.config/mgit/check.conf` in your home directory when `XDG_CONFIG_HOME` is unset) if it exists, else the shipped
`check.conf` as installed; with neither, the check fails. A file of your own replaces the shipped one, so start from
a copy of it. Each line is a rule, `KIND VALUE`:

    secret PATTERN    a key, token or password: FAIL
    private PATTERN   text that must not leave your machines: FAIL
    allow PATTERN     a hit whose printed "where: match" this matches is not a hit
    branch PATTERN    the branch names a push may update; any other: FAIL
    tag PATTERN       the tag names a push may create; any other: FAIL
    warn-size BYTES   a file over this: WARN
    max-size BYTES    a file over this: FAIL
    subject CHARS     a subject line longer than this: WARN

A PATTERN is a POSIX extended regular expression; a leading `(?i)` ignores case. The patterns are matched against
every line of every text file and message that would be sent, every path, and the author, committer and tagger of
every commit and tag. The shipped file refuses keys and tokens by their published shapes, passwords written into code
or urls, email addresses other than placeholders and GitHub's private addresses, branches other than `main`, tags
other than `vX.Y.Z`, and files over GitHub's 100 MiB limit. It explains each kind of rule and carries commented
examples for names, paths and addresses of your own.

Beside the rules, every check requires that each commit and tag names a person with an email, that each message is a
subject line and then a blank line before any body, that nothing a `.gitignore` ignores is committed, and that text
files have LF line endings. A binary file (a NUL in its first 8000 bytes, as git decides) gets the size rules and its
path only, and a file over the size limit is refused without its text being read. It warns about a Git LFS pointer
and a submodule entry, whose content a push does not carry.

Each hit is printed as `FAIL` or `WARN` with where it is (`path:line: match`, or the commit), then one summary line;
the exit status is 1 when anything failed.

## Guarantees

- Git's format: every object mgit writes is the one git would write for the same content, identities and dates;
  git reads mgit's index, refs and packs, and `git fsck` accepts them. Compressed bytes and pack layouts differ from
  git's; the objects in them do not.
- Determinism: mgit runs in one thread, and nothing it writes depends on chance. Given the same repository,
  environment and clock it writes the same objects; a commit's dates come from the clock unless `GIT_AUTHOR_DATE` and `GIT_COMMITTER_DATE` are set.
- Safety beside git: refs and the index are updated through lock files and renames, as git does, so a git or mgit
  running at the same time sees the old state or the new one, and a held lock stops the update. checkout and pull
  lock and check the refs they move before they change a file, so a held lock or a ref that moved stops them with
  the working tree, the index and HEAD as they were.
- Nothing half-received is kept: every object a clone or fetch receives is hashed and followed to its links before any
  ref moves; a pack that fails is removed and no ref moves. A refused push sends nothing.
- Stability: the repository format is git's and does not change. The commands and options follow git's where they
  overlap; messages and the check's output may change between releases. The functions in `src/mgit.h` are internal,
  not a library interface.

## Conventions

- Exit status: 0 on success; 1 for a negative answer (`diff --quiet` with changes, `config --get` of an unset name,
  `cat-file -e` of a missing object, `commit` with nothing to commit, a push with a rejected ref, a check that
  failed); 3 when `remote add` names an existing remote, as git's; 128 for an error, most usage errors included,
  printed as `mgit: <message>` on stderr; 129 with the full usage on stderr, for an unknown command or arguments
  the usage does not allow.
- Paths are printed in git's C-style quotes when they hold control, non-ASCII, `"` or `\` bytes (git's
  `core.quotePath`).
- Text from elsewhere (a far side's messages and refusal reasons, ref names, names and lines from fetched objects) is
  printed with C0 control characters shown as `^X`, as git shows them, and C1 controls (U+0080 to U+009F) and bytes
  that are not UTF-8 shown as `\xHH`, so it cannot drive the terminal. Valid UTF-8 is printed as it is.
- Sizes in `check.conf` are bytes; dates in objects are seconds since 1970 with the author's zone, as git keeps them.

## Known limits

Refused:

- Force pushes, deleting remote refs, and moving a tag that already exists on the far side.
- Non-fast-forward pulls and pushes: there is no merge and no rebase.
- SHA-256 repositories.
- Delta chains of more than 10000 deltas (git writes at most 4095) and delta cycles: such an object reads as corrupt.
- Trees nested more than 2048 below the root, git's own limit.
- https with credentials: a url with a user name or password is refused.
- A commit while git is in the middle of a merge, cherry-pick, revert or rebase; an index with unmerged or
  skip-worktree entries (a sparse checkout); a fetch that would move a branch that is checked out, here or in a linked
  worktree.
- Names git refuses in a path: `.git` in any case, and as NTFS reads it (`git~1`, `.git` followed by dots or spaces,
  up to the end, a `:` or a `\`, also after any `\`), and a symlink named `.gitmodules` or `gitmod~1` to `gitmod~4`,
  its regular NTFS short names (in any case, then dots or spaces to the end). Commit skips them with a
  warning, as it skips a directory that holds its own `.git` and no tracked file; checkout and clone refuse a tree
  that holds one, and a tree that names one path as both a file and a folder. As with git on Linux, HFS+'s ignorable characters (`.g\u200cit`) and a symlink named
  `.gitattributes` are taken, though `git fsck --strict` on a receiving side refuses them. The hashed short names
  NTFS gives `.gitmodules` once four names share its first six letters are not refused.

Not implemented: shallow clones, thin packs on fetch, protocol v2, following redirects, automatic gc, submodule
fetch, LFS and attributes (a clone that meets submodules, LFS pointers or `.gitattributes` says so), idx v1,
alternates and promisor clones.

Other limits:

- SHA-1 has no collision detection: the known colliding pairs that git (SHA-1DC) refuses are taken.
- A pack's REF_DELTA chains are rebuilt one level per pass over the whole pack, so a deep chain from a far side costs
  CPU in proportion to its depth times the pack's size: 8000 deltas take 5 s on an x86-64 desktop, where git
  index-pack takes 20 ms.
- As with git, a small pack can state and build a large object: a 16 KB pack of one 16 MiB base and a delta of
  copies builds 512 MiB (peak RSS 531 MiB, as git index-pack's). A stated size the entry's bytes cannot inflate to
  (deflate gives at most 1032 bytes for each byte it reads) or a delta's instructions cannot give is refused as
  corrupt before memory is taken for it.
- A fetched pack not yet checked for connectivity, its idx while it is written, and a file checkout is writing under
  a temporary name are removed on exit, a die, SIGINT, SIGTERM or SIGHUP, not on SIGKILL or power loss.
- Power loss: a command writes each new object under a temporary name with no flush of its own; one syncfs of the
  file system then puts them all on disk, and only then are they renamed into place. A ref, the index or config is
  renamed into place only after a syncfs has put its bytes and every object it may name on disk, a reflog line is
  written only once the names of the objects it names are on disk, and a last syncfs comes before the command returns
  (three for a commit of any size). So a repository reads as it was before the command or as it is after it, and what
  a command did is on disk when it returns. A syncfs also waits for everything else not yet written to that file
  system: other programs' files, and the working tree's when it shares it. Packs and their idx (fetch, gc) are flushed
  file by file. An object held under its temporary name (`objects/xx/tmp_obj_*`) is removed on exit and a die; a
  signal or a power cut can leave one, which git fsck passes over and git prune removes. init makes the repository in
  `.git.mgit-init` and renames it to `.git` once it is whole (a later init takes up one left behind), and finishes a
  `.git` that git does not take for a repository (no HEAD, an empty one, no objects or refs folder), as an init cut
  short leaves.
- https needs a curl that knows `--suppress-connect-headers` (7.54 or later, by curl's manual; tested with 8.23).
- Packs over 2 GiB are untested.
- A diff takes time in proportion to the two files' length times the number of changed lines, with no cost limit as
  git has: two wholly different 50,000-line files of repeating code-like lines take about 4 s on an x86-64 desktop,
  as long as `git diff --minimal`. Lines found in only one file are set aside first, so files with no line in common
  cost next to nothing.

## Testing

    ./test.sh

The suite builds `./mgit` (or tests the binary `MGIT=/path/to/mgit` names), then holds it against git in a temporary
directory: the same changes committed by both tools must give identical object ids, each tool must read what the
other wrote, and `git fsck` must accept what mgit writes. `HOME` and `XDG_CONFIG_HOME` point into the temporary
directory and git's system config is off, so your own git config and `check.conf` are not read. The network
parts run against stand-in `ssh` and `curl` scripts that serve made-up hosts from local repositories and refuse
every other host, so nothing leaves the machine.

A pass ends with `pass N  fail 0` and exit status 0; each failure prints a `FAIL` line, and the exit status is 1.
`MGIT_TEST_ROWS=1` also prints every passing row; `MGIT_PORTABLE=/path` names a `-DMK_SHA_PORTABLE` build for the
portable SHA-1 rows instead of building one. On an x86-64 desktop with git 2.56 it takes about a minute.

It needs, outside the repo: git as `/usr/bin/git`, with `git-upload-pack` and `git-receive-pack`; a C compiler as
`cc`, since some rows build small drivers around `src/`; and the usual GNU tools (coreutils, findutils, awk, sed,
grep, diffutils, tar). One row inflates a 256 MiB blob under a 400 MB address-space limit, and three read claimed
sizes under a 64 MiB one; an AddressSanitizer build cannot start under either.

A larger system test lives in `test/systest/`: a deterministic generator builds a synthetic repository of about 280
commits (thousands of files, odd names, symlinks, binaries to 50 MiB, deltas, tags, merges), pushes it with mgit,
clones it with mgit and git, and compares the clones over several rounds. It runs offline against a local stand-in
remote by default; its README says how to point it at a real one.

What it checks, by part:

- Blob, tree and commit ids: the same files and changes give git's ids, symlinks, modes and odd names included.
- Reading each other: git reads what mgit wrote, and mgit reads git's loose objects (several zlib levels), packed
  refs, packs (OFS_DELTA, REF_DELTA, a clone from a bundle) and index.
- Revisions, branches and ref locks: rev-parse forms, `--short` lengths as git's, a held lock stops an update.
- Corrupt objects and packs are refused, each corrupt copy confirmed by `git fsck`.
- status, diff and commit agree with `git add -A`, ignore rules included; `commit -- PATH` leaves the rest as in HEAD.
- Diffs are minimal against an LCS computed in awk and apply with `git apply` both ways; where only one minimal
  patch exists they are git's patch byte for byte, and `--name-only`, `--stat` and `log --stat` are git's byte for
  byte (`git diff --minimal`'s for generated code edits), between revisions too.
- log over every parent, `--first-parent`, `-<n>`, `--since`, `--until`, `--format`, `--stat` and paths, against git's.
- checkout: switching and detaching, carrying unrelated local changes over, refusing to overwrite a local change or
  an untracked file or to write through a symlinked directory, and the notices clone also gives. Hostile trees, each
  checked out twice in a row: a symlink to a folder outside followed by a file under its name, a chain of relative
  symlinks leading out, a folder turned symlink and back, a tree naming a symlink and a file under it, a symlinked
  `.gitmodules`, entries named `..` and `../z`, names with backslashes; nothing lands outside the work tree.
- Identities as git writes them: crud trimmed, delimiters dropped, empty and missing values, `$EMAIL`.
- Deflate: objects are Huffman-coded and git reads every one back; inflate refuses bad streams.
- gc: one pack and idx v2 that `git verify-pack`, `index-pack`, `fsck` and `clone` accept.
- Tags and remotes: the objects git tag writes, the config git writes and reads.
- push: to local paths and over ssh to git-receive-pack, fast-forward only, with deltas and thin packs, side-band
  messages from hooks, and the check before ssh starts.
- The pre-push check: a clean repository passes, each rule fails on one planted hit, binary files and files over
  max-size get only the size and path rules, host names are matched as words, LFS pointers and submodules warn.
- clone from a path, over ssh and over https, each against git clone of the same repository; fetch, negotiation and
  pull against git's.
- Refusals: SHA-256 repositories, credentials, other schemes, servers that are not smart HTTP, an occupied
  directory, and packs wrong in each way a far side could send them, none of which may leave a clone or move a ref.
- Hostile input: bad symrefs and ref names from a far side, crafted objects, delta sizes and copy lengths at their
  limits, entries and deltas stating 4 GiB that their bytes cannot give (refused within 64 MiB), delta cycles, chains
  and trees past the depth limits, and terminal escapes in what is printed (C0 and C1 controls, bytes that are not
  UTF-8).
- The portable SHA-1 rounds give git's ids too.
- Commands cut short: held locks, writes that fail and SIGTERM at each step of a fetch, a checkout and gc leave nothing
  half-done; a ref the far side's report leaves out, or its ssh failing, fails the push; symlinks under `refs/` are
  passed over.

## References

git's own documentation describes the formats and protocols mgit follows: gitrepository-layout(5),
gitformat-pack(5) (packs, idx v2 and the delta encoding), gitformat-index(5), gitprotocol-common(5) (pkt-lines),
gitprotocol-pack(5), gitprotocol-capabilities(5), gitprotocol-http(5), gitignore(5), git-check-ref-format(1) and
git-config(1) (the config file syntax).

- NIST, 2015, FIPS 180-4, "Secure Hash Standard".
- Gulley, Gopal, Yap, Feghali, Guilford and Wolrich, 2013, "Intel SHA Extensions: New Instructions Supporting the
  Secure Hash Algorithm on Intel Architecture Processors".
- Stevens and Shumow, 2017, "Speeding up Detection of SHA-1 Collision Attacks Using Unavoidable Attack Conditions"
  (SHA-1DC, which git uses and mgit does not).
- Deutsch, 1996, RFC 1951, "DEFLATE Compressed Data Format Specification version 1.3"; Deutsch and Gailly, 1996,
  RFC 1950, "ZLIB Compressed Data Format Specification version 3.3".
- Ziv and Lempel, 1977, "A Universal Algorithm for Sequential Data Compression"; Huffman, 1952, "A Method for the
  Construction of Minimum-Redundancy Codes".
- Myers, 1986, "An O(ND) Difference Algorithm and Its Variations" (its linear-space refinement).
- Noll, Vo, Eastlake and Hansen, 2026, RFC 9923, "The FNV Non-Cryptographic Hash Algorithm" (FNV-1a, by Fowler,
  Noll and Vo, 1991).
- Kounavis and Berry, 2005, "A Systematic Approach to Building High Performance Software-Based CRC Generators".
- Yergeau, 2003, RFC 3629, "UTF-8, a transformation format of ISO 10646"; Ecma International, 1991, ECMA-48 5th
  edition, "Control Functions for Coded Character Sets" (the C0 and C1 control sets).

## Changes in 6.2.3

Since 6.2.1, the last published version:

- SHA-1, zlib and CRC-32 come from mathkit's headers (see Building); mgit's own copies are gone.
- Power loss leaves a repository as it was before a command or as it is after it, and a command's work is on disk
  when it returns (see Known limits); an init cut short is finished by the next one.
- Text from elsewhere also shows C1 controls and bytes that are not UTF-8 as `\xHH`, ref names in push, fetch and
  pull reports included.
- A pack entry or delta stating a size its bytes or instructions cannot give is refused before memory is taken for
  it.
- checkout and clone refuse a tree that names one path as both a file and a folder, before writing anything.
- `test.sh` has rows for hostile trees at checkout, claimed sizes and C1 controls, and finds mathkit through
  `MATHKIT` or beside the folder.

## Licence

mgit is released under the Mozilla Public License 2.0; the full text is in `LICENSE`. You may use it in any project,
open or closed; changes to mgit's own files that you distribute must be published under the same licence.
