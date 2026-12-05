#define _DEFAULT_SOURCE
#include "mgit.h"

#include <dirent.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static const char *const names[] = { NULL, "commit", "tree", "blob", "tag" };

const char *type_name(int type)
{
	return type >= OBJ_COMMIT && type <= OBJ_TAG ? names[type] : "unknown";
}

int type_from_name(const char *s, size_t n)
{
	int t;

	for (t = OBJ_COMMIT; t <= OBJ_TAG; t++)
		if (strlen(names[t]) == n && !memcmp(names[t], s, n))
			return t;
	return 0;
}

/* "<type> <size>\0", returning its length including the NUL. */
static size_t header(char hdr[32], int type, size_t n)
{
	return (size_t)snprintf(hdr, 32, "%s %zu", type_name(type), n) + 1;
}

void object_hash(int type, const void *data, size_t n, unsigned char id[20])
{
	char hdr[32];
	size_t hl = header(hdr, type, n);
	mk_sha1_ctx c;

	mk_sha1_init(&c);
	mk_sha1_update(&c, hdr, hl);
	mk_sha1_update(&c, data, n);
	mk_sha1_final(&c, id);
}

static char *object_path(const unsigned char id[20])
{
	char hex[41];
	buf b = { 0 };

	id_to_hex(id, hex);
	buf_printf(&b, "%s/objects/%.2s/%s", git_dir, hex, hex + 2);
	return (char *)b.p;
}

/*
 * object_write puts an object's bytes under a temporary name in its folder, with no flush of its own, and holds it
 * there: disk_sync() renames each held object into place once a flush has put the bytes on disk, so a power cut never
 * leaves an object file short of its bytes, and one flush covers them all. Until then this process reads a held
 * object from its temporary name. A command that dies leaves none behind; a signal or a power cut can leave tmp_obj_
 * files, which git fsck passes over and git prune removes.
 */
static struct held {
	unsigned char id[20];
	char *tmp, *path;
} *held;
static size_t nheld, held_cap;
static struct idset held_ids;

static void held_drop(void)
{
	size_t i;

	for (i = 0; i < nheld; i++)
		if (held[i].tmp)
			unlink(held[i].tmp);
}

static void hold(const unsigned char id[20], char *tmp, char *path)
{
	static int armed;

	if (!armed) {
		atexit(held_drop);
		armed = 1;
	}
	if (nheld == held_cap) {
		held_cap = held_cap ? held_cap * 2 : 64;
		held = xrealloc(held, held_cap * sizeof *held);
	}
	memcpy(held[nheld].id, id, 20);
	held[nheld].tmp = tmp;
	held[nheld].path = path;
	nheld++;
	idset_add(&held_ids, id);
}

static const char *held_tmp(const unsigned char id[20])
{
	size_t i;

	if (idset_has(&held_ids, id))
		for (i = 0; i < nheld; i++)
			if (!memcmp(held[i].id, id, 20))
				return held[i].tmp;
	return NULL;
}

size_t objects_held(void)
{
	return nheld;
}

size_t objects_place(void)
{
	size_t i, n = nheld;

	for (i = 0; i < n; i++) {
		if (rename(held[i].tmp, held[i].path))
			die("cannot rename %s to %s: %s", held[i].tmp, held[i].path, strerror(errno));
		free(held[i].tmp);
		held[i].tmp = NULL;
		disk_changed(held[i].path);
		free(held[i].path);
	}
	nheld = 0;
	idset_free(&held_ids);
	return n;
}

void object_write(int type, const void *data, size_t n, unsigned char id[20])
{
	char hdr[32], *path, *dir, *tmp;
	buf raw = { 0 }, z = { 0 };
	int fd;

	object_hash(type, data, n, id);
	path = object_path(id);
	if (access(path, F_OK) == 0 || held_tmp(id) || pack_has(id)) {
		free(path);
		return;
	}
	buf_add(&raw, hdr, header(hdr, type, n));
	buf_add(&raw, data, n);
	zlib_compress(&z, raw.p, raw.len);
	buf_free(&raw);

	dir = xstrndup(path, strlen(path) - 39);
	if (!mkdir(dir, 0777))
		disk_changed(dir);
	else if (errno != EEXIST)
		die("cannot create %s: %s", dir, strerror(errno));
	tmp = path_join(dir, "tmp_obj_XXXXXX");
	fd = mkstemp(tmp);
	if (fd < 0)
		die("cannot create %s: %s", tmp, strerror(errno));
	write_all(fd, z.p, z.len, tmp);
	if (fchmod(fd, 0444) || close(fd))
		die("cannot write %s: %s", tmp, strerror(errno));
	disk_changed(tmp);
	hold(id, tmp, path);
	buf_free(&z);
	free(dir);
}

/* Dies unless the content hashes to id. */
void object_check(const unsigned char id[20], int type, const buf *b)
{
	unsigned char check[20];
	char hex[41];

	object_hash(type, b->p, b->len, check);
	if (memcmp(check, id, 20)) {
		id_to_hex(id, hex);
		die("corrupt packed object %s: hash mismatch", hex);
	}
}

/* Returns -1 if no loose object has this id; dies if one does but is corrupt. out receives the content. */
int loose_read(const unsigned char id[20], int *type, buf *out)
{
	char *path = object_path(id);
	buf z = { 0 }, raw = { 0 };
	unsigned char *nul, *p, check[20];
	size_t size = 0, hl;
	mk_sha1_ctx c;
	int t;

	if (read_file(path, &z)) {
		const char *t = errno == ENOENT ? held_tmp(id) : NULL;

		if (!t || read_file(t, &z)) {
			if (errno != ENOENT)
				die("cannot read %s: %s", t ? t : path, strerror(errno));
			free(path);
			buf_free(&z);
			return -1;
		}
	}
	if (zlib_inflate(&raw, z.p, z.len))
		die("corrupt object %s: bad zlib stream", path);
	buf_free(&z);
	nul = raw.len ? memchr(raw.p, 0, raw.len) : NULL;
	p = nul ? memchr(raw.p, ' ', (size_t)(nul - raw.p)) : NULL;
	t = p ? type_from_name((char *)raw.p, (size_t)(p - raw.p)) : 0;
	if (!t || p + 1 == nul)
		die("corrupt object %s: bad header", path);
	for (p++; p < nul; p++) {
		if (*p < '0' || *p > '9' || size > (SIZE_MAX - 9) / 10)
			die("corrupt object %s: bad header", path);
		size = size * 10 + (size_t)(*p - '0');
	}
	hl = (size_t)(nul - raw.p) + 1;
	if (raw.len - hl != size)
		die("corrupt object %s: size mismatch", path);
	mk_sha1_init(&c);
	mk_sha1_update(&c, raw.p, raw.len);
	mk_sha1_final(&c, check);
	if (memcmp(check, id, 20))
		die("corrupt object %s: hash mismatch", path);
	memmove(raw.p, raw.p + hl, size);
	raw.len = size;
	raw.p[size] = 0;
	buf_free(out);
	*out = raw;
	*type = t;
	free(path);
	return 0;
}

/* Returns -1 if the object is absent; dies if it is present but corrupt. out receives the content. */
int object_read(const unsigned char id[20], int *type, buf *out)
{
	if (!loose_read(id, type, out))
		return 0;
	if (pack_read(id, type, out))
		return -1;
	object_check(id, *type, out);
	return 0;
}

void object_read_or_die(const unsigned char id[20], int *type, buf *out)
{
	char hex[41];

	if (!object_read(id, type, out))
		return;
	id_to_hex(id, hex);
	die("object %s not found", hex);
}

int object_exists(const unsigned char id[20])
{
	char *path = object_path(id);
	int r = access(path, F_OK) == 0 || held_tmp(id);

	free(path);
	return r || pack_has(id);
}

struct hits {
	unsigned char first[20];
	int count;
};

/* An object can be both loose and packed, or in two packs; only a second distinct id makes a prefix ambiguous. */
static void hit(const unsigned char id[20], void *ctx)
{
	struct hits *h = ctx;

	if (h->count && !memcmp(h->first, id, 20))
		return;
	if (!h->count)
		memcpy(h->first, id, 20);
	h->count++;
}

/* hex is lowercase, 4 to 39 digits. Returns the number of distinct matching objects (2 means two or more); id is the first. */
int object_by_prefix(const char *hex, size_t n, unsigned char id[20])
{
	struct hits h = { { 0 }, 0 };
	buf path = { 0 };
	DIR *d;
	struct dirent *de;
	char full[41];
	unsigned char lid[20];

	buf_printf(&path, "%s/objects/%.2s", git_dir, hex);
	d = opendir((char *)path.p);
	buf_free(&path);
	while (d && (de = readdir(d))) {
		if (strlen(de->d_name) != 38 || memcmp(de->d_name, hex + 2, n - 2) || !is_hex(de->d_name, 38))
			continue;
		memcpy(full, hex, 2);
		memcpy(full + 2, de->d_name, 39);
		if (!hex_to_id(full, lid))
			hit(lid, &h);
	}
	if (d)
		closedir(d);
	pack_prefix(hex, n, hit, &h);
	memcpy(id, h.first, 20);
	return h.count > 1 ? 2 : h.count;
}
