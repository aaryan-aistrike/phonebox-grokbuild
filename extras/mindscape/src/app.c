// PhoneBox Mindscape: a small background app that runs bridge.py, so macOS asks about this app and not about all of Python.
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>
#ifdef __APPLE__
#include <mach-o/dyld.h>
#endif
static volatile sig_atomic_t stopping = 0;
static volatile pid_t child = 0;
static void stop(int s) { (void)s; stopping = 1; if (child > 0) kill(child, SIGTERM); }
static int line(const char *dir, const char *name, char *out, size_t n) {
  char p[PATH_MAX];
  snprintf(p, sizeof p, "%s/%s", dir, name);
  FILE *f = fopen(p, "r");
  if (!f) return 0;
  int ok = fgets(out, (int)n, f) != NULL;
  fclose(f);
  if (ok) out[strcspn(out, "\n")] = 0;
  return ok && out[0];
}
int main(void) {
  char raw[PATH_MAX], dir[PATH_MAX], py[PATH_MAX], vault[PATH_MAX], bridge[PATH_MAX + 16], logp[PATH_MAX];
#ifdef __APPLE__
  uint32_t n = sizeof raw;
  if (_NSGetExecutablePath(raw, &n)) return 1;
#else
  strcpy(raw, "/proc/self/exe");
#endif
  if (!realpath(raw, dir)) return 1;
  for (int i = 0; i < 4; i++) {  // <dir>/PhoneBox Mindscape.app/Contents/MacOS/phonebox-mindscape
    char *s = strrchr(dir, '/');
    if (!s) return 1;
    *s = 0;
  }
  if (!line(dir, "python.txt", py, sizeof py) || !line(dir, "vault.txt", vault, sizeof vault)) return 1;
  const char *home = getenv("HOME");
  snprintf(logp, sizeof logp, "%s/Library/Logs/phonebox-mindscape.log", home ? home : "/tmp");
  int fd = open(logp, O_WRONLY | O_CREAT | O_APPEND, 0600);
  if (fd >= 0) { dup2(fd, 1); dup2(fd, 2); if (fd > 2) close(fd); }
  snprintf(bridge, sizeof bridge, "%s/bridge.py", dir);
  signal(SIGTERM, stop);
  signal(SIGINT, stop);
  DIR *d = opendir(vault);  // macOS asks here, and this call waits for the answer
  if (d) { (void)readdir(d); closedir(d); }
  else fprintf(stderr, "vault: %s\n", strerror(errno));
  while (!stopping) {
    pid_t p = fork();
    if (p == 0) { signal(SIGTERM, SIG_DFL); signal(SIGINT, SIG_DFL); execl(py, py, bridge, (char *)NULL); _exit(127); }
    child = p;
    if (stopping && p > 0) kill(p, SIGTERM);
    if (p > 0) while (waitpid(p, NULL, 0) < 0 && errno == EINTR) {}
    child = 0;
    for (int i = 0; i < 10 && !stopping; i++) sleep(1);
  }
  return 0;
}
