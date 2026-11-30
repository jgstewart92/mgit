# mgit system test

A test of mgit against git at the scale of a real repository, beside the unit-level `test.sh` at the top of this
tree. `synth.c` generates a synthetic repository of about 260 MB and 280 commits; `run.sh` commits it with mgit,
pushes it with `mgit push`, clones it back with mgit and with git, and compares every clone with the repository the
commits were made in. Rounds after the first push add commits on top and fetch and pull them into the previous
round's clones as well. Nothing in the repository is a program: every file is generated test data, made from one
fixed seed, and every commit and tag date is synthetic (one minute apart from 2026-01-01 00:00 UTC), so the same
build gives the same bytes and the same commit ids on every run.

## Running it

    cd test/systest
    ./run.sh all

`all` builds `synth` and `mgit` (from this tree's `src/`) into the work directory, then runs `build`, `push`,
`delta`, `rename`, `tag`, `edit`, `refuse` and `negctl` in turn; each can also be run alone, in that order. With no
settings the remote is local: a bare repository in the work directory, reached through a stand-in `ssh` that runs
the command on this machine and refuses every other host, so nothing leaves the machine.

Settings, from the environment:

| variable | meaning |
| --- | --- |
| `SYSTEST_DIR` | where everything is written; `systest-work` in the current directory by default. `all` needs about 3 GB. |
| `SYSTEST_REMOTE` | `local` (the default), or the ssh url (`host:path` or `user@host:path`) of an empty repository that accepts the branch `main` and `vX.Y.Z` tags |
| `SYSTEST_REMOTE_HTTPS` | the same repository over https, for an mgit and a git clone over https in each round (optional) |
| `MGIT`, `SYNTH` | binaries to use instead of building them |
| `GIT_AUTHOR_NAME`, `GIT_AUTHOR_EMAIL`, `GIT_COMMITTER_NAME`, `GIT_COMMITTER_EMAIL` | who makes every commit and tag; a fixed synthetic identity at `example.com` by default |

A round against a real remote:

    SYSTEST_REMOTE=git@example.com:you/mgit-systest.git \
    SYSTEST_REMOTE_HTTPS=https://example.com/you/mgit-systest.git ./run.sh all

Every push goes through mgit's pre-push check with this tree's `check.conf`, not your own, so the identity must
pass its rules: an address at `example.com` or a GitHub `noreply` address. `ssh` is the one on your `PATH` when
`run.sh` starts, so host aliases and keys in your ssh config work as they do for git; your global and the system
git config are not read.

Results: each step writes its outputs and a `verify.txt` (one `ok` or `FAIL` line per check) to
`rounds/NN-NAME/`, one line per step to `results.tsv` (objects, bytes sent and received over ssh, seconds), and a log
to `logs/run.log`. A step exits 0 when every check passed and 1 otherwise. On an x86-64 desktop with a local remote,
`all` takes about five minutes: `build` about two, each round under one.

It needs bash, git with `git-upload-pack` and `git-receive-pack`, a C23 compiler as `cc`, and the GNU tools
(coreutils, findutils, grep, sed, awk); curl for the https clones.

## How each round is checked

A round adds commits with mgit and pushes them with `mgit push`, after `mgit push --dry-run`, which must send
nothing but a flush packet and leave the remote's refs as they were. Then fresh clones are made with mgit and with
git (over ssh, and over https when it is set) and each is compared with the repository the commits were made in:

- every file, empty directory and symlink: type, mode, size, and sha256 or link target;
- commit and tag ids, the log of every ref (`git log --all`), `mgit log` and `mgit log --first-parent` against
  git's, `mgit tag` against `git tag`, and the clone's refs against `git ls-remote`;
- `git fsck --strict`, and a clean `git status` and `mgit status`; with a local remote, `git fsck --strict` of the
  remote too.

The previous round's clones then `mgit fetch` and `mgit pull` the new commits and must match the fresh clones.
`run.sh verify` runs the comparisons again on the last round's clones as they are.

## What each part tests

| directory or commits | what it tests | how it is checked |
| --- | --- | --- |
| `start/`, commit 1 | a root commit (no parent) on `main` | ids and log |
| `many/`, commit 2 | 3013 files: 3000 small ones in 30 directories, 24 levels of directories, file names of 200 to 255 bytes (ASCII, 2-byte and 3-byte UTF-8), a 255-byte directory name holding a 255-byte file name, a path of about 3800 bytes | the file list and every file's sha256 |
| `names/`, commit 3 | 49 file names: leading, trailing and inner spaces, a tab, one name in both NFC and NFD, Latin, CJK, Hangul, Greek, Cyrillic, Hebrew, emoji and a zero-width space, bytes that are not UTF-8, names starting with `-`, `--` and dots, names that differ only in case (`Case.txt`, `case.txt`, `CASE.txt`; `Dir/` and `dir/`), quotes, a backslash and other shell and URL metacharacters | the exact name bytes in every clone |
| `empty/`, commits 4-6 | empty files, directories kept by an empty `.keep`, a file that becomes a directory and then a file again, a directory that becomes an empty file and then a directory again | types and sizes; no stray or missing directory after each step |
| `links/`, commits 7-9 | symlinks: relative, upward, absolute (to `/etc/hostname`), dangling, to a directory, to another link; a link retargeted; a file and a directory each replaced by a link, then both back; the executable bit set, cleared and set again | link targets and modes (100644, 100755, 120000) |
| `binary/`, commit 10 | incompressible data from 0 B to 20 MiB, on and beside the 4 KiB and 1 MiB boundaries; highly compressible data: zeros (1 MiB and 20 MiB), one 4 KiB block repeated to 20 MiB, one line of text repeated to 4 MiB | every file's sha256; pack sizes |
| `delta/`, commits 11-61 | one 1 MiB text file with lines edited, inserted and removed at each step, so packs and fetches can carry deltas | the file at every step; objects and bytes sent by each fetch |
| `history/`, commits 62-271 | a long history: a file added at each step, amended three steps later, every tenth one moved to `history/renamed/` five steps later, every fifteenth one deleted seven steps later | the log of every ref |
| tags | lightweight `v9001.1.1` to `v9001.1.4` (history steps 50, 100, 150, 200) and annotated `v9001.2.1` to `v9001.2.5` (steps 25, 75, 125, 175 and 210, the last with a second paragraph) | tag ids, peeled ids and messages; `mgit tag` against `git tag` |
| `merge/`, commits 272-276 (made with git) | three side commits, a two-parent merge and a three-parent (octopus) merge, the same content at two paths; mgit brings them in as a fast-forward | `git log --all` with parents; mgit's first-parent log |
| `notice/` and `.gitmodules`, commit 277 (made with git) | entries mgit stores but does not act on: a submodule entry (a gitlink whose URL, https://example.invalid/sub.git, does not resolve), an LFS pointer whose object was never uploaded, and `.gitattributes` filters | `mgit clone` prints a notice for each; the submodule stays an empty directory and the pointer stays as stored |
| `big50/`, commit 278 | one incompressible file just over 50 MiB, the size at which GitHub starts to warn | the pre-push check warns and the push goes on |
| `README.md`, commit 279 | this file | |

The rounds after the first push:

| round | what it adds | what it tests |
| --- | --- | --- |
| `delta` | ten more steps of the 1 MiB text | a push and a fetch that carry deltas |
| `rename` | 1000 files moved to another directory in one commit | a push of new trees and no new blobs |
| `tag` | the `empty/` step that turns files into directories, and two new tags, one annotated | new tags on a later commit |
| `edit` | ten commits that each change one line of the 1 MiB text | a push with deltas against a blob the remote already has |

## Refusals and negative controls

`run.sh refuse` tries, in a throwaway clone (`refuse/`), pushes the pre-push check must refuse: a file over 100 MiB,
CR LF line endings, a string shaped like an access key, an email address, a branch other than `main`, a tag not
shaped `vX.Y.Z`, and a non-fast-forward. Each must exit non-zero and say why, send at most a flush packet, and leave
the remote's refs (`git ls-remote`) as they were. The planted texts are put together by `synth plant` at run time, so
this directory itself passes the check.

`run.sh negctl` shows that each comparison the rounds rely on can fail: on a copy of the last round's mgit clone it
clears an executable bit, appends a byte, adds an empty directory, retargets a symlink, adds a tag, compares a log
from another revision, drops a commit from a log, and plants a corrupt object, and each comparison must catch its
break. The copy must match its round before the first break and again after the last is undone.

## The generator

    cc -std=c23 -O2 -ffp-contract=off -Wall -Wextra -o synth synth.c

| command | what it does |
| --- | --- |
| `synth tree SCENARIO STEP DIR` | writes the state of SCENARIO at STEP into DIR, which must not exist |
| `synth steps SCENARIO` | prints how many steps SCENARIO has |
| `synth plant KIND DIR` | writes one refusal case into DIR: `big`, `crlf`, `secret` or `email` |
| `synth raw FILE SIZE NAME` | writes SIZE bytes straight from the generator's stream NAME |
| `synth manifest DIR` | prints every file, symlink and empty directory under DIR (not `.git`), sorted by path bytes: type, mode, size, sha256 or link target, path (bytes below 0x20, 0x7f and `%` written as `%XX`) |
| `synth relay LOG LABEL` | copies stdin to stdout and appends `LABEL BYTES` to LOG at the end |

The random data is check-safe: a printable ASCII byte that follows a printable ASCII byte gets its top bit set, and
LF after CR becomes 0x8a, so no two printable bytes touch and no CR LF appears. Every rule of the pre-push check
needs at least two printable bytes in a row, so the data cannot trip one by chance, and at about 7.8 bits a byte
deflate cannot shrink it.

The stream for each file starts from the seed combined with the 64-bit FNV-1a hash of the file's name (Fowler, Noll
and Vo, 1991), and is drawn with splitmix64 (Steele, Lea and Flood, 2014, "Fast splittable pseudorandom number
generators"). The manifest's sha256 follows FIPS 180-4 (NIST, 2015, "Secure Hash Standard").
