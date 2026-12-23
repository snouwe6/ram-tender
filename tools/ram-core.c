// The core: brings the files starting up needs into memory, before anybody waits
// for them one small piece at a time.
//   ram-core early ROOT LIST NOTE   steps 0-99: until the login screen. Runs in the
//                                   initrd, as soon as the drive is there; ROOT is where
//                                   the system is mounted. Meanwhile it writes down which
//                                   files others open, to NOTE in /run ("" = don't).
//   ram-core rest LIST              all of it, once the drive has nothing else to do
//   ram-core last LIST              the same, but lets "rest" go first
//   ram-core order LIST             print the list in the order the files lie on the drive
//   ram-core held LIST              how much of them is in memory now
//   ram-core evict LIST             let go of them (for tests)
// LIST has lines "STEP<tab>PATH" (tools/ram-core-learn.sh). The files are read several
// at once: over USB that is 1.4 times as fast as one after the other.
#define _GNU_SOURCE
#include <fcntl.h>
#include <linux/fiemap.h>
#include <linux/fs.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/fanotify.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#ifndef __NR_cachestat
#define __NR_cachestat 451
#endif
enum { MOST = 20000, READERS = 16, WATCH = 25 }; // s; ram-recorder takes over after about 14
struct file { char *path; int step; uint64_t where; };
static struct file files[MOST];
static int count, next_file, loaded, untold;
static uint64_t bytes;
static int root = AT_FDCWD; // kept open: the paths change under us when the initrd ends

static double now(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }

static int open_file(const char *path) {
  if (root != AT_FDCWD) while (*path == '/') path++;
  return openat(root, path, O_RDONLY | O_CLOEXEC);
}

static uint64_t place(int fd) { // on the drive; 0 if the file system won't say
  struct { struct fiemap map; struct fiemap_extent first[1]; } q = {0};
  q.map.fm_length = ~0ull;
  q.map.fm_extent_count = 1;
  if (ioctl(fd, FS_IOC_FIEMAP, &q) || !q.map.fm_mapped_extents) return 0;
  return q.first[0].fe_physical;
}

static uint64_t in_memory(int fd, uint64_t size) {
  uint64_t all[2] = {0, 0}, cached[5] = {0};
  if (syscall(__NR_cachestat, fd, all, cached, 0)) return untold = 1, 0; // only their owner may ask
  return cached[0] * 4096 < size ? cached[0] * 4096 : size;
}

static int in_order(const void *a, const void *b) {
  const struct file *x = a, *y = b;
  if (x->step != y->step) return x->step - y->step;
  return (x->where > y->where) - (x->where < y->where);
}

static void read_list(const char *name, int last_step) {
  int fd = open_file(name);
  FILE *f = fd < 0 ? NULL : fdopen(fd, "r");
  char line[4200];
  if (!f) return;
  while (count < MOST && fgets(line, sizeof line, f)) {
    line[strcspn(line, "\n")] = 0;
    char *path = strchr(line, '\t');
    if (path && atoi(line) <= last_step) files[count++] = (struct file){strdup(path + 1), atoi(line), 0};
  }
  fclose(f);
}

static void *reader(void *unused) {
  char *buffer = malloc(1 << 20);
  for (int i; buffer && (i = __atomic_fetch_add(&next_file, 1, __ATOMIC_RELAXED)) < count;) {
    int fd = open_file(files[i].path);
    if (fd < 0) continue;
    posix_fadvise(fd, 0, 0, POSIX_FADV_SEQUENTIAL);
    for (ssize_t n; (n = read(fd, buffer, 1 << 20)) > 0;) __atomic_add_fetch(&bytes, n, __ATOMIC_RELAXED);
    close(fd);
    __atomic_add_fetch(&loaded, 1, __ATOMIC_RELAXED);
  }
  free(buffer);
  return unused;
}

static void *load(void *unused) {
  double start = now();
  pthread_t readers[READERS];
  int started = 0;
  while (started < READERS && !pthread_create(&readers[started], NULL, reader, NULL)) started++;
  for (int i = 0; i < started; i++) pthread_join(readers[i], NULL);
  printf("%d files, %.0f MB in %.1f s\n", loaded, bytes / 1048576.0, now() - start);
  fflush(stdout);
  return unused;
}

// Who opens what until the recorder is there? Only program files, each once, and when.
static void watch(int fan, int run, const char *note) {
  static struct { dev_t dev; ino_t ino; } seen[1 << 14];
  static char events[1 << 15] __attribute__((aligned(8)));
  char *text = NULL;
  size_t size = 0;
  int kept = 0;
  FILE *out = open_memstream(&text, &size);
  if (!out) return;
  for (double end = now() + WATCH, left; (left = end - now()) > 0;) {
    struct pollfd p = {fan, POLLIN, 0};
    if (poll(&p, 1, (int)(left * 1000) + 1) <= 0) continue;
    ssize_t n = read(fan, events, sizeof events);
    for (struct fanotify_event_metadata *m = (void *)events; FAN_EVENT_OK(m, n); m = FAN_EVENT_NEXT(m, n)) {
      if (m->fd < 0) continue;
      struct stat st;
      char link[40], path[4096];
      ssize_t len = 0;
      if (m->pid != getpid() && !fstat(m->fd, &st) && S_ISREG(st.st_mode) && st.st_size) {
        unsigned at = (st.st_ino * 0x9E3779B97F4A7C15ull ^ st.st_dev) >> 7 & 16383;
        while (seen[at].ino && (seen[at].ino != st.st_ino || seen[at].dev != st.st_dev)) at = (at + 1) & 16383;
        if (!seen[at].ino && kept < 12000) {
          seen[at].ino = st.st_ino, seen[at].dev = st.st_dev, kept++;
          snprintf(link, sizeof link, "/proc/self/fd/%d", m->fd);
          len = readlink(link, path, sizeof path - 1);
        }
      }
      close(m->fd);
      if (len <= 0) continue;
      path[len] = 0;
      char *store = strstr(path, "/nix/store/"); // with or without /sysroot in front
      if (store) fprintf(out, "%.0f\t%s\n", now(), store);
    }
  }
  fclose(out);
  int fd = openat(run, note, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
  if (fd >= 0) { if (write(fd, text, size) != (ssize_t)size && ftruncate(fd, 0)) perror(note); close(fd); }
  printf("%d files opened by others noted\n", kept);
}

static int early(const char *where, const char *list, const char *note) {
  int fan = -1, run = open("/run", O_PATH | O_DIRECTORY | O_CLOEXEC);
  root = open(where, O_PATH | O_DIRECTORY | O_CLOEXEC);
  if (root < 0) return perror(where), 1;
  if (*note) {
    fan = fanotify_init(FAN_CLASS_NOTIF | FAN_CLOEXEC | FAN_NONBLOCK, O_RDONLY | O_LARGEFILE | O_CLOEXEC | O_NOATIME);
    if (fan < 0 || fanotify_mark(fan, FAN_MARK_ADD | FAN_MARK_FILESYSTEM, FAN_OPEN, root, "nix/store")) perror("watching the drive"), fan = -1;
  }
  read_list(list, 99);
  pthread_t loader;
  if (pthread_create(&loader, NULL, load, NULL)) return 1;
  if (fan >= 0 && run >= 0) watch(fan, run, note);
  pthread_join(loader, NULL);
  return 0;
}

// Has anybody been waiting for the drive? Quiet for so many half seconds: our turn.
static void wait_for_quiet(int enough) {
  long long before = -1;
  for (int quiet = 0, i = 0; quiet < enough && i < 80; i++) { // 40 s at most
    char text[300] = "";
    FILE *f = fopen("/proc/pressure/io", "re");
    if (!f) return;
    char *line = fgets(text, sizeof text, f), *total = line ? strstr(line, "total=") : NULL;
    fclose(f);
    if (!total) return;
    long long stalled = atoll(total + 6);
    quiet = before >= 0 && stalled - before < 50000 ? quiet + 1 : 0; // under a tenth of the time
    before = stalled;
    usleep(500000);
  }
}

int main(int argc, char **argv) {
  if (argc == 5 && !strcmp(argv[1], "early")) return early(argv[2], argv[3], argv[4]);
  if (argc != 3) { fprintf(stderr, "usage: ram-core rest|last|order|held|evict LIST, or early ROOT LIST NOTE\n"); return 2; }
  read_list(argv[2], 1 << 30);
  if (!strcmp(argv[1], "rest")) { wait_for_quiet(4); load(NULL); return 0; }
  if (!strcmp(argv[1], "last")) { wait_for_quiet(9); load(NULL); return 0; }
  if (!strcmp(argv[1], "order")) {
    for (int i = 0; i < count; i++) {
      int fd = open_file(files[i].path);
      if (fd >= 0) files[i].where = place(fd), close(fd);
    }
    qsort(files, count, sizeof *files, in_order);
    for (int i = 0; i < count; i++) printf("%d\t%s\n", files[i].step, files[i].path);
    return 0;
  }
  uint64_t held = 0, total = 0;
  for (int i = 0; i < count; i++) {
    struct stat st;
    int fd = open_file(files[i].path);
    if (fd < 0) continue;
    if (!strcmp(argv[1], "evict")) posix_fadvise(fd, 0, 0, POSIX_FADV_DONTNEED);
    if (!fstat(fd, &st)) total += st.st_size, held += in_memory(fd, st.st_size);
    close(fd);
  }
  if (untold) return fprintf(stderr, "the kernel only tells root what is in memory of these files\n"), 1;
  printf(total < 10 << 20 ? "%.0f of %.0f KB\n" : "%.0f of %.0f MB\n", held / (total < 10 << 20 ? 1024.0 : 1048576.0), total / (total < 10 << 20 ? 1024.0 : 1048576.0));
  return 0;
}
