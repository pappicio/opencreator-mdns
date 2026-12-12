/*
 * OpenCreator mDNS - foreground supervisor for the Creator 5 (SoC side).
 *
 * C port of the former bin/mdns_service.py: same behaviour, no Python
 * interpreter resident in RAM.  Only libc, no other dependency.
 *
 *   opencreator-mdns            supervisor loop (foreground)
 *   opencreator-mdns --once     start/verify D-Bus + Avahi once and exit
 *   opencreator-mdns --sync     update remote_host in api-server.json once
 *
 * Build: see ../Makefile
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

/* Paths (overridable at build time with -D for tests). */
#ifndef DBUS_BIN
#define DBUS_BIN "/opt/bin/dbus-daemon"
#endif
#ifndef DBUS_UUIDGEN_BIN
#define DBUS_UUIDGEN_BIN "/opt/bin/dbus-uuidgen"
#endif
#ifndef AVAHI_BIN
#define AVAHI_BIN "/opt/sbin/avahi-daemon"
#endif
#ifndef RESOLVER_BIN
#define RESOLVER_BIN "/opt/bin/avahi-resolve-host-name"
#endif
#ifndef DBUS_RUN_DIR
#define DBUS_RUN_DIR "/opt/var/run/dbus"
#endif
#ifndef DBUS_LIB_DIR
#define DBUS_LIB_DIR "/opt/var/lib/dbus"
#endif
#ifndef API_CONFIG
#define API_CONFIG "/usr/data/opencreator/api-server.json"
#endif
#ifndef LOG_PATH
#define LOG_PATH "/tmp/opencreator-mdns.log"
#endif

#define EXPECTED_HOSTNAME "opencreatorsoc"
#define SBC_HOSTNAME "opencreatorsbc.local"
#define CHECK_INTERVAL 60
#define LOG_MAX_BYTES (512 * 1024)
#define JSON_MAX_BYTES (1024 * 1024)

static volatile sig_atomic_t running = 1;
static char avahi_config[PATH_MAX + 64];
static char errmsg[512];

/* ------------------------------------------------------------------ */
/* helpers                                                            */
/* ------------------------------------------------------------------ */

static void log_msg(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

static void log_msg(const char *fmt, ...)
{
    struct stat st;
    char backup[sizeof(LOG_PATH) + 4];
    char line[768];
    char ts[32];
    time_t now = time(NULL);
    struct tm tmv;
    va_list ap;
    FILE *f;

    if (stat(LOG_PATH, &st) == 0 && st.st_size > LOG_MAX_BYTES) {
        snprintf(backup, sizeof(backup), "%s.1", LOG_PATH);
        unlink(backup);
        rename(LOG_PATH, backup);
    }

    localtime_r(&now, &tmv);
    strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tmv);

    va_start(ap, fmt);
    vsnprintf(line, sizeof(line), fmt, ap);
    va_end(ap);

    f = fopen(LOG_PATH, "a");
    if (f) {
        fprintf(f, "%s %s\n", ts, line);
        fclose(f);
    }
}

static void set_err(const char *fmt, ...) __attribute__((format(printf, 1, 2)));

static void set_err(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(errmsg, sizeof(errmsg), fmt, ap);
    va_end(ap);
}

static void trim(char *s)
{
    size_t n = strlen(s), a = 0;
    while (n > 0 && (s[n - 1] == ' ' || s[n - 1] == '\t' || s[n - 1] == '\r' || s[n - 1] == '\n'))
        s[--n] = '\0';
    while (s[a] == ' ' || s[a] == '\t')
        a++;
    if (a)
        memmove(s, s + a, strlen(s + a) + 1);
}

static long long mono_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void mkdir_p(const char *path)
{
    char tmp[PATH_MAX];
    size_t i, n = strlen(path);

    if (n == 0 || n >= sizeof(tmp))
        return;
    memcpy(tmp, path, n + 1);
    for (i = 1; i < n; i++) {
        if (tmp[i] == '/') {
            tmp[i] = '\0';
            mkdir(tmp, 0755);
            tmp[i] = '/';
        }
    }
    mkdir(tmp, 0755);
}

static void drain(int fd, char *buf, size_t bufsz, size_t *len)
{
    char tmp[256];
    ssize_t r;

    while (fd >= 0 && (r = read(fd, tmp, sizeof(tmp))) > 0) {
        size_t room = bufsz > *len + 1 ? bufsz - *len - 1 : 0;
        size_t take = (size_t)r < room ? (size_t)r : room;
        if (buf && take) {
            memcpy(buf + *len, tmp, take);
            *len += take;
            buf[*len] = '\0';
        }
    }
}

/*
 * Run a command with a timeout.  Captures stdout into out (if not NULL)
 * and stderr into err (if not NULL).  Does not wait for pipe EOF, so
 * daemons that fork and keep inherited fds are fine.
 * Returns the exit status (0..255), or -1 on spawn failure, timeout or
 * death by signal.
 */
static int run_cmd(char *const argv[], int timeout_s, char *out, size_t outsz, char *err, size_t errsz)
{
    int po[2] = {-1, -1}, pe[2] = {-1, -1};
    size_t olen = 0, elen = 0;
    int status = 0;
    long long deadline;
    pid_t pid;

    if (out && outsz)
        out[0] = '\0';
    if (err && errsz)
        err[0] = '\0';

    if (pipe(pe) < 0)
        return -1;
    if (out && pipe(po) < 0) {
        close(pe[0]);
        close(pe[1]);
        return -1;
    }

    pid = fork();
    if (pid < 0) {
        close(pe[0]);
        close(pe[1]);
        if (po[0] >= 0) {
            close(po[0]);
            close(po[1]);
        }
        return -1;
    }

    if (pid == 0) {
        int dn = open("/dev/null", O_RDWR);
        if (dn >= 0)
            dup2(dn, 0);
        dup2(po[1] >= 0 ? po[1] : (dn >= 0 ? dn : 1), 1);
        dup2(pe[1], 2);
        if (dn > 2)
            close(dn);
        close(pe[0]);
        close(pe[1]);
        if (po[0] >= 0) {
            close(po[0]);
            close(po[1]);
        }
        execv(argv[0], argv);
        _exit(127);
    }

    close(pe[1]);
    if (po[1] >= 0)
        close(po[1]);
    fcntl(pe[0], F_SETFL, O_NONBLOCK);
    if (po[0] >= 0)
        fcntl(po[0], F_SETFL, O_NONBLOCK);

    deadline = mono_ms() + (long long)timeout_s * 1000;

    for (;;) {
        struct pollfd pf[2];
        int n = 0;
        pid_t w;

        if (po[0] >= 0) {
            pf[n].fd = po[0];
            pf[n].events = POLLIN;
            n++;
        }
        if (pe[0] >= 0) {
            pf[n].fd = pe[0];
            pf[n].events = POLLIN;
            n++;
        }

        if (n)
            poll(pf, n, 100);
        else
            usleep(100000);

        if (po[0] >= 0)
            drain(po[0], out, outsz, &olen);
        if (pe[0] >= 0)
            drain(pe[0], err, errsz, &elen);

        w = waitpid(pid, &status, WNOHANG);
        if (w == pid)
            break;
        if (w < 0 && errno != EINTR) {
            status = 0;
            break;
        }

        if (mono_ms() > deadline) {
            kill(pid, SIGKILL);
            waitpid(pid, &status, 0);
            if (po[0] >= 0)
                close(po[0]);
            close(pe[0]);
            return -1;
        }
    }

    if (po[0] >= 0) {
        drain(po[0], out, outsz, &olen);
        close(po[0]);
    }
    drain(pe[0], err, errsz, &elen);
    close(pe[0]);

    if (WIFEXITED(status))
        return WEXITSTATUS(status);
    return -1;
}

static void chomp(char *s)
{
    if (s)
        trim(s);
}

/* ------------------------------------------------------------------ */
/* process / service checks                                           */
/* ------------------------------------------------------------------ */

static int process_running(const char *name)
{
    DIR *d = opendir("/proc");
    struct dirent *e;
    int found = 0;

    if (!d)
        return 0;
    while (!found && (e = readdir(d)) != NULL) {
        char path[320], comm[64];
        const char *p;
        FILE *f;

        for (p = e->d_name; *p; p++)
            if (*p < '0' || *p > '9')
                break;
        if (*p || p == e->d_name)
            continue;

        snprintf(path, sizeof(path), "/proc/%s/comm", e->d_name);
        f = fopen(path, "r");
        if (!f)
            continue;
        if (fgets(comm, sizeof(comm), f)) {
            comm[strcspn(comm, "\n")] = '\0';
            if (strcmp(comm, name) == 0)
                found = 1;
        }
        fclose(f);
    }
    closedir(d);
    return found;
}

static int avahi_running(void)
{
    char *argv[] = {(char *)AVAHI_BIN, (char *)"-c", NULL};
    return run_cmd(argv, 5, NULL, 0, NULL, 0) == 0;
}

static int executable_file(const char *path)
{
    struct stat st;
    return stat(path, &st) == 0 && S_ISREG(st.st_mode) && access(path, X_OK) == 0;
}

static int ensure_hostname_config(void)
{
    FILE *f;
    char line[512];
    char section[64] = "";
    int count = 0, match = 0;

    if (access(avahi_config, F_OK) != 0) {
        set_err("Plugin Avahi configuration file is missing");
        return -1;
    }
    f = fopen(avahi_config, "r");
    if (!f) {
        set_err("Cannot read Avahi configuration: %s", strerror(errno));
        return -1;
    }

    while (fgets(line, sizeof(line), f)) {
        size_t n;

        trim(line);
        n = strlen(line);
        if (n >= 2 && line[0] == '[' && line[n - 1] == ']') {
            size_t i;
            snprintf(section, sizeof(section), "%.*s", (int)(n - 2), line + 1);
            trim(section);
            for (i = 0; section[i]; i++)
                if (section[i] >= 'A' && section[i] <= 'Z')
                    section[i] += 32;
        } else if (strcmp(section, "server") == 0 && strncmp(line, "host-name=", 10) == 0) {
            count++;
            if (strcmp(line, "host-name=" EXPECTED_HOSTNAME) == 0)
                match++;
        }
    }
    fclose(f);

    if (count != 1 || match != 1) {
        set_err("Avahi hostname must be configured in [server] as %s", EXPECTED_HOSTNAME);
        return -1;
    }
    return 0;
}

static int ensure_services(void)
{
    char err[256];
    int avahi_was_running, i;

    if (!executable_file(DBUS_BIN)) {
        set_err("Required executable is missing: %s", DBUS_BIN);
        return -1;
    }
    if (!executable_file(AVAHI_BIN)) {
        set_err("Required executable is missing: %s", AVAHI_BIN);
        return -1;
    }

    if (ensure_hostname_config() != 0)
        return -1;

    mkdir_p(DBUS_RUN_DIR);
    mkdir_p(DBUS_LIB_DIR);
    if (access(DBUS_LIB_DIR "/machine-id", F_OK) != 0) {
        char *argv[] = {(char *)DBUS_UUIDGEN_BIN, (char *)"--ensure", NULL};
        run_cmd(argv, 10, NULL, 0, NULL, 0);
    }

    if (!process_running("dbus-daemon")) {
        char *argv[] = {(char *)DBUS_BIN, (char *)"--system", (char *)"--fork", NULL};
        int rc;

        log_msg("D-Bus is not running; starting system bus");
        rc = run_cmd(argv, 15, NULL, 0, err, sizeof(err));
        if (rc != 0) {
            chomp(err);
            set_err("D-Bus start failed: %s", err);
            return -1;
        }
        sleep(1);
    }

    if (!process_running("dbus-daemon")) {
        set_err("D-Bus process did not appear");
        return -1;
    }

    avahi_was_running = avahi_running();
    if (!avahi_was_running) {
        char *argv[] = {(char *)AVAHI_BIN, (char *)"-D", (char *)"-f", avahi_config, NULL};
        int rc;

        log_msg("Avahi is not running; starting daemon");
        rc = run_cmd(argv, 15, NULL, 0, err, sizeof(err));
        if (rc != 0) {
            chomp(err);
            set_err("Avahi start failed: %s", err);
            return -1;
        }
    }

    for (i = 0; i < 10; i++) {
        if (avahi_running()) {
            if (!avahi_was_running)
                log_msg("mDNS recovered and is operational: %s.local", EXPECTED_HOSTNAME);
            return 0;
        }
        sleep(1);
    }

    set_err("Avahi did not become operational");
    return -1;
}

/* ------------------------------------------------------------------ */
/* remote_host sync (minimal JSON scanner, edits the file in place)   */
/* ------------------------------------------------------------------ */

struct jp {
    const char *s;
    size_t n;
    size_t i;
};

static void j_ws(struct jp *p)
{
    while (p->i < p->n && (p->s[p->i] == ' ' || p->s[p->i] == '\t' || p->s[p->i] == '\n' || p->s[p->i] == '\r'))
        p->i++;
}

/* p->i at opening quote; on success p->i is just after closing quote. */
static int j_string(struct jp *p)
{
    if (p->i >= p->n || p->s[p->i] != '"')
        return -1;
    p->i++;
    while (p->i < p->n) {
        unsigned char c = (unsigned char)p->s[p->i++];
        if (c == '"')
            return 0;
        if (c < 0x20)
            return -1;
        if (c == '\\') {
            if (p->i >= p->n)
                return -1;
            c = (unsigned char)p->s[p->i++];
            if (c == 'u') {
                int k;
                for (k = 0; k < 4; k++) {
                    if (p->i >= p->n)
                        return -1;
                    c = (unsigned char)p->s[p->i++];
                    if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')))
                        return -1;
                }
            } else if (!strchr("\"\\/bfnrt", c)) {
                return -1;
            }
        }
    }
    return -1;
}

static int j_value(struct jp *p, int depth);

static int j_literal(struct jp *p, const char *word)
{
    size_t l = strlen(word);
    if (p->n - p->i < l || memcmp(p->s + p->i, word, l) != 0)
        return -1;
    p->i += l;
    return 0;
}

static int j_value(struct jp *p, int depth)
{
    char c;

    if (depth > 64 || p->i >= p->n)
        return -1;
    c = p->s[p->i];

    if (c == '"')
        return j_string(p);
    if (c == 't')
        return j_literal(p, "true");
    if (c == 'f')
        return j_literal(p, "false");
    if (c == 'n')
        return j_literal(p, "null");
    if (c == '-' || (c >= '0' && c <= '9')) {
        size_t st = p->i;
        while (p->i < p->n && strchr("+-0123456789.eE", p->s[p->i]))
            p->i++;
        return p->i > st ? 0 : -1;
    }
    if (c == '[') {
        p->i++;
        j_ws(p);
        if (p->i < p->n && p->s[p->i] == ']') {
            p->i++;
            return 0;
        }
        for (;;) {
            j_ws(p);
            if (j_value(p, depth + 1) != 0)
                return -1;
            j_ws(p);
            if (p->i >= p->n)
                return -1;
            if (p->s[p->i] == ',') {
                p->i++;
                continue;
            }
            if (p->s[p->i] == ']') {
                p->i++;
                return 0;
            }
            return -1;
        }
    }
    if (c == '{') {
        p->i++;
        j_ws(p);
        if (p->i < p->n && p->s[p->i] == '}') {
            p->i++;
            return 0;
        }
        for (;;) {
            j_ws(p);
            if (j_string(p) != 0)
                return -1;
            j_ws(p);
            if (p->i >= p->n || p->s[p->i] != ':')
                return -1;
            p->i++;
            j_ws(p);
            if (j_value(p, depth + 1) != 0)
                return -1;
            j_ws(p);
            if (p->i >= p->n)
                return -1;
            if (p->s[p->i] == ',') {
                p->i++;
                continue;
            }
            if (p->s[p->i] == '}') {
                p->i++;
                return 0;
            }
            return -1;
        }
    }
    return -1;
}

struct jfind {
    int found;         /* top-level "remote_host" present */
    size_t vstart, vend; /* its value span */
    int empty;         /* top-level object has no members */
    size_t open_pos;   /* position of top-level '{' */
    size_t close_pos;  /* position of top-level '}' */
    size_t last_end;   /* end of last member value (when not empty) */
};

/* Validates the whole document and locates top-level "remote_host". */
static int json_scan(const char *s, size_t n, struct jfind *r)
{
    struct jp p = {s, n, 0};

    memset(r, 0, sizeof(*r));
    j_ws(&p);
    if (p.i >= n || s[p.i] != '{')
        return -1;
    r->open_pos = p.i++;
    j_ws(&p);
    if (p.i < n && s[p.i] == '}') {
        r->empty = 1;
        r->close_pos = p.i++;
    } else {
        for (;;) {
            size_t ks, ke, vs;
            j_ws(&p);
            ks = p.i;
            if (j_string(&p) != 0)
                return -1;
            ke = p.i;
            j_ws(&p);
            if (p.i >= n || s[p.i] != ':')
                return -1;
            p.i++;
            j_ws(&p);
            vs = p.i;
            if (j_value(&p, 1) != 0)
                return -1;
            if (ke - ks == strlen("\"remote_host\"") && memcmp(s + ks, "\"remote_host\"", ke - ks) == 0) {
                r->found = 1;
                r->vstart = vs;
                r->vend = p.i;
            }
            r->last_end = p.i;
            j_ws(&p);
            if (p.i >= n)
                return -1;
            if (s[p.i] == ',') {
                p.i++;
                continue;
            }
            if (s[p.i] == '}') {
                r->close_pos = p.i++;
                break;
            }
            return -1;
        }
    }
    j_ws(&p);
    return p.i == n ? 0 : -1;
}

static int write_atomic(const char *path, const char *a, size_t al, const char *b, size_t bl,
                        const char *c, size_t cl, mode_t mode)
{
    char tmp[PATH_MAX];
    int fd;

    snprintf(tmp, sizeof(tmp), "%s.tmp", path);
    fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, mode);
    if (fd < 0)
        return -1;
    fchmod(fd, mode);
    if ((al && write(fd, a, al) != (ssize_t)al) || (bl && write(fd, b, bl) != (ssize_t)bl) ||
        (cl && write(fd, c, cl) != (ssize_t)cl) || fsync(fd) < 0) {
        close(fd);
        unlink(tmp);
        return -1;
    }
    if (close(fd) < 0 || rename(tmp, path) < 0) {
        unlink(tmp);
        return -1;
    }
    return 0;
}

/* Returns the SBC IPv4 via mDNS into ip (>= 16 bytes), or -1. */
static int resolve_sbc(char *ip, size_t ipsz)
{
    char *argv[] = {(char *)RESOLVER_BIN, (char *)"-4", (char *)SBC_HOSTNAME, NULL};
    char out[256];
    struct in_addr a;
    char *save = NULL, *host, *addr;

    if (run_cmd(argv, 10, out, sizeof(out), NULL, 0) != 0)
        return -1;
    host = strtok_r(out, " \t\r\n", &save);
    addr = host ? strtok_r(NULL, " \t\r\n", &save) : NULL;
    if (!addr || inet_pton(AF_INET, addr, &a) != 1)
        return -1;
    snprintf(ip, ipsz, "%s", addr);
    return 0;
}

/*
 * Keep remote_host in api-server.json equal to the SBC mDNS name.
 * Only remote_host is touched (everything else in the file stays
 * byte-for-byte), and only when the SBC resolves and the value differs.
 * Returns 1 changed, 0 unchanged/not reachable/unreadable, -1 error.
 */
static int sync_remote_host(void)
{
    static const char want[] = "\"" SBC_HOSTNAME "\"";
    char ip[32];
    struct stat st;
    char *buf = NULL;
    size_t len = 0;
    struct jfind jf;
    int rc;

    if (resolve_sbc(ip, sizeof(ip)) != 0)
        return 0;

    if (stat(API_CONFIG, &st) == 0) {
        FILE *f;

        if (st.st_size > JSON_MAX_BYTES) {
            log_msg("api-server.json unreadable, not touching it: file too big");
            return 0;
        }
        buf = malloc((size_t)st.st_size + 1);
        f = buf ? fopen(API_CONFIG, "r") : NULL;
        if (!f) {
            log_msg("api-server.json unreadable, not touching it: %s", strerror(errno));
            free(buf);
            return 0;
        }
        len = fread(buf, 1, (size_t)st.st_size, f);
        fclose(f);
        buf[len] = '\0';

        if (json_scan(buf, len, &jf) != 0) {
            log_msg("api-server.json unreadable, not touching it: invalid JSON object");
            free(buf);
            return 0;
        }

        if (jf.found) {
            if (jf.vend - jf.vstart == sizeof(want) - 1 && memcmp(buf + jf.vstart, want, sizeof(want) - 1) == 0) {
                free(buf);
                return 0;
            }
            rc = write_atomic(API_CONFIG, buf, jf.vstart, want, sizeof(want) - 1, buf + jf.vend, len - jf.vend,
                              st.st_mode & 07777);
        } else if (jf.empty) {
            static const char body[] = "\n    \"remote_host\": " "\"" SBC_HOSTNAME "\"" "\n";
            rc = write_atomic(API_CONFIG, buf, jf.open_pos + 1, body, sizeof(body) - 1, buf + jf.close_pos,
                              len - jf.close_pos, st.st_mode & 07777);
        } else {
            static const char add[] = ",\n    \"remote_host\": " "\"" SBC_HOSTNAME "\"";
            rc = write_atomic(API_CONFIG, buf, jf.last_end, add, sizeof(add) - 1, buf + jf.last_end,
                              len - jf.last_end, st.st_mode & 07777);
        }
        free(buf);
    } else {
        static const char fresh[] = "{\n    \"sync_firmware_res\": true,\n    \"remote_host\": \"" SBC_HOSTNAME "\"\n}\n";
        rc = write_atomic(API_CONFIG, fresh, sizeof(fresh) - 1, NULL, 0, NULL, 0, 0644);
    }

    if (rc != 0) {
        set_err("cannot write %s: %s", API_CONFIG, strerror(errno));
        return -1;
    }
    log_msg("api-server.json: remote_host set to %s", SBC_HOSTNAME);
    return 1;
}

/* ------------------------------------------------------------------ */
/* main                                                               */
/* ------------------------------------------------------------------ */

static void stop_handler(int sig)
{
    (void)sig;
    running = 0;
}

static int find_plugin_dir(const char *argv0, char *dir, size_t sz)
{
    char exe[PATH_MAX], *slash;
    ssize_t n = readlink("/proc/self/exe", exe, sizeof(exe) - 1);

    if (n > 0) {
        exe[n] = '\0';
    } else if (!realpath(argv0, exe)) {
        return -1;
    }
    /* <plugin>/bin/<exe> -> <plugin> */
    slash = strrchr(exe, '/');
    if (!slash)
        return -1;
    *slash = '\0';
    slash = strrchr(exe, '/');
    if (!slash)
        return -1;
    *slash = '\0';
    snprintf(dir, sz, "%s", exe[0] ? exe : "/");
    return 0;
}

int main(int argc, char **argv)
{
    struct sigaction sa;
    char plugin_dir[PATH_MAX];
    int i, do_once = 0, do_sync = 0;

    for (i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--sync") == 0)
            do_sync = 1;
        else if (strcmp(argv[i], "--once") == 0)
            do_once = 1;
    }

    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = stop_handler; /* no SA_RESTART: sleep() returns early */
    sigemptyset(&sa.sa_mask);
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);

    if (find_plugin_dir(argv[0], plugin_dir, sizeof(plugin_dir)) != 0) {
        fprintf(stderr, "ERROR: cannot determine plugin directory\n");
        return 1;
    }
    snprintf(avahi_config, sizeof(avahi_config), "%s/config/avahi-daemon.conf", plugin_dir);

    if (do_sync) {
        int rc = sync_remote_host();
        if (rc < 0) {
            printf("ERROR: %s\n", errmsg);
            return 1;
        }
        puts(rc == 1 ? "remote_host updated" : "remote_host unchanged (or SBC not reachable)");
        return 0;
    }

    if (do_once) {
        if (ensure_services() != 0) {
            log_msg("ERROR: %s", errmsg);
            printf("ERROR: %s\n", errmsg);
            return 1;
        }
        return 0;
    }

    log_msg("OpenCreator mDNS supervisor started");
    while (running) {
        int t;

        if (ensure_services() != 0)
            log_msg("ERROR: %s", errmsg);

        if (sync_remote_host() < 0)
            log_msg("ERROR syncing remote_host: %s", errmsg);

        /* Short sleeps so a stop request is handled promptly. */
        for (t = 0; t < CHECK_INTERVAL && running; t++)
            sleep(1);
    }

    log_msg("OpenCreator mDNS supervisor stopped");
    return 0;
}
