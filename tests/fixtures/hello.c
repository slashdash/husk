#define _GNU_SOURCE
#include <stdio.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>
#include <fcntl.h>
#include <sys/types.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <termios.h>
#include <sys/ioctl.h>
#include <sched.h>
#include <errno.h>

int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "security") == 0) {
        unsigned long capeff = ~0UL, capprm = ~0UL;
        int nnp = -1, seccomp = -1;
        FILE *f = fopen("/proc/self/status", "r");
        if (f) {
            char line[256];
            while (fgets(line, sizeof(line), f)) {
                if (strncmp(line, "CapEff:", 7) == 0) sscanf(line + 7, "%lx", &capeff);
                else if (strncmp(line, "CapPrm:", 7) == 0) sscanf(line + 7, "%lx", &capprm);
                else if (strncmp(line, "NoNewPrivs:", 11) == 0) sscanf(line + 11, "%d", &nnp);
                else if (strncmp(line, "Seccomp:", 8) == 0) sscanf(line + 8, "%d", &seccomp);
            }
            fclose(f);
        }
        errno = 0;
        long ur = syscall(SYS_unshare, CLONE_NEWNS);
        int uerrno = errno;
        errno = 0;
        long uu = syscall(SYS_unshare, CLONE_NEWUSER);
        int uuerrno = errno;
        int fd = open("/rotest", O_WRONLY | O_CREAT | O_TRUNC, 0644);
        int roerrno = fd < 0 ? errno : 0;
        if (fd >= 0) close(fd);
        int tfd = open("/tmp/husk-write", O_WRONLY | O_CREAT | O_TRUNC, 0644);
        int tmpok = tfd >= 0 ? 1 : 0;
        if (tfd >= 0) close(tfd);
        printf("capeff=%lx capprm=%lx nnp=%d seccomp=%d unshare_rc=%ld unshare_errno=%d userns_rc=%ld userns_errno=%d rotest_errno=%d tmpwrite=%d\n",
               capeff, capprm, nnp, seccomp, ur, uerrno, uu, uuerrno, roerrno, tmpok);
        return 0;
    }
    if (argc > 1 && strcmp(argv[1], "spam") == 0) {
        for (int i = 0; i < 200; i++) {
            printf("spam line %03d xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n", i);
        }
        fflush(stdout);
        return 0;
    }
    if (argc > 1 && strcmp(argv[1], "stdin") == 0) {
        printf("tty=%d\n", isatty(0));
        fflush(stdout);
        char line[256];
        while (fgets(line, sizeof(line), stdin)) {
            printf("got:%s", line);
            fflush(stdout);
            if (line[0] == 'q') break;
        }
        return 0;
    }
    if (argc > 1 && strcmp(argv[1], "size") == 0) {
        struct winsize ws;
        memset(&ws, 0, sizeof(ws));
        ioctl(0, TIOCGWINSZ, &ws);
        printf("size=%dx%d tty=%d\n", ws.ws_row, ws.ws_col, isatty(0));
        fflush(stdout);
        return 0;
    }
    if (argc > 1 && strcmp(argv[1], "netcheck") == 0) {
        FILE *f = fopen("/proc/net/dev", "r");
        if (!f) { printf("ifaces=-1\n"); return 1; }
        char line[256];
        int lines = 0, count = 0;
        while (fgets(line, sizeof(line), f)) {
            if (++lines <= 2) continue;
            char *colon = strchr(line, ':');
            if (!colon) continue;
            char *name = line;
            while (*name == ' ' || *name == '\t') name++;
            int len = (int)(colon - name);
            if (len == 2 && name[0] == 'l' && name[1] == 'o') continue;
            if (len > 0) count++;
        }
        fclose(f);
        printf("ifaces=%d\n", count);
        return 0;
    }
    if (argc > 2 && strcmp(argv[1], "write") == 0) {
        const char *payload = argc > 3 ? argv[3] : "written";
        int fd = open(argv[2], O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd < 0) { perror("open"); return 1; }
        size_t len = strlen(payload);
        ssize_t written = write(fd, payload, len);
        int ok = written == (ssize_t)len;
        if (close(fd) != 0) ok = 0;
        if (!ok) { perror("write"); return 1; }
        printf("wrote %s\n", argv[2]);
        return 0;
    }
    if (argc > 2 && strcmp(argv[1], "read") == 0) {
        int fd = open(argv[2], O_RDONLY);
        if (fd < 0) { perror("open"); return 1; }
        char buf[4096];
        ssize_t n;
        while ((n = read(fd, buf, sizeof(buf))) > 0) {
            if (fwrite(buf, 1, (size_t)n, stdout) != (size_t)n) { close(fd); return 1; }
        }
        close(fd);
        fflush(stdout);
        return n < 0 ? 1 : 0;
    }
    int sleeping = argc > 1 && strcmp(argv[1], "sleep") == 0;
    if (getenv("HUSK_WRITE")) {
        int fd = open("/marker", O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd >= 0) {
            (void)write(fd, "persisted\n", 10);
            close(fd);
        }
    }
    char marker[64] = "-";
    int mfd = open("/marker", O_RDONLY);
    if (mfd >= 0) {
        char buf[63] = {0};
        ssize_t n = read(mfd, buf, sizeof(buf) - 1);
        close(mfd);
        if (n > 0) {
            while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r')) buf[--n] = 0;
            if (n > 0) snprintf(marker, sizeof(marker), "%s", buf);
        }
    }
    char host[256] = {0};
    char cwd[PATH_MAX] = {0};
    gethostname(host, sizeof(host) - 1);
    if (!getcwd(cwd, sizeof(cwd))) strcpy(cwd, "?");
    const char *msg = getenv("HUSK_TEST");
    printf("hello pid=%d ppid=%d uid=%d gid=%d host=%s cwd=%s msg=%s osrelease=%d marker=%s\n",
           getpid(), getppid(), getuid(), getgid(), host, cwd, msg ? msg : "",
           access("/etc/os-release", F_OK) == 0, marker);
    fflush(stdout);
    if (sleeping) {
        printf("sleeper ready\n");
        fflush(stdout);
        for (;;) pause();
    }
    if (argc > 1) return atoi(argv[1]);
    return 0;
}
