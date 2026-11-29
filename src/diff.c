#define _DEFAULT_SOURCE
#include "mgit.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

/*
 * mgit diff: HEAD to the working tree, or one tree to another, as a patch, names, a diffstat or an exit status.
 *
 * The line diff is Myers' O(ND) algorithm in its linear-space refinement (E. W. Myers, 1986, "An O(ND) Difference
 * Algorithm and Its Variations"), so every patch is a minimal edit script: its number of - and + lines is the least any
 * patch can have. Where several minimal scripts exist, each run of removed or added lines is then moved as far down
 * the file as it can go (see slide_down), the position git also prefers when nothing else decides; git's own
 * heuristics (its indent heuristic, and the cost limits that make some of its patches longer than minimal) are not
 * reproduced, so a patch can group lines differently from git's while counting the same or fewer.
 *
 * Everything else follows git's documented and observable output: the headers, three lines of context, hunks
 * joined when their contexts meet, git's default function name after each hunk header, "\ No newline at end of
 * file", git's binary rule (a NUL in the first 8000 bytes) and its diffstat layout. One thread; nothing is cached
 * between calls.
 */

enum { CONTEXT = 3, FUNCNAME_MAX = 80, BINARY_PEEK = 8000 };

/* A side's content cut into lines; line i is p[start[i]] up to p[start[i + 1]], its newline included if it has one. */
struct text {
	const unsigned char *p;
	size_t len, n;
	size_t *start;
};

static void text_split(struct text *t, const unsigned char *p, size_t len)
{
	size_t i, n = 0, cap = 64;

	t->p = p;
	t->len = len;
	t->start = xmalloc(cap * sizeof *t->start);
	t->start[0] = 0;
	for (i = 0; i < len;) {
		const unsigned char *nl = memchr(p + i, '\n', len - i);

		i = nl ? (size_t)(nl - p) + 1 : len;
		if (n + 2 > cap) {
			cap *= 2;
			t->start = xrealloc(t->start, cap * sizeof *t->start);
		}
		t->start[++n] = i;
	}
	t->n = n;
}

static size_t line_len(const struct text *t, size_t i)
{
	return t->start[i + 1] - t->start[i];
}

static const unsigned char *line_at(const struct text *t, size_t i)
{
	return t->p + t->start[i];
}

/*
 * Lines are compared by class: equal bytes, equal class. A class records how often it occurs on each side, which
 * lets lines found on one side only be set aside before the search (they can never be on a common subsequence).
 */
struct classes {
	uint32_t *slot;		/* open addressing over class numbers + 1; 0 is empty */
	size_t mask;
	struct cls {
		uint64_t hash;
		const unsigned char *p;
		size_t len, count[2];
	} *v;
	size_t n;
};

/*
 * FNV-1a, 64 bits (Fowler, Noll and Vo, 1991; Noll, Vo, Eastlake and Hansen, 2026, RFC 9923, "The FNV
 * Non-Cryptographic Hash Algorithm"): one pass, and spread enough for a table that compares the bytes on a hit.
 */
static uint64_t line_hash(const unsigned char *p, size_t n)
{
	uint64_t h = 14695981039346656037ull;

	while (n--) {
		h ^= *p++;
		h *= 1099511628211ull;
	}
	return h;
}

static uint32_t class_of(struct classes *c, const unsigned char *p, size_t len, int side)
{
	uint64_t h = line_hash(p, len);
	size_t i = (size_t)h & c->mask;

	for (; c->slot[i]; i = (i + 1) & c->mask) {
		struct cls *e = &c->v[c->slot[i] - 1];

		if (e->hash == h && e->len == len && !memcmp(e->p, p, len)) {
			e->count[side]++;
			return c->slot[i] - 1;
		}
	}
	c->v[c->n] = (struct cls){ h, p, len, { 0, 0 } };
	c->v[c->n].count[side] = 1;
	c->slot[i] = (uint32_t)++c->n;
	return (uint32_t)(c->n - 1);
}

/*
 * The search state for one diff: the two reduced sequences, which of their elements are on the common subsequence,
 * and the forward and reverse vectors of furthest-reaching paths, indexed by diagonal k = x - y, k from -M to N.
 */
struct lcs {
	const uint32_t *a, *b;
	unsigned char *on_a, *on_b;
	long *vf, *vb;
};

/*
 * The middle snake of a[alo, ahi) against b[blo, bhi), Myers' procedure: furthest-reaching D-paths are extended from
 * both corners at once until a forward and a reverse path overlap on one diagonal; the snake at the overlap lies on
 * a shortest edit path and splits it into two halves of about D/2 edits each. The callers have stripped any common
 * prefix and suffix, so both sides are non-empty and D is at least 2, and each half is a smaller problem.
 *
 * The paths are kept inside the edit graph: a move that would leave it (down from the last row, right from the last
 * column) is pulled back along its new diagonal to the graph's edge, a point the same number of edits still reaches.
 * So only the diagonals from -min(D, M) to min(D, N) are visited at step D, and the snake returned always lies in
 * the graph, as its start (*sx, *sy) and end (*ex, *ey) in the callers' coordinates.
 */
static void middle_snake(struct lcs *s, long alo, long ahi, long blo, long bhi, long *sx, long *sy, long *ex, long *ey)
{
	const uint32_t *a = s->a + alo, *b = s->b + blo;
	long n = ahi - alo, m = bhi - blo, delta = n - m, odd = delta & 1, d, k;
	long *vf = s->vf, *vb = s->vb;

	for (d = 0;; d++) {
		long lo = d > m ? -m : -d, hi = d > n ? n : d;
		long plo = d - 1 > m ? -m : -(d - 1), phi = d - 1 > n ? n : d - 1;

		if ((lo + d) & 1)
			lo++;
		if ((hi + d) & 1)
			hi--;
		for (k = lo; k <= hi; k += 2) {
			long x, y, x0;

			if (d == 0) {
				x = 0;
			} else {
				int down = k < d && k < n, right = k > -d && k > -m;

				x = down ? vf[k + 1] : -1;
				if (right && vf[k - 1] + 1 > x)
					x = vf[k - 1] + 1;
				if (x > n)
					x = n;
				if (x > m + k)
					x = m + k;
			}
			x0 = x;
			y = x - k;
			while (x < n && y < m && a[x] == b[y])
				x++, y++;
			vf[k] = x;
			if (odd && d > 0 && delta - k >= plo && delta - k <= phi && x + vb[delta - k] >= n) {
				*sx = alo + x0;
				*sy = blo + x0 - k;
				*ex = alo + x;
				*ey = blo + y;
				return;
			}
		}
		for (k = lo; k <= hi; k += 2) {
			long x, y, x0;

			if (d == 0) {
				x = 0;
			} else {
				int down = k < d && k < n, right = k > -d && k > -m;

				x = down ? vb[k + 1] : -1;
				if (right && vb[k - 1] + 1 > x)
					x = vb[k - 1] + 1;
				if (x > n)
					x = n;
				if (x > m + k)
					x = m + k;
			}
			x0 = x;
			y = x - k;
			while (x < n && y < m && a[n - 1 - x] == b[m - 1 - y])
				x++, y++;
			vb[k] = x;
			if (!odd && delta - k >= lo && delta - k <= hi && x + vf[delta - k] >= n) {
				*sx = alo + n - x;
				*sy = blo + m - y;
				*ex = alo + n - x0;
				*ey = blo + m - (x0 - k);
				return;
			}
		}
	}
}

/*
 * Marks a longest common subsequence of a[alo, ahi) and b[blo, bhi). A common prefix or suffix is always on some
 * longest one, so it is taken first; what is left is split at its middle snake. The left half recurses and the right
 * half loops, so the depth is about log2 of the edit distance.
 */
static void lcs_mark(struct lcs *s, long alo, long ahi, long blo, long bhi)
{
	for (;;) {
		long sx, sy, ex, ey;

		while (alo < ahi && blo < bhi && s->a[alo] == s->b[blo]) {
			s->on_a[alo++] = 1;
			s->on_b[blo++] = 1;
		}
		while (alo < ahi && blo < bhi && s->a[ahi - 1] == s->b[bhi - 1]) {
			s->on_a[--ahi] = 1;
			s->on_b[--bhi] = 1;
		}
		if (alo == ahi || blo == bhi)
			return;
		middle_snake(s, alo, ahi, blo, bhi, &sx, &sy, &ex, &ey);
		memset(s->on_a + sx, 1, (size_t)(ex - sx));
		memset(s->on_b + sy, 1, (size_t)(ey - sy));
		lcs_mark(s, alo, sx, blo, sy);
		alo = ex;
		blo = ey;
	}
}

/*
 * Moves each run of changed lines as far down as it goes without changing the edit's size: while the line after the
 * run equals the run's first line, that line joins the run and the first line becomes unchanged (it takes over the
 * other line's match). A run that meets the next one merges with it. Each side is done on its own; the matched lines
 * stay matched in order and with equal content, so the script stays valid and minimal.
 */
static void slide_down(unsigned char *ch, const uint32_t *cls, size_t n)
{
	size_t i = 0;

	while (i < n) {
		size_t s, e;

		if (!ch[i]) {
			i++;
			continue;
		}
		for (s = i, e = i; e < n && ch[e]; e++)
			;
		while (e < n && cls[s] == cls[e]) {
			ch[s++] = 0;
			ch[e++] = 1;
			while (e < n && ch[e])
				e++;
		}
		i = e;
	}
}

/*
 * The edit script of a against b: on return ca[i] is 1 for each line of a not kept (shown as -) and cb[j] for each
 * line of b not kept (shown as +). Minimal, then normalised by slide_down. The caller owns ca and cb (a->n and b->n
 * bytes).
 */
static void diff_lines(const struct text *a, const struct text *b, unsigned char *ca, unsigned char *cb)
{
	struct classes c = { 0 };
	struct lcs s;
	uint32_t *cls_a, *cls_b, *ra, *rb;
	size_t *map_a, *map_b, i, na = 0, nb = 0, cap = 16;

	memset(ca, 1, a->n);
	memset(cb, 1, b->n);
	if (a->n + b->n > UINT32_MAX - 1)
		die("too many lines to diff");
	while (cap < 2 * (a->n + b->n))
		cap *= 2;
	c.slot = calloc(cap, sizeof *c.slot);
	if (!c.slot)
		die("out of memory");
	c.mask = cap - 1;
	c.v = xmalloc((a->n + b->n + 1) * sizeof *c.v);
	cls_a = xmalloc((a->n + 1) * sizeof *cls_a);
	cls_b = xmalloc((b->n + 1) * sizeof *cls_b);
	for (i = 0; i < a->n; i++)
		cls_a[i] = class_of(&c, line_at(a, i), line_len(a, i), 0);
	for (i = 0; i < b->n; i++)
		cls_b[i] = class_of(&c, line_at(b, i), line_len(b, i), 1);

	ra = xmalloc((a->n + 1) * sizeof *ra);
	rb = xmalloc((b->n + 1) * sizeof *rb);
	map_a = xmalloc((a->n + 1) * sizeof *map_a);
	map_b = xmalloc((b->n + 1) * sizeof *map_b);
	for (i = 0; i < a->n; i++)
		if (c.v[cls_a[i]].count[1]) {
			map_a[na] = i;
			ra[na++] = cls_a[i];
		}
	for (i = 0; i < b->n; i++)
		if (c.v[cls_b[i]].count[0]) {
			map_b[nb] = i;
			rb[nb++] = cls_b[i];
		}

	s.a = ra;
	s.b = rb;
	s.on_a = calloc(na + 1, 1);
	s.on_b = calloc(nb + 1, 1);
	s.vf = xmalloc((na + nb + 1) * sizeof *s.vf);
	s.vb = xmalloc((na + nb + 1) * sizeof *s.vb);
	if (!s.on_a || !s.on_b)
		die("out of memory");
	s.vf += nb;
	s.vb += nb;
	lcs_mark(&s, 0, (long)na, 0, (long)nb);
	for (i = 0; i < na; i++)
		if (s.on_a[i])
			ca[map_a[i]] = 0;
	for (i = 0; i < nb; i++)
		if (s.on_b[i])
			cb[map_b[i]] = 0;
	slide_down(ca, cls_a, a->n);
	slide_down(cb, cls_b, b->n);

	free(s.vf - nb);
	free(s.vb - nb);
	free(s.on_a);
	free(s.on_b);
	free(map_a);
	free(map_b);
	free(ra);
	free(rb);
	free(cls_a);
	free(cls_b);
	free(c.v);
	free(c.slot);
}

/* One side of a pair: its blob (from the object store, or from the working tree), or nothing. */
struct side {
	const struct file *f;
	buf data;
	int binary;
};

static void side_load(struct side *sd, const struct file *f, int from_worktree)
{
	char hex[41];
	int type;

	memset(sd, 0, sizeof *sd);
	sd->f = f;
	if (!f)
		return;
	if ((f->mode & 0170000) == 0160000) {
		/* a submodule entry: git shows the commit it records as one line */
		id_to_hex(f->id, hex);
		buf_printf(&sd->data, "Subproject commit %s\n", hex);
		return;
	}
	if (from_worktree) {
		char *full = path_join(work_tree, f->path);
		int r;

		if ((f->mode & 0170000) == 0120000) {
			r = read_link(full, &sd->data);
		} else {
			int fd = open(full, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);

			r = fd < 0 ? -1 : read_fd(fd, &sd->data);
			if (fd >= 0)
				close(fd);
		}
		if (r)
			die("cannot read %s: %s", full, strerror(errno));
		free(full);
	} else {
		object_read_or_die(f->id, &type, &sd->data);
		if (type != OBJ_BLOB) {
			id_to_hex(f->id, hex);
			die("%s at %s is a %s, not a blob", hex, f->path, type_name(type));
		}
	}
	sd->binary = sd->data.len && memchr(sd->data.p, 0, sd->data.len < BINARY_PEEK ? sd->data.len : BINARY_PEEK);
}

static void side_free(struct side *sd)
{
	buf_free(&sd->data);
}

/* git's default hunk-header function name: a line starting with a letter, '_' or '$'. */
static int funcname_line(const unsigned char *p, size_t len)
{
	return len && ((*p >= 'a' && *p <= 'z') || (*p >= 'A' && *p <= 'Z') || *p == '_' || *p == '$');
}

/*
 * The nearest function line of a above line `before`, for hunks taken in order: lines already looked at are not
 * looked at again, so all the hunks of one file cost one pass. -1 for none.
 */
struct funcname {
	size_t scanned;
	long found;
};

static long funcname_find(struct funcname *fn, const struct text *a, size_t before)
{
	for (; fn->scanned < before; fn->scanned++)
		if (funcname_line(line_at(a, fn->scanned), line_len(a, fn->scanned)))
			fn->found = (long)fn->scanned;
	return fn->found;
}

static void put_line(buf *out, int c, const struct text *t, size_t i)
{
	size_t n = line_len(t, i);
	const unsigned char *p = line_at(t, i);

	buf_addc(out, c);
	buf_add(out, p, n);
	if (!n || p[n - 1] != '\n')
		buf_adds(out, "\n\\ No newline at end of file\n");
}

static void put_range(buf *out, size_t first, size_t count)
{
	if (count == 1)
		buf_printf(out, "%zu", first + 1);
	else
		buf_printf(out, "%zu,%zu", count ? first + 1 : first, count);
}

/* A run of changes: lines a0..a1 of a removed and b0..b1 of b added in their place (either may be empty). */
struct region {
	size_t a0, a1, b0, b1;
};

/*
 * The hunks of a's change to b, with CONTEXT lines around each change; two changes at most 2 * CONTEXT unchanged
 * lines apart share a hunk, as in git. Within a run of changes the removed lines come before the added ones.
 */
static void put_hunks(buf *out, const struct text *a, const struct text *b, const unsigned char *ca,
		      const unsigned char *cb)
{
	struct region *r = NULL;
	struct funcname fn = { 0, -1 };
	size_t nr = 0, cap = 0, i = 0, j = 0, h, k;

	while (i < a->n || j < b->n) {
		if (i < a->n && j < b->n && !ca[i] && !cb[j]) {
			i++, j++;
			continue;
		}
		if (nr == cap) {
			cap = cap ? 2 * cap : 16;
			r = xrealloc(r, cap * sizeof *r);
		}
		r[nr].a0 = i;
		r[nr].b0 = j;
		while (i < a->n && ca[i])
			i++;
		while (j < b->n && cb[j])
			j++;
		r[nr].a1 = i;
		r[nr].b1 = j;
		nr++;
	}
	for (h = 0; h < nr; h = k) {
		size_t pre, post, oa, ob, ea, eb, x;
		long f;

		for (k = h + 1; k < nr && r[k].a0 - r[k - 1].a1 <= 2 * CONTEXT; k++)
			;
		pre = r[h].a0 < CONTEXT ? r[h].a0 : CONTEXT;
		post = a->n - r[k - 1].a1 < CONTEXT ? a->n - r[k - 1].a1 : CONTEXT;
		oa = r[h].a0 - pre;
		ob = r[h].b0 - pre;
		ea = r[k - 1].a1 + post;
		eb = r[k - 1].b1 + post;
		buf_adds(out, "@@ -");
		put_range(out, oa, ea - oa);
		buf_adds(out, " +");
		put_range(out, ob, eb - ob);
		buf_adds(out, " @@");
		if ((f = funcname_find(&fn, a, oa)) >= 0) {
			const unsigned char *p = line_at(a, (size_t)f);
			size_t n = line_len(a, (size_t)f);

			if (n > FUNCNAME_MAX)
				n = FUNCNAME_MAX;
			while (n && (p[n - 1] == ' ' || p[n - 1] == '\t' || p[n - 1] == '\r' || p[n - 1] == '\n'))
				n--;
			buf_addc(out, ' ');
			buf_add(out, p, n);
		}
		buf_addc(out, '\n');
		for (x = oa; x < r[h].a0; x++)
			put_line(out, ' ', a, x);
		for (; h < k; h++) {
			for (x = r[h].a0; x < r[h].a1; x++)
				put_line(out, '-', a, x);
			for (x = r[h].b0; x < r[h].b1; x++)
				put_line(out, '+', b, x);
			for (x = r[h].a1; x < (h + 1 < k ? r[h + 1].a0 : ea); x++)
				put_line(out, ' ', a, x);
		}
	}
	free(r);
}

/* The +/- counts of a's change to b. */
static void count_lines(const buf *a, const buf *b, size_t *add, size_t *del)
{
	struct text ta, tb;
	unsigned char *ca, *cb;
	size_t i;

	text_split(&ta, a->p, a->len);
	text_split(&tb, b->p, b->len);
	ca = xmalloc(ta.n + 1);
	cb = xmalloc(tb.n + 1);
	diff_lines(&ta, &tb, ca, cb);
	*add = *del = 0;
	for (i = 0; i < ta.n; i++)
		*del += ca[i];
	for (i = 0; i < tb.n; i++)
		*add += cb[i];
	free(ca);
	free(cb);
	free(ta.start);
	free(tb.start);
}

static void put_abbrev(buf *out, const unsigned char *id)
{
	static const unsigned char zero[20];
	char hex[41];

	id_to_hex(id ? id : zero, hex);
	buf_add(out, hex, (size_t)abbrev_len(id ? id : zero, -1));
}

/*
 * One file's patch, in git's form. a or b is NULL for a file added or removed; a type change (a file turned symlink,
 * say) is shown by the caller as a removal and then an addition, as git shows it.
 */
static void put_patch(buf *out, const struct side *a, const struct side *b)
{
	const char *path = a->f ? a->f->path : b->f->path;
	int space = strchr(path, ' ') != NULL;

	buf_adds(out, "diff --git ");
	buf_quote(out, "a/", path);
	buf_addc(out, ' ');
	buf_quote(out, "b/", path);
	buf_addc(out, '\n');
	if (!a->f) {
		buf_printf(out, "new file mode %06o\nindex ", b->f->mode);
		put_abbrev(out, NULL);
		buf_adds(out, "..");
		put_abbrev(out, b->f->id);
		buf_addc(out, '\n');
	} else if (!b->f) {
		buf_printf(out, "deleted file mode %06o\nindex ", a->f->mode);
		put_abbrev(out, a->f->id);
		buf_adds(out, "..");
		put_abbrev(out, NULL);
		buf_addc(out, '\n');
	} else {
		if (a->f->mode != b->f->mode)
			buf_printf(out, "old mode %06o\nnew mode %06o\n", a->f->mode, b->f->mode);
		if (!memcmp(a->f->id, b->f->id, 20))
			return;
		buf_adds(out, "index ");
		put_abbrev(out, a->f->id);
		buf_adds(out, "..");
		put_abbrev(out, b->f->id);
		if (a->f->mode == b->f->mode)
			buf_printf(out, " %06o", a->f->mode);
		buf_addc(out, '\n');
	}
	if (a->binary || b->binary) {
		buf_adds(out, "Binary files ");
		if (a->f)
			buf_quote(out, "a/", path);
		else
			buf_adds(out, "/dev/null");
		buf_adds(out, " and ");
		if (b->f)
			buf_quote(out, "b/", path);
		else
			buf_adds(out, "/dev/null");
		buf_adds(out, " differ\n");
		return;
	}
	if (!a->data.len && !b->data.len)
		return;
	buf_adds(out, "--- ");
	if (a->f) {
		buf_quote(out, "a/", path);
		if (space)
			buf_addc(out, '\t');
	} else {
		buf_adds(out, "/dev/null");
	}
	buf_adds(out, "\n+++ ");
	if (b->f) {
		buf_quote(out, "b/", path);
		if (space)
			buf_addc(out, '\t');
	} else {
		buf_adds(out, "/dev/null");
	}
	buf_addc(out, '\n');
	{
		struct text ta, tb;
		unsigned char *ca, *cb;

		text_split(&ta, a->data.p, a->data.len);
		text_split(&tb, b->data.p, b->data.len);
		ca = xmalloc(ta.n + 1);
		cb = xmalloc(tb.n + 1);
		diff_lines(&ta, &tb, ca, cb);
		put_hunks(out, &ta, &tb, ca, cb);
		free(ca);
		free(cb);
		free(ta.start);
		free(tb.start);
	}
}

/* One diffstat row: a path (quoted as git quotes it) and its counts, or a binary file's sizes. */
struct stat_row {
	char *name;
	int binary, same;
	size_t add, del, size_a, size_b;
};

/*
 * COLUMNS when it reads as a positive number (leading blanks and a sign taken, trailing text ignored, as atoi reads
 * it), else the terminal's width when stdout is one, else 80, as git. Capped at INT_MAX so the layout cannot overflow.
 */
static long long stat_width(void)
{
	const char *c = getenv("COLUMNS");
	struct winsize ws;
	long long n = c ? strtoll(c, NULL, 10) : 0;

	if (n > 0)
		return n > INT_MAX ? INT_MAX : n;
	if (isatty(1) && !ioctl(1, TIOCGWINSZ, &ws) && ws.ws_col)
		return ws.ws_col;
	return 80;
}

/* A count scaled to a graph of width columns where max is the largest count: at least 1 for anything non-zero. */
static size_t scale(size_t it, long long width, size_t max)
{
	return it ? 1 + (size_t)((uint64_t)it * (uint64_t)(width - 1) / max) : 0;
}

/*
 * git's diffstat, its layout worked out from git's output. A row is " name | count graph", or "Bin" and the two
 * sizes for a binary file, at most width - 1 columns. The count column is as wide as the largest count (at least 3
 * when "Bin" is shown); a width under that plus 22 counts as that. The name column wants the longest name and the
 * graph the largest count (or a binary row's "X -> Y bytes"). When both do not fit, a graph wider than 3/8 of the
 * width less the count column and the separators is cut to that (to 6 if that is less); the names get what is left,
 * a longer name shown as "..." and its tail, cut from a '/' when the tail holds one; then the graph takes whatever
 * the names leave. A graph narrower than the largest count is scaled linearly, 1 + n * (width - 1) / max for any
 * n > 0: the row's total is scaled, at least 2 when it has both kinds, its smaller part (the removals on a tie) is
 * scaled, and the larger part is the rest, so the two always add up to the scaled total.
 */
static void put_stat(buf *out, const struct stat_row *r, size_t n)
{
	size_t i, max_len = 0, max_change = 0, bin_width = 0, adds = 0, dels = 0, digits = 1, v;
	long long width = stat_width(), number_width, name_width, graph_width;
	int any_binary = 0;

	for (i = 0; i < n; i++) {
		size_t len = strlen(r[i].name);

		if (len > max_len)
			max_len = len;
		if (r[i].binary) {
			char sizes[64];
			int w = r[i].same ? 0
					   : snprintf(sizes, sizeof sizes, "%zu -> %zu bytes", r[i].size_a, r[i].size_b);

			any_binary = 1;
			if ((size_t)w > bin_width)
				bin_width = (size_t)w;
			continue;
		}
		if (r[i].add + r[i].del > max_change)
			max_change = r[i].add + r[i].del;
		adds += r[i].add;
		dels += r[i].del;
	}
	for (v = max_change; v >= 10; v /= 10)
		digits++;
	number_width = (long long)digits;
	if (any_binary && number_width < 3)
		number_width = 3;
	if (width < number_width + 22)
		width = number_width + 22;
	name_width = (long long)max_len;
	graph_width = (long long)(max_change > bin_width ? max_change : bin_width);
	if (name_width + number_width + 6 + graph_width > width) {
		long long share = width * 3 / 8 - number_width - 6;

		if (graph_width > share)
			graph_width = share < 6 ? 6 : share;
		if (name_width > width - number_width - 6 - graph_width)
			name_width = width - number_width - 6 - graph_width;
		else
			graph_width = width - number_width - 6 - name_width;
	}
	for (i = 0; i < n; i++) {
		const char *name = r[i].name;
		size_t len = strlen(name), add = r[i].add, del = r[i].del;

		buf_addc(out, ' ');
		if ((long long)len > name_width) {
			const char *tail = name + len - (size_t)(name_width - 3), *slash = strchr(tail, '/');

			if (slash)
				tail = slash;
			len = strlen(tail) + 3;
			buf_adds(out, "...");
			buf_adds(out, tail);
		} else {
			buf_adds(out, name);
		}
		buf_printf(out, "%*s | ", (int)(name_width - (long long)len), "");
		if (r[i].binary) {
			buf_printf(out, "%*s", (int)number_width, "Bin");
			if (!r[i].same)
				buf_printf(out, " %zu -> %zu bytes", r[i].size_a, r[i].size_b);
			buf_addc(out, '\n');
			continue;
		}
		buf_printf(out, "%*zu", (int)number_width, add + del);
		if ((long long)max_change > graph_width) {
			size_t total = scale(add + del, graph_width, max_change);

			if (total < 2 && add && del)
				total = 2;
			if (add < del) {
				add = scale(add, graph_width, max_change);
				del = total - add;
			} else {
				del = scale(del, graph_width, max_change);
				add = total - del;
			}
		}
		if (add + del)
			buf_addc(out, ' ');
		for (; add; add--)
			buf_addc(out, '+');
		for (; del; del--)
			buf_addc(out, '-');
		buf_addc(out, '\n');
	}
	buf_printf(out, " %zu file%s changed", n, n == 1 ? "" : "s");
	if (adds || !dels)
		buf_printf(out, ", %zu insertion%s(+)", adds, adds == 1 ? "" : "s");
	if (dels || !adds)
		buf_printf(out, ", %zu deletion%s(-)", dels, dels == 1 ? "" : "s");
	buf_addc(out, '\n');
}

/*
 * The changes from a to b: names (mode 'n'), a diffstat ('s') or a patch (0), after lead when there is any. b's
 * contents come from the working tree when b_worktree is set, else from the object store, as a's always do. Returns
 * the number of paths that differ; a path whose type changed counts once, as in git's diffstat.
 */
static size_t show(const struct files *a, const struct files *b, int mode, const char *lead, int b_worktree)
{
	struct pair *ch;
	struct stat_row *rows = NULL;
	size_t n = files_diff(a, b, &ch), i;
	buf out = { 0 };

	if (n && lead)
		buf_adds(&out, lead);
	if (mode == 's')
		rows = xmalloc(n * sizeof *rows);
	for (i = 0; i < n; i++) {
		const struct file *fa = ch[i].a, *fb = ch[i].b;
		struct side sa, sb, none;

		if (mode == 'n') {
			buf_quote(&out, "", fa ? fa->path : fb->path);
			buf_addc(&out, '\n');
			continue;
		}
		side_load(&sa, fa, 0);
		side_load(&sb, fb, b_worktree);
		if (mode == 's') {
			struct stat_row *r = &rows[i];
			buf name = { 0 };

			memset(r, 0, sizeof *r);
			buf_quote(&name, "", fa ? fa->path : fb->path);
			r->name = (char *)name.p;
			r->binary = sa.binary || sb.binary;
			r->same = fa && fb && !memcmp(fa->id, fb->id, 20);
			r->size_a = sa.data.len;
			r->size_b = sb.data.len;
			if (!r->binary && !r->same)
				count_lines(&sa.data, &sb.data, &r->add, &r->del);
		} else if (fa && fb && ((fa->mode ^ fb->mode) & 0170000)) {
			side_load(&none, NULL, 0);
			put_patch(&out, &sa, &none);
			put_patch(&out, &none, &sb);
		} else {
			put_patch(&out, &sa, &sb);
		}
		side_free(&sa);
		side_free(&sb);
		if (mode != 's') {
			fwrite(out.p, 1, out.len, stdout);
			out.len = 0;
		}
	}
	if (mode == 's' && n) {
		put_stat(&out, rows, n);
		for (i = 0; i < n; i++)
			free(rows[i].name);
	}
	fwrite(out.p, 1, out.len, stdout);
	buf_free(&out);
	free(rows);
	free(ch);
	return n;
}

size_t diff_files_show(const struct files *a, const struct files *b, int mode, const char *lead)
{
	return show(a, b, mode, lead, 0);
}

/* The tree a revision names: a commit's, a tag's target's (peeled), or the tree itself, as git takes a tree-ish. */
static void tree_of(const char *spec, unsigned char tree[20])
{
	unsigned char id[20];
	struct commit c;
	buf b = { 0 };
	int type;

	if (rev_parse(spec, id))
		die("not a valid revision: %s", spec);
	for (;;) {
		object_read_or_die(id, &type, &b);
		if (type == OBJ_TREE)
			break;
		if (type == OBJ_COMMIT) {
			commit_parse(&b, &c);
			memcpy(id, c.tree, 20);
			free(c.parent);
			break;
		}
		if (type != OBJ_TAG || b.len < 47 || strncmp((char *)b.p, "object ", 7) ||
		    hex_to_id((char *)b.p + 7, id))
			die("%s is a %s, not a tree", spec, type_name(type));
		buf_free(&b);
	}
	buf_free(&b);
	memcpy(tree, id, 20);
}

static const char diff_usage[] = "usage: mgit diff [--quiet | --name-only | --stat] [<rev> <rev>] [-- <path>...]";

/*
 * mgit diff [--quiet | --name-only | --stat] [<rev> <rev>] [-- <path>...]. With no revisions, HEAD against what
 * git add -A would stage (status's view); with two, the first's tree against the second's. --quiet prints nothing
 * and exits 1 when anything differs, as git's --exit-code; otherwise the exit status is 0.
 */
int cmd_diff(int argc, char **argv)
{
	struct pathspec ps = { NULL, 0 };
	struct files fa = { 0 }, fb = { 0 };
	const char *rev[2];
	int i, nrev = 0, mode = -1, quiet = 0, b_worktree = 0, r = 0;

	for (i = 1; i < argc; i++) {
		const char *a = argv[i];
		int m;

		if (!strcmp(a, "--")) {
			i++;
			break;
		}
		m = !strcmp(a, "--quiet") ? 'q' : !strcmp(a, "--name-only") ? 'n' : !strcmp(a, "--stat") ? 's' : 0;
		if (m) {
			if (mode >= 0 && mode != m)
				die("%s", diff_usage);
			mode = m;
		} else if (a[0] == '-' || nrev == 2) {
			die("%s", diff_usage);
		} else {
			rev[nrev++] = a;
		}
	}
	if (nrev == 1)
		die("mgit diff takes two revisions, or none for HEAD to the working tree\n%s", diff_usage);
	if (mode == 'q') {
		quiet = 1;
		mode = 0;
	} else if (mode < 0) {
		mode = 0;
	}
	repo_find();
	pathspec_parse(&ps, argc - i, argv + i);
	if (nrev == 2) {
		unsigned char t[20];
		struct files all = { 0 };
		int k;

		for (k = 0; k < 2; k++) {
			tree_of(rev[k], t);
			tree_flatten(t, &all);
			files_keep(&all, &ps, 1, k ? &fb : &fa);
			files_free(&all);
		}
	} else {
		struct repo_state s;

		state_load(&s);
		worktree_scan(&s, 0, &ps, &fb);
		files_keep(&s.head_files, &ps, 1, &fa);
		b_worktree = 1;
	}
	if (quiet) {
		struct pair *ch;

		r = files_diff(&fa, &fb, &ch) ? 1 : 0;
		free(ch);
	} else {
		show(&fa, &fb, mode, NULL, b_worktree);
	}
	files_free(&fa);
	files_free(&fb);
	for (i = 0; (size_t)i < ps.n; i++)
		free(ps.v[i]);
	free(ps.v);
	return r;
}
