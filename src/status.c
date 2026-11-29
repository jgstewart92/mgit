#define _DEFAULT_SOURCE
#include "mgit.h"

#include <ctype.h>
#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>

static void status_header(const struct repo_state *s)
{
	char hex[41];

	if (s->head_ref && !strncmp(s->head_ref, "refs/heads/", 11)) {
		printf("On branch %s%s\n", s->head_ref + 11, s->have_head ? "" : " (no commits yet)");
	} else if (s->head_ref) {
		printf("On %s\n", s->head_ref);
	} else {
		id_to_hex(s->head, hex);
		printf("HEAD detached at %.7s\n", hex);
	}
}

/* Changes since HEAD in git diff --name-status form (A, D, M, T for file/symlink swaps), as git add -A would stage them. */
int cmd_status(int argc, char **argv)
{
	struct repo_state s;
	struct files w = { 0 };
	struct pair *ch;
	size_t n, i;
	buf out = { 0 };

	(void)argv;
	if (argc != 1)
		die("usage: mgit status");
	repo_find();
	state_load(&s);
	worktree_scan(&s, 0, NULL, &w);
	status_header(&s);
	n = files_diff(&s.head_files, &w, &ch);
	for (i = 0; i < n; i++) {
		const struct file *a = ch[i].a, *b = ch[i].b;

		buf_addc(&out, !a ? 'A' : !b ? 'D' : (a->mode ^ b->mode) & 0170000 ? 'T' : 'M');
		buf_addc(&out, '\t');
		buf_quote(&out, "", a ? a->path : b->path);
		buf_addc(&out, '\n');
	}
	if (!n)
		buf_adds(&out, "nothing to commit, working tree clean\n");
	fwrite(out.p, 1, out.len, stdout);
	buf_free(&out);
	free(ch);
	return 0;
}

