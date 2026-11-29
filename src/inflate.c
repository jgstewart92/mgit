/*
 * zlib stream decoder, written from P. Deutsch and J-L. Gailly, 1996, "ZLIB Compressed Data Format Specification
 * version 3.3" (RFC 1950) and P. Deutsch, 1996, "DEFLATE Compressed Data Format Specification version 1.3"
 * (RFC 1951).
 *
 * The output goes straight into the caller's buf, which doubles as the LZ77 window: a distance is checked against
 * what this stream has produced, so no second copy of the output is kept. A Huffman code is decoded through a table
 * indexed by the next few input bits. Codes longer than the table's index fall back to a search over the canonical
 * code (RFC 1951 section 3.2.2), which is short and rare, since a long code stands for a rare symbol.
 *
 * Code sets: an over-subscribed set is refused. An incomplete set is refused except for the one RFC 1951 section
 * 3.2.7 describes, a single code of length one; that form is accepted in every alphabet, and a distance code may
 * also be empty when the block holds only literals. A literal/length set must give end-of-block a code. A dynamic
 * header listing more than 286 literal/length codes or more than 30 distance codes is refused, since symbols
 * 286, 287, 30 and 31 never occur in valid data. Length symbol 284 with all five extra bits set gives 258, by the
 * table's arithmetic.
 *
 * The fixed codes of RFC 1951 section 3.2.6 are built into statics on first use, so no two threads may make the
 * first call at once. Dynamic codes live in the call's own state.
 */
#include <stdint.h>
#include <string.h>
#include "mgit.h"

enum {
	MAXLEN = 15,	/* longest code RFC 1951 allows */
	LBITS = 10,	/* index bits of the literal/length table */
	DBITS = 8,	/* index bits of the distance table */
	CBITS = 7,	/* index bits of the code-length table; its codes are at most 7 bits, so none are long */
	FAST_ROOM = 258 + 16,	/* most the fast loop writes for one symbol: a longest match and a copy's overshoot */
};

/*
 * A table entry. Bits 0-5: the code's length, alone in the low six bits so that a 64-bit shift can take the entry
 * itself as its count. Bits 8-11: how many extra bits follow the code. Bits 12-14: the kind. Bits 16-31: the value,
 * which is a literal byte or code-length symbol, a length or distance base, or, for a long code, the first index
 * bits of the code read most significant bit first.
 */
enum { K_LIT, K_BASE, K_EOB, K_LONG, K_BAD };
#define ENT(kind, extra, value) ((uint32_t)(value) << 16 | (uint32_t)(kind) << 12 | (uint32_t)(extra) << 8)
#define E_LEN(e) ((e) & 63)
#define E_EXTRA(e) ((e) >> 8 & 15)
#define E_KIND(e) ((e) >> 12 & 7)
#define E_VAL(e) ((e) >> 16)

/* RFC 1951 section 3.2.5: bases and extra bits of length symbols 257-285 and distance symbols 0-29. */
static const uint16_t len_base[29] = { 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67,
				       83, 99, 115, 131, 163, 195, 227, 258 };
static const unsigned char len_extra[29] = { 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4,
					     5, 5, 5, 5, 0 };
static const uint16_t dist_base[30] = { 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769,
					1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 };
static const unsigned char dist_extra[30] = { 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10,
					      11, 11, 12, 12, 13, 13 };
/* RFC 1951 section 3.2.7: the order in which code-length code lengths are sent. */
static const unsigned char cl_order[19] = { 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };

/*
 * A canonical Huffman code. fast has 1 << bits entries. first, count and start describe each code length: the
 * numeric value of its first code, how many codes it has, and where they begin in ent, which holds every code's
 * entry in canonical order (by length, then by symbol).
 */
struct code {
	uint32_t *fast;
	unsigned bits;
	unsigned first[MAXLEN + 1], count[MAXLEN + 1], start[MAXLEN + 1];
	uint32_t ent[288];
};

/*
 * One call's state. The bit buffer bb holds nb bits, next bit lowest; ghost of them are zeros past the input's end.
 * This stream's output runs from start to pos in out; lim is start plus the caller's maximum, and capmax the most
 * buffer the stream can need.
 */
struct inf {
	const unsigned char *in, *end;
	uint64_t bb;
	unsigned nb, ghost;
	buf *out;
	size_t start, pos, lim, capmax;
	struct code lit, dist, cl;
	uint32_t lfast[1 << LBITS], dfast[1 << DBITS], cfast[1 << CBITS];
};

static uint32_t fixed_lfast[1 << LBITS], fixed_dfast[1 << DBITS];
static struct code fixed_lit, fixed_dist;

static uint32_t tmpl_cl(unsigned s)
{
	return ENT(K_LIT, 0, s);
}

static uint32_t tmpl_lit(unsigned s)
{
	if (s < 256)
		return ENT(K_LIT, 0, s);
	if (s == 256)
		return ENT(K_EOB, 0, 0);
	if (s < 286)
		return ENT(K_BASE, len_extra[s - 257], len_base[s - 257]);
	return ENT(K_BAD, 0, 0);
}

static uint32_t tmpl_dist(unsigned s)
{
	return s < 30 ? ENT(K_BASE, dist_extra[s], dist_base[s]) : ENT(K_BAD, 0, 0);
}

/* The low n bits of x (n at most 16) in reverse order: a code is sent most significant bit first. */
static unsigned rev(unsigned x, unsigned n)
{
	x = (x & 0x5555) << 1 | (x >> 1 & 0x5555);
	x = (x & 0x3333) << 2 | (x >> 2 & 0x3333);
	x = (x & 0x0f0f) << 4 | (x >> 4 & 0x0f0f);
	x = (x & 0x00ff) << 8 | (x >> 8 & 0x00ff);
	return x >> (16 - n);
}

/*
 * Builds c over fast (1 << bits entries) from the code lengths of symbols 0 to n-1, 0 meaning unused, assigning
 * codes as RFC 1951 section 3.2.2 does. Returns 0, or -1 for a set the header comment refuses; empty_ok accepts a
 * set with no codes.
 */
static int build(struct code *c, uint32_t *fast, unsigned bits, const unsigned char *len, unsigned n,
		 uint32_t (*tmpl)(unsigned), int empty_ok)
{
	unsigned cnt[MAXLEN + 1] = { 0 }, next[MAXLEN + 1], code = 0, total = 0, size = 1u << bits, s, l, k, i;
	long left = 1;

	for (s = 0; s < n; s++)
		cnt[len[s]]++;
	cnt[0] = 0;
	for (l = 1; l <= MAXLEN; l++) {
		left = 2 * left - (long)cnt[l];
		if (left < 0)
			return -1;
		total += cnt[l];
	}
	if (left > 0 && !(total == 1 && cnt[1] == 1) && !(total == 0 && empty_ok))
		return -1;
	c->fast = fast;
	c->bits = bits;
	for (l = 1, k = 0; l <= MAXLEN; l++) {
		code = (code + cnt[l - 1]) << 1;
		c->first[l] = code;
		c->count[l] = cnt[l];
		c->start[l] = next[l] = k;
		k += cnt[l];
	}
	for (s = 0; s < n; s++)
		if (len[s])
			c->ent[next[len[s]]++] = tmpl(s) | len[s];
	if (left > 0)
		for (i = 0; i < size; i++)
			fast[i] = ENT(K_BAD, 0, 0);
	for (l = 1; l <= MAXLEN; l++)
		for (k = 0; k < cnt[l]; k++) {
			code = c->first[l] + k;
			if (l <= bits) {
				for (i = rev(code, l); i < size; i += 1u << l)
					fast[i] = c->ent[c->start[l] + k];
			} else {
				code >>= l - bits;
				fast[rev(code, bits)] = ENT(K_LONG, 0, code);
			}
		}
	return 0;
}

/*
 * The entry for a code longer than c's index bits, given the K_LONG entry e that its first bits found and at least
 * MAXLEN bits in bb. It extends the code a bit at a time until it falls inside one length's range of codes.
 */
static uint32_t long_code(const struct code *c, uint32_t e, uint64_t bb)
{
	unsigned code = E_VAL(e), l, i;

	for (l = c->bits + 1; l <= MAXLEN; l++) {
		code = code << 1 | (unsigned)(bb >> (l - 1) & 1);
		i = code - c->first[l];
		if (i < c->count[l])
			return c->ent[c->start[l] + i];
	}
	return ENT(K_BAD, 0, 0);
}

static void fixed_init(void)
{
	static int ready;
	unsigned char len[288];

	if (ready)
		return;
	memset(len, 8, 144);
	memset(len + 144, 9, 112);
	memset(len + 256, 7, 24);
	memset(len + 280, 8, 8);
	build(&fixed_lit, fixed_lfast, LBITS, len, 288, tmpl_lit, 0);
	memset(len, 5, 32);
	build(&fixed_dist, fixed_dfast, DBITS, len, 32, tmpl_dist, 0);
	ready = 1;
}

/*
 * Makes room in the output for want more bytes after pos, growing it geometrically, but never past capmax, the
 * most this stream can need. That bound is what lets an output of nearly the stated maximum fit in memory without
 * a doubling overshoot.
 */
static void reserve(struct inf *s, size_t want)
{
	buf *b = s->out;
	size_t need, cap;

	if (want > SIZE_MAX - s->pos)
		die("out of memory");
	need = s->pos + want;
	if (need <= b->cap)
		return;
	cap = b->cap > SIZE_MAX / 2 ? SIZE_MAX : b->cap * 2;
	if (cap < 256)
		cap = 256;
	if (cap > s->capmax)
		cap = s->capmax;
	if (cap < need)
		cap = need;
	b->p = xrealloc(b->p, cap);
	b->cap = cap;
}

/*
 * Tops the bit buffer up to at least 49 bits. Past the end of the input it adds zero bits and counts them in ghost,
 * so that a code near the end can still be looked up; consuming any of them means the input ended early.
 */
static void refill(struct inf *s)
{
	while (s->nb <= 48) {
		if (s->in < s->end)
			s->bb |= (uint64_t)*s->in++ << s->nb;
		else
			s->ghost += 8;
		s->nb += 8;
	}
}

static int drop(struct inf *s, unsigned k)
{
	s->bb >>= k;
	s->nb -= k;
	return s->nb < s->ghost ? -1 : 0;
}

/* The next k bits (k at most 32) as a number, least significant bit first. */
static int getbits(struct inf *s, unsigned k, unsigned *v)
{
	if (s->nb < k)
		refill(s);
	*v = (unsigned)(s->bb & ((UINT64_C(1) << k) - 1));
	return drop(s, k);
}

/* The next symbol of code c, as its entry; -1 for a bit pattern that is no code or a symbol that never occurs. */
static int getsym(struct inf *s, const struct code *c, uint32_t *e)
{
	uint32_t x;

	if (s->nb < MAXLEN)
		refill(s);
	x = c->fast[s->bb & ((1u << c->bits) - 1)];
	if (E_KIND(x) == K_LONG)
		x = long_code(c, x, s->bb);
	if (E_KIND(x) == K_BAD)
		return -1;
	*e = x;
	return drop(s, E_LEN(x));
}

/* Skips to the next byte boundary and hands the whole bytes left in the bit buffer back to the input. */
static int align(struct inf *s)
{
	if (drop(s, s->nb & 7))
		return -1;
	s->in -= (s->nb - s->ghost) >> 3;
	s->bb = 0;
	s->nb = 0;
	s->ghost = 0;
	return 0;
}

/* RFC 1951 section 3.2.4. */
static int stored(struct inf *s)
{
	size_t n;
	unsigned len, nlen;

	if (align(s) || s->end - s->in < 4)
		return -1;
	len = s->in[0] | (unsigned)s->in[1] << 8;
	nlen = s->in[2] | (unsigned)s->in[3] << 8;
	if (len != (~nlen & 0xffff))
		return -1;
	s->in += 4;
	n = len;
	if ((size_t)(s->end - s->in) < n || n > s->lim - s->pos)
		return -1;
	reserve(s, n + 1);
	memcpy(s->out->p + s->pos, s->in, n);
	s->pos += n;
	s->in += n;
	return 0;
}

/* RFC 1951 section 3.2.7: reads the code lengths and builds s->lit and s->dist. */
static int dynamic(struct inf *s)
{
	unsigned char len[286 + 30], cl[19] = { 0 }, fill;
	unsigned hlit, hdist, hclen, n, i, v, rep;
	uint32_t e;

	if (getbits(s, 5, &hlit) || getbits(s, 5, &hdist) || getbits(s, 4, &hclen))
		return -1;
	hlit += 257;
	hdist += 1;
	hclen += 4;
	if (hlit > 286 || hdist > 30)
		return -1;
	for (i = 0; i < hclen; i++) {
		if (getbits(s, 3, &v))
			return -1;
		cl[cl_order[i]] = (unsigned char)v;
	}
	if (build(&s->cl, s->cfast, CBITS, cl, 19, tmpl_cl, 0))
		return -1;
	n = hlit + hdist;
	for (i = 0; i < n;) {
		if (getsym(s, &s->cl, &e))
			return -1;
		v = E_VAL(e);
		if (v < 16) {
			len[i++] = (unsigned char)v;
			continue;
		}
		if (v == 16) {
			if (!i || getbits(s, 2, &rep))
				return -1;
			rep += 3;
			fill = len[i - 1];
		} else if (v == 17) {
			if (getbits(s, 3, &rep))
				return -1;
			rep += 3;
			fill = 0;
		} else {
			if (getbits(s, 7, &rep))
				return -1;
			rep += 11;
			fill = 0;
		}
		if (rep > n - i)
			return -1;
		memset(len + i, fill, rep);
		i += rep;
	}
	if (!len[256])
		return -1;
	if (build(&s->lit, s->lfast, LBITS, len, hlit, tmpl_lit, 0) ||
	    build(&s->dist, s->dfast, DBITS, len + hlit, hdist, tmpl_dist, 1))
		return -1;
	return 0;
}

static uint64_t load64(const unsigned char *p)
{
	return (uint64_t)p[0] | (uint64_t)p[1] << 8 | (uint64_t)p[2] << 16 | (uint64_t)p[3] << 24 |
	       (uint64_t)p[4] << 32 | (uint64_t)p[5] << 40 | (uint64_t)p[6] << 48 | (uint64_t)p[7] << 56;
}

/*
 * Copies a match of len bytes from dist back. For dist of 8 or more it copies whole chunks, which may write up to 15
 * bytes past the match; the caller has made room for that. Each chunk reads only bytes already written.
 */
static void copy_fast(unsigned char *d, size_t dist, unsigned len)
{
	const unsigned char *src = d - dist;
	unsigned char *e = d + len;

	if (dist >= 16) {
		do {
			memcpy(d, src, 16);
			d += 16;
			src += 16;
		} while (d < e);
	} else if (dist >= 8) {
		do {
			memcpy(d, src, 8);
			d += 8;
			src += 8;
		} while (d < e);
	} else if (dist == 1) {
		memset(d, *src, len);
	} else {
		do
			*d++ = *src++;
		while (d < e);
	}
}

/*
 * Decodes symbols while 8 input bytes remain, so that one 8-byte load refills the bit buffer with enough for a whole
 * length and distance (at most 48 bits), and while the buffer has FAST_ROOM bytes of room, so that no write needs a
 * check of its own. The refill keeps nb between 56 and 63 and fills every bit above nb with the input's next bits,
 * which later refills OR in again unchanged; so at least 16 valid bits remain after a symbol, and the next symbol's
 * entry is looked up before the refill rather than after it, keeping the refill off the path from one lookup to the
 * next. The bits above nb are cleared on the way out. Returns 0 at the end of the block, 1 when it stops for input
 * or room, -1 for bad data.
 */
static int fast(struct inf *s, const struct code *lc, const struct code *dc)
{
	const unsigned char *in = s->in, *last = s->end - 8;
	const uint32_t *lt = lc->fast, *dt = dc->fast;
	unsigned char *out = s->out->p;
	uint64_t bb = s->bb;
	size_t pos = s->pos, start = s->start, lim = s->lim, stop, dist;
	unsigned nb = s->nb, len;
	uint32_t e;
	int r = 1;

	stop = s->out->cap - FAST_ROOM;
	if (stop > lim)
		stop = lim;
	if (in > last || pos >= stop)
		return 1;
	bb |= load64(in) << nb;
	in += (63 - nb) >> 3;
	nb |= 56;
	e = lt[bb & ((1u << LBITS) - 1)];
	for (;;) {
		if (E_KIND(e) == K_LONG)
			e = long_code(lc, e, bb);
		if (E_KIND(e) == K_LIT) {
			bb >>= E_LEN(e);
			nb -= E_LEN(e);
			out[pos++] = (unsigned char)E_VAL(e);
		} else if (E_KIND(e) == K_BASE) {
			len = E_VAL(e) + (unsigned)(bb >> E_LEN(e) & ((1u << E_EXTRA(e)) - 1));
			bb >>= E_LEN(e) + E_EXTRA(e);
			nb -= E_LEN(e) + E_EXTRA(e);
			e = dt[bb & ((1u << DBITS) - 1)];
			if (E_KIND(e) == K_LONG)
				e = long_code(dc, e, bb);
			if (E_KIND(e) != K_BASE) {
				r = -1;
				break;
			}
			dist = E_VAL(e) + (size_t)(bb >> E_LEN(e) & ((1u << E_EXTRA(e)) - 1));
			bb >>= E_LEN(e) + E_EXTRA(e);
			nb -= E_LEN(e) + E_EXTRA(e);
			if (dist > pos - start || len > lim - pos) {
				r = -1;
				break;
			}
			copy_fast(out + pos, dist, len);
			pos += len;
		} else {
			r = -1;
			if (E_KIND(e) == K_EOB) {
				bb >>= E_LEN(e);
				nb -= E_LEN(e);
				r = 0;
			}
			break;
		}
		if (in > last || pos >= stop)
			break;
		e = lt[bb & ((1u << LBITS) - 1)];
		bb |= load64(in) << nb;
		in += (63 - nb) >> 3;
		nb |= 56;
	}
	s->in = in;
	s->bb = bb & ((UINT64_C(1) << nb) - 1);
	s->nb = nb;
	s->pos = pos;
	return r;
}

/* Decodes one block's symbols with codes lc and dc, up to and including end-of-block. */
static int codes(struct inf *s, const struct code *lc, const struct code *dc)
{
	const unsigned char *src;
	unsigned char *d;
	unsigned v, len;
	size_t dist;
	uint32_t e;
	int r;

	for (;;) {
		if (s->end - s->in >= 8 && s->pos < s->lim) {
			reserve(s, FAST_ROOM + 1);
			r = fast(s, lc, dc);
			if (r <= 0)
				return r;
		}
		if (getsym(s, lc, &e))
			return -1;
		if (E_KIND(e) == K_LIT) {
			if (s->pos == s->lim)
				return -1;
			reserve(s, 2);
			s->out->p[s->pos++] = (unsigned char)E_VAL(e);
			continue;
		}
		if (E_KIND(e) == K_EOB)
			return 0;
		if (getbits(s, E_EXTRA(e), &v))
			return -1;
		len = E_VAL(e) + v;
		if (getsym(s, dc, &e) || getbits(s, E_EXTRA(e), &v))
			return -1;
		dist = E_VAL(e) + (size_t)v;
		if (dist > s->pos - s->start || len > s->lim - s->pos)
			return -1;
		reserve(s, (size_t)len + 1);
		d = s->out->p + s->pos;
		src = d - dist;
		if (dist >= len)
			memcpy(d, src, len);
		else
			for (v = 0; v < len; v++)
				d[v] = src[v];
		s->pos += len;
	}
}

/*
 * Inflates the zlib stream at the start of in[0..n), appending at most max bytes to out and leaving what out held
 * alone. On success *used is the stream's length, Adler-32 trailer included, and 0 is returned; -1 means a bad
 * header, bad data, an Adler-32 mismatch, input that ends inside the stream, or output past max, and out may then
 * hold part of the output. out stays NUL-terminated. Dies only when memory runs out.
 */
int zlib_inflate_prefix(buf *out, const unsigned char *in, size_t n, size_t max, size_t *used)
{
	struct inf s;
	unsigned final, type;
	uint32_t sum;
	int r = 0;

	if (n < 2 || (in[0] & 15) != 8 || in[0] >> 4 > 7 || (in[0] << 8 | in[1]) % 31 || in[1] & 0x20)
		return -1;
	fixed_init();
	s.in = in + 2;
	s.end = in + n;
	s.bb = 0;
	s.nb = s.ghost = 0;
	s.out = out;
	s.start = s.pos = out->len;
	s.lim = max > SIZE_MAX - s.start ? SIZE_MAX : s.start + max;
	s.capmax = s.lim > SIZE_MAX - FAST_ROOM - 1 ? SIZE_MAX : s.lim + FAST_ROOM + 1;
	reserve(&s, 1);
	do {
		if (getbits(&s, 1, &final) || getbits(&s, 2, &type))
			r = -1;
		else if (type == 0)
			r = stored(&s);
		else if (type == 1)
			r = codes(&s, &fixed_lit, &fixed_dist);
		else if (type == 2)
			r = dynamic(&s) ? -1 : codes(&s, &s.lit, &s.dist);
		else
			r = -1;
	} while (!r && !final);
	if (!r && (align(&s) || s.end - s.in < 4))
		r = -1;
	if (!r) {
		sum = (uint32_t)s.in[0] << 24 | (uint32_t)s.in[1] << 16 | (uint32_t)s.in[2] << 8 | s.in[3];
		if (adler32(out->p + s.start, s.pos - s.start) != sum)
			r = -1;
		else
			*used = (size_t)(s.in + 4 - in);
	}
	out->len = s.pos;
	out->p[s.pos] = 0;
	return r;
}

/* zlib_inflate_prefix with no limit, for input that must be exactly one stream. */
int zlib_inflate(buf *out, const unsigned char *in, size_t n)
{
	size_t used;

	return zlib_inflate_prefix(out, in, n, SIZE_MAX, &used) || used != n ? -1 : 0;
}
