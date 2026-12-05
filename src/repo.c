#define _DEFAULT_SOURCE
#include "mgit.h"

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <signal.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include <unistd.h>

char *git_dir, *work_tree;

/* Finds the repository holding the current directory: 0, or -1 when there is none up to /. */
int repo_try_find(void)
{
	char cwd[PATH_MAX], *slash;
	struct stat st;

	if (!getcwd(cwd, sizeof cwd))
		die("cannot get current directory: %s", strerror(errno));
	for (;;) {
		char *g = path_join(strcmp(cwd, "/") ? cwd : "", ".git");
		char *head = path_join(g, "HEAD");
		int found = stat(head, &st) == 0;

		free(head);
		if (found) {
			git_dir = g;
			work_tree = xstrdup(cwd);
			return 0;
		}
		if (lstat(g, &st) == 0 && !S_ISDIR(st.st_mode))
			die("%s is a file; linked worktrees and submodules are not supported", g);
		free(g);
		if (!strcmp(cwd, "/"))
			return -1;
		slash = strrchr(cwd, '/');
		slash[slash == cwd] = 0;
	}
}

void repo_find(void)
{
	if (repo_try_find())
		die("not a git repository (or any parent up to /)");
}

/*
 * A config file as git writes it: [section] and [section "subsection"] headers (the section's case ignored, the
 * subsection's kept), key = value with values in any mix of plain and quoted parts, the escapes \" \\ \n \t \b,
 * comments after # or ; outside quotes, and backslash-newline continuations. Calls fn for each value (an empty
 * value for a valueless boolean). No includes. A file that cannot be read counts as empty.
 */
typedef void config_fn(const char *section, const char *sub, const char *key, const char *value, void *ctx);

static void config_parse(const char *path, config_fn *fn, void *ctx)
{
	buf b = { 0 }, sec = { 0 }, sub = { 0 }, val = { 0 }, key = { 0 };
	char *p;
	int have_sub = 0;

	if (read_file(path, &b)) {
		buf_free(&b);
		return;
	}
	if (memchr(b.p, 0, b.len))
		goto bad;
	buf_adds(&sec, "");
	p = (char *)b.p;
	if (b.len >= 3 && !memcmp(p, "\357\273\277", 3))
		p += 3;
	for (; *p;) {
		int quoted = 0;
		size_t trim;

		while (isspace((unsigned char)*p))
			p++;
		if (!*p)
			break;
		if (*p == '#' || *p == ';') {
			while (*p && *p != '\n')
				p++;
			continue;
		}
		if (*p == '[') {
			char *dot;

			sec.len = sub.len = 0;
			have_sub = 0;
			for (p++; isalnum((unsigned char)*p) || *p == '-' || *p == '.'; p++)
				buf_addc(&sec, tolower((unsigned char)*p));
			buf_adds(&sec, "");
			if (!sec.len)
				goto bad;
			if (*p == ' ' || *p == '\t') {
				while (*p == ' ' || *p == '\t')
					p++;
				if (*p++ != '"')
					goto bad;
				for (; *p && *p != '"' && *p != '\n'; p++) {
					if (*p == '\\' && p[1] && p[1] != '\n')
						p++;
					buf_addc(&sub, *p);
				}
				if (*p++ != '"')
					goto bad;
				buf_adds(&sub, "");
				have_sub = 1;
			}
			if ((dot = strchr((char *)sec.p, '.'))) {
				buf joined = { 0 };

				buf_adds(&joined, dot + 1);
				if (have_sub) {
					buf_addc(&joined, '.');
					buf_add(&joined, sub.p, sub.len);
				}
				buf_free(&sub);
				sub = joined;
				sec.len = (size_t)(dot - (char *)sec.p);
				*dot = 0;
				have_sub = 1;
			}
			if (*p++ != ']')
				goto bad;
			continue;
		}
		if (!isalpha((unsigned char)*p))
			goto bad;
		key.len = 0;
		for (; isalnum((unsigned char)*p) || *p == '-'; p++)
			buf_addc(&key, tolower((unsigned char)*p));
		buf_adds(&key, "");
		while (*p == ' ' || *p == '\t' || *p == '\r')
			p++;
		val.len = 0;
		buf_adds(&val, "");
		trim = 0;
		if (*p == '=') {
			for (p++; *p == ' ' || *p == '\t'; p++)
				;
		} else if (*p && *p != '\n' && *p != '#' && *p != ';') {
			goto bad;
		}
		for (; *p && *p != '\n'; p++) {
			if (!quoted && (*p == '#' || *p == ';')) {
				while (*p && *p != '\n')
					p++;
				break;
			}
			if (*p == '"') {
				quoted = !quoted;
				trim = val.len;
				continue;
			}
			if (*p == '\\') {
				p++;
				if (!*p)
					break;
				if (*p == '\r' && p[1] == '\n')
					p++;
				if (*p == '\n')
					continue;
				if (!strchr("ntb\\\"", *p))
					goto bad;
				buf_addc(&val, *p == 'n' ? '\n' : *p == 't' ? '\t' : *p == 'b' ? '\b' : *p);
				trim = val.len;
				continue;
			}
			buf_addc(&val, *p);
			if (quoted || !isspace((unsigned char)*p))
				trim = val.len;
		}
		if (quoted)
			goto bad;
		val.len = trim;
		val.p[val.len] = 0;
		fn((char *)sec.p, have_sub ? (char *)sub.p : NULL, (char *)key.p, (char *)val.p, ctx);
	}
	buf_free(&b);
	buf_free(&sec);
	buf_free(&sub);
	buf_free(&val);
	buf_free(&key);
	return;
bad:
	die("bad config in file %s", path);
}

struct config_query {
	const char *section, *sub, *key;
	char *res;
};

static void config_match(const char *section, const char *sub, const char *key, const char *value, void *ctx)
{
	struct config_query *q = ctx;

	if (strcasecmp(section, q->section) || strcasecmp(key, q->key) || (q->sub ? !sub || strcmp(sub, q->sub) : !!sub))
		return;
	free(q->res);
	q->res = xstrdup(value);
}

/*
 * The config files in git's order of precedence: the repository's, then .gitconfig in the home directory, then
 * $XDG_CONFIG_HOME/git/config, else .config/git/config in the home directory (XDG_CONFIG_HOME unset or empty).
 * No system file.
 */
static void config_paths(char *paths[3])
{
	const char *home = getenv("HOME"), *xdg = getenv("XDG_CONFIG_HOME");

	paths[0] = git_dir ? path_join(git_dir, "config") : NULL;
	paths[1] = home ? path_join(home, ".gitconfig") : NULL;
	paths[2] = xdg && *xdg ? path_join(xdg, "git/config") : home ? path_join(home, ".config/git/config") : NULL;
}

/*
 * section.sub.key (sub NULL for none) from the first file that sets it, the last value there winning, over the files
 * the mask names: 1 the repository's, 2 the home directory's .gitconfig, 4 $XDG_CONFIG_HOME/git/config.
 */
char *config_get_in(const char *section, const char *sub, const char *key, int files)
{
	struct config_query q = { section, sub, key, NULL };
	char *paths[3];
	int i;

	config_paths(paths);
	for (i = 0; i < 3; i++) {
		if (!q.res && paths[i] && files & (1 << i))
			config_parse(paths[i], config_match, &q);
		free(paths[i]);
	}
	return q.res;
}

char *config_get_sub(const char *section, const char *sub, const char *key)
{
	return config_get_in(section, sub, key, 7);
}

char *config_get(const char *section, const char *key)
{
	return config_get_sub(section, NULL, key);
}

struct config_all {
	const char *section, *sub, *key;
	char **v;
	size_t n;
};

static void config_collect(const char *section, const char *sub, const char *key, const char *value, void *ctx)
{
	struct config_all *q = ctx;

	if (strcasecmp(section, q->section) || strcasecmp(key, q->key) || (q->sub ? !sub || strcmp(sub, q->sub) : !!sub))
		return;
	q->v = xrealloc(q->v, (q->n + 1) * sizeof *q->v);
	q->v[q->n++] = xstrdup(value);
}

/* Every value of a multi-valued key (remote.NAME.fetch), in the order git reads them: the global files, then the repository's. */
char **config_get_all(const char *section, const char *sub, const char *key, size_t *count)
{
	struct config_all q = { section, sub, key, NULL, 0 };
	char *paths[3];
	int i;

	config_paths(paths);
	for (i = 2; i >= 0; i--) {
		if (paths[i])
			config_parse(paths[i], config_collect, &q);
		free(paths[i]);
	}
	*count = q.n;
	return q.v;
}

struct config_subs {
	const char *section;
	char **v;
	size_t n;
};

static void config_sub(const char *section, const char *sub, const char *key, const char *value, void *ctx)
{
	struct config_subs *s = ctx;
	size_t i;

	(void)key;
	(void)value;
	if (!sub || strcasecmp(section, s->section))
		return;
	for (i = 0; i < s->n; i++)
		if (!strcmp(s->v[i], sub))
			return;
	s->v = xrealloc(s->v, (s->n + 1) * sizeof *s->v);
	s->v[s->n++] = xstrdup(sub);
}

static int cmp_name(const void *a, const void *b)
{
	return strcmp(*(char *const *)a, *(char *const *)b);
}

/* The subsections of section that hold a value in any config file, sorted (git remote lists remotes this way). */
char **config_subsections(const char *section, size_t *count)
{
	struct config_subs s = { section, NULL, 0 };
	char *paths[3];
	int i;

	config_paths(paths);
	for (i = 0; i < 3; i++) {
		if (paths[i])
			config_parse(paths[i], config_sub, &s);
		free(paths[i]);
	}
	if (s.n)
		qsort(s.v, s.n, sizeof *s.v, cmp_name);
	*count = s.n;
	return s.v;
}

/*
 * What SIGINT, SIGTERM or SIGHUP removes before the process ends (the DOOM_ slots in mgit.h). A slot's path is read
 * by the handler only while live[slot] is set, and it is set only once the path is whole, so a signal while a slot
 * changes removes nothing rather than a name made of the old path and the new.
 */
static char doomed[DOOM_SLOTS][PATH_MAX];
static volatile sig_atomic_t live[DOOM_SLOTS];

static void doomed_signal(int sig)
{
	size_t i;

	for (i = 0; i < DOOM_SLOTS; i++)
		if (live[i])
			unlink(doomed[i]);
	signal(sig, SIG_DFL);
	raise(sig);
}

/*
 * Sets what slot names for removal on a signal (path NULL clears it; so does a path of PATH_MAX bytes or more). The
 * first call installs the handlers, except for a signal that is already ignored.
 */
void remove_if_killed(int slot, const char *path)
{
	static const int sigs[] = { SIGINT, SIGTERM, SIGHUP };
	static int armed;
	size_t i;

	if (!armed) {
		for (i = 0; i < sizeof sigs / sizeof *sigs; i++) {
			struct sigaction old;

			if (!sigaction(sigs[i], NULL, &old) && old.sa_handler != SIG_IGN)
				signal(sigs[i], doomed_signal);
		}
		armed = 1;
	}
	live[slot] = 0;
	atomic_signal_fence(memory_order_seq_cst);
	if (path && strlen(path) < sizeof doomed[slot]) {
		strcpy(doomed[slot], path);
		atomic_signal_fence(memory_order_seq_cst);
		live[slot] = 1;
	}
}

/* rename(from, to), with slot moved from the one name to the other while SIGINT, SIGTERM and SIGHUP wait. */
int rename_if_killed(int slot, const char *from, const char *to)
{
	sigset_t sigs, old;
	int r;

	sigemptyset(&sigs);
	sigaddset(&sigs, SIGINT);
	sigaddset(&sigs, SIGTERM);
	sigaddset(&sigs, SIGHUP);
	sigprocmask(SIG_BLOCK, &sigs, &old);
	r = rename(from, to);
	if (!r)
		remove_if_killed(slot, to);
	sigprocmask(SIG_SETMASK, &old, NULL);
	return r;
}

/* The lock slot holding path, or -1 */
static int lock_slot(const char *path)
{
	int i;

	for (i = DOOM_LOCK; i < DOOM_SLOTS; i++)
		if (live[i] && !strcmp(doomed[i], path))
			return i;
	return -1;
}

/* Removes path, a lock this process holds. */
void lock_drop(const char *path)
{
	int i = lock_slot(path);

	if (i >= 0) {
		live[i] = 0;
		unlink(path);
	}
}

static void locks_drop(void)
{
	int i;

	for (i = DOOM_LOCK; i < DOOM_SLOTS; i++)
		if (live[i]) {
			live[i] = 0;
			unlink(doomed[i]);
		}
}

/*
 * Creates path as a lock file (O_EXCL), held until lock_done: an exit, a die, or SIGINT, SIGTERM or SIGHUP before then
 * removes it, as git does its lock files. Returns the open descriptor, or -1 with errno set (EEXIST: the lock exists).
 */
int lock_take(const char *path)
{
	static int armed;
	int fd, i;

	if (!armed) {
		atexit(locks_drop);
		armed = 1;
	}
	for (i = DOOM_LOCK; i < DOOM_SLOTS && live[i]; i++)
		;
	if (i == DOOM_SLOTS)
		die("more than %d locks held at once", DOOM_SLOTS - DOOM_LOCK);
	fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0666);
	if (fd >= 0)
		remove_if_killed(i, path);
	return fd;
}

/* The lock at path was renamed into place: no longer this process's to remove. */
void lock_done(const char *path)
{
	int i = lock_slot(path);

	if (i >= 0)
		live[i] = 0;
}

/* Appends text to the repository's config, through config.lock as git does. */
void config_append(const char *text)
{
	char *path = path_join(git_dir, "config"), *lock = path_join(git_dir, "config.lock");
	buf b = { 0 };
	int fd = lock_take(lock);

	if (fd < 0)
		die("cannot lock %s: %s", path, strerror(errno));
	if (read_file(path, &b) && errno != ENOENT) {
		lock_drop(lock);
		die("cannot read %s: %s", path, strerror(errno));
	}
	if (b.len && b.p[b.len - 1] != '\n')
		buf_addc(&b, '\n');
	buf_adds(&b, text);
	write_all(fd, b.p, b.len, lock);
	if (close(fd))
		die("cannot write %s: %s", path, strerror(errno));
	disk_changed(lock);
	disk_sync();
	if (rename(lock, path))
		die("cannot write %s: %s", path, strerror(errno));
	lock_done(lock);
	disk_changed(path);
	buf_free(&b);
	free(lock);
	free(path);
}

/* The rules of git check-ref-format, which also keep ref lookups inside the git directory. */
int refname_ok(const char *name)
{
	const char *p, *comp = name;
	size_t n = strlen(name);

	if (!n || name[0] == '/' || name[n - 1] == '/' || name[n - 1] == '.' || !strcmp(name, "@") ||
	    strstr(name, "..") || strstr(name, "@{") || strstr(name, "//"))
		return 0;
	for (p = name;; p++) {
		if (*p == '/' || !*p) {
			if (*comp == '.' || (p - comp >= 5 && !memcmp(p - 5, ".lock", 5)))
				return 0;
			if (!*p)
				return 1;
			comp = p + 1;
		} else if ((unsigned char)*p < 0x20 || *p == 0x7f || strchr(" ~^:?*[\\", *p)) {
			return 0;
		}
	}
}

static int read_loose(const char *name, buf *b)
{
	char *path = path_join(git_dir, name);
	int r = read_file(path, b);

	if (r && errno != ENOENT && errno != EISDIR && errno != ENOTDIR)
		die("cannot read %s: %s", path, strerror(errno));
	free(path);
	if (!r)
		while (b->len && isspace(b->p[b->len - 1]))
			b->p[--b->len] = 0;
	return r;
}

static int packed_lookup(const char *name, unsigned char id[20])
{
	char *path = path_join(git_dir, "packed-refs"), *line, *next;
	size_t n = strlen(name);
	buf b = { 0 };
	int r = -1;

	if (read_file(path, &b)) {
		if (errno != ENOENT)
			die("cannot read %s: %s", path, strerror(errno));
	} else {
		for (line = (char *)b.p; line && r; line = next) {
			next = strchr(line, '\n');
			if (next)
				*next++ = 0;
			if (strlen(line) == 41 + n && line[40] == ' ' && !strcmp(line + 41, name) && !hex_to_id(line, id))
				r = 0;
		}
	}
	buf_free(&b);
	free(path);
	return r;
}

/*
 * Resolves a ref, following symbolic refs, loose file first and then packed-refs. -1 if it does not exist; dies on a
 * malformed ref, a symbolic ref to a name refname_ok refuses, or a chain of 5 symbolic refs.
 */
int ref_read(const char *name, unsigned char id[20])
{
	char *cur = xstrdup(name);
	int depth, r;

	for (depth = 0; depth < 5; depth++) {
		buf b = { 0 };

		if (read_loose(cur, &b)) {
			buf_free(&b);
			r = packed_lookup(cur, id);
			free(cur);
			return r;
		}
		if (!strncmp((char *)b.p, "ref: ", 5)) {
			free(cur);
			cur = xstrdup((char *)b.p + 5);
			buf_free(&b);
			if (!refname_ok(cur))
				die("bad symbolic ref in %s", name);
			continue;
		}
		if (b.len != 40 || hex_to_id((char *)b.p, id))
			die("bad ref %s", cur);
		buf_free(&b);
		free(cur);
		return 0;
	}
	die("symbolic ref loop at %s", name);
}

/* The ref HEAD points at, or NULL when HEAD is detached. */
char *head_symref(void)
{
	buf b = { 0 };
	char *r = NULL;

	if (read_loose("HEAD", &b))
		die("cannot read HEAD");
	if (!strncmp((char *)b.p, "ref: ", 5))
		r = xstrdup((char *)b.p + 5);
	buf_free(&b);
	if (r && !refname_ok(r))
		die("bad symbolic ref in HEAD");
	return r;
}

/*
 * ref_update in two steps, for a command that changes other things in between and must not start on them unless the
 * ref can move: ref_lock makes name.lock (and the directories it needs) and checks the ref as ref_update does, old_id
 * NULL meaning the ref must not exist yet, unless any is set; it dies, the lock removed and nothing else changed, when
 * the lock is held or the check fails. ref_commit writes value and a newline through the lock and renames it into
 * place.
 */
void ref_lock(struct ref_lock *l, const char *name, const unsigned char *old_id, int any)
{
	unsigned char cur[20];
	char *p;
	int have;

	l->path = path_join(git_dir, name);
	l->lock = xmalloc(strlen(l->path) + 6);
	sprintf(l->lock, "%s.lock", l->path);
	for (p = l->path + strlen(git_dir) + 1; (p = strchr(p, '/')); p++) {
		*p = 0;
		if (!mkdir(l->path, 0777))
			disk_changed(l->path);
		else if (errno != EEXIST)
			die("cannot create %s: %s", l->path, strerror(errno));
		*p = '/';
	}
	l->fd = lock_take(l->lock);
	if (l->fd < 0 && errno == EEXIST)
		die("%s exists: another process is updating %s, or the lock is stale", l->lock, name);
	if (l->fd < 0)
		die("cannot create %s: %s", l->lock, strerror(errno));
	if (any)
		return;
	have = ref_read(name, cur) == 0;
	if (old_id ? !have || memcmp(cur, old_id, 20) : have) {
		close(l->fd);
		lock_drop(l->lock);
		if (old_id)
			die("%s moved while this command ran; nothing updated", name);
		die("%s already exists", name);
	}
}

void ref_commit(struct ref_lock *l, const char *value)
{
	write_all(l->fd, value, strlen(value), l->lock);
	write_all(l->fd, "\n", 1, l->lock);
	if (close(l->fd))
		die("cannot write %s: %s", l->lock, strerror(errno));
	disk_changed(l->lock);
	disk_sync();	/* its bytes and every object written so far on disk, those objects in place */
	if (rename(l->lock, l->path))
		die("cannot rename %s: %s", l->lock, strerror(errno));
	lock_done(l->lock);
	disk_changed(l->path);
	free(l->lock);
	free(l->path);
}

/* name (HEAD, or a ref such as refs/remotes/origin/HEAD) as a symbolic ref to target, through name.lock. */
void symref_set(const char *name, const char *target)
{
	struct ref_lock l;
	buf v = { 0 };

	ref_lock(&l, name, NULL, 1);
	buf_printf(&v, "ref: %s", target);
	ref_commit(&l, (char *)v.p);
	buf_free(&v);
}

void head_set_symref(const char *ref)
{
	symref_set("HEAD", ref);
}

/* Compare-and-swap: old_id NULL means the ref must not exist yet. */
void ref_update(const char *name, const unsigned char new_id[20], const unsigned char *old_id)
{
	struct ref_lock l;
	char hex[41];

	ref_lock(&l, name, old_id, 0);
	id_to_hex(new_id, hex);
	ref_commit(&l, hex);
}

/*
 * Appends git's reflog line "<old> <new> <ident>\t<msg>\n" to logs/NAME, so HEAD@{n} and HEAD@{<time>} keep working.
 * As core.logAllRefUpdates says: unset or true creates the log (a repository with a working tree), false only appends
 * to a log that exists. A failed write is reported and does not undo the update.
 */
void reflog_append(const char *name, const unsigned char *old_id, const unsigned char new_id[20], const char *ident,
		   size_t ident_len, const char *msg)
{
	static const unsigned char zero[20];
	char *v = config_get("core", "logallrefupdates"), oh[41], nh[41], *p;
	int create = !v || !strcasecmp(v, "true") || !strcasecmp(v, "always") || !strcasecmp(v, "yes") ||
		     !strcasecmp(v, "on") || !strcmp(v, "1");
	buf path = { 0 }, line = { 0 };
	int fd;

	free(v);
	buf_printf(&path, "%s/logs/%s", git_dir, name);
	if (!create && access((char *)path.p, F_OK))
		goto out;
	for (p = (char *)path.p + strlen(git_dir) + 1; (p = strchr(p, '/')); p++) {
		int r;

		*p = 0;
		r = mkdir((char *)path.p, 0777);
		if (!r)
			disk_changed((char *)path.p);
		*p = '/';
		if (r && errno != EEXIST)
			break;
	}
	id_to_hex(old_id ? old_id : zero, oh);
	id_to_hex(new_id, nh);
	buf_printf(&line, "%s %s %.*s\t%s\n", oh, nh, (int)ident_len, ident, msg);
	objects_on_disk();	/* the line names objects: their names on disk first, as a write is not ordered after names */
	fd = open((char *)path.p, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0666);
	if (fd < 0) {
		warning("cannot append to %s: %s", (char *)path.p, strerror(errno));
		goto out;
	}
	if (write(fd, line.p, line.len) != (ssize_t)line.len)
		warning("cannot append to %s: %s", (char *)path.p, strerror(errno));
	if (close(fd))
		warning("cannot write %s: %s", (char *)path.p, strerror(errno));
	disk_changed((char *)path.p);
out:
	buf_free(&path);
	buf_free(&line);
}

void peel_to_commit(unsigned char id[20])
{
	for (;;) {
		buf b = { 0 };
		char hex[41];
		int type;

		object_read_or_die(id, &type, &b);
		id_to_hex(id, hex);
		if (type == OBJ_COMMIT) {
			buf_free(&b);
			return;
		}
		if (type != OBJ_TAG || b.len < 47 || strncmp((char *)b.p, "object ", 7) || hex_to_id((char *)b.p + 7, id))
			die("%s is a %s, not a commit", hex, type_name(type));
		buf_free(&b);
	}
}

static int nth_parent(unsigned char id[20], unsigned long k)
{
	struct commit c;
	buf b = { 0 };
	int type, r = -1;

	peel_to_commit(id);
	object_read_or_die(id, &type, &b);
	commit_parse(&b, &c);
	if (k >= 1 && k <= (unsigned long)c.nparent) {
		memcpy(id, c.parent[k - 1], 20);
		r = 0;
	}
	free(c.parent);
	buf_free(&b);
	return r;
}

/*
 * Full hex, then git's ref search order, then an abbreviated hex id of 4 to 39 digits (dies when it is ambiguous).
 * The name as given is tried only when it starts with refs/ or is all capitals and underscores (HEAD, FETCH_HEAD).
 */
static int resolve_base(const char *s, unsigned char id[20])
{
	static const char *const rules[] = { "%s", "refs/%s", "refs/tags/%s", "refs/heads/%s",
		"refs/remotes/%s", "refs/remotes/%s/HEAD" };
	size_t n = strlen(s), i;
	char lower[41];
	int r;

	if (n == 40 && is_hex(s, 40))
		return hex_to_id(s, id);
	for (i = 0; i < sizeof rules / sizeof *rules; i++) {
		buf name = { 0 };

		if (i == 0 && strncmp(s, "refs/", 5) && strspn(s, "ABCDEFGHIJKLMNOPQRSTUVWXYZ_") != n)
			continue;
		buf_printf(&name, rules[i], s);
		r = refname_ok((char *)name.p) ? ref_read((char *)name.p, id) : -1;
		buf_free(&name);
		if (!r)
			return 0;
	}
	if (n >= 4 && n < 40 && is_hex(s, n)) {
		for (i = 0; i < n; i++)
			lower[i] = (char)tolower((unsigned char)s[i]);
		lower[n] = 0;
		r = object_by_prefix(lower, n, id);
		if (r > 1)
			die("short object id %s is ambiguous", s);
		return r == 1 ? 0 : -1;
	}
	return -1;
}

/* <base> followed by any of ~N and ^N (N defaults to 1; ^0 peels to the commit). */
int rev_parse(const char *spec, unsigned char id[20])
{
	size_t n = strcspn(spec, "~^");
	char *base = xstrndup(spec, n);
	const char *p = spec + n;
	int r = resolve_base(base, id);

	free(base);
	while (!r && *p) {
		char op = *p++;
		unsigned long k = 1;

		if (op != '~' && op != '^')
			return -1;
		if (isdigit((unsigned char)*p)) {
			char *e;

			k = strtoul(p, &e, 10);
			p = e;
		}
		if (op == '^' && k == 0)
			peel_to_commit(id);
		else if (op == '^')
			r = nth_parent(id, k);
		else
			while (!r && k--)
				r = nth_parent(id, 1);
	}
	return r;
}

static void add_name(char ***names, size_t *n, char *name)
{
	*names = xrealloc(*names, (*n + 1) * sizeof **names);
	(*names)[(*n)++] = name;
}

static void collect(const char *dir, const char *prefix, char ***names, size_t *n)
{
	DIR *d = opendir(dir);
	struct dirent *de;

	if (!d)
		return;
	while ((de = readdir(d))) {
		size_t len = strlen(de->d_name);
		struct stat st;
		char *full, *name;

		if (de->d_name[0] == '.' || (len > 5 && !strcmp(de->d_name + len - 5, ".lock")))
			continue;
		full = path_join(dir, de->d_name);
		name = xmalloc(strlen(prefix) + len + 2);
		sprintf(name, "%s%s", prefix, de->d_name);
		/* a ref is never a symlink in git's format, and following one can loop (a link to its own directory) */
		if (lstat(full, &st))
			st.st_mode = 0;
		if (S_ISLNK(st.st_mode)) {
			free(name);
		} else if (S_ISDIR(st.st_mode)) {
			strcat(name, "/");
			collect(full, name, names, n);
			free(name);
		} else {
			add_name(names, n, name);
		}
		free(full);
	}
	closedir(d);
}

/* Whether a linked worktree (git worktree add) has branch name checked out; git branch marks those with '+'. */
int checked_out_elsewhere(const char *name)
{
	char *dir = path_join(git_dir, "worktrees");
	DIR *d = opendir(dir);
	struct dirent *de;
	int found = 0;

	while (d && !found && (de = readdir(d))) {
		buf head = { 0 }, path = { 0 };

		if (de->d_name[0] == '.')
			continue;
		buf_printf(&path, "%s/%s/HEAD", dir, de->d_name);
		if (!read_file((char *)path.p, &head)) {
			while (head.len && isspace(head.p[head.len - 1]))
				head.p[--head.len] = 0;
			found = !strncmp((char *)head.p, "ref: refs/heads/", 16) && !strcmp((char *)head.p + 16, name);
		}
		buf_free(&head);
		buf_free(&path);
	}
	if (d)
		closedir(d);
	free(dir);
	return found;
}

/* The refs under prefix ("refs/heads/", or "refs/" for all), named without it, loose and packed, sorted and unique. */
char **ref_list(const char *prefix, size_t *count)
{
	char **names = NULL, *dir = path_join(git_dir, prefix), *path = path_join(git_dir, "packed-refs");
	char *line, *next;
	size_t n = 0, i, j, np = strlen(prefix);
	buf b = { 0 };

	collect(dir, "", &names, &n);
	if (!read_file(path, &b)) {
		for (line = (char *)b.p; line; line = next) {
			next = strchr(line, '\n');
			if (next)
				*next++ = 0;
			if (strlen(line) > 41 + np && line[40] == ' ' && !strncmp(line + 41, prefix, np))
				add_name(&names, &n, xstrdup(line + 41 + np));
		}
	}
	buf_free(&b);
	free(dir);
	free(path);
	if (n)
		qsort(names, n, sizeof *names, cmp_name);
	for (i = j = 0; i < n; i++) {
		if (j && !strcmp(names[j - 1], names[i]))
			free(names[i]);
		else
			names[j++] = names[i];
	}
	*count = j;
	return names;
}

/* Branch names (without refs/heads/), loose and packed, sorted and unique. */
char **branch_list(size_t *count)
{
	return ref_list("refs/heads/", count);
}
