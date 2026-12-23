// Looks after memory the way a phone or a Mac does, app by app. It runs as you,
// needs no root, and uses only what the kernel already offers:
//
//   what you use      is protected: the focused app's memory goes last
//                     (Windows and iOS rank memory by importance; here: memory.low)
//                     A program inside a terminal counts with the terminal, also when
//                     it has a memory group of its own, as in kitty
//   what you can't see is squeezed into zram after a while, a little at a time
//                     (macOS's compressor, Android's cached apps; here: memory.reclaim)
//   how much          is decided by feedback, not a fixed number: an app that stalls,
//                     or fetches its memory back, is left alone for longer each time
//                     (Meta's Senpai stops at 0.1 % stall; macOS watches for thrashing)
//   the file cache    is never touched: reading it back over USB 2.0 is the slow part
//
// How keen it is depends on how much memory is available, like macOS's levels.
// A heavy task gets room: anything whose memory grows fast, in front or not, an
// app, a virtual machine or a system build; also a full-screen app and `make-room`.
// An app that is busy out of sight (music, Claude Code) only loses its coldest part.
//
// What it does and why is in $XDG_RUNTIME_DIR/ram-tender: `state` is this moment,
// `log` the decisions. `ram why` and the bar's memory panel read them.
//   ram-tender [-v]
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

enum { APPS = 256, TICK = 5, MB = 1 << 20 };
#define STALL_LIMIT 0.001 // of the time: Meta's figure
#define WORKING 0.03      // of one CPU core: more than that is not idle
#define SURGE (512LL * MB) // grown by this much without a quiet minute: a heavy task

struct app {
  char name[256];
  int here, visible, focused;
  double seen, rest_until, rest; // last on screen; left alone until; for how long next time
  long long anon, swap, stall, refault, asked, low, squeezed;
  char label[40];         // what its window calls itself
  long long cpu, size, surge; // CPU time so far; memory last time; growth without a quiet minute
  double busy, grew, told; // share of a core; last time it grew; last time squeezing it was logged
  const char *state;
  double born;            // when we first saw it
  int own, host;          // it has a window itself; else the process with the window it runs in
};
// The windows there are now.
static struct { int pid, visible, focused; char label[32]; } shown[APPS];
static int shows;
// Watched but not touched: they belong to the system.
static struct { const char *path, *label; long long size, surge; double grew; } outside[] = {
  {"/sys/fs/cgroup/machine.slice", "a virtual machine", -1, 0, 0},
  {"/sys/fs/cgroup/system.slice/nix-daemon.service", "a system build", -1, 0, 0},
};
static struct app apps[APPS];
static int count, verbose, fullscreen;
static char slice[400];
static volatile sig_atomic_t room_asked, stopping;
static void on_signal(int s) { if (s == SIGUSR1) room_asked = 1; else stopping = 1; }

static double now(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec + t.tv_nsec / 1e9;
}

static char text[1 << 16];
static char *slurp(const char *dir, const char *file) {
  char path[1200];
  snprintf(path, sizeof path, dir ? "%s/%s" : "%s%s", dir ? dir : "", file);
  int f = open(path, O_RDONLY | O_CLOEXEC);
  ssize_t n = f < 0 ? -1 : read(f, text, sizeof text - 1);
  if (f >= 0) close(f);
  text[n > 0 ? n : 0] = 0;
  return n < 0 ? NULL : text;
}
static long long field(const char *from, const char *key) { // "key 123" at the start of a line
  size_t n = strlen(key);
  for (const char *p = from; p && *p; p = strchr(p, '\n') ? strchr(p, '\n') + 1 : NULL)
    if (!strncmp(p, key, n) && (p[n] == ' ' || p[n] == ':')) return atoll(p + n + 1);
  return 0;
}
static int put(const char *dir, const char *file, const char *value) {
  char path[1200];
  snprintf(path, sizeof path, "%s/%s", dir, file);
  int f = open(path, O_WRONLY | O_CLOEXEC);
  if (f < 0) return -1;
  int r = write(f, value, strlen(value)) < 0 ? -errno : 0;
  close(f);
  return r;
}

// ── What it did and why ───────────────────────────────────────────────────────
static char notes[300]; // the folder for state and log; empty if there is none
static void note(const char *format, ...) {
  char line[400], when[16], path[400], old[400];
  va_list v;
  va_start(v, format);
  vsnprintf(line, sizeof line, format, v);
  va_end(v);
  if (verbose) printf("  %s\n", line);
  if (!notes[0]) return;
  time_t t = time(NULL);
  strftime(when, sizeof when, "%H:%M:%S", localtime(&t));
  snprintf(path, sizeof path, "%s/log", notes);
  FILE *f = fopen(path, "ae");
  if (!f) return;
  fprintf(f, "%s  %s\n", when, line);
  long size = ftell(f);
  fclose(f);
  if (size > 48 << 10) { snprintf(old, sizeof old, "%s/log.old", notes); rename(path, old); }
}

static struct app *app_named(const char *name, double t) {
  struct app *spare = NULL;
  for (int i = 0; i < count; i++) {
    if (!strcmp(apps[i].name, name)) return &apps[i];
    if (!apps[i].name[0]) spare = &apps[i];
  }
  if (!spare) {
    if (count == APPS) return NULL;
    spare = &apps[count++];
  }
  memset(spare, 0, sizeof *spare);
  snprintf(spare->name, sizeof spare->name, "%s", name);
  spare->born = t;
  spare->seen = t; // new: starting up counts as being used
  return spare;
}

// ── Which windows are there? Umbriel tells us, one line of JSON a change ──────
static void window(const char *json, size_t length, double t) {
  char one[8192], path[64];
  if (length >= sizeof one) length = sizeof one - 1; // the title is cut, at worst
  memcpy(one, json, length);
  one[length] = 0;
  char *pid = strstr(one, "\"pid\":"); // quotes inside a title are escaped: no mix-up
  if (!pid) return;
  snprintf(path, sizeof path, "/proc/%d/cgroup", atoi(pid + 6));
  char *group = slurp(NULL, path), *in = group ? strstr(group, "/app.slice/") : NULL;
  if (!in) return;
  in += strlen("/app.slice/");
  in[strcspn(in, "/\n")] = 0;
  struct app *a = app_named(in, t);
  if (!a) return;
  char *id = strstr(one, "\"app_id\":\"");
  if (id) snprintf(a->label, sizeof a->label, "%.*s", (int)strcspn(id + 10, "\"\\\t"), id + 10);
  a->own = 1;
  a->visible |= strstr(one, "\"visible\":true") != NULL;
  if (shows < APPS) {
    shown[shows].pid = atoi(pid + 6);
    shown[shows].visible = strstr(one, "\"visible\":true") != NULL;
    shown[shows].focused = strstr(one, "\"focused\":true") != NULL;
    snprintf(shown[shows++].label, sizeof shown->label, "%.31s", a->label);
  }
  if (strstr(one, "\"focused\":true")) {
    a->focused = 1;
    fullscreen = strstr(one, "\"fullscreen\":true") != NULL;
  }
}

// ── Programs that run inside a window of another group ───────────────────────
static int parent(int pid) {
  char path[64];
  snprintf(path, sizeof path, "/proc/%d/stat", pid);
  char *stat = slurp(NULL, path), *end = stat ? strrchr(stat, ')') : NULL; // a name may hold anything
  return end && strlen(end) > 4 ? atoi(end + 4) : 0;
}
// kitty gives what runs in it a group of its own, so the window's group says nothing about
// it. Its family does: go up from its first process until one has a window.
static void find_host(struct app *a) {
  char dir[900];
  snprintf(dir, sizeof dir, "%s/%s", slice, a->name);
  char *first = slurp(dir, "cgroup.procs");
  int pid = first ? atoi(first) : 0;
  for (int up = 0; pid > 1 && up < 12; up++, pid = parent(pid))
    for (int i = 0; i < shows; i++)
      if (shown[i].pid == pid) {
        a->host = pid;
        snprintf(a->label, sizeof a->label, "in %s", shown[i].label);
        return;
      }
}
static void with_hosts(double t) {
  for (int i = 0; i < count; i++) {
    struct app *a = &apps[i];
    if (!a->name[0] || a->own) continue;
    if (!a->host && t - a->born < 60) find_host(a); // later nothing changes: a child has one parent
    for (int w = 0; a->host && w < shows; w++)
      if (shown[w].pid == a->host) a->visible |= shown[w].visible, a->focused |= shown[w].focused;
  }
}

static void windows(const char *line, double t) {
  for (int i = 0; i < count; i++) {
    if (apps[i].visible) apps[i].seen = t;
    apps[i].visible = apps[i].focused = apps[i].own = 0;
  }
  fullscreen = shows = 0;
  int depth = 0, quoted = 0;
  const char *start = NULL;
  for (const char *p = line; *p; p++) {
    if (quoted) {
      if (*p == '\\' && p[1]) p++;
      else if (*p == '"') quoted = 0;
    } else if (*p == '"') quoted = 1;
    else if (*p == '{' && ++depth == 2) start = p;
    else if (*p == '}' && depth-- == 2 && start) window(start, p - start + 1, t);
  }
  with_hosts(t);
}

static int follow(pid_t *child) {
  int ends[2];
  if (pipe2(ends, O_CLOEXEC)) return -1;
  if ((*child = fork()) == 0) {
    prctl(PR_SET_PDEATHSIG, SIGTERM);
    dup2(ends[1], 1);
    execlp("umbriel", "umbriel", "subscribe", "windows", (char *)NULL);
    _exit(1);
  }
  close(ends[1]);
  fcntl(ends[0], F_SETFL, O_NONBLOCK);
  return ends[0];
}

static const char *called(struct app *a) { // a name for people
  static char name[48];
  if (a->label[0]) return a->label;
  const char *p = a->name;
  if (!strncmp(p, "app-", 4)) p += 4;
  if (!strncmp(p, "umbriel-", 8)) return "background program";
  snprintf(name, sizeof name, "%.40s", p);
  char *end = strrchr(name, '.');
  if (end) *end = 0;
  end = strrchr(name, '@');
  if (end) *end = 0;
  for (char *q = name; (q = strstr(q, "\\x2d"));) *q = '-', memmove(q + 1, q + 4, strlen(q + 4) + 1);
  end = strrchr(name, '-'); // org.chromium.Chromium-54109 is Chromium
  if (end && end[1] && strspn(end + 1, "0123456789") == strlen(end + 1)) *end = 0;
  end = strrchr(name, '.');
  return end && end[1] ? end + 1 : name;
}

// ── Every few seconds ───────────────────────────────────────────────────────
static void measure(double t) {
  for (int i = 0; i < count; i++) apps[i].here = 0;
  DIR *d = opendir(slice);
  if (!d) return;
  for (struct dirent *e; (e = readdir(d));) {
    if (e->d_type != DT_DIR || e->d_name[0] == '.') continue;
    struct app *a = app_named(e->d_name, t);
    char dir[900];
    snprintf(dir, sizeof dir, "%s/%s", slice, e->d_name);
    char *stat = a ? slurp(dir, "memory.stat") : NULL;
    if (!stat) continue;
    a->here = 1;
    a->anon = field(stat, "anon");
    long long refault = field(stat, "workingset_refault_anon");
    a->swap = slurp(dir, "memory.swap.current") ? atoll(text) : 0;
    long long cpu = slurp(dir, "cpu.stat") ? field(text, "usage_usec") : 0;
    a->busy = a->cpu ? (cpu - a->cpu) / 1e6 / TICK : 0;
    a->cpu = cpu;
    long long size = a->anon + a->swap;
    if (a->size && size - a->size > 48LL * MB) a->surge += size - a->size, a->grew = t;
    else if (t - a->grew > 60) a->surge = 0;
    a->size = size;
    char *total = slurp(dir, "memory.pressure") ? strstr(text, "total=") : NULL;
    long long stall = total ? atoll(total + 6) : 0;
    if (a->asked) { // how did it take the last squeeze?
      double stalled = (stall - a->stall) / 1e6 / TICK;
      long long back = (refault - a->refault) * 4096;
      if (stalled > STALL_LIMIT || back > a->asked / 4) {
        a->rest = a->rest ? a->rest * 2 : 30;
        if (a->rest > 1800) a->rest = 1800;
        a->rest_until = t + a->rest;
        if (a->rest >= 60 || back > 16LL * MB) note("%s wants its memory back (%lld MB): left alone for %.0f s", called(a), back / MB, a->rest);
      } else if (a->rest > 30) a->rest /= 2;
      a->asked = 0;
    }
    a->stall = stall, a->refault = refault;
  }
  closedir(d);
  for (unsigned i = 0; i < sizeof outside / sizeof *outside; i++) {
    char *stat = slurp(outside[i].path, "memory.stat");
    long long size = stat ? field(stat, "anon") + field(stat, "shmem") : 0;
    if (outside[i].size >= 0 && size - outside[i].size > 48LL * MB) outside[i].surge += size - outside[i].size, outside[i].grew = t;
    else if (t - outside[i].grew > 60) outside[i].surge = 0;
    outside[i].size = size;
  }
  for (int i = 0; i < count; i++) if (!apps[i].here) memset(&apps[i], 0, sizeof apps[i]);
  with_hosts(t); // something new may have started without a new window
}

static void set_low(const char *dir, long long bytes) {
  char value[32];
  snprintf(value, sizeof value, "%lld", bytes);
  put(dir, "memory.low", value);
}

static void protect(long long total) {
  long long sum = 0, front = 0;
  for (int i = 0; i < count; i++) {
    struct app *a = &apps[i];
    if (!a->here) continue;
    char dir[900];
    snprintf(dir, sizeof dir, "%s/%s", slice, a->name);
    // The focused app, with its cache, up to half the RAM; others on screen a bit.
    long long want = a->focused ? total / 2 : a->visible ? 256LL * MB : 0;
    if (want != a->low) set_low(dir, want), a->low = want;
    if (a->focused) front = want; // a terminal and what runs in it share one half
    else sum += want;
  }
  sum += front;
  static long long before = -1;
  if (sum != before) set_low(slice, before = sum); // a child can't have more than its parent
}

static void squeeze(struct app *a, long long bytes, const char *why) {
  if (bytes > a->anon) bytes = a->anon;
  if (bytes < MB) return;
  char dir[900], order[64];
  snprintf(dir, sizeof dir, "%s/%s", slice, a->name);
  snprintf(order, sizeof order, "%lld swappiness=max", bytes); // app memory only, no files
  double t = now();
  if (t - a->told > 120 && a->anon > 48LL * MB) note("squeezing %s (%lld MB): %s", called(a), a->anon / MB, why), a->told = t;
  int r = put(dir, "memory.reclaim", order);
  a->asked = bytes;
  a->squeezed += bytes;
  if (verbose) printf("    %4lld of %4lld MB  %.60s%s\n", bytes / MB, a->anon / MB, a->name, r == -EAGAIN ? " (not all)" : "");
  if (r == -EAGAIN) a->rest_until = t + 30; // little left that can go
}

// On battery it works less: compressing costs power, and holding memory doesn't.
static int on_battery(void) {
  static const char *plug;
  if (!plug) plug = getenv("RAM_TENDER_PLUG") ? getenv("RAM_TENDER_PLUG") : "/sys/class/power_supply/AC/online";
  char *online = slurp(NULL, plug);
  return online && online[0] == '0';
}

// Who is a heavy task right now? NULL if nobody.
static const char *heavy(double part) {
  static char name[64];
  long long most = 0;
  const char *who = NULL;
  for (int i = 0; i < count; i++) {
    if (!apps[i].here || apps[i].surge < SURGE || apps[i].surge < most) continue;
    most = apps[i].surge;
    snprintf(name, sizeof name, "%s", called(&apps[i]));
    who = name;
  }
  for (unsigned i = 0; i < sizeof outside / sizeof *outside; i++)
    if (outside[i].surge >= SURGE && outside[i].surge > most) most = outside[i].surge, who = outside[i].label;
  // With plenty left there is nothing to make room for yet.
  return part < 0.5 ? who : NULL;
}

static void warn(double t, double part, double stalled) {
  static double last = -1e9;
  if (part > 0.08 || stalled < 1 || t - last < 600) return;
  last = t;
  struct app *most = NULL;
  for (int i = 0; i < count; i++)
    if (apps[i].here && (!most || apps[i].anon + apps[i].swap > most->anon + most->swap)) most = &apps[i];
  char body[160];
  snprintf(body, sizeof body, "%s holds the most: %.1f GB. Closing something now keeps the system from doing it.", most ? called(most) : "The system", most ? (most->anon + most->swap) / 1073741824.0 : 0);
  note("warned you: RAM is nearly full, %s holds the most", most ? called(most) : "the system");
  if (fork() == 0) {
    execlp("notify-send", "notify-send", "-u", "critical", "-a", "RAM", "RAM is nearly full", body, (char *)NULL);
    _exit(1);
  }
}

static void save_state(long long total, long long available, const char *room) {
  if (!notes[0]) return;
  char tmp[400], path[400];
  snprintf(tmp, sizeof tmp, "%s/state.new", notes);
  snprintf(path, sizeof path, "%s/state", notes);
  FILE *f = fopen(tmp, "we");
  if (!f) return;
  fprintf(f, "total\t%lld\navailable\t%lld\nroom\t%s\nbattery\t%d\n", total / MB, available / MB, room ? room : "", on_battery());
  for (int i = 0; i < count; i++)
    if (apps[i].here && apps[i].anon + apps[i].swap >= 8 * MB)
      fprintf(f, "app\t%s\t%lld\t%lld\t%s\n", called(&apps[i]), apps[i].anon / MB, apps[i].swap / MB, apps[i].state);
  fclose(f);
  rename(tmp, path);
}

static void tend(double t, double room_until) {
  char *info = slurp(NULL, "/proc/meminfo");
  if (!info) return;
  long long total = field(info, "MemTotal") * 1024, available = field(info, "MemAvailable") * 1024;
  long long swap_free = field(info, "SwapFree") * 1024;
  double part = (double)available / total;
  char *stall = slurp(NULL, "/proc/pressure/memory");
  double stalled = stall && strstr(stall, "avg10=") ? atof(strstr(stall, "avg10=") + 6) : 0;
  protect(total);
  warn(t, part, stalled);

  const char *room = t < room_until ? "you asked for it" : heavy(part);
  if (!room && fullscreen && part < 0.6) room = "a full-screen app";
  static char before[64];
  if (strcmp(room ? room : "", before)) {
    if (room) note("making room for %s: other apps step aside", room);
    else note("no more room needed: %.1f GB available", available / 1073741824.0);
    snprintf(before, sizeof before, "%s", room ? room : "");
  }

  // How long an app must have been out of sight, and how much of it goes at once.
  double hidden = part > 0.6 ? 900 : part > 0.4 ? 180 : 30, share = part > 0.6 ? 0.03 : part > 0.4 ? 0.06 : 0.15;
  int saving = on_battery() && part > 0.25; // unless memory is really short
  if (saving) hidden *= 3, share /= 2;
  if (room) hidden = 0, share = 0.34;
  // Somebody is already waiting for memory: the kernel is on it, don't pile on.
  int hands_off = stalled > 5 || swap_free < total / 10;
  for (int i = 0; i < count; i++) {
    struct app *a = &apps[i];
    if (!a->here) continue;
    if (a->focused || a->visible) a->seen = t;
    int resting = t < a->rest_until && t >= room_until, small = a->anon < 8 * MB;
    int growing = a->surge >= SURGE, working = a->busy >= WORKING;
    int idle = !a->visible && t - a->seen >= hidden;
    a->state = growing ? "heavy task, left alone" : a->focused ? "in front, protected" : a->visible ? "on screen" : resting ? "wants its memory, left alone"
             : working ? "working out of sight" : idle ? "idle, squeezed" : "out of sight";
    if (hands_off || resting || small || growing) continue;
    if (idle && !working) squeeze(a, a->anon * share + 4 * MB, room ? "room is needed" : part > 0.4 ? "out of sight for a while" : "out of sight and memory is short");
    else if (!a->visible && working && (room || (part < 0.6 && !saving))) squeeze(a, a->anon * 0.01 + MB, "working, so only its coldest part");
    // On screen, but memory is getting short: only its coldest part, gently.
    else if (a->visible && part < 0.4 && !room && !saving) squeeze(a, a->anon * (a->focused ? 0.005 : 0.02) + MB, "memory is short, only its coldest part");
  }
  save_state(total, available, room);
  if (verbose) printf("available %.0f %%%s%s\n", part * 100, room ? ", making room for " : "", room ? room : "");
}

int main(int argc, char **argv) {
  verbose = argc > 1 && !strcmp(argv[1], "-v");
  setvbuf(stdout, NULL, _IOLBF, 0);
  if (getenv("RAM_TENDER_SLICE")) snprintf(slice, sizeof slice, "%s", getenv("RAM_TENDER_SLICE"));
  else snprintf(slice, sizeof slice, "/sys/fs/cgroup/user.slice/user-%d.slice/user@%d.service/app.slice", getuid(), getuid());
  if (access(slice, W_OK) || access("/proc/pressure/memory", R_OK)) {
    fprintf(stderr, "no memory groups to look after at %s\n", slice);
    return 1;
  }
  if (getenv("XDG_RUNTIME_DIR")) {
    snprintf(notes, sizeof notes, "%s/ram-tender", getenv("XDG_RUNTIME_DIR"));
    if (mkdir(notes, 0700) && errno != EEXIST) notes[0] = 0;
  }
  struct sigaction act = {.sa_handler = on_signal};
  sigaction(SIGUSR1, &act, NULL);
  sigaction(SIGTERM, &act, NULL);
  sigaction(SIGINT, &act, NULL);

  static char line[1 << 19];
  size_t have = 0;
  int skipping = 0;
  pid_t child = -1;
  int events = -1;
  double next = now() + 1.5, room_until = 0, retry = 0; // the windows come first
  while (!stopping) {
    double t = now();
    if (events < 0 && t >= retry) events = follow(&child), have = 0, retry = t + 10;
    struct pollfd p = {events, POLLIN, 0};
    poll(&p, 1, next > t ? (int)((next - t) * 1000) + 1 : 0);
    if (events >= 0 && p.revents) {
      ssize_t n = read(events, line + have, sizeof line - 1 - have);
      if (n > 0) {
        have += n;
        line[have] = 0;
        for (char *end; (end = memchr(line, '\n', have));) {
          *end = 0;
          if (!skipping) windows(line, now());
          skipping = 0;
          have -= end + 1 - line;
          memmove(line, end + 1, have + 1);
        }
        if (have == sizeof line - 1) have = 0, skipping = 1;
      } else if (n == 0 || (errno != EAGAIN && errno != EINTR)) { // the desktop went away
        close(events);
        events = -1;
        waitpid(child, NULL, 0);
      }
    }
    t = now();
    if (room_asked) room_asked = 0, room_until = t + 20, next = t;
    if (t < next) continue;
    next = t + TICK;
    // Without the list of windows nothing is known to be out of sight.
    while (waitpid(-1, NULL, WNOHANG) > 0) {} // the odd notification; losing the window list shows as a closed pipe
    measure(t);
    if (events >= 0) tend(t, room_until);
  }
  for (int i = 0; i < count; i++)
    if (apps[i].low) {
      char dir[900];
      snprintf(dir, sizeof dir, "%s/%s", slice, apps[i].name);
      set_low(dir, 0);
    }
  set_low(slice, 0);
  if (child > 0) kill(child, SIGTERM);
  return 0;
}
