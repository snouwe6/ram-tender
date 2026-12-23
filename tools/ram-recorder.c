// Writes down how memory and the drive are really used, so the RAM setup can be
// built on facts: which program files had to come from the drive, for whom and
// when, and how much memory each app holds. Names, sizes and times only, never
// what is in a file, and your own documents are not named at all.
//   ram-recorder FOLDER
// FOLDER/files-DATE.tsv     what was opened, how often, how much of it came from the drive
// FOLDER/samples-DATE.tsv   the whole system every 10 s, each app every minute
// Everything is kept in memory and written every 10 minutes and when it stops.
#define _GNU_SOURCE
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/fanotify.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#ifndef __NR_cachestat
#define __NR_cachestat 451
#endif
enum { FILES = 1 << 16, WAITING = 400, SETTLE = 4, SAMPLE = 10, FLUSH = 600 };
struct range { uint64_t off, len; };
struct cached { uint64_t cache, dirty, writeback, evicted, recently_evicted; };

struct file { // one program and one file it opens
  char *path, program[16];
  dev_t dev; ino_t ino;
  uint32_t opens, cold, boot; // cold: something of it had to be read; boot: in the first two minutes
  uint64_t size, read;        // bytes
  double first;
};
static struct file files[FILES];
static int used;
struct waiting { int fd, file; uint64_t before; double at; };
static struct waiting waiting[WAITING];
static int waits;
static long unseen; // opens we had no room for
static char *samples; static size_t have, room;
static const char *folder;
static volatile sig_atomic_t stopping;
static void on_term(int s) { (void)s; stopping = 1; }

static double boottime(void) { struct timespec t; clock_gettime(CLOCK_BOOTTIME, &t); return t.tv_sec + t.tv_nsec / 1e9; }

static uint64_t in_cache(int fd) { // bytes of it in memory
  struct range r = {0, 0};
  struct cached c = {0};
  return syscall(__NR_cachestat, fd, &r, &c, 0) ? 0 : c.cache * 4096;
}

static int slurp(const char *path, char *to, size_t size) {
  int f = open(path, O_RDONLY | O_CLOEXEC);
  if (f < 0) return to[0] = 0, -1;
  ssize_t n = read(f, to, size - 1);
  close(f);
  to[n > 0 ? n : 0] = 0;
  return n;
}

// Program files and app data keep their names. Anything else at home is "(yours)".
static int name_it(int fd, char *to, size_t size) {
  char link[40];
  snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
  ssize_t n = readlink(link, to, size - 1);
  if (n <= 0) return 0;
  to[n] = 0;
  if (!strncmp(to, "/proc/", 6) || !strncmp(to, "/sys/", 5) || !strncmp(to, "/dev/", 5) || !strncmp(to, "/run/", 5)) return 0;
  if (!strncmp(to, "/home/", 6)) {
    char *in = strchr(to + 6, '/');
    if (!in) return 0;
    if (in[1] != '.') snprintf(to, size, "(yours)");
    else { // ~/.config/app/... : the app's folder is enough
      int parts = 0;
      for (char *p = in + 1; *p; p++) if (*p == '/' && ++parts == 3) { *p = 0; break; }
    }
  }
  return 1;
}

static int find(const char *program, const struct stat *st, const char *path, double t) {
  int yours = path[0] == '(';
  uint64_t h = (yours ? 7 : st->st_ino * 0x9E3779B97F4A7C15ull ^ st->st_dev);
  for (const char *p = program; *p; p++) h = (h ^ (unsigned char)*p) * 0x100000001B3ull;
  for (int i = 0; i < 64; i++) {
    int at = (h + i) & (FILES - 1);
    struct file *f = &files[at];
    if (!f->path) {
      if (used > FILES * 3 / 4) return -1;
      used++;
      f->path = strdup(path);
      snprintf(f->program, sizeof f->program, "%s", program);
      f->dev = yours ? 0 : st->st_dev, f->ino = yours ? 0 : st->st_ino, f->first = t;
      return at;
    }
    if (f->ino == (yours ? 0 : st->st_ino) && f->dev == (yours ? 0 : st->st_dev) && !strcmp(f->program, program)) return at;
  }
  return -1;
}

static void settle(double t, int all) { // some seconds later: how much was read since?
  int kept = 0;
  for (int i = 0; i < waits; i++) {
    struct waiting *w = &waiting[i];
    if (!all && t - w->at < SETTLE) { waiting[kept++] = *w; continue; }
    uint64_t after = in_cache(w->fd);
    if (after > w->before) files[w->file].read += after - w->before, files[w->file].cold++;
    close(w->fd);
  }
  waits = kept;
}

static void opened(int fd, int pid, double t) {
  char path[4096], comm[32], proc[40];
  struct stat st;
  if (fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_size == 0 || !name_it(fd, path, sizeof path)) { close(fd); return; }
  snprintf(proc, sizeof proc, "/proc/%d/comm", pid);
  if (slurp(proc, comm, sizeof comm) <= 0) strcpy(comm, "(gone)");
  comm[strcspn(comm, "\n\t")] = 0;
  int at = find(comm, &st, path, t);
  if (at < 0) { unseen++; close(fd); return; }
  struct file *f = &files[at];
  f->opens++, f->size = st.st_size;
  if (t < 120) f->boot++;
  uint64_t now = in_cache(fd), full = (st.st_size + 4095) & ~4095ull;
  if (now >= full || waits == WAITING) { if (now < full) unseen++; close(fd); return; }
  waiting[waits++] = (struct waiting){fd, at, now, t};
}

static void add(const char *line, int n) {
  if (have + n + 1 > room) {
    char *more = realloc(samples, room = (room + n) * 2);
    if (!more) return;
    samples = more;
  }
  memcpy(samples + have, line, n);
  have += n;
}

static long long field(const char *from, const char *key) {
  size_t n = strlen(key);
  for (const char *p = from; p && *p; p = strchr(p, '\n') ? strchr(p, '\n') + 1 : NULL)
    if (!strncmp(p, key, n) && (p[n] == ' ' || p[n] == ':')) return atoll(p + n + 1);
  return 0;
}

static char text[1 << 16];
static long long stall(const char *path, const char *kind) {
  char *p = slurp(path, text, sizeof text) > 0 ? strstr(text, kind) : NULL;
  p = p ? strstr(p, "total=") : NULL;
  return p ? atoll(p + 6) / 1000 : 0; // ms
}

static void apps(const char *slice, const char *label, long when) {
  DIR *d = opendir(slice);
  if (!d) return;
  for (struct dirent *e; (e = readdir(d));) {
    if (e->d_type != DT_DIR || e->d_name[0] == '.') continue;
    char p[1024], line[700];
    snprintf(p, sizeof p, "%s/%s/memory.stat", slice, e->d_name);
    if (slurp(p, text, sizeof text) <= 0) continue;
    long long anon = field(text, "anon") >> 20, file = field(text, "file") >> 20, back = field(text, "workingset_refault_anon"), reread = field(text, "workingset_refault_file");
    snprintf(p, sizeof p, "%s/%s/memory.swap.current", slice, e->d_name);
    long long swap = slurp(p, text, sizeof text) > 0 ? atoll(text) >> 20 : 0;
    if (anon + file + swap < 5) continue;
    snprintf(p, sizeof p, "%s/%s/memory.low", slice, e->d_name); // ram-tender protects what is on screen
    int shown = slurp(p, text, sizeof text) > 0 ? atoll(text) > (1LL << 30) ? 2 : atoll(text) > 0 : 0;
    int n = snprintf(line, sizeof line, "app\t%ld\t%s\t%.200s\t%lld\t%lld\t%lld\t%lld\t%lld\t%d\n", when, label, e->d_name, anon, file, swap, back, reread, shown);
    add(line, n);
  }
  closedir(d);
}

// The drive with the programs on it: /sys/class/block/NAME/stat.
static const char *drive(void) {
  static char path[400];
  if (*path) return path;
  strcpy(path, "/sys/class/block/dm-0/stat");
  FILE *f = fopen("/proc/self/mountinfo", "re");
  char line[4096], where[1024], source[1024], real[PATH_MAX];
  size_t best = 0;
  while (f && fgets(line, sizeof line, f)) {
    char *after = strstr(line, " - ");
    if (sscanf(line, "%*s %*s %*s %*s %1023s", where) != 1 || !after || sscanf(after, " - %*s %1023s", source) != 1) continue;
    if (source[0] != '/' || (strcmp(where, "/") && strcmp(where, "/nix") && strcmp(where, "/nix/store"))) continue;
    if (strlen(where) >= best && realpath(source, real)) best = strlen(where), snprintf(path, sizeof path, "/sys/class/block/%.300s/stat", strrchr(real, '/') + 1);
  }
  if (f) fclose(f);
  return path;
}

static void sample(int each_app) {
  char line[400];
  long when = time(NULL);
  if (slurp("/proc/meminfo", text, sizeof text) <= 0) return;
  long long free = field(text, "MemFree") >> 10, available = field(text, "MemAvailable") >> 10, cached = field(text, "Cached") >> 10, anon = field(text, "AnonPages") >> 10, shmem = field(text, "Shmem") >> 10, slab = field(text, "Slab") >> 10, gpu = field(text, "GPUActive") >> 10;
  long long orig = 0, held = 0, x, sectors = 0, written = 0;
  if (slurp("/sys/block/zram0/mm_stat", text, sizeof text) > 0) sscanf(text, "%lld %lld %lld", &orig, &x, &held);
  if (slurp(drive(), text, sizeof text) > 0) sscanf(text, "%*s %*s %lld %*s %*s %*s %lld", &sectors, &written);
  long long mem = stall("/proc/pressure/memory", "some"), io = stall("/proc/pressure/io", "some");
  int n = snprintf(line, sizeof line, "all\t%ld\t%.0f\t%lld\t%lld\t%lld\t%lld\t%lld\t%lld\t%lld\t%lld\t%lld\t%lld\t%lld\t%lld\t%lld\n", when, boottime(), free, available, cached, anon, shmem, slab, gpu, orig >> 20, held >> 20, sectors / 2048, written / 2048, mem, io);
  add(line, n);
  if (!each_app) return;
  char path[300];
  DIR *d = opendir("/sys/fs/cgroup/user.slice");
  if (d) {
    for (struct dirent *e; (e = readdir(d));) {
      int uid;
      if (sscanf(e->d_name, "user-%d.slice", &uid) != 1) continue;
      snprintf(path, sizeof path, "/sys/fs/cgroup/user.slice/user-%d.slice/user@%d.service/app.slice", uid, uid);
      apps(path, "app", when);
      snprintf(path, sizeof path, "/sys/fs/cgroup/user.slice/user-%d.slice/user@%d.service/session.slice", uid, uid);
      apps(path, "desktop", when);
    }
    closedir(d);
  }
  apps("/sys/fs/cgroup/system.slice", "system", when);
  apps("/sys/fs/cgroup/machine.slice", "machine", when);
}

static void flush(void) {
  char path[512], tmp[560], day[32], boot[64] = "";
  time_t now = time(NULL);
  strftime(day, sizeof day, "%F", localtime(&now));
  slurp("/proc/sys/kernel/random/boot_id", boot, 9); // one list of files for every start
  if (have) {
    snprintf(path, sizeof path, "%s/samples-%s.tsv", folder, day);
    int f = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0640);
    if (f >= 0) { if (write(f, samples, have) == (ssize_t)have) have = 0; close(f); }
    if (have > 8 << 20) have = 0; // can't be written: don't hoard
  }
  snprintf(path, sizeof path, "%s/files-%s-%s.tsv", folder, day, boot);
  snprintf(tmp, sizeof tmp, "%s.new", path);
  FILE *f = fopen(tmp, "we");
  if (!f) return;
  fchmod(fileno(f), 0640);
  fprintf(f, "# program\topens\tcold\tat boot\tsize KB\tread KB\tfirst s\tpath   (not seen: %ld)\n", unseen);
  for (int i = 0; i < FILES; i++)
    if (files[i].path)
      fprintf(f, "%s\t%u\t%u\t%u\t%llu\t%llu\t%.0f\t%s\n", files[i].program, files[i].opens, files[i].cold, files[i].boot, (unsigned long long)files[i].size >> 10, (unsigned long long)files[i].read >> 10, files[i].first, files[i].path);
  if (fclose(f) == 0) rename(tmp, path);
}

int main(int argc, char **argv) {
  if (argc != 2) return 2;
  folder = argv[1];
  struct sigaction act = {.sa_handler = on_term};
  sigaction(SIGTERM, &act, NULL);
  sigaction(SIGINT, &act, NULL);
  int fan = fanotify_init(FAN_CLASS_NOTIF | FAN_CLOEXEC | FAN_NONBLOCK, O_RDONLY | O_LARGEFILE | O_CLOEXEC | O_NOATIME);
  if (fan < 0) perror("fanotify"); // the samples are still worth having
  else if (fanotify_mark(fan, FAN_MARK_ADD | FAN_MARK_FILESYSTEM, FAN_OPEN, AT_FDCWD, "/nix/store")) perror("watching the drive");
  double next = boottime(), flushed = next;
  long ticks = 0;
  static char events[1 << 15] __attribute__((aligned(8)));
  while (!stopping) {
    double t = boottime();
    double until = next < t + 1 && waits ? next : waits ? t + 1 : next;
    struct pollfd p = {fan, POLLIN, 0};
    poll(&p, fan >= 0, until > t ? (int)((until - t) * 1000) + 1 : 0);
    t = boottime();
    ssize_t n;
    for (int rounds = 0; fan >= 0 && rounds < 16 && (n = read(fan, events, sizeof events)) > 0; rounds++)
      for (struct fanotify_event_metadata *m = (void *)events; FAN_EVENT_OK(m, n); m = FAN_EVENT_NEXT(m, n)) {
        if (m->mask & FAN_Q_OVERFLOW) unseen++;
        if (m->fd < 0) continue;
        if (m->pid == getpid()) close(m->fd);
        else opened(m->fd, m->pid, t);
      }
    settle(t, 0);
    if (t < next) continue;
    next = t + SAMPLE;
    sample(ticks++ % 6 == 0);
    if (t - flushed >= FLUSH || ticks == 18) flush(), flushed = t;
  }
  settle(0, 1);
  sample(1);
  flush();
  return 0;
}
