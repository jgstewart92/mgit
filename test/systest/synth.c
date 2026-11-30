/*
 * synth: the generator behind mgit's system test. Every byte it writes depends only on one fixed seed and the
 * file's own name, never on the order files are written, so every run gives the same trees and the same commit ids.
 *
 *   synth tree SCENARIO STEP DIR   write the state of SCENARIO at STEP into DIR (made; must not exist)
 *   synth steps SCENARIO           how many steps SCENARIO has
 *   synth plant KIND DIR           one case the pre-push check must refuse, into DIR: big, crlf, secret, email
 *   synth raw FILE SIZE NAME       SIZE bytes straight from the PRNG (every byte value), not check-safe
 *   synth manifest DIR             every file, link and empty directory under DIR (not .git): type, mode, size,
 *                                  sha256 or link target, path; sorted by path bytes
 *   synth relay LOG LABEL          stdin to stdout as it comes; at the end appends "LABEL BYTES" to LOG
 *
 * The random files pushed are "check-safe": a printable ASCII byte that follows a printable ASCII byte gets its top
 * bit set, and LF after CR becomes 0x8a, so no two printable bytes ever touch and no CR LF appears. Every rule of the
 * pre-push check needs at least two printable bytes in a row, so the data cannot trip one by chance; it still
 * carries about 7.8 bits a byte, so deflate cannot shrink it. `synth raw` gives the plain PRNG stream.
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static const uint64_t seed = 0x6d67697420323032ULL;

[[noreturn]] static void die(const char *fmt, ...)
{
	va_list ap;

	fputs("synth: ", stderr);
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fputc('\n', stderr);
	exit(1);
}

static void *xmalloc(size_t n)
{
	void *p = malloc(n ? n : 1);

	if (!p)
		die("out of memory");
	return p;
}

static void *xrealloc(void *p, size_t n)
{
	p = realloc(p, n ? n : 1);
	if (!p)
		die("out of memory");
	return p;
}

/* ---- the PRNG: splitmix64 (Steele, Lea and Flood, 2014, "Fast splittable pseudorandom number generators"), one
 * stream per name, its start the seed xor the name's 64-bit FNV-1a hash ---- */

static uint64_t next(uint64_t *s)
{
	uint64_t z = (*s += 0x9e3779b97f4a7c15ULL);

	z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ULL;
	z = (z ^ (z >> 27)) * 0x94d049bb133111ebULL;
	return z ^ (z >> 31);
}

static uint64_t stream(const char *name)
{
	uint64_t h = 0xcbf29ce484222325ULL;

	for (; *name; name++)
		h = (h ^ (unsigned char)*name) * 0x100000001b3ULL;
	return seed ^ h;
}

static uint64_t below(uint64_t *s, uint64_t n)
{
	return next(s) % n;
}

/* ---- text ---- */

static const char *const words[] = {
	"river", "stone", "maple", "cloud", "amber", "field", "harbor", "lantern", "meadow", "orbit", "pebble",
	"quartz", "ripple", "summit", "timber", "valley", "willow", "zephyr", "anchor", "beacon", "canyon", "dune",
	"ember", "fern", "glacier", "hollow", "island", "juniper", "kelp", "lagoon", "marsh", "nectar", "oasis",
	"prairie", "quill", "reef", "sierra", "tundra", "umber", "vapor", "wren", "yarrow", "basalt", "cobalt",
	"drift", "estuary", "fjord", "grove", "heath", "inlet", "jetty", "knoll", "ledge", "mesa", "nook", "outcrop",
	"plateau", "ridge", "shoal", "tor", "upland", "vale", "weir", "birch",
};
enum { NWORDS = sizeof words / sizeof *words };

typedef struct {
	char *p;
	size_t len, cap;
} buf;

static void badd(buf *b, const void *p, size_t n)
{
	if (b->len + n + 1 > b->cap) {
		b->cap = (b->len + n + 1) * 2;
		b->p = xrealloc(b->p, b->cap);
	}
	memcpy(b->p + b->len, p, n);
	b->len += n;
	b->p[b->len] = 0;
}

static void bprintf(buf *b, const char *fmt, ...)
{
	va_list ap;
	int n;

	va_start(ap, fmt);
	n = vsnprintf(NULL, 0, fmt, ap);
	va_end(ap);
	if (b->len + (size_t)n + 1 > b->cap) {
		b->cap = (b->len + (size_t)n + 1) * 2;
		b->p = xrealloc(b->p, b->cap);
	}
	va_start(ap, fmt);
	vsnprintf(b->p + b->len, (size_t)n + 1, fmt, ap);
	va_end(ap);
	b->len += (size_t)n;
}

/* lo..hi words separated by spaces, then LF */
static void wordline(buf *b, uint64_t *s, int lo, int hi)
{
	int n = lo + (int)below(s, (uint64_t)(hi - lo + 1)), i;

	for (i = 0; i < n; i++) {
		const char *w = words[below(s, NWORDS)];

		if (i)
			badd(b, " ", 1);
		badd(b, w, strlen(w));
	}
	badd(b, "\n", 1);
}

/* ---- writing files (relative to the current directory, which is the tree being written) ---- */

static void mkparents(const char *path)
{
	char *p = strdup(path), *q;

	if (!p)
		die("out of memory");
	for (q = p + 1; *q; q++) {
		if (*q != '/')
			continue;
		*q = 0;
		if (mkdir(p, 0755) && errno != EEXIST)
			die("mkdir %s: %s", p, strerror(errno));
		*q = '/';
	}
	free(p);
}

static void put(const char *path, const void *data, size_t n, int mode)
{
	const char *p = data;
	int fd;

	mkparents(path);
	fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (fd < 0)
		die("open %s: %s", path, strerror(errno));
	while (n) {
		ssize_t w = write(fd, p, n);

		if (w < 0)
			die("write %s: %s", path, strerror(errno));
		p += w;
		n -= (size_t)w;
	}
	if (fchmod(fd, (mode_t)mode) || close(fd))
		die("close %s: %s", path, strerror(errno));
}

static void putstr(const char *path, const char *s, int mode)
{
	put(path, s, strlen(s), mode);
}

static void putlink(const char *path, const char *target)
{
	mkparents(path);
	if (symlink(target, path))
		die("symlink %s: %s", path, strerror(errno));
}

/* A few lines of words, named after the file. */
static void puttext(const char *path, int lines, int mode)
{
	uint64_t s = stream(path);
	buf b = { 0 };
	int i;

	for (i = 0; i < lines; i++)
		wordline(&b, &s, 3, 9);
	put(path, b.p ? b.p : "", b.len, mode);
	free(b.p);
}

static int printable(unsigned c)
{
	return c >= 0x20 && c <= 0x7e;
}

/* size bytes from the stream "name"; safe: as the header says; block: repeat the first block bytes */
static void putrand(const char *path, uint64_t size, const char *name, int safe, size_t block)
{
	enum { CHUNK = 1 << 20 };
	unsigned char *b = xmalloc(CHUNK);
	uint64_t s = stream(name), left = size;
	unsigned prev = 0;
	size_t i, n;
	int fd;

	mkparents(path);
	fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (fd < 0)
		die("open %s: %s", path, strerror(errno));
	for (int first = 1; left; first = 0) {
		n = left < CHUNK ? (size_t)left : CHUNK;
		if (!block || first) {
			size_t gen = block ? block : n;

			for (i = 0; i < gen; i += 8) {
				uint64_t r = next(&s);
				size_t k;

				for (k = 0; k < 8 && i + k < gen; k++) {
					unsigned c = (unsigned)(r >> (8 * k)) & 0xff;

					if (safe && printable(prev) && printable(c))
						c |= 0x80;
					if (safe && prev == '\r' && c == '\n')
						c = 0x8a;
					b[i + k] = (unsigned char)c;
					prev = c;
				}
			}
			if (block) {
				/* the seam where the block repeats: its last byte meets its first */
				if (safe && printable(b[block - 1]) && printable(b[0]))
					b[0] |= 0x80;
				if (safe && b[block - 1] == '\r' && b[0] == '\n')
					b[0] = 0x8a;
				for (i = block; i < CHUNK; i++)
					b[i] = b[i - block];
			}
		}
		for (i = 0; i < n;) {
			ssize_t w = write(fd, b + i, n - i);

			if (w < 0)
				die("write %s: %s", path, strerror(errno));
			i += (size_t)w;
		}
		left -= n;
	}
	if (close(fd))
		die("close %s: %s", path, strerror(errno));
	free(b);
}

static void putzeros(const char *path, uint64_t size)
{
	static unsigned char z[1 << 16];
	int fd;

	mkparents(path);
	fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (fd < 0)
		die("open %s: %s", path, strerror(errno));
	while (size) {
		size_t n = size < sizeof z ? (size_t)size : sizeof z;
		ssize_t w = write(fd, z, n);

		if (w < 0)
			die("write %s: %s", path, strerror(errno));
		size -= (uint64_t)w;
	}
	if (close(fd))
		die("close %s: %s", path, strerror(errno));
}

/* ---- SHA-256 (FIPS 180-4), for the manifest and the LFS pointer ---- */

typedef struct {
	uint32_t h[8];
	unsigned char blk[64];
	size_t n;
	uint64_t total;
} sha256;

static const uint32_t K[64] = {
	0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, 0xd807aa98,
	0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
	0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8,
	0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
	0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819,
	0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
	0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
	0xc67178f2,
};

static uint32_t ror(uint32_t x, int n)
{
	return (x >> n) | (x << (32 - n));
}

static void sha_block(sha256 *c, const unsigned char *p)
{
	uint32_t w[64], a, b, d, e, f, g, h, cc, t1, t2;
	int i;

	for (i = 0; i < 16; i++)
		w[i] = (uint32_t)p[4 * i] << 24 | (uint32_t)p[4 * i + 1] << 16 | (uint32_t)p[4 * i + 2] << 8 | p[4 * i + 3];
	for (; i < 64; i++)
		w[i] = w[i - 16] + (ror(w[i - 15], 7) ^ ror(w[i - 15], 18) ^ (w[i - 15] >> 3)) + w[i - 7] +
		       (ror(w[i - 2], 17) ^ ror(w[i - 2], 19) ^ (w[i - 2] >> 10));
	a = c->h[0], b = c->h[1], cc = c->h[2], d = c->h[3], e = c->h[4], f = c->h[5], g = c->h[6], h = c->h[7];
	for (i = 0; i < 64; i++) {
		t1 = h + (ror(e, 6) ^ ror(e, 11) ^ ror(e, 25)) + ((e & f) ^ (~e & g)) + K[i] + w[i];
		t2 = (ror(a, 2) ^ ror(a, 13) ^ ror(a, 22)) + ((a & b) ^ (a & cc) ^ (b & cc));
		h = g, g = f, f = e, e = d + t1, d = cc, cc = b, b = a, a = t1 + t2;
	}
	c->h[0] += a, c->h[1] += b, c->h[2] += cc, c->h[3] += d, c->h[4] += e, c->h[5] += f, c->h[6] += g, c->h[7] += h;
}

static void sha_init(sha256 *c)
{
	static const uint32_t iv[8] = { 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
					0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 };

	memcpy(c->h, iv, sizeof iv);
	c->n = 0;
	c->total = 0;
}

static void sha_update(sha256 *c, const void *data, size_t n)
{
	const unsigned char *p = data;

	c->total += n;
	while (n) {
		size_t k = 64 - c->n < n ? 64 - c->n : n;

		memcpy(c->blk + c->n, p, k);
		c->n += k, p += k, n -= k;
		if (c->n == 64) {
			sha_block(c, c->blk);
			c->n = 0;
		}
	}
}

static void sha_hex(sha256 *c, char out[65])
{
	uint64_t bits = c->total * 8;
	unsigned char pad = 0x80, len[8];
	int i;

	sha_update(c, &pad, 1);
	pad = 0;
	while (c->n != 56)
		sha_update(c, &pad, 1);
	for (i = 0; i < 8; i++)
		len[i] = (unsigned char)(bits >> (56 - 8 * i));
	sha_update(c, len, 8);
	for (i = 0; i < 8; i++)
		sprintf(out + 8 * i, "%08x", c->h[i]);
}

/* ---- the scenarios ---- */

static void sc_start(int step)
{
	(void)step;
	putstr("start.txt",
	       "Synthetic system-test data for mgit, made by a deterministic generator (one fixed seed).\n"
	       "Every file in this repository is generated test data; none of it is a program.\n",
	       0644);
}

/* a few thousand small files, 24 levels of directories, names of 200 to 255 bytes, a path of about 3800 bytes */
static void sc_many(int step)
{
	char path[4096], name[256];
	int d, f, i;

	(void)step;
	for (d = 0; d < 30; d++)
		for (f = 0; f < 100; f++) {
			snprintf(path, sizeof path, "files/dir%02d/f%03d.txt", d, f);
			puttext(path, 1 + (d * 100 + f) % 4, 0644);
		}
	strcpy(path, "deep");
	for (i = 1; i <= 24; i++) {
		size_t l = strlen(path);

		snprintf(path + l, sizeof path - l, "/l%02d", i);
		if (i % 6 == 0) {
			char p2[4096];

			snprintf(p2, sizeof p2, "%s/at-level-%02d.txt", path, i);
			puttext(p2, 2, 0644);
		}
	}
	strcat(path, "/leaf.txt");
	puttext(path, 3, 0644);
	{
		static const int lens[] = { 255, 254, 250, 200 };

		for (i = 0; i < 4; i++) {
			int n = lens[i], k;

			for (k = 0; k < n; k++)
				name[k] = (char)('a' + (k * 7 + i) % 26);
			name[n] = 0;
			memcpy(name, "len", 3);
			name[3] = (char)('0' + n / 100), name[4] = (char)('0' + n / 10 % 10), name[5] = (char)('0' + n % 10);
			snprintf(path, sizeof path, "long/%s", name);
			puttext(path, 1, 0644);
		}
	}
	/* 255 bytes of UTF-8: 127 two-byte letters and one x; 85 three-byte letters */
	name[0] = 0;
	for (i = 0; i < 127; i++)
		strcat(name, "\xc3\xa9");
	strcat(name, "x");
	snprintf(path, sizeof path, "long/%s", name);
	puttext(path, 1, 0644);
	name[0] = 0;
	for (i = 0; i < 85; i++)
		strcat(name, "\xe5\xad\x97");
	snprintf(path, sizeof path, "long/%s", name);
	puttext(path, 1, 0644);
	/* a 255-byte directory name holding a 255-byte file name */
	for (i = 0; i < 255; i++)
		name[i] = (char)('A' + i % 26);
	name[255] = 0;
	snprintf(path, sizeof path, "long/%s/%s", name, name);
	puttext(path, 1, 0644);
	/* 14 directories of 250 bytes and a 250-byte file: about 3770 bytes under this scenario */
	strcpy(path, "longpath");
	for (i = 0; i < 15; i++) {
		size_t l = strlen(path);
		int k;

		path[l++] = '/';
		for (k = 0; k < 250; k++)
			path[l + (size_t)k] = (char)('a' + (k + i) % 26);
		path[l + 250] = 0;
	}
	puttext(path, 1, 0644);
}

static void sc_names(int step)
{
	static const char *const names[] = {
		"with space.txt", "  two leading spaces.txt", "trailing space.txt ", "tab\there.txt",
		"caf\xc3\xa9.txt",			/* NFC */
		"cafe\xcc\x81.txt",			/* NFD: e and a combining acute */
		"na\xc3\xafve r\xc3\xa9sum\xc3\xa9.txt", "\xc3\x85ngstr\xc3\xb6m.txt",
		"\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e\xe3\x81\xae\xe3\x83\x95\xe3\x82\xa1\xe3\x82\xa4\xe3\x83\xab.txt",
		"\xe4\xb8\xad\xe6\x96\x87\xe7\x9b\xae\xe5\xbd\x95/\xe6\x96\x87\xe4\xbb\xb6.txt",
		"\xed\x95\x9c\xea\xb5\xad\xec\x96\xb4.txt", "emoji-\xf0\x9f\x9a\x80.txt",
		"\xf0\x9f\x99\x82/\xf0\x9f\x8e\x89.txt", "\xce\x95\xce\xbb\xce\xbb\xce\xb7\xce\xbd\xce\xb9\xce\xba\xce\xac.txt",
		"\xd1\x80\xd1\x83\xd1\x81\xd1\x81\xd0\xba\xd0\xb8\xd0\xb9.txt", "\xd7\xa2\xd7\x91\xd7\xa8\xd7\x99\xd7\xaa.txt",
		"zero\xe2\x80\x8bwidth.txt", "not-utf8-\xff\xfe.txt",
		"-rf", "--help", "-", "-n.txt", "-dir/-file",
		".hidden", "..double-dot", "...triple", ".dir/.inner",
		"Case.txt", "case.txt", "CASE.txt", "Dir/a.txt", "dir/a.txt",
		"quote'single.txt", "dq\"double.txt", "back\\slash.txt", "star*.txt", "q?mark.txt", "[brackets].txt",
		"semi;colon.txt", "hash#.txt", "pct%41.txt", "brace{}.txt", "amp&.txt", "pipe|.txt", "lt<gt>.txt",
		"colon:name.txt", "dollar$sign.txt", "eq=sign.txt", "comma,name.txt",
	};
	size_t i;

	(void)step;
	for (i = 0; i < sizeof names / sizeof *names; i++) {
		buf b = { 0 };

		bprintf(&b, "name %zu\n", i);
		put(names[i], b.p, b.len, 0644);
		free(b.p);
	}
}

/* empty files, placeholder-kept directories, and flip: a file, then a directory, then a file again */
static void sc_empty(int step)
{
	put("zero.txt", "", 0, 0644);
	put("sub/zero-too", "", 0, 0644);
	put("kept/.keep", "", 0, 0644);
	put("kept/deeper/still/.keep", "", 0, 0644);
	if (step == 2) {
		puttext("flip/inside.txt", 2, 0644);
		puttext("flip/sub/x.txt", 1, 0644);
		put("nest/flop", "", 0, 0644);
	} else {
		putstr("flip", step == 1 ? "flip is a file\n" : "flip is a file again\n", 0644);
		puttext("nest/flop/inner.txt", 1, 0644);
	}
}

/* symlinks of four kinds, the exec bit set and cleared, a file that becomes a link, a directory that becomes one */
static void sc_links(int step)
{
	puttext("target.txt", 2, 0644);
	puttext("dir/inner.txt", 2, 0644);
	putlink("rel", step == 2 ? "dir/inner.txt" : "target.txt");
	putlink("up", "../links/target.txt");
	putlink("abs", "/etc/hostname");
	putlink("dangling", "no/such/file");
	putlink("dirlink", "dir");
	putlink("chain", "rel");
	putstr("exec/run.sh", "#!/bin/sh\necho run\n", step == 2 ? 0644 : 0755);
	putstr("exec/plain.sh", "#!/bin/sh\necho plain\n", step == 2 ? 0755 : 0644);
	putstr("exec/always", "#!/bin/sh\necho always\n", 0755);
	if (step == 2) {
		putlink("typechange", "target.txt");
		putlink("swapdir", "dir");
	} else {
		putstr("typechange", step == 1 ? "a file first\n" : "a file again\n", 0644);
		puttext("swapdir/in.txt", 1, 0644);
	}
}

static const uint64_t sizes[] = { 0, 1, 2, 255, 4095, 4096, 4097, 65535, 65536, 1048575, 1048576, 1048577, 8388608, 20971520 };

static void sc_binary(int step)
{
	size_t i;

	(void)step;
	for (i = 0; i < sizeof sizes / sizeof *sizes; i++) {
		char path[64];

		snprintf(path, sizeof path, "random/r%08llu.bin", (unsigned long long)sizes[i]);
		putrand(path, sizes[i], path, 1, 0);
	}
	putzeros("compressible/zeros-1M.bin", 1048576);
	putzeros("compressible/zeros-20M.bin", 20971520);
	putrand("compressible/block4k-20M.bin", 20971520, "compressible/block4k-20M.bin", 1, 4096);
	{
		uint64_t s = stream("compressible/text-4M.txt");
		buf b = { 0 }, line = { 0 };

		wordline(&line, &s, 8, 8);
		while (b.len < 4194304)
			badd(&b, line.p, line.len);
		put("compressible/text-4M.txt", b.p, b.len, 0644);
		free(b.p);
		free(line.p);
	}
}

static void sc_big50(int step)
{
	(void)step;
	putrand("over-50MiB.bin", 52428800 + 4096, "big50/over-50MiB.bin", 1, 0);
}

/* one text file of about 1 MiB, a little different at each step: a line edited, inserted (every fifth) or removed
 * (every seventh) */
static void sc_delta(int step)
{
	char **line = NULL;
	size_t n = 0, cap = 0, bytes = 0, i;
	uint64_t s = stream("delta/base");
	buf b = { 0 };
	int k;

	while (bytes < 1048576) {
		buf l = { 0 };

		bprintf(&l, "%05zu ", n);
		wordline(&l, &s, 6, 12);
		if (n == cap)
			line = xrealloc(line, (cap = cap ? 2 * cap : 1024) * sizeof *line);
		line[n++] = l.p;
		bytes += l.len;
	}
	for (k = 1; k <= step; k++) {
		char nm[32];
		uint64_t e;
		size_t at;

		snprintf(nm, sizeof nm, "delta/edit-%d", k);
		e = stream(nm);
		at = (size_t)below(&e, n);
		if (k % 7 == 0) {
			free(line[at]);
			memmove(line + at, line + at + 1, (n - at - 1) * sizeof *line);
			n--;
		} else {
			buf l = { 0 };

			bprintf(&l, "edit %d: ", k);
			wordline(&l, &e, 4, 8);
			if (k % 5 == 0) {
				if (n == cap)
					line = xrealloc(line, (cap *= 2) * sizeof *line);
				memmove(line + at + 1, line + at, (n - at) * sizeof *line);
				n++;
			} else {
				free(line[at]);
			}
			line[at] = l.p;
		}
	}
	for (i = 0; i < n; i++) {
		badd(&b, line[i], strlen(line[i]));
		free(line[i]);
	}
	free(line);
	put("text-1M.txt", b.p, b.len, 0644);
	free(b.p);
}

/* 210 steps: file i appears at step i, is amended at i+3, moved to renamed/ at i+5 when i%10==0, and deleted at
 * i+7 when i%15==0 */
static void sc_history(int step)
{
	char path[64], nm[32];
	int i;

	for (i = 1; i <= step; i++) {
		uint64_t s;
		buf b = { 0 };

		if (i % 15 == 0 && step >= i + 7)
			continue;
		snprintf(nm, sizeof nm, "history/%d", i);
		s = stream(nm);
		bprintf(&b, "entry %d\n", i);
		wordline(&b, &s, 4, 10);
		if (step >= i + 3)
			bprintf(&b, "amended at step %d\n", i + 3);
		snprintf(path, sizeof path, "%slog-%03d.txt", i % 10 == 0 && step >= i + 5 ? "renamed/" : "", i);
		put(path, b.p, b.len, 0644);
		free(b.p);
	}
	snprintf(path, sizeof path, "step %d\n", step);
	putstr("step.txt", path, 0644);
}

/* the delta series continued after the first push: steps 52 to 61 */
static void sc_delta_more(int step)
{
	sc_delta(51 + step);
}

static void sc_merge_a(int step)
{
	(void)step;
	puttext("a.txt", 3, 0644);
}

static void sc_merge_b(int step)
{
	(void)step;
	puttext("b.txt", 3, 0644);
}

/* an LFS pointer and two .gitattributes filters; the submodule entry is made with git */
static void sc_notice(int step)
{
	static const char obj[] = "a synthetic large object that was never uploaded\n";
	char hex[65];
	sha256 c;
	buf b = { 0 };

	(void)step;
	sha_init(&c);
	sha_update(&c, obj, sizeof obj - 1);
	sha_hex(&c, hex);
	bprintf(&b, "version https://git-lfs.github.com/spec/v1\noid sha256:%s\nsize %zu\n", hex, sizeof obj - 1);
	put("model.bin", b.p, b.len, 0644);
	putstr(".gitattributes", "*.bin filter=lfs diff=lfs merge=lfs -text\n*.dat filter=synthfilter\n", 0644);
	putstr("plain.dat", "a file a filter would touch; mgit writes it as stored\n", 0644);
	free(b.p);
}

static const struct scenario {
	const char *name;
	int steps;
	void (*fn)(int);
} scenarios[] = {
	{ "start", 1, sc_start }, { "many", 1, sc_many }, { "names", 1, sc_names }, { "empty", 3, sc_empty },
	{ "links", 3, sc_links }, { "binary", 1, sc_binary }, { "big50", 1, sc_big50 }, { "delta", 51, sc_delta },
	{ "history", 210, sc_history }, { "merge-a", 1, sc_merge_a }, { "merge-b", 1, sc_merge_b },
	{ "notice", 1, sc_notice }, { "delta-more", 10, sc_delta_more },
};

static const struct scenario *find(const char *name)
{
	size_t i;

	for (i = 0; i < sizeof scenarios / sizeof *scenarios; i++)
		if (!strcmp(scenarios[i].name, name))
			return &scenarios[i];
	die("no scenario %s", name);
}

static void enter(const char *dir)
{
	if (mkdir(dir, 0755))
		die("mkdir %s: %s", dir, strerror(errno));
	if (chdir(dir))
		die("chdir %s: %s", dir, strerror(errno));
}

/* ---- the refusal cases (each text is put together at run time, so this source itself passes the check) ---- */

static void plant(const char *kind)
{
	char s[128];

	if (!strcmp(kind, "big")) {
		putzeros("over-100MiB.bin", 104857600 + 1);
	} else if (!strcmp(kind, "crlf")) {
		putstr("crlf.txt", "line one\r\nline two\r\n", 0644);
	} else if (!strcmp(kind, "secret")) {
		snprintf(s, sizeof s, "key id %s%s%s\n", "AK", "IA", "SYNTHETIC0TEST00");
		putstr("creds.txt", s, 0644);
	} else if (!strcmp(kind, "email")) {
		snprintf(s, sizeof s, "contact %s%s\n", "someone@", "mail.invalid");
		putstr("contact.txt", s, 0644);
	} else {
		die("no plant %s (big, crlf, secret, email)", kind);
	}
}

/* ---- manifest ---- */

struct entry {
	char *path, *line;
};

static struct entry *ents;
static size_t nents, capents;

static void esc(buf *b, const char *s)
{
	for (; *s; s++) {
		unsigned c = (unsigned char)*s;

		if (c < 0x20 || c == 0x7f || c == '%')
			bprintf(b, "%%%02X", c);
		else
			badd(b, s, 1);
	}
}

static void add_entry(const char *path, buf *line)
{
	if (nents == capents)
		ents = xrealloc(ents, (capents = capents ? 2 * capents : 4096) * sizeof *ents);
	ents[nents].path = strdup(path);
	ents[nents++].line = line->p;
	line->p = NULL;
	line->len = line->cap = 0;
}

static void walk(int dfd, const char *rel)
{
	DIR *d = fdopendir(dfd);
	struct dirent *e;
	int any = 0;

	if (!d)
		die("fdopendir %s: %s", rel, strerror(errno));
	while ((e = readdir(d))) {
		char *path;
		struct stat st;
		buf line = { 0 };

		if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, ".."))
			continue;
		if (!*rel && !strcmp(e->d_name, ".git"))
			continue;
		any = 1;
		path = xmalloc(strlen(rel) + strlen(e->d_name) + 2);
		sprintf(path, "%s%s%s", rel, *rel ? "/" : "", e->d_name);
		if (fstatat(dirfd(d), e->d_name, &st, AT_SYMLINK_NOFOLLOW))
			die("stat %s: %s", path, strerror(errno));
		if (S_ISDIR(st.st_mode)) {
			int sub = openat(dirfd(d), e->d_name, O_RDONLY | O_DIRECTORY);

			if (sub < 0)
				die("open %s: %s", path, strerror(errno));
			walk(sub, path);
		} else if (S_ISLNK(st.st_mode)) {
			char t[4096];
			ssize_t n = readlinkat(dirfd(d), e->d_name, t, sizeof t - 1);

			if (n < 0)
				die("readlink %s: %s", path, strerror(errno));
			t[n] = 0;
			badd(&line, "l - - ", 6);
			esc(&line, t);
			badd(&line, " ", 1);
			esc(&line, path);
			add_entry(path, &line);
		} else if (S_ISREG(st.st_mode)) {
			int fd = openat(dirfd(d), e->d_name, O_RDONLY);
			static unsigned char rb[1 << 16];
			char hex[65];
			sha256 c;
			ssize_t n;

			if (fd < 0)
				die("open %s: %s", path, strerror(errno));
			sha_init(&c);
			while ((n = read(fd, rb, sizeof rb)) > 0)
				sha_update(&c, rb, (size_t)n);
			if (n < 0)
				die("read %s: %s", path, strerror(errno));
			close(fd);
			sha_hex(&c, hex);
			bprintf(&line, "f %03o %lld %s ", st.st_mode & 0777, (long long)st.st_size, hex);
			esc(&line, path);
			add_entry(path, &line);
		} else {
			bprintf(&line, "? %o - - ", st.st_mode);
			esc(&line, path);
			add_entry(path, &line);
		}
		free(path);
	}
	if (!any && *rel) {
		buf line = { 0 };

		badd(&line, "e - - - ", 8);
		esc(&line, rel);
		add_entry(rel, &line);
	}
	closedir(d);
}

static int cmp_ent(const void *a, const void *b)
{
	return strcmp(((const struct entry *)a)->path, ((const struct entry *)b)->path);
}

static void manifest(const char *dir)
{
	int fd = open(dir, O_RDONLY | O_DIRECTORY);
	size_t i;

	if (fd < 0)
		die("open %s: %s", dir, strerror(errno));
	walk(fd, "");
	qsort(ents, nents, sizeof *ents, cmp_ent);
	for (i = 0; i < nents; i++)
		printf("%s\n", ents[i].line);
}

/* ---- relay: stdin to stdout, counting the bytes, for the test's ssh wrapper ---- */

static void relay(const char *log, const char *label)
{
	static char b[1 << 16];
	unsigned long long total = 0;
	FILE *f;

	signal(SIGPIPE, SIG_IGN);

	for (;;) {
		ssize_t n = read(0, b, sizeof b), off = 0;

		if (n < 0 && errno == EINTR)
			continue;
		if (n <= 0)
			break;
		while (off < n) {
			ssize_t w = write(1, b + off, (size_t)(n - off));

			if (w < 0) {
				if (errno == EINTR)
					continue;
				goto done;
			}
			off += w;
		}
		total += (unsigned long long)n;
	}
done:
	close(1);
	if ((f = fopen(log, "a"))) {
		fprintf(f, "%s %llu\n", label, total);
		fclose(f);
	}
}

int main(int argc, char **argv)
{
	if (argc == 5 && !strcmp(argv[1], "tree")) {
		const struct scenario *sc = find(argv[2]);
		int step = atoi(argv[3]);

		if (step < 1 || step > sc->steps)
			die("%s has steps 1 to %d", sc->name, sc->steps);
		enter(argv[4]);
		sc->fn(step);
	} else if (argc == 3 && !strcmp(argv[1], "steps")) {
		printf("%d\n", find(argv[2])->steps);
	} else if (argc == 4 && !strcmp(argv[1], "plant")) {
		if (chdir(argv[3]))
			die("chdir %s: %s", argv[3], strerror(errno));
		plant(argv[2]);
	} else if (argc == 5 && !strcmp(argv[1], "raw")) {
		putrand(argv[2], strtoull(argv[3], NULL, 10), argv[4], 0, 0);
	} else if (argc == 3 && !strcmp(argv[1], "manifest")) {
		manifest(argv[2]);
	} else if (argc == 4 && !strcmp(argv[1], "relay")) {
		relay(argv[2], argv[3]);
	} else {
		fputs("usage: synth tree SCENARIO STEP DIR | steps SCENARIO | plant KIND DIR | raw FILE SIZE NAME |\n"
		      "       manifest DIR | relay LOG LABEL\n",
		      stderr);
		return 2;
	}
	return 0;
}
