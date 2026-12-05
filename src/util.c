#define _GNU_SOURCE	/* syncfs */
#include "mgit.h"
#include "mk_text.h"

#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

/*
 * Text from elsewhere (a far side, an object, a ref name) on its way to a terminal: how many bytes at s[i] (i < n) form
 * one unit, and in out what is shown for them, NUL-terminated. A C0 control other than newline, CR and tab, and DEL,
 * is shown as ^X, as git shows them. A C1 control (U+0080-U+009F) and a byte that does not begin valid UTF-8 (RFC 3629)
 * are shown as \xHH for each of their bytes, since some terminals act on C1 bytes as CSI, OSC and the like. Anything
 * else, valid UTF-8 included, is shown as it is.
 */
static size_t masked_unit(const unsigned char *s, size_t n, size_t i, char out[17])
{
	uint32_t c;
	size_t k, j;

	if (s[i] < 0x80) {
		if ((s[i] < 0x20 && s[i] != '\n' && s[i] != '\r' && s[i] != '\t') || s[i] == 0x7f) {
			out[0] = '^';
			out[1] = (char)(s[i] ^ 0x40);
			out[2] = 0;
		} else {
			out[0] = (char)s[i];
			out[1] = 0;
		}
		return 1;
	}
	k = mk_utf8_get(s, n, i, &c);
	if (k && c > 0x9f) {
		memcpy(out, s + i, k);
		out[k] = 0;
		return k;
	}
	if (!k)
		k = 1;
	for (j = 0; j < k; j++)
		snprintf(out + 4 * j, 5, "\\x%02x", s[i + j]);
	return k;
}

/* p[0, n) to stderr, masked as masked_unit says. A UTF-8 character split between two calls is shown as \xHH bytes. */
void remote_write(const void *p, size_t n)
{
	const unsigned char *s = p;
	char u[17];
	size_t i = 0;

	while (i < n) {
		i += masked_unit(s, n, i, u);
		fputs(u, stderr);
	}
}

/* s appended to b, masked as masked_unit says: for text from elsewhere printed on stdout. */
void buf_add_masked(buf *b, const char *s)
{
	size_t n = strlen(s), i = 0;
	char u[17];

	buf_adds(b, "");
	while (i < n) {
		i += masked_unit((const unsigned char *)s, n, i, u);
		buf_adds(b, u);
	}
}

/* A message on stderr after pre; what it quotes from a far side may hold any byte, so it is masked. */
static void say(const char *pre, const char *fmt, va_list ap)
{
	va_list aq;
	char *s;
	int n;

	fflush(stdout);
	fputs(pre, stderr);
	va_copy(aq, ap);
	n = vsnprintf(NULL, 0, fmt, aq);
	va_end(aq);
	if (n >= 0 && (s = malloc((size_t)n + 1))) {
		vsnprintf(s, (size_t)n + 1, fmt, ap);
		remote_write(s, (size_t)n);
		free(s);
	} else {
		vfprintf(stderr, fmt, ap);
	}
	fputc('\n', stderr);
}

void die(const char *fmt, ...)
{
	va_list ap;

	va_start(ap, fmt);
	say("mgit: ", fmt, ap);
	va_end(ap);
	exit(128);
}

void warning(const char *fmt, ...)
{
	va_list ap;

	va_start(ap, fmt);
	say("mgit: warning: ", fmt, ap);
	va_end(ap);
}

void notice(const char *fmt, ...)
{
	va_list ap;

	va_start(ap, fmt);
	say("mgit: notice: ", fmt, ap);
	va_end(ap);
}

void *xmalloc(size_t n)
{
	void *p = malloc(n ? n : 1);

	if (!p)
		die("out of memory");
	return p;
}

void *xrealloc(void *p, size_t n)
{
	p = realloc(p, n ? n : 1);
	if (!p)
		die("out of memory");
	return p;
}

char *xstrdup(const char *s)
{
	return xstrndup(s, strlen(s));
}

char *xstrndup(const char *s, size_t n)
{
	char *p = xmalloc(n + 1);

	memcpy(p, s, n);
	p[n] = 0;
	return p;
}

char *path_join(const char *a, const char *b)
{
	size_t na = strlen(a), nb = strlen(b);
	char *p = xmalloc(na + nb + 2);

	memcpy(p, a, na);
	p[na] = '/';
	memcpy(p + na + 1, b, nb + 1);
	return p;
}

void buf_grow(buf *b, size_t extra)
{
	size_t need, cap;

	if (extra > SIZE_MAX - b->len - 1)
		die("out of memory");
	need = b->len + extra + 1;
	if (need <= b->cap)
		return;
	cap = b->cap ? b->cap : 64;
	while (cap < need)
		cap = cap > SIZE_MAX / 2 ? need : cap * 2;
	b->p = xrealloc(b->p, cap);
	b->cap = cap;
}

void buf_add(buf *b, const void *d, size_t n)
{
	buf_grow(b, n);
	if (n)
		memcpy(b->p + b->len, d, n);
	b->len += n;
	b->p[b->len] = 0;
}

void buf_addc(buf *b, int c)
{
	unsigned char ch = (unsigned char)c;

	buf_add(b, &ch, 1);
}

void buf_adds(buf *b, const char *s)
{
	buf_add(b, s, strlen(s));
}

void buf_printf(buf *b, const char *fmt, ...)
{
	va_list ap;
	int n;

	va_start(ap, fmt);
	n = vsnprintf(NULL, 0, fmt, ap);
	va_end(ap);
	if (n < 0)
		die("formatting failed");
	buf_grow(b, (size_t)n);
	va_start(ap, fmt);
	vsnprintf((char *)b->p + b->len, (size_t)n + 1, fmt, ap);
	va_end(ap);
	b->len += (size_t)n;
}

static int must_quote(unsigned char c)
{
	return c < 0x20 || c >= 0x7f || c == '"' || c == '\\';
}

/* prefix + path, in git's C-style quotes when path has control, non-ASCII, '"' or '\' bytes (core.quotePath). */
void buf_quote(buf *b, const char *prefix, const char *path)
{
	static const char esc[] = "\a\b\t\n\v\f\r\"\\", rep[] = "abtnvfr\"\\";
	const char *p, *q;

	for (p = path; *p && !must_quote((unsigned char)*p); p++)
		;
	if (!*p) {
		buf_adds(b, prefix);
		buf_adds(b, path);
		return;
	}
	buf_addc(b, '"');
	buf_adds(b, prefix);
	for (p = path; *p; p++) {
		unsigned char c = (unsigned char)*p;

		if ((q = strchr(esc, c)))
			buf_printf(b, "\\%c", rep[q - esc]);
		else if (must_quote(c))
			buf_printf(b, "\\%03o", c);
		else
			buf_addc(b, c);
	}
	buf_addc(b, '"');
}

void buf_free(buf *b)
{
	free(b->p);
	b->p = NULL;
	b->len = b->cap = 0;
}

/* mk_zlib.h's output on a buf: grown through xrealloc, which dies when memory runs out and never refuses. */
static void *zlib_grow(void *ctx, void *p, size_t size)
{
	(void)ctx;
	return xrealloc(p, size);
}

int zlib_inflate_prefix(buf *out, const unsigned char *in, size_t n, size_t max, size_t *used)
{
	mk_zlib_out o = { out->p, out->len, out->cap, zlib_grow, NULL };
	int r = mk_zlib_inflate(&o, in, n, max, used);

	out->p = o.p;
	out->len = o.len;
	out->cap = o.cap;
	return r ? -1 : 0;
}

int zlib_inflate(buf *out, const unsigned char *in, size_t n)
{
	mk_zlib_out o = { out->p, out->len, out->cap, zlib_grow, NULL };
	int r = mk_zlib_inflate(&o, in, n, SIZE_MAX, NULL);

	out->p = o.p;
	out->len = o.len;
	out->cap = o.cap;
	return r ? -1 : 0;
}

/* in[0..n) appended to out as a zlib stream. mgit runs one thread, so one work space (about 350 KiB) serves every call. */
void zlib_compress(buf *out, const unsigned char *in, size_t n)
{
	static mk_zlib_work work;
	mk_zlib_out o = { out->p, out->len, out->cap, zlib_grow, NULL };

	if (mk_zlib_compress(&o, in, n, &work))
		die("out of memory");
	out->p = o.p;
	out->len = o.len;
	out->cap = o.cap;
	buf_grow(out, 0);
	out->p[out->len] = 0;
}

int read_fd(int fd, buf *out)
{
	for (;;) {
		ssize_t r;

		buf_grow(out, 65536);
		r = read(fd, out->p + out->len, out->cap - out->len - 1);
		if (r < 0) {
			if (errno == EINTR)
				continue;
			return -1;
		}
		if (r == 0)
			break;
		out->len += (size_t)r;
	}
	out->p[out->len] = 0;
	return 0;
}

int read_file(const char *path, buf *out)
{
	int fd = open(path, O_RDONLY | O_CLOEXEC), r, e;

	if (fd < 0)
		return -1;
	r = read_fd(fd, out);
	e = errno;
	close(fd);
	errno = e;
	return r;
}

int read_link(const char *path, buf *out)
{
	size_t cap = 256;

	for (;;) {
		ssize_t r;

		buf_grow(out, cap);
		r = readlink(path, (char *)out->p + out->len, cap);
		if (r < 0)
			return -1;
		if ((size_t)r < cap) {
			out->len += (size_t)r;
			out->p[out->len] = 0;
			return 0;
		}
		cap *= 2;
	}
}

/* All n bytes to fd: 0, or -1 with errno set. */
int write_full(int fd, const void *d, size_t n)
{
	const unsigned char *p = d;

	while (n) {
		ssize_t w = write(fd, p, n);

		if (w < 0) {
			if (errno == EINTR)
				continue;
			return -1;
		}
		p += w;
		n -= (size_t)w;
	}
	return 0;
}

void write_all(int fd, const void *d, size_t n, const char *what)
{
	if (write_full(fd, d, n))
		die("cannot write %s: %s", what, strerror(errno));
}

/*
 * Each file system written since its last flush, with a folder on it held open: syncfs needs a file there, and one
 * open from the first write on also reports a write-back error that came in between.
 */
static struct disk {
	dev_t dev;
	int fd, changed;
	char *where;
} *disks;
static size_t ndisks;
static int placed;	/* objects the last flush put in place: their names are not on disk yet */

void disk_changed(const char *path)
{
	char *d = xstrdup(path), *s;
	struct stat st;
	size_t i;

	/* path's folder, or the nearest one above it still there (a removed folder's parent is on its file system) */
	for (;;) {
		s = strrchr(d, '/');
		if (!s) {
			free(d);
			d = xstrdup(".");
		} else if (s == d) {
			s[1] = 0;
		} else {
			*s = 0;
		}
		if (!stat(d, &st))
			break;
		if (errno != ENOENT || !strcmp(d, ".") || !strcmp(d, "/"))
			die("cannot find the file system of %s: %s", path, strerror(errno));
	}
	for (i = 0; i < ndisks && disks[i].dev != st.st_dev; i++)
		;
	if (i == ndisks) {
		int fd = open(d, O_RDONLY | O_DIRECTORY | O_CLOEXEC);

		if (fd < 0)
			die("cannot open %s: %s", d, strerror(errno));
		disks = xrealloc(disks, (ndisks + 1) * sizeof *disks);
		disks[ndisks++] = (struct disk){ st.st_dev, fd, 0, d };
		d = NULL;
	}
	disks[i].changed = 1;
	free(d);
}

void disk_sync(void)
{
	size_t i;

	for (i = 0; i < ndisks; i++) {
		if (!disks[i].changed)
			continue;
		if (syncfs(disks[i].fd))
			die("cannot flush the file system holding %s: %s", disks[i].where, strerror(errno));
		disks[i].changed = 0;
	}
	placed = objects_place() != 0;
}

void objects_on_disk(void)
{
	while (objects_held() || placed)
		disk_sync();
}

void disk_done(void)
{
	do
		disk_sync();
	while (placed);
}

static const char hexdigits[] = "0123456789abcdef";

static int hexval(int c)
{
	if (c >= '0' && c <= '9')
		return c - '0';
	if (c >= 'a' && c <= 'f')
		return c - 'a' + 10;
	if (c >= 'A' && c <= 'F')
		return c - 'A' + 10;
	return -1;
}

void id_to_hex(const unsigned char id[20], char hex[41])
{
	int i;

	for (i = 0; i < 20; i++) {
		hex[2 * i] = hexdigits[id[i] >> 4];
		hex[2 * i + 1] = hexdigits[id[i] & 15];
	}
	hex[40] = 0;
}

int hex_to_id(const char *hex, unsigned char id[20])
{
	int i, hi, lo;

	for (i = 0; i < 20; i++) {
		if ((hi = hexval(hex[2 * i])) < 0 || (lo = hexval(hex[2 * i + 1])) < 0)
			return -1;
		id[i] = (unsigned char)(hi << 4 | lo);
	}
	return 0;
}

int is_hex(const char *s, size_t n)
{
	while (n--)
		if (hexval(*s++) < 0)
			return 0;
	return 1;
}
