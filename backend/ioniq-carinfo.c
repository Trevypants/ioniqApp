/*
 * ioniq-carinfo.c - Live car data and service reminder for petrol / diesel / hybrid cars (Gen5W_L).
 *
 * Reads a few broadcast frames from raw SocketCAN (never sends), feeds the split-screen panel
 * (IoniqFuelPanel.qml) through /tmp/ioniq_panel, counts down the km to the next service, and
 * keeps one line per finished drive in drives.csv.
 * Frames only pile up in the kernel queue while this process sleeps; it wakes once per 1-2 s
 * to drain them, and waits on the socket itself while the car's bus is silent.
 *
 * "drive" is a second, separate process for every kind of car: see ioniq-drivedata.h.
 */
#define _GNU_SOURCE

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <math.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifdef __linux__
#include <linux/can.h>
#include <linux/can/raw.h>
#include <net/if.h>
#include <sys/xattr.h>
#endif

#ifdef __APPLE__
#define MTIM st_mtimespec
#else
#define MTIM st_mtim
#endif

#define NEVER          (-1000000000000LL)
#define STALE_MS       10000LL
#define RUN_FRESH_MS   4000LL     /* engine counts as off this long after its last frame */
#define RUN_RPM        200.0
#define NEW_TRIP_MS    600000LL
#define VISIBLE_MS     12000LL
#define SAVE_EVERY_MS  300000LL
#define FIRST_SAVE_MS  30000LL
#define REMIND_FROM_MS 20000LL    /* let the clock and the home screen settle first */
#define REMIND_TO_MS   600000LL
#define ODO_JUMP       20000      /* 2000 km in 0.1 km */
#define RING_N         60
#define RING_NONE      INT_MIN
#define DRAIN_SAFE     200        /* frames that fit the socket queue even at ~2 KB truesize each */
#define DRAIN_MAX      4096
#define TILES          11
#define DRIVES_MAX     200
#define DRIVES_CAP     32768      /* 200 lines need about 16 KB */
#define DRIVE_MIN_M    500.0
#define DRIVE_OFF_MS   30000LL    /* a red light with the engine off (start-stop, hybrid) is not worth a write */

static volatile sig_atomic_t g_stop = 0;

static void on_term(int sig) {
    (void)sig;
    g_stop = 1;
}

/* BOOTTIME = MONOTONIC + suspend time: a night in standby must not look like a short stop. */
static int64_t now_ms(void) {
    struct timespec ts;
#ifdef __linux__
    if (clock_gettime(CLOCK_BOOTTIME, &ts) != 0)
#endif
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
}

static const char *env_or(const char *name, const char *def) {
    const char *v = getenv(name);
    return (v && *v) ? v : def;
}

static const char *base_dir(void) { return env_or("IONIQAPP_BASE", "/rw_data/ioniqapp"); }
static const char *box_dir(void) { return env_or("IONIQ_PANELBOX", "/tmp/ioniq_panel"); }

/* ============================================================================
 * Files
 * ============================================================================ */

static void smack_fd(int fd, const char *label) {
#ifdef __linux__
    (void)fsetxattr(fd, "security.SMACK64", label, 1, 0);
#else
    (void)fd;
    (void)label;
#endif
}

/* Atomic replace inside an open directory; never follows a planted symlink. */
static int write_at(int dfd, const char *name, const char *label, const char *data, int durable) {
    char tmp[64];
    size_t len = strlen(data), off = 0;
    snprintf(tmp, sizeof(tmp), "%s.n", name);
    (void)unlinkat(dfd, tmp, 0);
    int fd = openat(dfd, tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0644);
    if (fd < 0) return -1;
    (void)fchmod(fd, 0644);
    smack_fd(fd, label);
    while (off < len) {
        ssize_t n = write(fd, data + off, len - off);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        off += (size_t)n;
    }
    int ok = (off == len);
    if (ok && durable && fsync(fd) != 0) ok = 0;
    if (close(fd) != 0) ok = 0;
    if (ok && renameat(dfd, tmp, dfd, name) == 0) {
        if (durable) (void)fsync(dfd);   /* or a power cut can undo the rename */
        return 0;
    }
    (void)unlinkat(dfd, tmp, 0);
    return -1;
}

static int write_base(const char *name, const char *data) {
    int dfd = open(base_dir(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dfd < 0) return -1;
    int rc = write_at(dfd, name, "_", data, 1);
    close(dfd);
    return rc;
}

static int read_base(const char *name, char *out, size_t cap) {
    char path[PATH_MAX];
    size_t len = 0;
    out[0] = '\0';
    snprintf(path, sizeof(path), "%s/%s", base_dir(), name);
    int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return -1;
    while (len < cap - 1) {
        ssize_t n = read(fd, out + len, cap - 1 - len);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        len += (size_t)n;
    }
    close(fd);
    out[len] = '\0';
    return 0;
}

/* Value of "key=" at a line start. A last line without '\n' was cut off, unless allow_cut. */
static int get_key(const char *text, const char *key, int allow_cut, char *out, size_t cap) {
    size_t kl = strlen(key);
    for (const char *p = text; p && *p;) {
        const char *e = strchr(p, '\n');
        if (strncmp(p, key, kl) == 0 && p[kl] == '=' && (e || allow_cut)) {
            const char *v = p + kl + 1;
            size_t n = e ? (size_t)(e - v) : strlen(v);
            while (n > 0 && (v[n - 1] == '\r' || v[n - 1] == ' ')) n--;
            if (n >= cap) return 0;
            memcpy(out, v, n);
            out[n] = '\0';
            return 1;
        }
        p = e ? e + 1 : NULL;
    }
    return 0;
}

static int get_int(const char *text, const char *key, long lo, long hi, long *out) {
    char b[24], *end;
    if (!get_key(text, key, 0, b, sizeof(b)) || !b[0]) return 0;
    errno = 0;
    long v = strtol(b, &end, 10);
    if (errno || *end || v < lo || v > hi) return 0;
    *out = v;
    return 1;
}

/* ============================================================================
 * Car model: decoding, trip, histories, service countdown
 * ============================================================================ */

enum { V_RPM, V_SPD, V_CLT, V_V12, V_AVG, V_RANGE, V_OT, V_ATF, V_N };

typedef struct { double v; int64_t t; } Val;

typedef struct {
    int v[RING_N];
    int head;              /* oldest slot */
    int64_t period, slot;  /* slot = now / period of the bucket being filled, -1 = none yet */
    double sum;
    int n;
} Ring;

typedef struct {
    int64_t start, last_tick;
    Val val[V_N];
    int64_t rpm_main_t;    /* last 0x316, so 0x15F stays a fallback */
    int can1_seen, can0_seen;
    double spd_sum;
    int spd_n;
    Ring hr, hc;

    int running, trip;
    int64_t run_start, last_run, trip_ms, trip_start;
    long rpm_pass, clt_pass;    /* highest value in this pass, LONG_MIN = none */
    long rpm_max, clt_max;      /* ...and in this trip while the engine ran */
    long trip_odo0;        /* odometer where this trip began, -1 until a frame comes */
    double since_m;        /* metres integrated from speed since the last odometer frame */
    double trip_m;

    long odo;              /* 0.1 km, -1 = unknown */
    int odo_live;          /* a frame came in this process, not only the saved value */
    long cand;
    int cand_n;
    int svc_known, svc_live;
    long svc, svc_odo;     /* km; svc_odo -1 = bind to the next odometer frame */

    char rem_day[16];
} Model;

static void ring_init(Ring *r, int64_t period) {
    memset(r, 0, sizeof(*r));
    for (int i = 0; i < RING_N; i++) r->v[i] = RING_NONE;
    r->period = period;
    r->slot = -1;
}

static void ring_advance(Ring *r, int64_t now) {
    int64_t s = now / r->period;
    if (r->slot < 0) r->slot = s;
    if (s - r->slot > RING_N + 1) r->slot = s - (RING_N + 1);
    while (r->slot < s) {
        r->v[r->head] = r->n ? (int)lround(r->sum / r->n) : RING_NONE;
        r->head = (r->head + 1) % RING_N;
        r->sum = 0;
        r->n = 0;
        r->slot++;
    }
}

static void ring_add(Ring *r, double v) {
    r->sum += v;
    r->n++;
}

static void model_init(Model *m, int64_t now) {
    memset(m, 0, sizeof(*m));
    m->start = m->last_tick = now;
    for (int i = 0; i < V_N; i++) m->val[i].t = NEVER;
    m->rpm_main_t = m->last_run = NEVER;
    ring_init(&m->hr, 5000);
    ring_init(&m->hc, 10000);
    m->odo = m->trip_odo0 = m->svc_odo = -1;
    m->rpm_pass = m->clt_pass = m->rpm_max = m->clt_max = LONG_MIN;
}

static int fresh(const Model *m, int k, int64_t now) {
    return now - m->val[k].t <= STALE_MS;
}

static void put(Model *m, int k, double v, int64_t now) {
    m->val[k].v = v;
    m->val[k].t = now;
    long *top = k == V_RPM ? &m->rpm_pass : k == V_CLT ? &m->clt_pass : NULL;
    if (top && lround(v) > *top) *top = lround(v);
}

static int svc_shown(const Model *m, long *out) {
    if (!m->svc_known) return 0;
    *out = (m->svc_odo < 0 || m->odo < 0) ? m->svc : m->svc - (m->odo / 10 - m->svc_odo);
    return 1;
}

static void trip_update(Model *m) {
    double d = m->since_m;
    if (m->trip_odo0 >= 0) d += (double)(m->odo - m->trip_odo0) * 100.0;
    if (d > m->trip_m) m->trip_m = d;   /* the odometer may correct the estimate: never count down */
}

static void odo_accept(Model *m, long raw, int rebase) {
    long shown;
    if (rebase && (m->svc_live || raw < m->odo) && svc_shown(m, &shown)) {
        m->svc = shown;
        m->svc_odo = -1;
    }
    m->odo = raw;
    m->odo_live = 1;
    m->cand_n = 0;
    if (m->svc_known && m->svc_odo < 0) m->svc_odo = raw / 10;
    if (m->trip) {
        if (rebase || m->trip_odo0 < 0) m->trip_odo0 = raw - lround(m->trip_m / 100.0);
        m->since_m = 0;
        trip_update(m);
    }
}

static void odo_frame(Model *m, long raw) {
    if (raw <= 0) return;
    if (m->odo < 0 || (raw >= m->odo && raw - m->odo <= ODO_JUMP)) {
        odo_accept(m, raw, 0);
        return;
    }
    /* Backwards or a big jump: believe it only when three frames agree within 1 km */
    m->cand_n = (m->cand_n > 0 && labs(raw - m->cand) <= 10) ? m->cand_n + 1 : 1;
    m->cand = raw;
    if (m->cand_n >= 3) odo_accept(m, raw, 1);
}

static void svc_frame(Model *m, long interval, long raw) {
    long shown;
    if (interval == 0 || raw > interval) return;
    /* A cluster that stops at 0 must not reset our own overdue count */
    if (raw == 0 && svc_shown(m, &shown) && shown <= 0) return;
    m->svc = raw;
    m->svc_known = m->svc_live = 1;
    m->svc_odo = m->odo_live ? m->odo / 10 : -1;
}

/* bus: 0 = can0, 1 = can1, anything else is ignored */
static void model_frame(Model *m, int bus, uint32_t id, int dlc, const uint8_t *d, int64_t now) {
    id &= 0x1FFFFFFFu;
    if (bus == 1) {
        m->can1_seen = 1;
        if (id == 0x316 && dlc >= 7) {
            unsigned r = d[2] | (unsigned)d[3] << 8;
            if (r != 0xFFFF) {
                put(m, V_RPM, r * 0.25, now);
                m->rpm_main_t = now;
                ring_add(&m->hr, r * 0.25);
            }
            if (d[6] != 0xFF) {
                put(m, V_SPD, d[6], now);
                m->spd_sum += d[6];
                m->spd_n++;
            }
        } else if (id == 0x329 && dlc >= 2) {
            if (d[1] != 0 && d[1] != 0xFF) {
                put(m, V_CLT, d[1] * 0.75 - 48.0, now);
                ring_add(&m->hc, d[1] * 0.75 - 48.0);
            }
        } else if (id == 0x545 && dlc >= 4) {
            if (d[3] != 0 && d[3] != 0xFF) put(m, V_V12, d[3] * 0.1015625, now);
        } else if (id == 0x50C && dlc >= 5) {
            int a = (d[0] >> 6) + d[1] * 4, r = d[3] + (d[4] & 3) * 256;
            if (a != 0 && a != 1023) put(m, V_AVG, a * 0.1, now);
            if (r != 0 && r != 1023) put(m, V_RANGE, r, now);
        } else if (id == 0x383 && dlc >= 4) {
            if (d[3] != 0 && d[3] != 0xFF) put(m, V_OT, d[3] * 0.5 - 40.0, now);
        } else if (id == 0x111 && dlc >= 5) {
            if (d[4] != 0 && d[4] != 0xFF) put(m, V_ATF, d[4] - 40.0, now);
        }
    } else if (bus == 0) {
        if (id == 0x15F && dlc >= 3) {
            unsigned r = (unsigned)d[1] << 8 | d[2];
            if (r != 0xFFFF) {
                m->can0_seen = 1;
                if (now - m->rpm_main_t > STALE_MS) {
                    put(m, V_RPM, r * 0.25, now);
                    ring_add(&m->hr, r * 0.25);
                }
            }
        } else if (id == 0x56E && dlc >= 4) {
            long raw = (long)d[1] << 16 | (long)d[2] << 8 | d[3];
            if (raw > 0 && raw != 0xFFFFFF) {
                m->can0_seen = 1;
                odo_frame(m, raw);
            }
        } else if (id == 0x1D5 && dlc >= 8) {
            long interval = (long)d[2] << 8 | d[3];
            long raw = (long)d[6] << 8 | d[7];
            if (interval != 0 && raw <= interval) {
                m->can0_seen = 1;
                svc_frame(m, interval, raw);
            }
        }
    }
}

/* Call before the frames of a pass... */
static void model_begin(Model *m, int64_t now) {
    ring_advance(&m->hr, now);
    ring_advance(&m->hc, now);
    m->spd_sum = 0;
    m->spd_n = 0;
    m->rpm_pass = m->clt_pass = LONG_MIN;
}

/* ...and after them. Returns 1 when the engine has just stopped. */
static int model_end(Model *m, int64_t now) {
    int64_t dt = now - m->last_tick;
    int was = m->running;
    m->last_tick = now;
    if (dt < 0) dt = 0;
    if (dt > STALE_MS) dt = STALE_MS;

    /* Moving with the engine stopped (hybrid) is still driving */
    m->running = (now - m->val[V_RPM].t <= RUN_FRESH_MS && m->val[V_RPM].v >= RUN_RPM) ||
                 (now - m->val[V_SPD].t <= RUN_FRESH_MS && m->val[V_SPD].v > 0);
    if (!m->running) return was;

    if (!was) {
        m->run_start = now;
        if (!m->trip || now - m->last_run >= NEW_TRIP_MS) {
            m->trip = 1;
            m->trip_start = now;
            m->trip_ms = 0;
            m->rpm_max = m->clt_max = LONG_MIN;
            m->trip_odo0 = -1;
            m->since_m = m->trip_m = 0;
        }
    } else {
        double kmh = m->spd_n ? m->spd_sum / m->spd_n
                   : now - m->val[V_SPD].t <= RUN_FRESH_MS ? m->val[V_SPD].v : 0;
        m->trip_ms += dt;
        m->since_m += kmh / 3.6 * (double)dt / 1000.0;
        trip_update(m);
    }
    if (m->rpm_pass > m->rpm_max) m->rpm_max = m->rpm_pass;
    if (m->clt_pass > m->clt_max) m->clt_max = m->clt_pass;
    m->last_run = now;
    return 0;
}

static void state_parse(Model *m, const char *text) {
    long v;
    if (get_int(text, "odo", 1, 1600000, &v)) m->odo = v * 10;
    if (get_int(text, "svc", -200000, 65535, &v)) {
        m->svc = v;
        m->svc_known = 1;
        if (m->odo > 0 && get_int(text, "svc_odo", 0, m->odo / 10, &v)) m->svc_odo = v;
    }
}

/* Whole km, so the file changes at most once per km */
static void state_format(const Model *m, char *out, size_t cap) {
    int n = 0;
    out[0] = '\0';
    if (m->odo > 0) n += snprintf(out + n, cap - (size_t)n, "odo=%ld\n", m->odo / 10);
    if (m->svc_known) n += snprintf(out + n, cap - (size_t)n, "svc=%ld\n", m->svc);
    if (m->svc_known && m->svc_odo >= 0) snprintf(out + n, cap - (size_t)n, "svc_odo=%ld\n", m->svc_odo);
}

/* today is "" while the clock is not set yet */
static int remind_due(const Model *m, int service_km, const char *today, int64_t now, long *km) {
    return service_km > 0 && m->running && *today && strcmp(today, m->rem_day) != 0 &&
           now - m->run_start >= REMIND_FROM_MS && now - m->run_start <= REMIND_TO_MS &&
           svc_shown(m, km) && *km <= service_km;
}

/* ============================================================================
 * Settings, choices and the panel line
 * ============================================================================ */

typedef struct {
    char lang[8];
    int service_km;
    int drives;            /* keep the drive history (DRIVE_LOG=on) */
    double price;          /* of a litre of fuel, 0 = not set */
    char cur[4];
    int hd, tl[6];
} Conf;

static void conf_init(Conf *c) {
    static const int def[6] = { 0, 1, 2, 3, 5, 6 };
    memset(c, 0, sizeof(*c));
    strcpy(c->lang, "en");
    memcpy(c->tl, def, sizeof(def));
}

static int parse_tl(const char *s, int out[6]) {
    int t[6];
    unsigned used = 0;
    for (int i = 0; i < 6; i++) {
        if (*s < '0' || *s > '9') return 0;
        int v = *s++ - '0';
        if (v == 1 && *s == '0') { v = 10; s++; }
        if (v >= TILES || (used & 1u << v) || *s != (i < 5 ? '.' : '\0')) return 0;
        used |= 1u << v;
        t[i] = v;
        s++;
    }
    memcpy(out, t, sizeof(t));
    return 1;
}

static int parse_hd(const char *s, int *out) {
    if ((s[0] != '0' && s[0] != '1') || s[1]) return 0;
    *out = s[0] - '0';
    return 1;
}

static void choices_parse(Conf *c, const char *text) {
    char b[32];
    if (get_key(text, "hd", 0, b, sizeof(b))) (void)parse_hd(b, &c->hd);
    if (get_key(text, "tl", 0, b, sizeof(b))) (void)parse_tl(b, c->tl);
}

static void choices_format(const Conf *c, char *out, size_t cap) {
    snprintf(out, cap, "hd=%d\ntl=%d.%d.%d.%d.%d.%d\n", c->hd,
             c->tl[0], c->tl[1], c->tl[2], c->tl[3], c->tl[4], c->tl[5]);
}

static int lang_ok(const char *s) {
    size_t n = strlen(s);
    return (n == 2 || n == 3) && strspn(s, "abcdefghijklmnopqrstuvwxyz") == n;
}

/* Same order as get_lang() in ioniq-lang.sh */
static void settings_parse(Conf *c, const char *text) {
    static const char *const keys[] = { "LANG_MODE", "LANG", "DETECTED_LANG" };
    char b[32];
    strcpy(c->lang, "en");
    for (int i = 0; i < 3; i++) {
        if (get_key(text, keys[i], 1, b, sizeof(b)) && lang_ok(b)) {
            strcpy(c->lang, b);
            break;
        }
    }
    c->service_km = 0;
    if (get_key(text, "SERVICE_KM", 1, b, sizeof(b)) &&
        (!strcmp(b, "500") || !strcmp(b, "1000") || !strcmp(b, "2000"))) c->service_km = atoi(b);
    c->drives = get_key(text, "DRIVE_LOG", 1, b, sizeof(b)) && !strcmp(b, "on");
    /* "6.49:PLN", for the drive data */
    c->price = 0;
    if (get_key(text, "FUEL_PRICE", 1, b, sizeof(b))) {
        size_t n = strcspn(b, ":");
        if (n > 0 && n <= 6 && strspn(b, "0123456789.") == n && strlen(b + n) == 4 &&
            strspn(b + n + 1, "ABCDEFGHIJKLMNOPQRSTUVWXYZ") == 3) {
            memcpy(c->cur, b + n + 1, 4);
            c->price = strtod(b, NULL);
        }
    }
}

static void settings_reload(Conf *c) {
    static struct stat last;
    char path[PATH_MAX], text[8192];
    struct stat st;
    snprintf(path, sizeof(path), "%s/settings.conf", base_dir());
    if (stat(path, &st) != 0) memset(&st, 0, sizeof(st));
    if (st.st_ino == last.st_ino && st.st_size == last.st_size &&
        st.MTIM.tv_sec == last.MTIM.tv_sec && st.MTIM.tv_nsec == last.MTIM.tv_nsec) return;
    last = st;
    (void)read_base("settings.conf", text, sizeof(text));
    settings_parse(c, text);
}

typedef struct { char *p; size_t left; } Out;

static void add(Out *o, const char *fmt, ...) __attribute__((format(printf, 2, 3)));
static void add(Out *o, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(o->p, o->left, fmt, ap);
    va_end(ap);
    if (n < 0) return;
    if ((size_t)n >= o->left) n = (int)o->left - 1;
    o->p += n;
    o->left -= (size_t)n;
}

static void add_ring(Out *o, const char *key, const Ring *r) {
    add(o, " %s=", key);
    for (int i = 0; i < RING_N; i++) {
        int v = r->v[(r->head + i) % RING_N];
        if (i) add(o, ",");
        if (v == RING_NONE) add(o, "-");
        else add(o, "%d", v);
    }
}

/* live = 0 leaves out what will be outdated when the panel is opened again */
static void line_format(const Model *m, const Conf *c, long seq, int live, int64_t now,
                        char *buf, size_t cap) {
    static const struct { int k; const char *name; int dec; } F[] = {
        { V_RPM, "rpm", 0 }, { V_SPD, "spd", 0 }, { V_CLT, "clt", 0 }, { V_ATF, "atf", 0 },
        { V_OT, "ot", 1 }, { V_V12, "v12", 1 }, { V_RANGE, "range", 0 }, { V_AVG, "avg", 1 },
    };
    Out o = { buf, cap };
    long svc;
    add(&o, "n=%ld lang=%s hd=%d tl=%d.%d.%d.%d.%d.%d", seq, c->lang, c->hd,
        c->tl[0], c->tl[1], c->tl[2], c->tl[3], c->tl[4], c->tl[5]);
    if (!m->can1_seen && !m->can0_seen && now - m->start >= STALE_MS) add(&o, " err=no-can");
    for (size_t i = 0; live && i < sizeof(F) / sizeof(F[0]); i++) {
        if (!fresh(m, F[i].k, now)) continue;
        if (F[i].dec) add(&o, " %s=%.1f", F[i].name, m->val[F[i].k].v);
        else add(&o, " %s=%ld", F[i].name, lround(m->val[F[i].k].v));
    }
    if (m->odo > 0) add(&o, " odo=%ld", m->odo / 10);
    if (svc_shown(m, &svc)) add(&o, " svc=%ld", svc);
    if (live && m->trip) add(&o, " dk=%.1f dt=%lld", m->trip_m / 1000.0, (long long)(m->trip_ms / 1000));
    if (live) {
        add_ring(&o, "hr", &m->hr);
        add_ring(&o, "hc", &m->hc);
    }
    add(&o, "\n");
}

/* ============================================================================
 * Panel box
 * ============================================================================ */

static int box_open(void) {
    static ino_t known;
    const char *path = box_dir();
    struct stat st;
    for (int i = 0; i < 2; i++) {
        int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (fd >= 0) {
            if (fstat(fd, &st) == 0 && (st.st_ino != known || (st.st_mode & 0777) != 0777)) {
                known = st.st_ino;
                (void)fchmod(fd, 0777);
                smack_fd(fd, "*");
            }
            return fd;
        }
        if (errno == ENOTDIR || errno == ELOOP) (void)unlink(path);
        else if (errno != ENOENT) return -1;
        if (mkdir(path, 0777) != 0) return -1;
    }
    return -1;
}

/* Takes and deletes the panel's files. Returns bit 0 = panel is visible, bit 1 = choice changed. */
static int box_scan(int bfd, Conf *c) {
    int res = 0, seen = 0;
    struct timespec hd_t = { 0, 0 }, tl_t = { 0, 0 };
    Conf old = *c;
    int dfd = openat(bfd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    DIR *dir = dfd >= 0 ? fdopendir(dfd) : NULL;
    if (!dir) {
        if (dfd >= 0) close(dfd);
        return 0;
    }
    struct dirent *de;
    while ((de = readdir(dir)) != NULL && seen++ < 256) {
        char v[32];
        struct stat st;
        const char *n = de->d_name;
        size_t len = strlen(n);
        if (n[0] == '.' || strcmp(n, "line") == 0) continue;
        int reg = fstatat(bfd, n, &st, AT_SYMLINK_NOFOLLOW) == 0 && S_ISREG(st.st_mode);
        if (unlinkat(bfd, n, 0) != 0) {
            (void)unlinkat(bfd, n, AT_REMOVEDIR);
            continue;
        }
        if (!reg || len < 7 || len - 7 >= sizeof(v) || strcmp(n + len - 4, ".png") != 0) continue;
        if (strcmp(n, "see.png") == 0) {
            res |= 1;
            continue;
        }
        /* Two quick taps can both be waiting: the newer file wins */
        struct timespec *t = strncmp(n, "hd_", 3) == 0 ? &hd_t : strncmp(n, "tl_", 3) == 0 ? &tl_t : NULL;
        if (!t || st.MTIM.tv_sec < t->tv_sec ||
            (st.MTIM.tv_sec == t->tv_sec && st.MTIM.tv_nsec < t->tv_nsec)) continue;
        memcpy(v, n + 3, len - 7);
        v[len - 7] = '\0';
        if (t == &hd_t ? parse_hd(v, &c->hd) : parse_tl(v, c->tl)) {
            *t = st.MTIM;
            res |= 1;
        }
    }
    closedir(dir);
    if (c->hd != old.hd || memcmp(c->tl, old.tl, sizeof(old.tl)) != 0) res |= 2;
    return res;
}

/* ============================================================================
 * Frame source: SocketCAN, or a text file for tests (IONIQ_CARINFO_REPLAY)
 * ============================================================================ */

typedef void (*Sink)(void *ctx, int bus, uint32_t id, int dlc, const uint8_t *d, int64_t t);

typedef struct {
    const uint32_t *ids;
    int nids;
    int stamps;            /* give the sink the time a frame arrived, not the time it was read */
    int64_t last;          /* newest time given to the sink */
    Sink sink;
    void *ctx;
    const char *replay;
    int fd;
    int64_t retry_at, backoff;
    struct { int idx, bus; } ifs[8];
    int nifs;
} Source;

static void source_init(Source *s) {
    memset(s, 0, sizeof(*s));
    s->fd = -1;
    s->replay = getenv("IONIQ_CARINFO_REPLAY");
    if (s->replay && !*s->replay) s->replay = NULL;
}

static int bus_of(const char *name) {
    return strcmp(name, "can0") == 0 ? 0 : strcmp(name, "can1") == 0 ? 1 : -1;
}

/* "can1 316 05 1a 48 0d 1a 14 00 7f" */
static int replay_line(Sink sink, void *ctx, const char *s, int64_t now) {
    char ifn[8];
    unsigned id, b;
    int used = 0, dlc = 0;
    uint8_t d[8] = { 0 };
    if (sscanf(s, "%7s %x%n", ifn, &id, &used) != 2) return 0;
    while (dlc < 8) {
        int k = 0;
        s += used;
        if (sscanf(s, "%2x%n", &b, &k) != 1) break;
        d[dlc++] = (uint8_t)b;
        used = k;
    }
    sink(ctx, bus_of(ifn), id, dlc, d, now);
    return 1;
}

#ifdef __linux__
static int can_open(const Source *src) {
    enum { N = 16 };
    int s = socket(PF_CAN, SOCK_RAW | SOCK_NONBLOCK | SOCK_CLOEXEC, CAN_RAW);
    if (s < 0) return -1;
    int rcvbuf = src->stamps ? 1048576 : 262144;   /* the drive data has frames every 10-20 ms */
    if (setsockopt(s, SOL_SOCKET, SO_RCVBUFFORCE, &rcvbuf, sizeof(rcvbuf)) != 0)
        (void)setsockopt(s, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof(rcvbuf));

    /* No CAN_EFF_FLAG in the mask: can0 frames may carry it on 11-bit ids */
    struct can_filter flt[N];
    int n = src->nids < N ? src->nids : N, on = 1;
    for (int i = 0; i < n; i++) {
        flt[i].can_id = src->ids[i];
        flt[i].can_mask = CAN_EFF_MASK | CAN_RTR_FLAG;
    }
    struct sockaddr_can addr;
    memset(&addr, 0, sizeof(addr));
    addr.can_family = AF_CAN;
    addr.can_ifindex = 0;   /* all interfaces, also ones that appear later */
    if (setsockopt(s, SOL_CAN_RAW, CAN_RAW_FILTER, flt, (socklen_t)(n * (int)sizeof(flt[0]))) != 0 ||
        bind(s, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(s);
        return -1;
    }
    if (src->stamps) (void)setsockopt(s, SOL_SOCKET, SO_TIMESTAMP, &on, sizeof(on));
    return s;
}

static int if_bus(Source *s, int idx) {
    char name[IF_NAMESIZE];
    for (int i = 0; i < s->nifs; i++)
        if (s->ifs[i].idx == idx) return s->ifs[i].bus;
    if (!if_indextoname((unsigned)idx, name)) return -1;
    if (s->nifs == 8) s->nifs = 0;
    s->ifs[s->nifs].idx = idx;
    s->ifs[s->nifs].bus = bus_of(name);
    return s->ifs[s->nifs++].bus;
}

static void retry_later(Source *s, int64_t now) {
    s->backoff = s->backoff == 0 ? 1000 : s->backoff < 30000 ? s->backoff * 2 : 60000;
    s->retry_at = now + s->backoff;
}

/* When the frame arrived, on the clock of now_ms(). The kernel uses the wall clock, which jumps when the GPS time
 * comes in: a time that cannot be right becomes the time of the frame before. */
static int64_t frame_time(Source *s, struct msghdr *mh, int64_t real_off, int64_t now) {
    int64_t t = now;
    for (struct cmsghdr *c = CMSG_FIRSTHDR(mh); s->stamps && c; c = CMSG_NXTHDR(mh, c)) {
        struct timeval tv;
        if (c->cmsg_level != SOL_SOCKET || c->cmsg_type != SCM_TIMESTAMP) continue;
        memcpy(&tv, CMSG_DATA(c), sizeof(tv));
        t = (int64_t)tv.tv_sec * 1000LL + tv.tv_usec / 1000 - real_off;
        if (t > now + 200 || t < now - 30000) t = s->last;
    }
    if (t < s->last) t = s->last;
    s->last = t;
    return t;
}
#endif

/* Reads everything queued. Returns the number of frames. */
static int source_drain(Source *s, int64_t now) {
    int n = 0;
    if (s->replay) {
        /* The file is the bus right now: read again on every pass, empty = silent */
        char buf[128];
        FILE *f = fopen(s->replay, "r");
        while (f && n < DRAIN_MAX && fgets(buf, sizeof(buf), f)) n += replay_line(s->sink, s->ctx, buf, now);
        if (f) fclose(f);
        return n;
    }
#ifdef __linux__
    if (s->fd < 0) {
        if (now < s->retry_at) return 0;
        s->fd = can_open(s);
        if (s->fd < 0) {
            retry_later(s, now);
            return 0;
        }
    }
    struct timespec real;
    clock_gettime(CLOCK_REALTIME, &real);
    int64_t real_off = (int64_t)real.tv_sec * 1000LL + real.tv_nsec / 1000000L - now_ms();
    while (n < DRAIN_MAX) {
        struct can_frame cf;
        struct sockaddr_can src;
        struct iovec iov = { &cf, sizeof(cf) };
        union { char b[128]; struct cmsghdr align; } ctl;
        struct msghdr mh;
        memset(&mh, 0, sizeof(mh));
        mh.msg_name = &src;
        mh.msg_namelen = sizeof(src);
        mh.msg_iov = &iov;
        mh.msg_iovlen = 1;
        if (s->stamps) {
            mh.msg_control = ctl.b;
            mh.msg_controllen = sizeof(ctl.b);
        }
        ssize_t r = recvmsg(s->fd, &mh, 0);
        if (r == (ssize_t)sizeof(cf)) {
            n++;
            s->backoff = 0;
            if (!(cf.can_id & (CAN_RTR_FLAG | CAN_ERR_FLAG)))
                s->sink(s->ctx, if_bus(s, src.can_ifindex), cf.can_id,
                        cf.can_dlc <= 8 ? cf.can_dlc : 8, cf.data, s->stamps ? frame_time(s, &mh, real_off, now) : now);
            continue;
        }
        if (r < 0 && errno == EINTR) continue;
        /* ENETDOWN is reported once and the socket keeps working when the interface returns */
        if (r >= 0 || (errno != EAGAIN && errno != ENETDOWN)) {
            close(s->fd);
            s->fd = -1;
            retry_later(s, now);
        }
        break;
    }
#endif
    return n;
}

/* Sleeps; with fd >= 0 also wakes for the first frame. TERM/INT are only let in here. */
static int nap(int fd, int64_t ms) {
    struct timespec ts = { (time_t)(ms / 1000), (long)(ms % 1000) * 1000000L };
    sigset_t none;
    fd_set r;
    sigemptyset(&none);
    FD_ZERO(&r);
    if (fd >= 0) FD_SET(fd, &r);
    return pselect(fd + 1, fd >= 0 ? &r : NULL, NULL, NULL, &ts, &none) > 0;
}

/* ============================================================================
 * Drive history: drives.csv, newest line last
 *
 * The unit can lose power long before a stop counts as the end of a drive, so the line is written soon after
 * the engine stops and replaced when the drive goes on. The newest line also keeps when the engine stopped:
 * after a power cut only that tells whether the next start continues it.
 * ============================================================================ */

#define DRIVES_FILE "drives.csv"
#define DRIVES_HEAD "start,minutes,km,avg_kmh,max_coolant_c,max_rpm,car_avg_l_100km,odometer_km,end\n"

typedef struct {
    char start[20];              /* local time, "" = the clock was not set */
    double ms, m;
    long clt, rpm, avg10, odo;   /* LONG_MIN = unknown; avg10 is the car's own average, not this drive's */
    long long end;               /* 0 = unknown */
} Drive;

typedef struct {
    int trips;            /* trips of this process so far */
    int64_t trip;         /* m->trip_start of the current one */
    int dirty;            /* driven since the last write */
    int has_base;         /* this trip continues base, a drive from before a restart */
    Drive base;
    char row[128];        /* this trip's line in the file, "" = none yet */
} DriveLog;

/* Takes the next field of a line. Empty is LONG_MIN; anything else must be a number in lo..hi. */
static int drive_num(const char **p, double lo, double hi, double *out) {
    char b[24], *end;
    size_t n = strcspn(*p, ",");
    if (n >= sizeof(b)) return 0;
    memcpy(b, *p, n);
    b[n] = '\0';
    *p += n + ((*p)[n] == ',');
    *out = (double)LONG_MIN;
    if (!n) return 1;
    if (strspn(b, "-.0123456789") != n) return 0;
    *out = strtod(b, &end);
    return !*end && *out >= lo && *out <= hi;
}

static int drive_parse(const char *line, Drive *d) {
    double v[8];
    size_t n = strcspn(line, ",");
    int commas = 0;
    for (const char *c = line; *c; c++) commas += *c == ',';
    if (commas != 8 || (n != 0 && n != 16) || strspn(line, "-: 0123456789") != n) return 0;
    memcpy(d->start, line, n);
    d->start[n] = '\0';
    line += n + 1;
    if (!drive_num(&line, 0, 1e5, &v[0]) || !drive_num(&line, 0, 1e5, &v[1]) || !drive_num(&line, 0, 1e4, &v[2]) ||
        !drive_num(&line, -60, 200, &v[3]) || !drive_num(&line, 0, 20000, &v[4]) ||
        !drive_num(&line, 0, 200, &v[5]) || !drive_num(&line, 0, 2e6, &v[6]) || !drive_num(&line, 1, 1e11, &v[7]) ||
        v[0] < 0 || v[1] < 0) return 0;
    d->ms = v[0] * 60000.0;
    d->m = v[1] * 1000.0;
    d->clt = (long)v[3];
    d->rpm = (long)v[4];
    d->avg10 = v[5] < 0 ? LONG_MIN : lround(v[5] * 10.0);
    d->odo = (long)v[6];
    d->end = v[7] < 0 ? 0 : (long long)v[7];
    return 1;
}

static void add_num(Out *o, long v) {
    if (v == LONG_MIN) add(o, ",");
    else add(o, ",%ld", v);
}

static void drive_format(const Drive *d, char *buf, size_t cap) {
    Out o = { buf, cap };
    add(&o, "%s,%.1f,%.1f", d->start, d->ms / 60000.0, d->m / 1000.0);
    add_num(&o, d->ms >= 1000 ? lround(d->m * 3600.0 / d->ms) : LONG_MIN);
    add_num(&o, d->clt);
    add_num(&o, d->rpm);
    if (d->avg10 == LONG_MIN) add(&o, ",");
    else add(&o, ",%ld.%ld", d->avg10 / 10, d->avg10 % 10);
    add_num(&o, d->odo);
    if (d->end > 0) add(&o, ",%lld\n", d->end);
    else add(&o, ",\n");
}

/* "YYYY-MM-DD HH:MM", or "" for a clock that is not set */
static void date_str(time_t t, char out[20]) {
    struct tm tmv;
    out[0] = '\0';
    if (localtime_r(&t, &tmv) && tmv.tm_year >= 124 && tmv.tm_year < 1000) strftime(out, 20, "%Y-%m-%d %H:%M", &tmv);
}

/* The dates are counted back from the clock at the stop: by then it is right even if it was not at the start */
static void drive_now(const Model *m, int64_t now, time_t wall, Drive *d, long long *began) {
    char b[20];
    time_t end = wall - (time_t)((now - m->last_run) / 1000);
    time_t start = wall - (time_t)((now - m->trip_start) / 1000);
    date_str(start, d->start);
    date_str(end, b);
    *began = d->start[0] ? (long long)start : 0;
    d->end = b[0] ? (long long)end : 0;
    d->ms = (double)m->trip_ms;
    d->m = m->trip_m;
    d->clt = m->clt_max;
    d->rpm = m->rpm_max;
    d->avg10 = m->val[V_AVG].t >= m->trip_start ? lround(m->val[V_AVG].v * 10.0) : LONG_MIN;
    d->odo = m->odo_live ? m->odo / 10 : LONG_MIN;
}

static void drive_join(Drive *d, const Drive *old) {
    memcpy(d->start, old->start, sizeof(d->start));
    d->ms += old->ms;
    d->m += old->m;
    if (old->clt > d->clt) d->clt = old->clt;
    if (old->rpm > d->rpm) d->rpm = old->rpm;
    if (d->avg10 == LONG_MIN) d->avg10 = old->avg10;
    if (d->odo == LONG_MIN) d->odo = old->odo;
}

/* Writes the current trip as the newest line. Damaged lines are dropped. */
static void drive_save(DriveLog *l, const Model *m, int64_t now, time_t wall) {
    static char in[DRIVES_CAP], out[DRIVES_CAP + 256];
    const char *line[DRIVES_CAP / 9 + 1];
    char row[sizeof(l->row)];
    int n = 0;
    long long began;
    Drive d, old, last;

    l->dirty = 0;
    memset(&last, 0, sizeof(last));
    if (read_base(DRIVES_FILE, in, sizeof(in)) != 0 && errno != ENOENT) return;
    for (char *p = in, *e; (e = strchr(p, '\n')) != NULL; p = e + 1) {
        *e = '\0';
        if (!drive_parse(p, &old)) continue;
        last = old;
        line[n++] = p;
    }
    drive_now(m, now, wall, &d, &began);
    size_t rl = strcspn(l->row, "\n");
    if (rl && n > 0 && strlen(line[n - 1]) == rl && strncmp(line[n - 1], l->row, rl) == 0) {
        n--;
    } else if (!rl && l->trips == 1 && n > 0 && began && last.end &&
               began - last.end >= -60 && (began - last.end) * 1000 < NEW_TRIP_MS) {
        /* The first trip after a restart began within 10 minutes of the last stop: still the same drive */
        l->base = last;
        l->has_base = 1;
        n--;
    }
    if (l->has_base) drive_join(&d, &l->base);
    if (d.m < DRIVE_MIN_M) return;
    drive_format(&d, row, sizeof(row));

    Out o = { out, sizeof(out) };
    add(&o, "%s", DRIVES_HEAD);
    for (int i = n >= DRIVES_MAX ? n - DRIVES_MAX + 1 : 0; i < n; i++)   /* older lines lose their end time */
        add(&o, "%.*s,\n", (int)(strrchr(line[i], ',') - line[i]), line[i]);
    add(&o, "%s", row);
    if (write_base(DRIVES_FILE, out) == 0) memcpy(l->row, row, sizeof(row));
}

/* While the history is off: what was driven until now is not written later either, unless the drive goes on
 * after it is turned on again */
static void drive_skip(DriveLog *l) {
    l->dirty = 0;
}

/* After every pass. Saves once the ignition is off (no more frames) or the engine has been off for a while. */
static void drive_check(DriveLog *l, const Model *m, int64_t now, time_t wall, int quit) {
    if (!m->trip) return;
    if (!l->trips || l->trip != m->trip_start) {
        int trips = l->trips + 1;
        memset(l, 0, sizeof(*l));
        l->trips = trips;
        l->trip = m->trip_start;
    }
    if (m->running) l->dirty = 1;
    if (!l->dirty) return;
    if (quit || (!m->running && (now - m->last_run >= DRIVE_OFF_MS ||
                                 (now - m->val[V_RPM].t > RUN_FRESH_MS && now - m->val[V_SPD].t > RUN_FRESH_MS))))
        drive_save(l, m, now, wall);
}

/* ============================================================================
 * Commands
 * ============================================================================ */

static void today_str(char out[16]) {
    time_t t = time(NULL);
    struct tm tmv;
    out[0] = '\0';
    if (localtime_r(&t, &tmv) && tmv.tm_year >= 124) strftime(out, 16, "%Y-%m-%d", &tmv);
}

static pid_t spawn_remind(long km) {
    char script[PATH_MAX], arg[24];
    snprintf(script, sizeof(script), "%s/bin/ioniq-carinfo.sh", base_dir());
    snprintf(arg, sizeof(arg), "%ld", km);
    pid_t p = fork();
    if (p != 0) return p;
    sigset_t none;
    sigemptyset(&none);
    signal(SIGTERM, SIG_DFL);
    signal(SIGINT, SIG_DFL);
    signal(SIGHUP, SIG_DFL);
    signal(SIGPIPE, SIG_DFL);
    sigprocmask(SIG_SETMASK, &none, NULL);
    int nul = open("/dev/null", O_RDWR);
    if (nul >= 0) {
        dup2(nul, 0);
        dup2(nul, 1);
        dup2(nul, 2);
        if (nul > 2) close(nul);
    }
    execl("/bin/sh", "sh", script, "remind", arg, (char *)NULL);
    _exit(127);
}

static void remind_check(Model *m, const Conf *c, int64_t now, pid_t *child) {
    char today[16], day[32];
    long km;
    if (*child > 0) {
        if (waitpid(*child, NULL, WNOHANG) == 0) return;
        *child = 0;
    }
    if (c->service_km <= 0 || !m->running) return;
    today_str(today);
    if (!remind_due(m, c->service_km, today, now, &km)) return;
    (void)read_base("carinfo.reminded", day, sizeof(day));
    day[strcspn(day, "\r\n")] = '\0';
    int done = strcmp(day, today) == 0;
    snprintf(m->rem_day, sizeof(m->rem_day), "%s", today);
    if (done) return;
    snprintf(day, sizeof(day), "%s\n", today);
    (void)write_base("carinfo.reminded", day);
    *child = spawn_remind(km);
}

static void load_all(Model *m, Conf *c, char *saved, size_t cap) {
    char text[512];
    conf_init(c);
    (void)read_base("fuelpanel.conf", text, sizeof(text));
    choices_parse(c, text);
    settings_reload(c);
    (void)read_base("carinfo.state", saved, cap);
    state_parse(m, saved);
}

static void state_save(const Model *m, char *saved, size_t cap) {
    char text[96];
    state_format(m, text, sizeof(text));
    if (!text[0] || strcmp(text, saved) == 0) return;
    if (write_base("carinfo.state", text) == 0) snprintf(saved, cap, "%s", text);
}

static const uint32_t model_ids[] = { 0x316, 0x15F, 0x329, 0x545, 0x50C, 0x383, 0x111, 0x56E, 0x1D5 };

static void model_sink(void *ctx, int bus, uint32_t id, int dlc, const uint8_t *d, int64_t t) {
    model_frame(ctx, bus, id, dlc, d, t);
}

static void model_source(Source *s, Model *m) {
    source_init(s);
    s->ids = model_ids;
    s->nids = sizeof(model_ids) / sizeof(model_ids[0]);
    s->sink = model_sink;
    s->ctx = m;
}

/* TERM and INT only get through while the process sleeps in nap() */
static void catch_signals(void) {
    sigset_t block;
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_term;
    sigemptyset(&sa.sa_mask);
    sigemptyset(&block);
    sigaddset(&block, SIGTERM);
    sigaddset(&block, SIGINT);
    sigprocmask(SIG_BLOCK, &block, NULL);
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);
    signal(SIGHUP, SIG_IGN);
    signal(SIGPIPE, SIG_IGN);
}

#include "ioniq-drivedata.h"

static int cmd_run(void) {
    static Model m;
    static DriveLog drives;
    Source src;
    Conf conf;
    char saved[512], buf[2048];
    pid_t child = 0;

    catch_signals();
    int64_t now = now_ms(), prev = now, seen_t = NEVER, saved_t = now - SAVE_EVERY_MS + FIRST_SAVE_MS;
    long seq = (long)(now / 1000);   /* at most one line a second, so a restart never repeats a number */
    int shown = 1;                   /* start with an idle line */
    int woke = 0;
    model_init(&m, now);
    model_source(&src, &m);
    load_all(&m, &conf, saved, sizeof(saved));

    while (!g_stop) {
        now = now_ms();
        model_begin(&m, now);
        int n = source_drain(&src, now);
        int64_t fit = n > 0 ? (now - prev) * DRAIN_SAFE / n : LLONG_MAX;
        if (n > DRAIN_SAFE) {
            /* The queue may have been full, and then the kernel dropped the newest: look again */
            (void)nap(-1, 120);
            now = now_ms();
            (void)source_drain(&src, now);
        }
        prev = now;
        int stopped = model_end(&m, now);

        settings_reload(&conf);
        int bfd = box_open();
        int got = bfd >= 0 ? box_scan(bfd, &conf) : 0;
        if (got & 1) seen_t = now;
        if (got & 2) {
            choices_format(&conf, buf, sizeof(buf));
            (void)write_base("fuelpanel.conf", buf);
        }
        int visible = now - seen_t < VISIBLE_MS;
        if (bfd >= 0) {
            if (visible || shown) {
                line_format(&m, &conf, ++seq, visible, now, buf, sizeof(buf));
                (void)write_at(bfd, "line", "*", buf, 0);
            }
            close(bfd);
            shown = visible;
        }

        if (stopped || now - saved_t >= SAVE_EVERY_MS) {
            state_save(&m, saved, sizeof(saved));
            saved_t = now;
        }
        if (conf.drives) drive_check(&drives, &m, now, time(NULL), 0);
        else drive_skip(&drives);
        remind_check(&m, &conf, now, &child);

        int64_t ms = visible ? 1000 : n > 0 ? 2000 : 5000;
        if (drives.dirty && !m.running) ms = 1000;   /* the power may go soon */
        if (fit < ms) ms = fit < 200 ? 200 : fit;
        /* Woken for nothing (socket error): plain sleep this time, so it can never spin */
        int fd = (n == 0 && !woke) ? src.fd : -1;
        woke = nap(fd, ms);
    }
    state_save(&m, saved, sizeof(saved));
    settings_reload(&conf);   /* it may be stopped because the history was just turned off */
    if (conf.drives) drive_check(&drives, &m, now_ms(), time(NULL), 1);
    int bfd = box_open();
    if (bfd >= 0) {
        (void)unlinkat(bfd, "line", 0);
        close(bfd);
    }
    return 0;
}

static int cmd_once(void) {
    static Model m;
    Source src;
    Conf conf;
    char saved[512], buf[2048];
    int64_t now = now_ms(), end = now + 3000;
    model_init(&m, now - STALE_MS);
    m.last_tick = now;
    model_source(&src, &m);
    load_all(&m, &conf, saved, sizeof(saved));
    do {
        now = now_ms();
        model_begin(&m, now);
        (void)source_drain(&src, now);
        (void)model_end(&m, now);
        (void)nap(-1, 250);
    } while (now < end);
    line_format(&m, &conf, 1, 1, now, buf, sizeof(buf));
    fputs(buf, stdout);
    return 0;
}

/* ============================================================================
 * Built-in deterministic self-test
 * ============================================================================ */

#define CHECK(cond, msg) do { \
    if (!(cond)) { \
        fprintf(stderr, "SELFTEST FAIL (%s:%d): %s\n", __FILE__, __LINE__, msg); \
        return 1; \
    } \
} while (0)

static int near(double a, double b) { return fabs(a - b) < 0.001; }

/* One pass with the given frames, NULL-terminated */
static int pass(Model *m, int64_t now, ...) {
    va_list ap;
    const char *f;
    model_begin(m, now);
    va_start(ap, now);
    while ((f = va_arg(ap, const char *)) != NULL) (void)replay_line(model_sink, m, f, now);
    va_end(ap);
    return model_end(m, now);
}

static int has(const char *line, const char *kv) {
    char b[128];
    snprintf(b, sizeof(b), " %s ", kv);
    return strstr(line, b) != NULL;
}

static void odo_text(char *b, size_t cap, long raw) {
    snprintf(b, cap, "can0 56E 00 %02lx %02lx %02lx 00 02 00 00", raw >> 16 & 255, raw >> 8 & 255, raw & 255);
}

static int touch_at(int fd, const char *name, long sec) {
    struct timespec ts[2] = { { sec, 0 }, { sec, 0 } };
    int f = openat(fd, name, O_WRONLY | O_CREAT, 0644);
    if (f < 0) return -1;
    close(f);
    return utimensat(fd, name, ts, 0);
}

#define IDLE   "can1 316 05 1a 48 0d 1a 14 00 7f"   /* 850 rpm, 0 km/h */
#define DRIVE  "can1 316 05 16 40 11 16 14 48 7f"   /* 1104 rpm, 72 km/h = 20 m/s */
#define OFF    "can1 316 05 00 00 00 00 00 00 7f"
#define END    (char *)NULL

static int test_model(void) {
    static Model m;
    static const char want[] = "n=7 lang=en hd=0 tl=0.1.2.3.5.6 rpm=1104 spd=0 clt=44 atf=34 ot=4.5 v12=14.0 "
                               "range=436 avg=6.1 odo=39114 svc=1000 dk=0.0 dt=0 hr=-,";
    Conf c;
    char b[2048], o[64];
    long v;
    conf_init(&c);

    /* First and last frames recorded in the car (cold, then warm engine) */
    model_init(&m, 0);
    pass(&m, 1000, "can1 316 05 16 40 11 16 14 00 7f", "can1 329 4a 7b 80 8c 31 2d 00 10",
         "can1 545 d8 54 00 8a 00 00 00 00", "can1 50C 48 0f 00 b4 05 50 00 22",
         "can1 383 00 28 c3 59 59 00 01 ea", "can1 111 00 80 00 ff 4a 9d 10 9c",
         "can0 56E 00 05 f7 ec 00 02 00 00", "can0 1D5 00 00 75 30 00 00 03 e8", END);
    CHECK(near(m.val[V_RPM].v, 1104), "rpm 1104");
    CHECK(near(m.val[V_SPD].v, 0), "spd 0");
    CHECK(near(m.val[V_CLT].v, 44.25), "coolant 44.25");
    CHECK(near(m.val[V_V12].v, 14.015625), "12V 14.0");
    CHECK(near(m.val[V_AVG].v, 6.1), "avg 6.1");
    CHECK(near(m.val[V_RANGE].v, 436), "range 436");
    CHECK(near(m.val[V_OT].v, 4.5), "outside 4.5");
    CHECK(near(m.val[V_ATF].v, 34), "gearbox 34");
    CHECK(m.odo == 391148, "odo 39114.8");
    line_format(&m, &c, 7, 1, 1000, b, sizeof(b));
    CHECK(strncmp(b, want, sizeof(want) - 1) == 0, "full line");
    pass(&m, 2000, "can1 316 05 1a 46 0d 1a 14 00 7f", "can1 329 84 9c 7f 8c 31 2b 00 10",
         "can1 545 d8 68 00 89 00 00 00 00", "can1 50C 88 0f 00 b3 05 50 80 82",
         "can1 383 00 28 62 59 5c 00 01 4e", "can1 111 00 80 00 ff 4d 9b 0c 90", END);
    CHECK(near(m.val[V_RPM].v, 849.5), "rpm 849.5");
    CHECK(near(m.val[V_CLT].v, 69), "coolant 69");
    CHECK(near(m.val[V_V12].v, 13.9140625), "12V 13.9");
    CHECK(near(m.val[V_AVG].v, 6.2), "avg 6.2");
    CHECK(near(m.val[V_RANGE].v, 435), "range 435");
    CHECK(near(m.val[V_ATF].v, 37), "gearbox 37");

    /* Unknown values, short frames, wrong bus */
    pass(&m, 3000, "can1 50C 00 00 00 00 00 00 00 00", "can1 50C c0 ff 00 ff 03 00 00 00",
         "can1 383 00 00 00 00 00 00 00 00", "can1 383 00 00 00 ff 00 00 00 00",
         "can1 111 00 00 00 00 ff 00 00 00", "can1 545 00 00", "can0 329 00 01 00 00 00 00 00 00",
         "can2 316 00 00 00 00 00 00 50 00", "can0 1D5 00 00 00 00 00 00 00 00", "garbage", "", END);
    CHECK(near(m.val[V_AVG].v, 6.2) && near(m.val[V_RANGE].v, 435), "avg/range 0 and 1023 unknown");
    CHECK(near(m.val[V_OT].v, 4.5) && near(m.val[V_ATF].v, 37) && near(m.val[V_CLT].v, 69), "unknown kept out");
    CHECK(near(m.val[V_SPD].v, 0) && near(m.val[V_V12].v, 13.9140625), "short frame and can2 ignored");
    CHECK(svc_shown(&m, &v) && v == 1000, "all-zero service frame ignored");

    /* Stale after 10 s, odo and svc stay */
    line_format(&m, &c, 1, 1, 12000, b, sizeof(b));
    CHECK(has(b, "rpm=850"), "10 s old is still shown");
    line_format(&m, &c, 1, 1, 12001, b, sizeof(b));
    CHECK(!strstr(b, "rpm=") && !strstr(b, "v12="), "stale left out");
    CHECK(has(b, "odo=39114") && has(b, "svc=1000"), "odo and svc never stale");
    line_format(&m, &c, 1, 0, 3000, b, sizeof(b));
    CHECK(!strstr(b, "rpm=") && !strstr(b, "hr=") && has(b, "odo=39114"), "idle line");

    /* Fallback rpm on can0, with the EFF flag, only while 0x316 is silent */
    pass(&m, 4000, IDLE, "can0 8000015F 00 11 58 00 00 00 00 00", END);
    CHECK(near(m.val[V_RPM].v, 850), "0x316 wins");
    pass(&m, 15000, "can0 8000015F 00 11 58 00 00 00 00 00", END);
    CHECK(near(m.val[V_RPM].v, 1110), "0x15F fallback 1110");
    pass(&m, 16000, "can0 15F 00 0d 44 00 00 00 00 00", END);
    CHECK(near(m.val[V_RPM].v, 849), "0x15F fallback 849");

    /* err=no-can */
    model_init(&m, 0);
    pass(&m, 5000, "can0 329 00 01 00 00 00 00 00 00", "can0 1D5 00 00 00 00 00 00 00 00", END);
    line_format(&m, &c, 1, 1, 5000, b, sizeof(b));
    CHECK(!strstr(b, "err="), "no error in the first 10 s");
    line_format(&m, &c, 1, 1, 11000, b, sizeof(b));
    CHECK(has(b, "err=no-can"), "no-can without valid can0/can1 petrol frames");
    pass(&m, 12000, IDLE, END);
    line_format(&m, &c, 1, 1, 12000, b, sizeof(b));
    CHECK(!strstr(b, "err="), "can1 clears no-can");
    model_init(&m, 0);
    line_format(&m, &c, 1, 1, 11000, b, sizeof(b));
    CHECK(has(b, "err=no-can"), "no-can before any frame");
    pass(&m, 12000, "can0 15F 00 11 58 00 00 00 00 00", END);
    line_format(&m, &c, 1, 1, 12000, b, sizeof(b));
    CHECK(!strstr(b, "err="), "valid can0 0x15F clears no-can");
    model_init(&m, 0);
    pass(&m, 12000, "can0 56E 00 05 f7 ec 00 02 00 00", END);
    line_format(&m, &c, 1, 1, 12000, b, sizeof(b));
    CHECK(!strstr(b, "err="), "valid can0 0x56E clears no-can");
    model_init(&m, 0);
    pass(&m, 12000, "can0 1D5 00 00 75 30 00 00 03 e8", END);
    line_format(&m, &c, 1, 1, 12000, b, sizeof(b));
    CHECK(!strstr(b, "err="), "valid can0 0x1D5 clears no-can");

    /* Histories */
    model_init(&m, 0);
    pass(&m, 1000, "can1 316 00 00 a0 0f 00 00 00 00", "can1 329 00 40", END);   /* 1000 rpm, 0 C */
    pass(&m, 3000, "can1 316 00 00 40 1f 00 00 00 00", "can1 329 00 38", END);   /* 2000 rpm, -6 C */
    pass(&m, 5000, OFF, END);
    pass(&m, 20000, END);
    line_format(&m, &c, 1, 1, 20000, b, sizeof(b));
    CHECK(strstr(b, ",-,1500,0,-,- hc=") != NULL, "rpm averages per 5 s, gaps as -");
    CHECK(strstr(b, ",-,-3,-\n") != NULL, "coolant average per 10 s");
    int commas = 0;
    for (const char *p = strstr(b, "hr="); *p; p++) commas += *p == ',';
    CHECK(commas == 118, "60 values in each history");
    pass(&m, 100000000, END);
    for (int i = 0; i < RING_N; i++) CHECK(m.hr.v[i] == RING_NONE, "long silence clears the history");

    /* Trip from speed only */
    model_init(&m, 0);
    int64_t t = 0;
    pass(&m, t, DRIVE, END);
    for (int i = 0; i < 100; i++) pass(&m, t += 1000, DRIVE, END);
    CHECK(m.trip_ms == 100000 && near(m.trip_m, 2000), "100 s at 72 km/h = 2 km");
    /* First odometer frame anchors the trip; a later one replaces the estimate */
    odo_text(o, sizeof(o), 100000);
    pass(&m, t += 1000, DRIVE, o, END);
    CHECK(m.trip_odo0 == 99980, "trip start = odometer minus driven");
    for (int i = 0; i < 9; i++) pass(&m, t += 1000, DRIVE, END);
    odo_text(o, sizeof(o), 100010);
    pass(&m, t += 1000, DRIVE, o, END);
    CHECK(near(m.trip_m, 3020), "odometer gives the distance");
    pass(&m, t += 1000, IDLE, o, END);
    CHECK(near(m.trip_m, 3020), "distance never goes back");
    /* Short stop continues the trip, 10 minutes start a new one */
    int64_t ms = m.trip_ms;
    CHECK(pass(&m, t += 1000, OFF, END) == 1, "engine stop is reported");
    CHECK(pass(&m, t += 1000, OFF, END) == 0, "engine stop only once");
    pass(&m, t += 597000, IDLE, END);
    CHECK(m.running && m.trip_ms == ms, "pause under 10 min continues, is not counted");
    pass(&m, t += 1000, OFF, END);
    pass(&m, t += 599000, IDLE, END);
    CHECK(m.trip_ms == 0 && near(m.trip_m, 0), "new trip after 10 min");
    CHECK(pass(&m, t += 5000, END) == 1, "silent bus means engine off");
    /* Hybrid: moving without the engine */
    pass(&m, t += 1000, "can1 316 00 00 00 00 00 00 24 00", END);
    CHECK(m.running, "electric driving counts");

    /* Odometer plausibility */
    model_init(&m, 0);
    odo_text(o, sizeof(o), 391148);
    pass(&m, 1000, o, "can0 56E 00 00 00 00 00 00 00 00", "can0 56E 00 ff ff ff 00 00 00 00", END);
    CHECK(m.odo == 391148, "odo 0 and all-ones ignored");
    odo_text(o, sizeof(o), 391147);
    pass(&m, 2000, o, o, END);
    CHECK(m.odo == 391148, "backwards ignored twice");
    odo_text(b, sizeof(b), 391149);
    pass(&m, 3000, b, o, o, END);
    CHECK(m.odo == 391149, "a good frame resets the doubt");
    odo_text(o, sizeof(o), 391149 + 20000);
    pass(&m, 4000, o, END);
    CHECK(m.odo == 411149, "2000 km forward accepted");
    odo_text(o, sizeof(o), 411149 + 20001);
    pass(&m, 5000, o, o, END);
    CHECK(m.odo == 411149, "bigger jump ignored twice");
    pass(&m, 6000, o, END);
    CHECK(m.odo == 431150, "bigger jump accepted on the third frame");
    return 0;
}

static int test_service(void) {
    static Model m;
    char o[64], s[96];
    long v = 0;

    /* The service frame comes before this session's odometer; the saved odometer is old */
    model_init(&m, 0);
    state_parse(&m, "odo=39000\nsvc=900\nsvc_odo=38900\n");
    CHECK(svc_shown(&m, &v) && v == 800, "saved countdown");
    pass(&m, 1000, "can0 1D5 00 00 75 30 00 00 02 58", END);
    CHECK(svc_shown(&m, &v) && v == 600, "car's value wins");
    odo_text(o, sizeof(o), 391148);
    pass(&m, 2000, o, END);
    CHECK(svc_shown(&m, &v) && v == 600, "bound to the live odometer");
    odo_text(o, sizeof(o), 391248);
    pass(&m, 3000, o, END);
    CHECK(svc_shown(&m, &v) && v == 590, "counts down");
    state_format(&m, s, sizeof(s));
    CHECK(strcmp(s, "odo=39124\nsvc=600\nsvc_odo=39114\n") == 0, "state text");
    odo_text(o, sizeof(o), 398148);
    pass(&m, 4000, o, END);
    CHECK(svc_shown(&m, &v) && v == -100, "overdue goes negative");
    pass(&m, 5000, "can0 1D5 00 00 75 30 00 00 00 00", END);
    CHECK(svc_shown(&m, &v) && v == -100, "0 from the car keeps the overdue count");
    pass(&m, 6000, "can0 1D5 00 00 75 30 00 00 ff 9c", END);
    CHECK(svc_shown(&m, &v) && v == -100, "more than the interval ignored");
    pass(&m, 7000, "can0 1D5 00 00 75 30 00 00 75 30", END);
    CHECK(svc_shown(&m, &v) && v == 30000, "service reset");

    /* A wrong first odometer must not turn into a false reminder */
    model_init(&m, 0);
    pass(&m, 1000, "can0 56E 00 00 00 32 00 00 00 00", "can0 1D5 00 00 75 30 00 00 23 28", END);
    odo_text(o, sizeof(o), 391148);
    pass(&m, 2000, o, o, o, END);
    CHECK(m.odo == 391148 && svc_shown(&m, &v) && v == 9000, "rebase keeps the service value");

    /* Corrupt and truncated state */
    static const char *const bad[] = { "", "\n\n", "odo=", "odo=391", "odo=abc\nsvc=zz\n", "odo=-5\n",
                                       "odo=99999999999999999999\nsvc=1e3\n", "=\n=5\nxodo=5\n" };
    for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++) {
        model_init(&m, 0);
        state_parse(&m, bad[i]);
        CHECK(m.odo == -1 && !m.svc_known, "bad state ignored");
    }
    model_init(&m, 0);
    state_parse(&m, "odo=39114\nsvc=600\nsvc_odo=391");
    CHECK(m.odo == 391140 && m.svc_odo == -1 && svc_shown(&m, &v) && v == 600, "cut-off last line ignored");
    model_init(&m, 0);
    state_parse(&m, "odo=100\nsvc=600\nsvc_odo=39114\n");
    CHECK(m.svc_odo == -1, "svc_odo ahead of odo ignored");

    /* Reminder */
    model_init(&m, 0);
    state_parse(&m, "odo=39114\nsvc=600\nsvc_odo=39114\n");
    CHECK(!remind_due(&m, 1000, "2026-12-26", 60000, &v), "engine off: no reminder");
    pass(&m, 1000, IDLE, END);
    CHECK(!remind_due(&m, 1000, "2026-12-26", 1000, &v), "not in the first seconds");
    CHECK(remind_due(&m, 1000, "2026-12-26", 21000, &v) && v == 600, "reminder due");
    CHECK(!remind_due(&m, 500, "2026-12-26", 21000, &v), "still above the limit");
    CHECK(!remind_due(&m, 0, "2026-12-26", 21000, &v), "reminder off");
    CHECK(!remind_due(&m, 1000, "", 21000, &v), "clock not set");
    CHECK(!remind_due(&m, 1000, "2026-12-26", 700000, &v), "only after the engine starts");
    strcpy(m.rem_day, "2026-12-26");
    CHECK(!remind_due(&m, 1000, "2026-12-26", 21000, &v), "once a day");
    CHECK(remind_due(&m, 1000, "2026-12-27", 21000, &v), "next day again");
    return 0;
}

static int test_choices(void) {
    Conf c;
    int t[6], h = 0;
    char b[64];
    conf_init(&c);
    CHECK(parse_tl("10.9.8.7.6.5", t) && t[0] == 10 && t[5] == 5, "tl");
    static const char *const bad[] = { "", "0.1.2.3.4", "0.1.2.3.4.5.6", "0.1.2.3.4.4", "0.1.2.3.4.11",
                                       "00.1.2.3.4.5", "0.1.2.3.4.5 ", "0..2.3.4.5", "-1.1.2.3.4.5", "0.1.2.3.4.5." };
    for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++) CHECK(!parse_tl(bad[i], t), "bad tl");
    CHECK(parse_hd("1", &h) && h == 1 && !parse_hd("2", &h) && !parse_hd("", &h) && !parse_hd("10", &h), "hd");
    choices_parse(&c, "hd=1\ntl=6.5.4.3.2.10\n");
    choices_format(&c, b, sizeof(b));
    CHECK(strcmp(b, "hd=1\ntl=6.5.4.3.2.10\n") == 0, "choices round trip");
    choices_parse(&c, "hd=7\ntl=1.1.1.1.1.1\n");
    CHECK(c.hd == 1 && c.tl[0] == 6, "bad saved choices ignored");

    settings_parse(&c, "X=1\nLANG=pl\nSERVICE_KM=1000\n");
    CHECK(!strcmp(c.lang, "pl") && c.service_km == 1000 && !c.drives, "settings");
    settings_parse(&c, "DRIVE_LOG=on\n");
    CHECK(c.drives, "drive history on");
    settings_parse(&c, "DRIVE_LOG=1\n");
    CHECK(!c.drives, "bad DRIVE_LOG");
    settings_parse(&c, "LANG_MODE=auto\nDETECTED_LANG=de\r\nSERVICE_KM=off");
    CHECK(!strcmp(c.lang, "de") && c.service_km == 0, "detected language, CR");
    settings_parse(&c, "LANG=../x\nSERVICE_KM=9999\n");
    CHECK(!strcmp(c.lang, "en") && c.service_km == 0, "bad settings");
    return 0;
}

static int test_files(const char *dir) {
    char box[PATH_MAX], victim[PATH_MAX], b[64];
    struct stat st;
    Conf c;
    conf_init(&c);
    snprintf(box, sizeof(box), "%s/box", dir);
    snprintf(victim, sizeof(victim), "%s/victim", dir);
    setenv("IONIQAPP_BASE", dir, 1);
    setenv("IONIQ_PANELBOX", box, 1);

    CHECK(write_base("victim", "safe\n") == 0 && read_base("victim", b, sizeof(b)) == 0 &&
          !strcmp(b, "safe\n"), "atomic write");
    CHECK(symlink(dir, box) == 0, "plant a link as the box");
    int fd = box_open();
    CHECK(fd >= 0 && lstat(box, &st) == 0 && S_ISDIR(st.st_mode) && (st.st_mode & 0777) == 0777,
          "box replaces a link, mode 0777");
    CHECK(box_scan(fd, &c) == 0, "empty box");
    CHECK(touch_at(fd, "see.png", 100) == 0 && box_scan(fd, &c) == 1, "see.png = visible");
    CHECK(touch_at(fd, "hd_1.png", 200) == 0 && touch_at(fd, "hd_0.png", 100) == 0 &&
          touch_at(fd, "tl_0.1.2.3.4.10.png", 100) == 0, "choices");
    CHECK(box_scan(fd, &c) == 3 && c.hd == 1 && c.tl[5] == 10 && c.tl[4] == 4, "newest choice wins");
    CHECK(touch_at(fd, "hd_1.png", 300) == 0 && box_scan(fd, &c) == 1, "same choice is no change");
    static const char *const junk[] = { "hd_2.png", "xx_1.png", "hd_.png", "tl_1.png", "junk", "a.png",
                                        "tl_0.1.2.3.4.5.6.7.8.9.10.0.1.2.3.4.5.6.7.8.9.png" };
    static const char *const links[] = { "hd_0.png", "line.n" };
    for (size_t i = 0; i < sizeof(junk) / sizeof(junk[0]); i++) CHECK(touch_at(fd, junk[i], 1) == 0, "junk");
    for (size_t i = 0; i < 2; i++) CHECK(symlinkat(victim, fd, links[i]) == 0, "plant links");
    CHECK(box_scan(fd, &c) == 0 && c.hd == 1, "junk and links ignored");
    for (size_t i = 0; i < sizeof(junk) / sizeof(junk[0]); i++)
        CHECK(fstatat(fd, junk[i], &st, AT_SYMLINK_NOFOLLOW) != 0, "junk deleted");
    for (size_t i = 0; i < 2; i++) CHECK(fstatat(fd, links[i], &st, AT_SYMLINK_NOFOLLOW) != 0, "links deleted");
    CHECK(symlinkat(victim, fd, "line") == 0 && symlinkat(victim, fd, "line.n") == 0 &&
          write_at(fd, "line", "*", "n=1\n", 0) == 0, "line over planted links");
    CHECK(fstatat(fd, "line", &st, AT_SYMLINK_NOFOLLOW) == 0 && S_ISREG(st.st_mode), "line is a file");
    CHECK(read_base("victim", b, sizeof(b)) == 0 && !strcmp(b, "safe\n"), "link target untouched");
    (void)unlinkat(fd, "line", 0);
    close(fd);
    return 0;
}

/* One car trip through the passes, 1 s apart; the wall clock is wall0 + t */
typedef struct { Model m; DriveLog l; int64_t t; time_t wall0; } Sim;

static void sim_boot(Sim *s, int64_t t) {
    memset(s, 0, sizeof(*s));
    s->t = t;
    s->wall0 = 1798200000;       /* 2026-12-25 12:00:00 UTC */
    model_init(&s->m, t);
}

static void sim(Sim *s, int sec, const char *frame) {
    while (sec-- > 0) {
        s->t += 1000;
        pass(&s->m, s->t, frame, END);
        drive_check(&s->l, &s->m, s->t, s->wall0 + (time_t)(s->t / 1000), 0);
    }
}

/* The file must be the header and these lines (older lines without an end time) */
static int drives_are(const char *want) {
    static char b[DRIVES_CAP];
    size_t h = strlen(DRIVES_HEAD);
    int none = read_base(DRIVES_FILE, b, sizeof(b)) != 0;
    if (none ? !*want : strncmp(b, DRIVES_HEAD, h) == 0 && strcmp(b + h, want) == 0) return 1;
    fprintf(stderr, "want:\n%sgot:\n%s", want, b);
    return 0;
}

/* Drives 2 km in 100 s, turns the engine off and waits */
static void sim_drive(Sim *s, int wait) {
    sim(s, 101, DRIVE);
    sim(s, 1, OFF);
    sim(s, wait - 1, "");
}

static int test_drives(void) {
    static Sim s;
    static char b[DRIVES_CAP];
    char path[PATH_MAX], o[64];
    snprintf(path, sizeof(path), "%s/%s", base_dir(), DRIVES_FILE);
    setenv("TZ", "UTC", 1);
    tzset();

    /* One line per drive, written once the frames stop */
    sim_boot(&s, 0);
    odo_text(o, sizeof(o), 391128);
    sim(&s, 1, o);
    sim(&s, 1, "can1 316 05 16 80 3e 16 14 48 7f");     /* 4000 rpm */
    sim(&s, 1, "can1 329 84 bb 7f 8c 31 2b 00 10");     /* 92 C */
    sim(&s, 1, "can1 50C 48 0f 00 b4 05 50 00 22");
    sim(&s, 98, DRIVE);
    CHECK(drives_are(""), "nothing is written while driving");
    odo_text(o, sizeof(o), 391148);
    sim(&s, 1, OFF);
    sim(&s, 1, o);
    CHECK(drives_are(""), "engine off, frames still coming");
    sim(&s, 5, "");
    CHECK(drives_are("2026-12-25 12:00,1.7,2.0,72,92,4000,6.1,39114,1798200102\n"), "drive written after the stop");
    (void)unlink(path);
    sim(&s, 900, "");
    CHECK(drives_are(""), "one write per stop");

    /* Red light: no write in the first 30 s with the engine off */
    sim_boot(&s, 0);
    sim(&s, 101, DRIVE);
    sim(&s, 29, OFF);
    CHECK(drives_are(""), "red light");
    sim(&s, 101, DRIVE);
    sim(&s, 30, OFF);
    CHECK(drives_are("2026-12-25 12:00,3.3,4.0,72,,1104,,,1798200231\n"), "ignition left on");

    /* A stop under 10 minutes continues the drive, a longer one ends it */
    (void)unlink(path);
    sim_boot(&s, 0);
    sim_drive(&s, 300);
    CHECK(drives_are("2026-12-25 12:00,1.7,2.0,72,,1104,,,1798200101\n"), "first part");
    sim_drive(&s, 598);
    CHECK(drives_are("2026-12-25 12:00,3.3,4.0,72,,1104,,,1798200502\n"), "short stop");
    sim_drive(&s, 600);
    CHECK(drives_are("2026-12-25 12:00,5.0,6.0,72,,1104,,,1798201201\n"), "9:59 is still a short stop");
    sim_drive(&s, 60);
    CHECK(drives_are("2026-12-25 12:00,5.0,6.0,72,,1104,,,\n"
                     "2026-12-25 12:30,1.7,2.0,72,,1104,,,1798201902\n"), "10 minutes end the drive");

    /* Power cut 60 s after the stop, on again 4 minutes later. The monotonic clock starts over. */
    int64_t up = s.t;
    sim_boot(&s, 0);
    s.wall0 += up / 1000 + 240;
    sim_drive(&s, 60);
    CHECK(drives_are("2026-12-25 12:00,5.0,6.0,72,,1104,,,\n"
                     "2026-12-25 12:30,3.4,4.0,71,,1104,,,1798202303\n"), "restart within 10 minutes");
    /* The same process goes on: still one line */
    sim_drive(&s, 60);
    CHECK(drives_are("2026-12-25 12:00,5.0,6.0,72,,1104,,,\n"
                     "2026-12-25 12:30,5.0,6.0,72,,1104,,,1798202464\n"), "stop after the restart");
    up += 240000 + s.t;
    sim_boot(&s, 0);
    s.wall0 += up / 1000 + 539;                         /* 60 s off so far, starts at 600 s */
    sim_drive(&s, 60);
    CHECK(read_base(DRIVES_FILE, b, sizeof(b)) == 0 && strstr(b, ",5.0,6.0,72,,1104,,,\n2026-12-25 12:51,1.7,2.0,"),
          "restart after 10 minutes");

    /* Stopped while driving (update, panel off), started again at once */
    (void)unlink(path);
    sim_boot(&s, 0);
    sim(&s, 101, DRIVE);
    drive_check(&s.l, &s.m, s.t, s.wall0 + 101, 1);
    up = s.t;
    sim_boot(&s, up + 2000);
    sim_drive(&s, 10);
    CHECK(drives_are("2026-12-25 12:00,3.4,4.0,71,,1104,,,1798200204\n"), "service restart in the middle");

    /* Clock not set at the start, right at the stop */
    (void)unlink(path);
    sim_boot(&s, 0);
    s.wall0 = 0;
    sim(&s, 50, DRIVE);
    s.wall0 = 1798200000;
    sim_drive(&s, 10);
    CHECK(drives_are("2026-12-25 12:00,2.5,3.0,72,,1104,,,1798200151\n"), "clock jump during the drive");
    /* Never set: no date, and a restart cannot know the pause */
    (void)unlink(path);
    for (int i = 0; i < 2; i++) {
        sim_boot(&s, 0);
        s.wall0 = 1500000000;
        sim_drive(&s, 10);
    }
    CHECK(drives_are(",1.7,2.0,72,,1104,,,\n,1.7,2.0,72,,1104,,,\n"), "date before 2024 left empty");
    /* The clock went back: not the same drive */
    (void)unlink(path);
    sim_boot(&s, 0);
    sim_drive(&s, 10);
    sim_boot(&s, 0);
    s.wall0 -= 3600;
    sim_drive(&s, 10);
    CHECK(drives_are("2026-12-25 12:00,1.7,2.0,72,,1104,,,\n2026-12-25 11:00,1.7,2.0,72,,1104,,,1798196501\n"),
          "clock behind the last stop");

    /* Too short, alone and as the end of a drive from before a restart */
    (void)unlink(path);
    sim_boot(&s, 0);
    sim(&s, 25, DRIVE);
    sim(&s, 10, OFF);
    sim(&s, 10, "");
    CHECK(drives_are(""), "480 m is not stored");
    CHECK(write_base(DRIVES_FILE, DRIVES_HEAD "2026-12-25 11:30,30,20.0,40,95,3000,6.4,39114,1798199800\n") == 0, "file");
    sim_boot(&s, 0);
    sim(&s, 25, DRIVE);
    sim(&s, 10, OFF);
    sim(&s, 10, "");
    CHECK(drives_are("2026-12-25 11:30,30.4,20.5,40,95,3000,6.4,39114,1798200025\n"), "short end of a drive is added");

    /* Cleared by the user: old lines stay gone */
    (void)unlink(path);
    sim_drive(&s, 10);
    CHECK(read_base(DRIVES_FILE, b, sizeof(b)) == 0 && strchr(strchr(b, '\n') + 1, '\n')[1] == '\0', "one line after clear");

    /* Damaged file: good lines survive, the cut-off last one does not */
    CHECK(write_base(DRIVES_FILE, "junk\n\n,,,,,,,,\n2026-12-24 08:00,10,5.0,30,,,,,\n2026-12-24 09:00,x,5.0,30,,,,,\n"
                     "2026-12-24 09:00,10,5.0,30,,,,\n$(id),10,5.0,30,,,,,\n2026-12-24 09:00,10,nan,30,,,,,\n"
                     "2026-12-24 10:00,10,5.0,30,,,,,17982") == 0, "damaged file");
    sim_boot(&s, 0);
    sim_drive(&s, 10);
    CHECK(drives_are("2026-12-24 08:00,10,5.0,30,,,,,\n2026-12-25 12:00,1.7,2.0,72,,1104,,,1798200101\n"), "damaged lines dropped");

    /* 200 lines at most */
    Out out = { b, sizeof(b) };
    add(&out, "%s", DRIVES_HEAD);
    for (int i = 0; i < 230; i++) add(&out, "2026-11-01 08:00,%d,5.0,30,,,,,\n", i + 1);
    CHECK(write_base(DRIVES_FILE, b) == 0, "long file");
    sim_boot(&s, 0);
    sim_drive(&s, 10);
    CHECK(read_base(DRIVES_FILE, b, sizeof(b)) == 0, "read");
    int lines = -1;
    for (const char *c = b; *c; c++) lines += *c == '\n';
    CHECK(lines == DRIVES_MAX && strncmp(b + strlen(DRIVES_HEAD), "2026-11-01 08:00,32,", 20) == 0, "newest 200 kept");
    return 0;
}

/* ---- drive data: a made-up car, one frame of each kind every 20 ms ---- */

typedef struct {
    Dd d;
    int64_t t;
    double v, a;               /* km/h, m/s2 */
    double tilt, side;         /* what the sensor shows on top */
    double turn;               /* deg/s */
    double rpm, flow;          /* flow is raw, < 0 = no frame */
    int spin;                  /* the front wheels turn faster */
    int step;                  /* ms between two frames */
} Car;

static void car_put(Car *c, int64_t t) {
    uint8_t b[8];
    uint64_t f = (uint64_t)lround((c->v / 3.6 * c->turn * M_PI / 180 + c->side + 10.23) * 100) |
                 (uint64_t)lround((c->a + c->tilt + 10.23) * 100) << 13 | (uint64_t)lround((c->turn + 40.95) * 100) << 40;
    for (int i = 0; i < 8; i++) b[i] = (uint8_t)(f >> 8 * i);
    dd_frame(&c->d, 1, 0x220, 8, b, t);
    for (int i = 0; i < 4; i++) {
        unsigned w = (unsigned)lround((c->v + (i < 2 ? c->spin : 0)) * 32) | (unsigned)(i & 3) << 14;   /* counter on top */
        b[2 * i] = (uint8_t)w;
        b[2 * i + 1] = (uint8_t)(w >> 8);
    }
    dd_frame(&c->d, 1, 0x386, 8, b, t);
    memset(b, 0, sizeof(b));
    b[2] = (uint8_t)lround(c->rpm * 4);
    b[3] = (uint8_t)(lround(c->rpm * 4) >> 8);
    dd_frame(&c->d, 1, 0x316, 8, b, t);
    if (c->flow < 0) return;
    b[0] = (uint8_t)lround(c->flow);
    b[1] = (uint8_t)(lround(c->flow) >> 8);
    dd_frame(&c->d, 1, 0x200, 6, b, t);
}

static void car_go(Car *c, double a, double sec) {
    c->a = a;
    for (int i = 0; i < (int)lround(sec * 1000 / c->step); i++) {
        c->t += c->step;
        c->v += a * 3.6 * c->step / 1000;
        if (c->v <= 0) c->v = c->a = 0;
        car_put(c, c->t);
    }
}

static void car_new(Car *c, int fuel) {
    memset(c, 0, sizeof(*c));
    dd_init(&c->d, fuel);
    c->t = 100000;
    c->step = 20;
    c->rpm = 800;
    c->flow = -1;
}

static const char *car_says(Car *c, const char *key) {
    static char text[512], v[24];
    static Conf conf;
    conf_init(&conf);
    conf.price = 6.5;
    strcpy(conf.cur, "PLN");
    dd_format(&c->d, &conf, c->t, text, sizeof(text));
    return get_key(text, key, 0, v, sizeof(v)) ? v : "-";
}
#define SAYS(key, want) do { if (strcmp(car_says(&c, key), want) != 0) { \
        fprintf(stderr, "SELFTEST FAIL (%s:%d): %s is %s, not %s\n", __FILE__, __LINE__, key, car_says(&c, key), want); \
        return 1; \
    } } while (0)

static int test_drive(void) {
    static Car c;
    Dd *d = &c.d;

    /* Bytes to values: a wrong place or scale in the decoder fails here. Worked out by hand from the tables */
    dd_init(d, 1);
    dd_frame(d, 1, 0x220, 8, (const uint8_t *)"\x63\x64\xa5\xfa\x00\xc7\x10\x00", 1000);
    CHECK(near(d->lat, 1.0) && near(d->lon, 3.0) && near(d->bar, 25.0) && near(d->yaw, 2.0), "0x220");
    dd_frame(d, 1, 0x386, 8, (const uint8_t *)"\x40\x06\x40\x46\x60\x86\x60\xc6", 1000);
    CHECK(near(d->wheel[0], 50) && near(d->wheel[1], 50) && near(d->wheel[2], 51) && near(d->wheel[3], 51) && near(d->v, 50), "0x386");
    dd_frame(d, 1, 0x2B0, 5, (const uint8_t *)"\x9c\xff\x00\x07\x00", 1000);
    CHECK(near(d->steer, -10.0), "0x2B0");
    dd_frame(d, 1, 0x316, 8, (const uint8_t *)"\x05\x16\x40\x11\x16\x14\x00\x7f", 1000);
    dd_frame(d, 1, 0x200, 6, (const uint8_t *)"\xe8\x03\x00\x00\x00\x00", 1000);
    CHECK(near(d->rpm, 1104) && near(d->flow, 12.8), "0x200");
    /* Not measured, cut off, or on the other bus: nothing changes */
    dd_frame(d, 1, 0x386, 8, (const uint8_t *)"\xff\x3f\xff\x3f\xff\x3f\xff\x3f", 1020);
    dd_frame(d, 1, 0x386, 6, (const uint8_t *)"\0\0\0\0\0\0\0\0", 1020);
    dd_frame(d, 0, 0x2B0, 5, (const uint8_t *)"\0\0\0\0\0", 1020);
    dd_frame(d, 1, 0x220, 8, (const uint8_t *)"\xff\xff\xff\xff\xff\xff\xff\xff", 1020);
    dd_frame(d, 1, 0x220, 8, (const uint8_t *)"\0\0\0\0\0\0\0\0", 1020);
    CHECK(near(d->v, 50) && d->spd_t == 1000 && near(d->lon, 3.0) && d->dyn_t == 1000 && near(d->steer, -10), "unusable frames");

    /* Standing on a slope with a sensor that is not at zero, then 5 m/s2 up to 126 km/h: 100 / 3.6 / 5 = 5.56 s */
    car_new(&c, 1);
    c.tilt = 0.39;
    c.side = 0.2;
    SAYS("ax", "-");
    SAYS("t100", "-");
    SAYS("brakes", "-");
    car_go(&c, 0, 5);
    SAYS("ax", "0.0");
    SAYS("ay", "0.0");
    SAYS("axmax", "-");
    car_go(&c, 5, 7);
    SAYS("ax", "5.0");
    SAYS("t100", "5.6");
    SAYS("t80120", "2.2");
    SAYS("axmax", "5.0");
    SAYS("accels", "1");
    SAYS("brakes", "0");
    /* Straight on for a while, a left turn of 10 deg/s, a hard stop */
    car_go(&c, 0, 60);
    SAYS("ax", "0.0");
    c.turn = 10;
    car_go(&c, 0, 2);
    CHECK(fabs(atof(car_says(&c, "ay")) - c.v / 3.6 * 10 * M_PI / 180) < 0.2, "ay in a turn");
    c.turn = 0;
    car_go(&c, 0, 2);
    car_go(&c, -8, 6);
    SAYS("brakes", "1");
    CHECK(fabs(atof(car_says(&c, "axmin")) + 8) < 0.3 && fabs(atof(car_says(&c, "ax"))) < 0.3, "axmin");
    /* The next drive starts at zero, a short stop does not */
    c.rpm = 0;
    c.t += 500000;
    car_go(&c, 0, 2);
    car_go(&c, 1, 3);
    SAYS("t100", "5.6");
    car_go(&c, -3, 4);
    c.t += 700000;
    car_go(&c, 0, 2);
    SAYS("t100", "5.6");
    car_go(&c, 1, 3);
    SAYS("t100", "-");
    SAYS("brakes", "0");

    /* No standstill before it, or only a moment: no time */
    car_new(&c, 0);
    car_go(&c, 2, 3);
    car_go(&c, 5, 6);
    SAYS("t100", "-");
    SAYS("t80120", "2.2");
    car_new(&c, 0);
    c.v = 20;
    car_go(&c, -5, 1.6);
    car_go(&c, 5, 6);
    SAYS("t100", "-");
    /* Given up at 60 and tried again: still no time, and not one that counts from the first start */
    car_new(&c, 0);
    car_go(&c, 0, 3);
    car_go(&c, 5, 3.4);
    car_go(&c, -2, 2);
    car_go(&c, 5, 6);
    SAYS("t100", "-");
    /* A gear change costs a little speed, that is part of it */
    car_new(&c, 0);
    car_go(&c, 0, 3);
    car_go(&c, 5, 3);
    car_go(&c, -1, 0.3);
    car_go(&c, 5, 3);
    SAYS("t100", "5.9");
    /* In traffic: 31 s */
    car_new(&c, 0);
    car_go(&c, 0, 3);
    car_go(&c, 0.89, 33);
    SAYS("t100", "-");
    /* Frames lost for 0.4 s: fine. For a second: no time, and nothing hard is counted */
    car_new(&c, 0);
    car_go(&c, 0, 3);
    car_go(&c, 5, 2);
    c.t += 400;
    c.v += 5 * 3.6 * 0.4;
    car_go(&c, 5, 4);
    SAYS("t100", "5.6");
    car_new(&c, 0);
    car_go(&c, 0, 3);
    car_go(&c, 5, 2);
    c.t += 1000;
    c.v += 5 * 3.6;
    car_go(&c, 5, 3);
    SAYS("t100", "-");
    /* Only five frames a second, and the start is halfway between two of them */
    car_new(&c, 0);
    c.step = 200;
    car_go(&c, 0, 5);
    c.v = -1.8;
    car_go(&c, 5, 6);
    SAYS("t100", "5.6");
    /* The front wheels spin: the speed of the car counts */
    car_new(&c, 0);
    car_go(&c, 0, 3);
    c.spin = 15;
    car_go(&c, 5, 6);
    SAYS("t100", "5.6");
    /* One impossible speed in between */
    car_new(&c, 0);
    car_go(&c, 0, 3);
    car_go(&c, 5, 2);
    dd_frame(d, 1, 0x386, 8, (const uint8_t *)"\0\x20\0\x20\0\x20\0\x20", c.t + 10);
    car_go(&c, 5, 4);
    SAYS("t100", "5.6");
    /* A pothole is no hard braking */
    car_go(&c, 0, 5);
    car_go(&c, -9, 0.06);
    car_go(&c, 0, 1);
    SAYS("brakes", "0");

    /* Fuel: 100 raw = 1.28 ml/s = 4.608 l/h; at 72 km/h 6.4 l/100 km; 600 s = 0.768 l */
    car_new(&c, 1);
    c.flow = 100;
    car_go(&c, 0, 5);
    SAYS("lh", "4.6");
    SAYS("l100", "-");
    car_go(&c, 4, 5);
    d->ml = 0;
    car_go(&c, 0, 600);
    SAYS("lh", "4.6");
    SAYS("l100", "6.4");
    SAYS("trip_l", "0.77");
    SAYS("trip_cost", "4.99");
    SAYS("cur", "PLN");
    /* A hole is not filled up */
    double ml = d->ml;
    c.t += 60000;
    car_go(&c, 0, 1);
    CHECK(fabs(d->ml - ml - 1.28) < 0.06, "fuel in a hole");
    /* Stop-start: the engine stops, whatever 0x200 says */
    car_go(&c, -4, 6);
    ml = d->ml;
    c.rpm = 0;
    car_go(&c, 0, 30);
    SAYS("lh", "0.0");
    CHECK(d->ml - ml < 0.1, "fuel with the engine off");
    /* Old values are not "now"; the drive stays */
    c.t += 3000;
    SAYS("lh", "-");
    SAYS("ax", "-");
    CHECK(atof(car_says(&c, "trip_l")) > 0.7, "litres stay");

    /* An electric car: 0x200 is something else. Not told that it is a petrol car, or told so by mistake */
    for (int fuel = 0; fuel < 2; fuel++) {
        car_new(&c, fuel);
        c.flow = 0x2804;
        car_go(&c, 0, 5);
        car_go(&c, 3, 10);
        SAYS("lh", "-");
        SAYS("l100", "-");
        SAYS("trip_l", "-");
        SAYS("trip_cost", "-");
        CHECK(atof(car_says(&c, "t100")) > 9, "the rest works");
    }
    return 0;
}

static int test_price(void) {
    static const char *const bad[] = { "", "FUEL_PRICE=6.49\n", "FUEL_PRICE=:PLN\n", "FUEL_PRICE=6.49:pln\n", "FUEL_PRICE=6.49:PLNX\n",
                                       "FUEL_PRICE=1e3:PLN\n", "FUEL_PRICE=1234.56:PLN\n", "FUEL_PRICE=-1:PLN\n" };
    Conf c;
    conf_init(&c);
    settings_parse(&c, "LANG=pl\nFUEL_PRICE=6.49:PLN\n");
    CHECK(near(c.price, 6.49) && strcmp(c.cur, "PLN") == 0, "price");
    for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++) {
        settings_parse(&c, bad[i]);
        CHECK(c.price == 0, bad[i]);
    }
    return 0;
}

static int run_selftest(void) {
    char dir[PATH_MAX], p[PATH_MAX + 16];
    if (test_model() || test_service() || test_choices() || test_price() || test_drive()) return 1;
    snprintf(dir, sizeof(dir), "%s/carinfo.XXXXXX", env_or("TMPDIR", "/tmp"));
    CHECK(mkdtemp(dir) != NULL, "mkdtemp");
    int rc = test_files(dir) || test_drives();
    snprintf(p, sizeof(p), "%s/" DRIVES_FILE, dir);
    (void)unlink(p);
    snprintf(p, sizeof(p), "%s/victim", dir);
    (void)unlink(p);
    snprintf(p, sizeof(p), "%s/box", dir);
    (void)rmdir(p);
    (void)rmdir(dir);
    if (rc == 0) printf("SELFTEST OK\n");
    return rc;
}

int main(int argc, char **argv) {
    const char *cmd = argc > 1 ? argv[1] : "";
    if (strcmp(cmd, "run") == 0) return cmd_run();
    if (strcmp(cmd, "once") == 0) return cmd_once();
    /* "fuel" = the caller knows that this is a petrol car */
    int fuel = argc > 2 && strcmp(argv[2], "fuel") == 0;
    if (strcmp(cmd, "drive") == 0) return cmd_drive(fuel);
    if (strcmp(cmd, "drive-once") == 0) return cmd_drive_once(fuel);
    if (strcmp(cmd, "--selftest") == 0) return run_selftest();
    fprintf(stderr, "Usage: %s {run|once|drive [fuel]|drive-once [fuel]|--selftest}\n", argv[0]);
    return 2;
}
