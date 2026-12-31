/*
 * ioniq-autoheat.c - Event-driven Auto-Heated Seats & Steering Wheel on Ignition for Gen5W_L.
 *
 * Designed for Linux Gen5W_L (IONIQ 5, IONIQ 6, Kia EV6, and compatible 3DHigh/3DExtend units).
 * Compiled statically for Intel Atom E39xx (Silvermont, zero AVX/BMI/FMA).
 *
 * Architecture (100% firmware-verified against 260128/260820 AppVH, AppHomeScreen, TmsRemoteApp,
 * and micommanager_userspace):
 *   1. Executed from tmpfs as /run/ioniqapp/TestCrypto so /proc/<pid>/exe satisfies
 *      micommanager_userspace's sender whitelist without colliding with /navi/Bin/CANService
 *      (killed by AppNavi on launch), /tmp/CANService (iap2vs), /run/ioniqapp/AppHomeScreen
 *      (ioniq-sli.sh), or `pidof AppHomeScreen`.
 *   2. Watches System D-Bus (com.lge.car.micom.tmu):
 *        - NotifyTMUPowerConditionEvent (0x8340, ay): real vehicle IGN bit ((b[0] >> 1) & 1),
 *          distinct from Bluelink Remote Climate IGN3 ((b[0] >> 5) & 1).
 *        - NotifyTMUBCANCARIFEvent (0x834B, ay): per-door Open bits ((b[0] >> 4) & 0x0F:
 *          0x10=Driver, 0x20=Front Passenger, 0x40=Rear Left, 0x80=Rear Right) and Unlock bits
 *          (b[0] & 0x0F; b[0]==0x00 = all doors closed & locked).
 *      Also attaches to Session D-Bus (/tmp/session_appmgr) for ApplicationManager ign_status
 *      and initial ask_ign_status sync.
 *   3. At IGN ON + 5s (plus event-driven full-trip passenger boarding whenever a passenger/rear
 *      door opens while IGN is ON, or via can1 SBR/seatbelt signals where wired):
 *        - Primes read-only SetDATCInitialRequest + SetUSMInitialRequest + SetClusterInitialRequest.
 *        - Reads SocketCAN (AF_CAN ifindex=0):
 *            * Outside temp: 0x31C / 0x0C431A02 (d[0]*0.5 - 41.0 C, valid d[0]=3..202) with
 *              fallback 0x226 / 0x08822501 (d[3] - 40.0 C, valid d[3]=1..140; rejects 0/0xFF).
 *            * Seat SHVU options & live states: 0x496 (Drv), 0x475 (Pas), 0x438 (RL), 0x453 (RR)
 *              -> opt = d[0] & 0x07 (2-step vs 3-step heat), state = (d[0] >> 3) & 0x0F (2 = Off).
 *            * Per-seat Low / Med / High outside-temperature thresholds (drv_t1..3, pas_t1..3,
 *              rl_t1..3, rr_t1..3, plus t_wheel).
 *            * Steering wheel heater live state: 0x418 ((d[1] & 0x04) != 0 -> ON).
 *            * Occupancy signals: MICOM 0x834B per-door bitmaps + can0 0x411 3M door switches,
 *              plus can1 ValetModeCommon SBR/seatbelt signals (0x411 Warn_PassStOccSta /
 *              Warn_AsstStBltSwSta, 0x418 Warn_RrLftSBRMATSwSta / Warn_RrRhtSBRMATSwSta,
 *              0x541 CF_Gway_AstSeatBeltSw) on platforms with wired can1.
 *        - Never overwrites a seat or wheel already ON (e.g. Bluelink Remote Climate or manual tap).
 *        - Sends AppHomeScreen's exact 3DHigh SetCANMicomRecv pulses:
 *            * 0x04A2 d4/d5 seat state (6=Low, 7=Med on 3-step, 8=High / 2-step Level 2),
 *              followed 120 ms later by neutral 04 A2 08 FF FF FF FF FF FF FF FF.
 *            * 0x04CA d6=0x7F press, followed 300 ms later by d6=0x3F release (only when 0x418==0).
 */
#define _GNU_SOURCE

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#ifdef __linux__
#include <linux/can.h>
#include <linux/can/raw.h>
#include <net/if.h>
#include <sys/prctl.h>
#include <sys/xattr.h>
#endif

#define ZONE_DRV 0
#define ZONE_PAS 1
#define ZONE_RL  2
#define ZONE_RR  3
#define NUM_SEATS 4

typedef enum {
    MODE_OFF    = 0,
    MODE_AUTO   = 1, /* Driver & Steering Wheel */
    MODE_DOOR   = 2, /* Passenger & Rear seats: heat only when door opened for this trip */
    MODE_ALWAYS = 3, /* Passenger & Rear seats: always heat on cold ignition */
    MODE_SOLO   = 4  /* Driver Only HVAC: ON when solo, OFF when passenger/rear door boards */
} ZoneMode;

typedef enum {
    VENT_OFF    = 0,
    VENT_DRIVER = 1, /* Front Driver seat on warm ignition */
    VENT_DOOR   = 2, /* Front Driver + occupied Front Passenger (including mid-trip boarding) */
    VENT_ALWAYS = 3  /* Both Front Driver and Front Passenger on warm ignition */
} VentIgnMode;

typedef struct {
    ZoneMode seat_mode[NUM_SEATS];
    ZoneMode wheel_mode;
    ZoneMode driver_only_mode;
    VentIgnMode vent_ign;
    int t_lvl1;              /* Global/Driver Low  when temp_c < t_lvl1 (default 10 C) */
    int t_lvl2;              /* Global/Driver Med  when temp_c < t_lvl2 (default  5 C) */
    int t_lvl3;              /* Global/Driver High when temp_c < t_lvl3 (default  0 C) */
    int seat_t1[NUM_SEATS];  /* Per-seat Low  threshold (< seat_t1[z], default 10 C) */
    int seat_t2[NUM_SEATS];  /* Per-seat Med  threshold (< seat_t2[z], default  5 C) */
    int seat_t3[NUM_SEATS];  /* Per-seat High threshold (< seat_t3[z], default  0 C) */
    int t_wheel;             /* Steering wheel ON when temp_c < t_wheel (default 10 C) */
    int vent_t1;             /* Front seat Vent Low  when temp_c >= vent_t1 (default 22 C) */
    int vent_t2;             /* Front seat Vent Med  when temp_c >= vent_t2 (default 26 C) */
    int vent_t3;             /* Front seat Vent High when temp_c >= vent_t3 (default 30 C) */
    int off_min;             /* Auto-off timer in minutes (0=Off, 5, 10, 15, 20) */
} AutoHeatConfig;

typedef struct {
    int has_temp;
    double temp_c;
    int has_31c;
    double temp_31c;
    int has_31c_m40;
    int has_226;
    double temp_226;
    int used_cached_226;
    double cached_226;

    int seat_seen[NUM_SEATS];
    uint8_t seat_opt[NUM_SEATS];
    uint8_t seat_state[NUM_SEATS];

    int wheel_seen;
    int wheel_on;

    int has_380;
    uint8_t d380[8];
    int has_382;
    uint8_t d382[8];
    int has_383;
    int is_29bit_383;
    uint8_t d383[8];
    int has_384;
    int is_29bit_384;
    uint8_t d384[8];

    int hvac_seen;
    int hvac_active;
    int driver_only_seen;
    int driver_only_on;
    int ac_seen;
    int ac_on;
    int auto_seen;
    int auto_on;
    int recirc_seen;
    int recirc_on;
    int blower_seen;
    int blower_step;
    int target_seen;
    double target_c;

    uint8_t can_door_open_mask; /* Bitmask (1<<zone) from can0 3M 0x411 door switches */
    uint8_t sbr_seen_mask;      /* Bitmask (1<<zone) when can1 SBR/seatbelt frames are present */
    uint8_t sbr_occ_mask;       /* Bitmask (1<<zone) occupied via can1 SBR pressure mat / belt */

    int saw_3dhigh;
    int saw_2d;
    int saw_29bit;
    int frames_total;
} CanSnapshot;

typedef struct {
    uint8_t cur_open_mask;
    uint8_t cur_unlock_mask;
    int64_t pre_ign_boarded_ms[NUM_SEATS];
    int64_t ign_off_ms;
    int saw_all_locked_since_ign_off;
    int live_boarded_mask;
} DoorTracker;

#define EXIT_COOLDOWN_MS    90000LL   /* Ignore exit door openings for 90s after IGN OFF unless locked */
#define PRE_IGN_EXPIRE_MS   600000LL  /* Pre-ignition door open valid for 10 min before IGN ON */
#define CLU_CACHE_EXPIRE_MS 1800000LL /* Recent cluster 0x226 integer C cache valid for 30 min across IGN OFF -> Bluelink IGN3 */
#define CLU_31C_MAX_DIFF_C  2.0       /* Max normal cluster rounding/damping offset vs live DATC 0x31C */
#define IGN_SETTLE_MS       5000LL    /* Wait 5s after IGN ON for DATC/SHVU/ICU CAN readiness */
#define BOARDING_SETTLE_MS  1500LL    /* 1.5s settle after passenger door opens during trip */
#define LOG_MAX_BYTES       131072L   /* 128 KB log cap on /rw_data */

static volatile sig_atomic_t g_stop_flag = 0;
static volatile sig_atomic_t g_reload_flag = 0;

static void on_term_sig(int sig) {
    (void)sig;
    g_stop_flag = 1;
}

static void on_hup_sig(int sig) {
    (void)sig;
    g_reload_flag = 1;
}

static int64_t monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
}

static void sleep_ms(int ms) {
    if (ms <= 0) return;
    struct timespec req, rem;
    req.tv_sec = ms / 1000;
    req.tv_nsec = (long)(ms % 1000) * 1000000L;
    while (nanosleep(&req, &rem) != 0 && errno == EINTR) {
        req = rem;
        if (g_stop_flag) break;
    }
}

static void smack_floor(const char *path) {
#ifdef __linux__
    if (path && *path) {
        (void)setxattr(path, "security.SMACK64", "_", 1, 0);
    }
#else
    (void)path;
#endif
}

static const char *base_dir(void) {
    const char *b = getenv("IONIQAPP_BASE");
    return (b && *b) ? b : "/rw_data/ioniqapp";
}

static const char *run_dir(void) {
    const char *r = getenv("IONIQAPP_RUNDIR");
    return (r && *r) ? r : "/run/ioniqapp";
}

static int is_mock_mode(void) {
    const char *m = getenv("IONIQAPP_MOCK");
    return (m && strcmp(m, "1") == 0) ? 1 : 0;
}

static void log_msg(const char *fmt, ...) {
    char log_path[PATH_MAX];
    char tmp_path[PATH_MAX];
    snprintf(log_path, sizeof(log_path), "%s/logs/autoheat.log", base_dir());

    int lfd = open(log_path, O_RDONLY);
    if (lfd >= 0) {
        off_t sz = lseek(lfd, 0, SEEK_END);
        if (sz > LOG_MAX_BYTES) {
            off_t keep = LOG_MAX_BYTES / 2;
            if (lseek(lfd, sz - keep, SEEK_SET) >= 0) {
                char *buf = malloc((size_t)keep);
                if (buf) {
                    ssize_t n = read(lfd, buf, (size_t)keep);
                    if (n > 0) {
                        snprintf(tmp_path, sizeof(tmp_path), "%s.tmp", log_path);
                        int tfd = open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
                        if (tfd >= 0) {
                            const char *nl = memchr(buf, '\n', (size_t)n);
                            const char *start = nl ? (nl + 1) : buf;
                            size_t wlen = (size_t)(n - (start - buf));
                            if (wlen > 0) (void)write(tfd, start, wlen);
                            close(tfd);
                            smack_floor(tmp_path);
                            (void)rename(tmp_path, log_path);
                        }
                    }
                    free(buf);
                }
            }
        }
        close(lfd);
    }

    FILE *fp = fopen(log_path, "a");
    if (!fp) return;

    time_t now = time(NULL);
    struct tm tmv;
    char tbuf[32] = "0000-00-00 00:00:00";
    if (localtime_r(&now, &tmv)) {
        strftime(tbuf, sizeof(tbuf), "%Y-%m-%d %H:%M:%S", &tmv);
    }
    fprintf(fp, "[%s] ", tbuf);

    va_list ap;
    va_start(ap, fmt);
    vfprintf(fp, fmt, ap);
    va_end(ap);

    fputc('\n', fp);
    fclose(fp);
    smack_floor(log_path);
}

static void write_last_event(const char *detail) {
    char last_path[PATH_MAX];
    char tmp_path[PATH_MAX];
    snprintf(last_path, sizeof(last_path), "%s/autoheat.last", run_dir());
    snprintf(tmp_path, sizeof(tmp_path), "%s/autoheat.last.tmp.%d", run_dir(), (int)getpid());

    time_t now = time(NULL);
    struct tm tmv;
    char tbuf[16] = "now";
    if (localtime_r(&now, &tmv)) {
        strftime(tbuf, sizeof(tbuf), "%H:%M:%S", &tmv);
    }

    FILE *fp = fopen(tmp_path, "w");
    if (!fp) return;
    fprintf(fp, "%s (%s)\n", tbuf, (detail && *detail) ? detail : "done");
    fclose(fp);
    chmod(tmp_path, 0644);
    smack_floor(tmp_path);
    (void)rename(tmp_path, last_path);
    smack_floor(last_path);
}

/*
 * Publish per-ignition front-seat ownership to /run/ioniqapp/autoheat.ign_seats so
 * ioniq-rclimate.sh leaves alone (0xF nibble) any front seat that autoheat is about
 * to evaluate (pending=1) or has activated/preserved for the current ignition (#24).
 */
static void write_ign_seats_state(int pending, int drv_active, int pas_active) {
    char st_path[PATH_MAX];
    char tmp_path[PATH_MAX];
    snprintf(st_path, sizeof(st_path), "%s/autoheat.ign_seats", run_dir());
    snprintf(tmp_path, sizeof(tmp_path), "%s/autoheat.ign_seats.tmp.%d", run_dir(), (int)getpid());

    FILE *fp = fopen(tmp_path, "w");
    if (!fp) return;
    fprintf(fp, "pending=%d\ndrv=%d\npas=%d\n",
            pending ? 1 : 0, drv_active ? 1 : 0, pas_active ? 1 : 0);
    fclose(fp);
    chmod(tmp_path, 0644);
    smack_floor(tmp_path);
    (void)rename(tmp_path, st_path);
    smack_floor(st_path);
}

static void clear_ign_seats_state(void) {
    char st_path[PATH_MAX];
    snprintf(st_path, sizeof(st_path), "%s/autoheat.ign_seats", run_dir());
    (void)unlink(st_path);
}

/* ============================================================================
 * Configuration Parsing & Validation
 * ============================================================================ */

static void config_init_defaults(AutoHeatConfig *cfg) {
    memset(cfg, 0, sizeof(*cfg));
    for (int i = 0; i < NUM_SEATS; i++) {
        cfg->seat_mode[i] = MODE_OFF;
        cfg->seat_t1[i] = 10;
        cfg->seat_t2[i] = 5;
        cfg->seat_t3[i] = 0;
    }
    cfg->wheel_mode = MODE_OFF;
    cfg->driver_only_mode = MODE_OFF;
    cfg->vent_ign = VENT_OFF;
    cfg->t_lvl1 = 10;
    cfg->t_lvl2 = 5;
    cfg->t_lvl3 = 0;
    cfg->t_wheel = 10;
    cfg->vent_t1 = 22;
    cfg->vent_t2 = 26;
    cfg->vent_t3 = 30;
    cfg->off_min = 0;
}

static int normalize_off_min(int v) {
    if (v == 5 || v == 10 || v == 15 || v == 20) return v;
    return 0;
}

static int clamp_temp(int v) {
    if (v < -25) return -25;
    if (v > 25) return 25;
    return v;
}

static int clamp_vent_temp(int v) {
    if (v < 10) return 10;
    if (v > 40) return 40;
    return v;
}

static void config_normalize(AutoHeatConfig *cfg) {
    if (cfg->seat_mode[ZONE_DRV] != MODE_AUTO) cfg->seat_mode[ZONE_DRV] = MODE_OFF;
    if (cfg->wheel_mode != MODE_AUTO) cfg->wheel_mode = MODE_OFF;
    if (cfg->driver_only_mode != MODE_SOLO) cfg->driver_only_mode = MODE_OFF;
    if (cfg->vent_ign < VENT_OFF || cfg->vent_ign > VENT_ALWAYS) cfg->vent_ign = VENT_OFF;
    for (int i = ZONE_PAS; i < NUM_SEATS; i++) {
        if (cfg->seat_mode[i] != MODE_DOOR && cfg->seat_mode[i] != MODE_ALWAYS) {
            cfg->seat_mode[i] = MODE_OFF;
        }
    }
    for (int i = 0; i < NUM_SEATS; i++) {
        cfg->seat_t1[i] = clamp_temp(cfg->seat_t1[i]);
        cfg->seat_t2[i] = clamp_temp(cfg->seat_t2[i]);
        cfg->seat_t3[i] = clamp_temp(cfg->seat_t3[i]);
        if (cfg->seat_t2[i] > cfg->seat_t1[i]) cfg->seat_t2[i] = cfg->seat_t1[i];
        if (cfg->seat_t3[i] > cfg->seat_t2[i]) cfg->seat_t3[i] = cfg->seat_t2[i];
    }
    cfg->t_lvl1 = cfg->seat_t1[ZONE_DRV];
    cfg->t_lvl2 = cfg->seat_t2[ZONE_DRV];
    cfg->t_lvl3 = cfg->seat_t3[ZONE_DRV];
    cfg->t_wheel = clamp_temp(cfg->t_wheel);

    int front_heat_max = (cfg->seat_t1[ZONE_DRV] > cfg->seat_t1[ZONE_PAS])
                       ? cfg->seat_t1[ZONE_DRV] : cfg->seat_t1[ZONE_PAS];
    int min_vt1 = front_heat_max + 2;
    if (min_vt1 < 10) min_vt1 = 10;
    if (min_vt1 > 40) min_vt1 = 40;
    cfg->vent_t1 = clamp_vent_temp(cfg->vent_t1);
    if (cfg->vent_t1 < min_vt1) cfg->vent_t1 = min_vt1;
    cfg->vent_t2 = clamp_vent_temp(cfg->vent_t2);
    if (cfg->vent_t2 < cfg->vent_t1) cfg->vent_t2 = cfg->vent_t1;
    cfg->vent_t3 = clamp_vent_temp(cfg->vent_t3);
    if (cfg->vent_t3 < cfg->vent_t2) cfg->vent_t3 = cfg->vent_t2;
    cfg->off_min = normalize_off_min(cfg->off_min);
}

static ZoneMode parse_mode_str(const char *s, int allow_door_always) {
    if (!s) return MODE_OFF;
    if (strcasecmp(s, "auto") == 0 || strcasecmp(s, "on") == 0 || strcmp(s, "1") == 0) {
        return allow_door_always ? MODE_ALWAYS : MODE_AUTO;
    }
    if (allow_door_always) {
        if (strcasecmp(s, "door") == 0 || strcasecmp(s, "occ") == 0) return MODE_DOOR;
        if (strcasecmp(s, "always") == 0) return MODE_ALWAYS;
    }
    return MODE_OFF;
}

static ZoneMode parse_driver_only_str(const char *s) {
    if (!s) return MODE_OFF;
    if (strcasecmp(s, "solo") == 0 || strcasecmp(s, "auto") == 0 ||
        strcasecmp(s, "door") == 0 || strcasecmp(s, "on") == 0 || strcmp(s, "1") == 0) {
        return MODE_SOLO;
    }
    return MODE_OFF;
}

static const char *mode_to_str(ZoneMode m) {
    switch (m) {
        case MODE_AUTO:   return "auto";
        case MODE_DOOR:   return "door";
        case MODE_ALWAYS: return "always";
        case MODE_SOLO:   return "solo";
        default:          return "off";
    }
}

static VentIgnMode parse_vent_ign_str(const char *s) {
    if (!s) return VENT_OFF;
    if (strcasecmp(s, "driver") == 0 || strcasecmp(s, "drv") == 0) return VENT_DRIVER;
    if (strcasecmp(s, "door") == 0 || strcasecmp(s, "auto") == 0 || strcasecmp(s, "occ") == 0) return VENT_DOOR;
    if (strcasecmp(s, "always") == 0 || strcasecmp(s, "on") == 0 || strcmp(s, "1") == 0) return VENT_ALWAYS;
    return VENT_OFF;
}

static const char *vent_ign_to_str(VentIgnMode m) {
    switch (m) {
        case VENT_DRIVER: return "driver";
        case VENT_DOOR:   return "door";
        case VENT_ALWAYS: return "always";
        default:          return "off";
    }
}

static void config_parse_text(AutoHeatConfig *cfg, const char *text) {
    config_init_defaults(cfg);
    if (!text) return;
    int has_t1[NUM_SEATS] = {0, 0, 0, 0};
    int has_t2[NUM_SEATS] = {0, 0, 0, 0};
    int has_t3[NUM_SEATS] = {0, 0, 0, 0};
    const char *p = text;
    while (*p) {
        const char *nl = strchr(p, '\n');
        size_t len = nl ? (size_t)(nl - p) : strlen(p);
        char line[256];
        if (len >= sizeof(line)) len = sizeof(line) - 1;
        memcpy(line, p, len);
        line[len] = '\0';

        char *s = line;
        while (*s && isspace((unsigned char)*s)) s++;
        if (*s && *s != '#') {
            char *eq = strchr(s, '=');
            if (eq) {
                *eq = '\0';
                char *k = s;
                char *v = eq + 1;
                char *kend = eq - 1;
                while (kend >= k && isspace((unsigned char)*kend)) *kend-- = '\0';
                while (*v && isspace((unsigned char)*v)) v++;
                char *vend = v + strlen(v) - 1;
                while (vend >= v && isspace((unsigned char)*vend)) *vend-- = '\0';

                if (strcmp(k, "drv") == 0) cfg->seat_mode[ZONE_DRV] = parse_mode_str(v, 0);
                else if (strcmp(k, "wheel") == 0) cfg->wheel_mode = parse_mode_str(v, 0);
                else if (strcmp(k, "driver_only") == 0) cfg->driver_only_mode = parse_driver_only_str(v);
                else if (strcmp(k, "pas") == 0) cfg->seat_mode[ZONE_PAS] = parse_mode_str(v, 1);
                else if (strcmp(k, "rl") == 0) cfg->seat_mode[ZONE_RL] = parse_mode_str(v, 1);
                else if (strcmp(k, "rr") == 0) cfg->seat_mode[ZONE_RR] = parse_mode_str(v, 1);
                else if (strcmp(k, "t_lvl1") == 0) {
                    int tv = atoi(v);
                    cfg->t_lvl1 = tv;
                    for (int z = 0; z < NUM_SEATS; z++) if (!has_t1[z]) cfg->seat_t1[z] = tv;
                } else if (strcmp(k, "t_lvl2") == 0) {
                    int tv = atoi(v);
                    cfg->t_lvl2 = tv;
                    for (int z = 0; z < NUM_SEATS; z++) if (!has_t2[z]) cfg->seat_t2[z] = tv;
                } else if (strcmp(k, "t_lvl3") == 0) {
                    int tv = atoi(v);
                    cfg->t_lvl3 = tv;
                    for (int z = 0; z < NUM_SEATS; z++) if (!has_t3[z]) cfg->seat_t3[z] = tv;
                } else if (strcmp(k, "drv_t1") == 0) { cfg->seat_t1[ZONE_DRV] = atoi(v); has_t1[ZONE_DRV] = 1; }
                else if (strcmp(k, "drv_t2") == 0)   { cfg->seat_t2[ZONE_DRV] = atoi(v); has_t2[ZONE_DRV] = 1; }
                else if (strcmp(k, "drv_t3") == 0)   { cfg->seat_t3[ZONE_DRV] = atoi(v); has_t3[ZONE_DRV] = 1; }
                else if (strcmp(k, "pas_t1") == 0)   { cfg->seat_t1[ZONE_PAS] = atoi(v); has_t1[ZONE_PAS] = 1; }
                else if (strcmp(k, "pas_t2") == 0)   { cfg->seat_t2[ZONE_PAS] = atoi(v); has_t2[ZONE_PAS] = 1; }
                else if (strcmp(k, "pas_t3") == 0)   { cfg->seat_t3[ZONE_PAS] = atoi(v); has_t3[ZONE_PAS] = 1; }
                else if (strcmp(k, "rl_t1") == 0)    { cfg->seat_t1[ZONE_RL] = atoi(v);  has_t1[ZONE_RL] = 1; }
                else if (strcmp(k, "rl_t2") == 0)    { cfg->seat_t2[ZONE_RL] = atoi(v);  has_t2[ZONE_RL] = 1; }
                else if (strcmp(k, "rl_t3") == 0)    { cfg->seat_t3[ZONE_RL] = atoi(v);  has_t3[ZONE_RL] = 1; }
                else if (strcmp(k, "rr_t1") == 0)    { cfg->seat_t1[ZONE_RR] = atoi(v);  has_t1[ZONE_RR] = 1; }
                else if (strcmp(k, "rr_t2") == 0)    { cfg->seat_t2[ZONE_RR] = atoi(v);  has_t2[ZONE_RR] = 1; }
                else if (strcmp(k, "rr_t3") == 0)    { cfg->seat_t3[ZONE_RR] = atoi(v);  has_t3[ZONE_RR] = 1; }
                else if (strcmp(k, "t_wheel") == 0)  cfg->t_wheel = atoi(v);
                else if (strcmp(k, "vent_ign") == 0) cfg->vent_ign = parse_vent_ign_str(v);
                else if (strcmp(k, "vent_t1") == 0)  cfg->vent_t1 = atoi(v);
                else if (strcmp(k, "vent_t2") == 0)  cfg->vent_t2 = atoi(v);
                else if (strcmp(k, "vent_t3") == 0)  cfg->vent_t3 = atoi(v);
                else if (strcmp(k, "off_min") == 0 || strcmp(k, "AUTOHEAT_OFF_MIN") == 0)
                    cfg->off_min = normalize_off_min(atoi(v));
            }
        }
        if (!nl) break;
        p = nl + 1;
    }
    config_normalize(cfg);
}

static void config_load(AutoHeatConfig *cfg) {
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/autoheat.conf", base_dir());
    FILE *fp = fopen(path, "r");
    if (!fp) {
        config_init_defaults(cfg);
        return;
    }
    char buf[2048];
    size_t n = fread(buf, 1, sizeof(buf) - 1, fp);
    buf[n] = '\0';
    fclose(fp);
    config_parse_text(cfg, buf);
}

static int config_any_heater_enabled(const AutoHeatConfig *cfg) {
    if (cfg->wheel_mode != MODE_OFF) return 1;
    for (int i = 0; i < NUM_SEATS; i++) {
        if (cfg->seat_mode[i] != MODE_OFF) return 1;
    }
    return 0;
}

static int config_any_enabled(const AutoHeatConfig *cfg) {
    if (cfg->driver_only_mode != MODE_OFF) return 1;
    if (cfg->vent_ign != VENT_OFF) return 1;
    return config_any_heater_enabled(cfg);
}

/* ============================================================================
 * Pure Hardware Protocol Logic (Seats, Wheel, CAN Decoding, Door Boarding)
 * ============================================================================ */

static int desired_seat_level_zone(double temp_c, const AutoHeatConfig *cfg, int zone) {
    if (zone < 0 || zone >= NUM_SEATS) return 0;
    if (temp_c < (double)cfg->seat_t3[zone]) return 3;
    if (temp_c < (double)cfg->seat_t2[zone]) return 2;
    if (temp_c < (double)cfg->seat_t1[zone]) return 1;
    return 0;
}

static int desired_seat_level(double temp_c, const AutoHeatConfig *cfg) {
    return desired_seat_level_zone(temp_c, cfg, ZONE_DRV);
}

static int seat_heat_steps(uint8_t opt) {
    switch (opt & 0x07) {
        case 1:
        case 5:
            return 2; /* 2-step heat (Low=6, High=8; state 7 does not exist) */
        case 2:
        case 6:
            return 3; /* 3-step heat (Low=6, Med=7, High=8) */
        default:
            return 0; /* 0=none, 3/4=vent-only, 7=invalid */
    }
}

static int desired_seat_level_for_opt(double temp_c, const AutoHeatConfig *cfg, int zone, uint8_t opt) {
    if (zone < 0 || zone >= NUM_SEATS) return 0;
    if (seat_heat_steps(opt) == 2) {
        if (temp_c < (double)cfg->seat_t3[zone]) return 3;
        if (temp_c < (double)cfg->seat_t1[zone]) return 1;
        return 0;
    }
    return desired_seat_level_zone(temp_c, cfg, zone);
}

static uint8_t seat_target_can_state(int desired_lvl, uint8_t opt) {
    int steps = seat_heat_steps(opt);
    if (steps <= 0 || desired_lvl <= 0) return 0;
    if (steps == 2) {
        return (desired_lvl == 1) ? 6 : 8;
    }
    if (desired_lvl == 1) return 6;
    if (desired_lvl == 2) return 7;
    return 8;
}

static int seat_vent_steps(uint8_t opt) {
    switch (opt & 0x07) {
        case 3:
        case 4:
        case 6:
            return 3; /* 3-step ventilation (Low=3, Med=4, High=5) */
        case 5:
            return 2; /* 2-step ventilation (Low=3, High=5; state 4 does not exist) */
        default:
            return 0; /* 0=none/unseen, 1/2=heat-only, 7=invalid */
    }
}

static uint8_t desired_vent_can_state(double temp_c, const AutoHeatConfig *cfg, int seat_seen, uint8_t opt) {
    if (temp_c < (double)cfg->vent_t1) return 0;
    if (seat_seen && seat_vent_steps(opt) == 0) return 0;
    int steps = seat_seen ? seat_vent_steps(opt) : 3;
    if (temp_c >= (double)cfg->vent_t3) return 5;
    if (temp_c >= (double)cfg->vent_t2) return (steps == 2) ? 5 : 4;
    return 3;
}

static int build_seat_4a2_frames(int zone, uint8_t can_state, uint8_t press_out[11], uint8_t rel_out[11]) {
    if (zone < 0 || zone >= NUM_SEATS) return -1;
    if (can_state < 2 || can_state > 8) return -1;

    memset(press_out, 0xFF, 11);
    press_out[0] = 0x04;
    press_out[1] = 0xA2;
    press_out[2] = 0x08;

    switch (zone) {
        case ZONE_DRV: press_out[3 + 4] = (uint8_t)((can_state << 4) | 0x0F); break;
        case ZONE_PAS: press_out[3 + 4] = (uint8_t)(0xF0 | can_state); break;
        case ZONE_RL:  press_out[3 + 5] = (uint8_t)((can_state << 4) | 0x0F); break;
        case ZONE_RR:  press_out[3 + 5] = (uint8_t)(0xF0 | can_state); break;
        default: return -1;
    }

    memset(rel_out, 0xFF, 11);
    rel_out[0] = 0x04;
    rel_out[1] = 0xA2;
    rel_out[2] = 0x08;
    return 0;
}

static void build_wheel_4ca_frames(uint8_t press_out[11], uint8_t rel_out[11]) {
    memset(press_out, 0xFF, 11);
    press_out[0] = 0x04;
    press_out[1] = 0xCA;
    press_out[2] = 0x08;
    press_out[3 + 6] = 0x7F;

    memset(rel_out, 0xFF, 11);
    rel_out[0] = 0x04;
    rel_out[1] = 0xCA;
    rel_out[2] = 0x08;
    rel_out[3 + 6] = 0x3F;
}

/*
 * AppVH HU_CNTL_E_01 (0x04A1) OEM voice-recognition steering-wheel heater command (IGN ON):
 *   - 3DHigh   (11-bit CAN, e.g. Kia EV6 MY22-24 / IONIQ 5/6): d[1] bits 5:4 (0xDF=ON, 0xCF=OFF)
 *   - 3DExtend (29-bit CAN-FD):                                d[1] bits 3:2 (0xF7=ON, 0xF3=OFF)
 *   All other payload bytes MUST remain 0xFF so window/sunroof fields are never touched.
 *   Followed 200 ms later by neutral all-0xFF release frame.
 */
static void build_wheel_4a1_frames(int enable, int is_3d_extend,
                                   uint8_t press_out[11], uint8_t rel_out[11]) {
    memset(press_out, 0xFF, 11);
    press_out[0] = 0x04;
    press_out[1] = 0xA1;
    press_out[2] = 0x08;
    if (is_3d_extend) {
        press_out[3 + 1] = enable ? 0xF7u : 0xF3u;
    } else {
        press_out[3 + 1] = enable ? 0xDFu : 0xCFu;
    }

    memset(rel_out, 0xFF, 11);
    rel_out[0] = 0x04;
    rel_out[1] = 0xA1;
    rel_out[2] = 0x08;
}

/*
 * TmsRemoteApp TMU_01_200ms (0x04A2) heating1=3 steering-wheel-only fallback:
 *   d[2] = 0xDF (bit 5 cleared = steering wheel ON; bit 7 stays 1 so rear defogger is never touched).
 *   Followed 300 ms later by neutral all-0xFF release frame.
 */
static void build_wheel_4a2_frames(uint8_t press_out[11], uint8_t rel_out[11]) {
    memset(press_out, 0xFF, 11);
    press_out[0] = 0x04;
    press_out[1] = 0xA2;
    press_out[2] = 0x08;
    press_out[3 + 2] = 0xDFu;

    memset(rel_out, 0xFF, 11);
    rel_out[0] = 0x04;
    rel_out[1] = 0xA2;
    rel_out[2] = 0x08;
}

/*
 * AppHomeScreen HU_DATC_PE_02 (0x041D) "Driver Only" command:
 *   enable = 1 (ON):  d[4] = 0xFD, followed 150 ms later by neutral d[4] = 0xFF
 *   enable = 0 (OFF): d[4] = 0xFC, followed 150 ms later by neutral d[4] = 0xFF
 */
static void build_driver_only_41d_frames(int enable, uint8_t press_out[11], uint8_t rel_out[11]) {
    memset(press_out, 0xFF, 11);
    press_out[0] = 0x04;
    press_out[1] = 0x1D;
    press_out[2] = 0x08;
    press_out[3 + 4] = enable ? 0xFDu : 0xFCu;

    memset(rel_out, 0xFF, 11);
    rel_out[0] = 0x04;
    rel_out[1] = 0x1D;
    rel_out[2] = 0x08;
}

static void can_snapshot_finalize(CanSnapshot *snap) {
    snap->has_temp = 0;
    snap->temp_c = 0.0;
    /*
     * Prefer CLU_02 (0x226 / 0x08822501, integer C shown on the instrument cluster) whenever it is
     * present and within normal rounding/damping hysteresis (<= 2.0 C) of DATC_04 (0x31C / 0x0C431A02),
     * so user-configured integer C thresholds match the dashboard display 1:1 (#24). If 0x226 differs
     * by > 2.0 C (e.g. a stale cached frame after an overnight temperature swing), trust live 0x31C.
     */
    if (snap->has_31c_m40 && snap->has_226 && snap->temp_226 <= -38.0) {
        snap->has_temp = 1;
        snap->temp_c = -40.0;
    } else if (snap->has_226 && (!snap->has_31c || fabs(snap->temp_226 - snap->temp_31c) <= CLU_31C_MAX_DIFF_C)) {
        snap->has_temp = 1;
        snap->temp_c = snap->temp_226;
    } else if (snap->has_31c) {
        snap->has_temp = 1;
        snap->temp_c = snap->temp_31c;
    }

    snap->hvac_seen = 0;
    snap->hvac_active = 0;
    snap->driver_only_seen = 0;
    snap->driver_only_on = 0;
    snap->ac_seen = 0;
    snap->ac_on = 0;
    snap->auto_seen = 0;
    snap->auto_on = 0;
    snap->recirc_seen = 0;
    snap->recirc_on = 0;
    snap->blower_seen = 0;
    snap->blower_step = 0;
    snap->target_seen = 0;
    snap->target_c = 0.0;

    /* On 2D 11-bit platforms (e.g. CN7_PE Elantra), 0x383/0x384 belong to non-HVAC ECUs.
     * Require a 3DHigh anchor (0x380, 0x382, 29-bit 0x0E038301/0x0E038401, or 3DHigh SHVU/wheel
     * with no 2D frames) before decoding 0x383/0x384. */
    int allow_383_384 = snap->has_380 || snap->has_382 ||
                        snap->is_29bit_383 || snap->is_29bit_384 ||
                        (!snap->saw_2d && (snap->seat_seen[0] || snap->seat_seen[1] || snap->wheel_seen));
    if (allow_383_384 && (snap->has_380 || snap->has_382 || snap->has_383 || snap->has_384)) {
        snap->saw_3dhigh = 1;
        uint8_t blower = snap->has_384 ? (uint8_t)(snap->d384[3] & 0x0Fu) : 0u;
        uint8_t run = snap->has_383 ? (uint8_t)(snap->d383[4] & 0x03u) : 0u;
        uint8_t shown = snap->has_380 ? snap->d380[3] : 0u;

        if (snap->has_380) {
            if (shown == 1u) {
                snap->target_seen = 1;
                snap->target_c = 16.0;
            } else if (shown == 254u) {
                snap->target_seen = 1;
                snap->target_c = 28.0;
            } else if (shown >= 6u && shown <= 26u) {
                snap->target_seen = 1;
                snap->target_c = 14.0 + (double)shown * 0.5;
            }
        }

        if (snap->has_382) {
            /* 0x382 / 0x0E038201 (AppVH VH_ThirdHighCanParser):
             *   d[5] bits 3:2 = DATC_AutoDisp (1 = ON, 0/2 = OFF)
             *   d[6] bits 1:0 = DATC_AcDisp   (1 = ON, 0/2 = OFF)
             *   d[6] bits 3:2 = intake        (1 = Recirc, 0/2 = Fresh) */
            uint8_t auto_bits = (uint8_t)((snap->d382[5] >> 2) & 0x03u);
            uint8_t ac_bits = (uint8_t)(snap->d382[6] & 0x03u);
            uint8_t rec_bits = (uint8_t)((snap->d382[6] >> 2) & 0x03u);
            if (auto_bits <= 2u) {
                snap->auto_seen = 1;
                snap->auto_on = (auto_bits == 1u) ? 1 : 0;
            }
            if (ac_bits <= 2u) {
                snap->ac_seen = 1;
                snap->ac_on = (ac_bits == 1u) ? 1 : 0;
            }
            if (rec_bits <= 2u) {
                snap->recirc_seen = 1;
                snap->recirc_on = (rec_bits == 1u) ? 1 : 0;
            }
        }

        if (snap->has_384 && blower <= 9u) {
            snap->blower_seen = 1;
            snap->blower_step = (blower == 0u) ? 0 : (int)(blower > 1u ? (blower - 1u) : 1u);
        }

        if (snap->has_384 && blower > 0u) {
            snap->hvac_seen = 1;
            snap->hvac_active = 1;
        } else if (snap->has_383 && run == 1u) {
            snap->hvac_seen = 1;
            snap->hvac_active = 1;
        } else if (snap->has_383 && run == 2u) {
            snap->hvac_seen = 1;
            snap->hvac_active = 0;
        } else if (snap->has_380) {
            snap->hvac_seen = 1;
            snap->hvac_active = (shown != 0u && shown != 0xFFu) ? 1 : 0;
        }

        if (snap->has_384) {
            uint8_t do_bits = (uint8_t)((snap->d384[4] >> 4) & 0x03u);
            if (do_bits == 1u) {
                snap->driver_only_seen = 1;
                snap->driver_only_on = 1;
            } else if (do_bits == 0u || do_bits == 2u) {
                snap->driver_only_seen = 1;
                snap->driver_only_on = 0;
            }
        }
    }
}

/*
 * Note on Gen5W_L SocketCAN (`can0` MICOM SPI bridge):
 *   The kernel driver sets CAN_EFF_FLAG (0x80000000) even on standard 11-bit frames (id <= 0x7FF).
 *   Because all 29-bit CAN-FD sub-frame IDs on Gen5W_L are >= 0x00010000 ((key << 8) | chunk),
 *   there is zero overlap with 11-bit IDs (0x000..0x7FF). Always mask with 0x1FFFFFFF and match
 *   both 11-bit and 29-bit IDs regardless of CAN_EFF_FLAG.
 */
static void parse_can_frame_bus(uint32_t raw_id, int is_eff, int is_can1, uint8_t dlc,
                                const uint8_t d[8], CanSnapshot *snap) {
    (void)is_eff;
    if (raw_id & 0x60000000u) return; /* Ignore RTR (0x40000000) and ERR (0x20000000) */
    uint32_t id = raw_id & 0x1FFFFFFFu;
    snap->frames_total++;

    /* Outside temperature: DATC_04 (0x31C / 29-bit 0x0C431A02), 0.5 C resolution */
    if (id == 0x31Cu || id == 0x0C431A02u) {
        if (id > 0x7FFu) snap->saw_29bit = 1;
        if (dlc >= 1) {
            if (d[0] >= 3 && d[0] <= 202) {
                snap->has_31c = 1;
                snap->temp_31c = (double)d[0] * 0.5 - 41.0;
            } else if (d[0] == 2) {
                snap->has_31c_m40 = 1;
            }
        }
    }

    /* Outside temperature fallback: CLU_02 (0x226 / 29-bit 0x08822501), 1.0 C resolution */
    if (id == 0x226u || id == 0x08822501u) {
        if (id > 0x7FFu) snap->saw_29bit = 1;
        if (dlc >= 4 && d[3] >= 1 && d[3] <= 140) {
            snap->has_226 = 1;
            snap->temp_226 = (double)d[3] - 40.0;
        }
    }

    /* 4 Seat Heat/Vent Unit status frames (AppVH VH_ThirdHighCanParser) */
    if (dlc >= 1) {
        int z = -1;
        if (id == 0x496u) z = ZONE_DRV;
        else if (id == 0x475u) z = ZONE_PAS;
        else if (id == 0x438u) z = ZONE_RL;
        else if (id == 0x453u) z = ZONE_RR;
        if (z >= 0) {
            snap->seat_seen[z] = 1;
            snap->seat_opt[z] = (uint8_t)(d[0] & 0x07);
            snap->seat_state[z] = (uint8_t)((d[0] >> 3) & 0x0F);
            snap->saw_3dhigh = 1;
        }
    }

    /* ICU_08_200ms (0x418): steering wheel heater status (d[1] bit 2 = 0x04),
     * plus Rear Left / Rear Right SBR pressure mat & belt status when received on can1
     * (TmsFgApp canInterface::set_ICU_08_200ms / ValetModeCommon::checkBeltAndSeatStatus). */
    if (id == 0x418u && dlc >= 2) {
        snap->wheel_seen = 1;
        snap->wheel_on = (d[1] & 0x04) ? 1 : 0;
        snap->saw_3dhigh = 1;
        if (is_can1 && dlc >= 3) {
            uint8_t rl_sbr = (uint8_t)((d[2] >> 2) & 0x03u);
            uint8_t rr_sbr = (uint8_t)((d[2] >> 4) & 0x03u);
            if (rl_sbr != 3u) {
                snap->sbr_seen_mask |= (uint8_t)(1u << ZONE_RL);
                if (rl_sbr == 1u) snap->sbr_occ_mask |= (uint8_t)(1u << ZONE_RL);
                else              snap->sbr_occ_mask &= (uint8_t)~(1u << ZONE_RL);
            }
            if (rr_sbr != 3u) {
                snap->sbr_seen_mask |= (uint8_t)(1u << ZONE_RR);
                if (rr_sbr == 1u) snap->sbr_occ_mask |= (uint8_t)(1u << ZONE_RR);
                else              snap->sbr_occ_mask &= (uint8_t)~(1u << ZONE_RR);
            }
        }
    }

    /* ICU_02_200ms (0x411):
     *   - On can0 (MICOM SPI 3M E-GMP layout, TmsFgApp check_ICU_02_200ms_3M):
     *     d[3] bits 1:0 = Drv door, d[4] bits 3:2 = Pas door, d[6] bits 5:4 = RL door, d[7] bits 1:0 = RR door.
     *   - On can1 (direct vehicle CAN, TmsFgApp canInterface::set_ICU_02_200ms):
     *     d[4] bits 5:4 = Warn_AsstStBltSwSta, d[5] bits 3:2 = Warn_DrvStBltSwSta,
     *     d[5] bits 7:6 = Warn_PassStOccSta (1 = front passenger seat pressure sensor occupied). */
    if (id == 0x411u && dlc >= 8) {
        if (!is_can1) {
            uint8_t dm = 0;
            if ((d[3] & 0x03u) == 1u)        dm |= (uint8_t)(1u << ZONE_DRV);
            if (((d[4] >> 2) & 0x03u) == 1u) dm |= (uint8_t)(1u << ZONE_PAS);
            if (((d[6] >> 4) & 0x03u) == 1u) dm |= (uint8_t)(1u << ZONE_RL);
            if ((d[7] & 0x03u) == 1u)        dm |= (uint8_t)(1u << ZONE_RR);
            snap->can_door_open_mask = dm;
        } else {
            uint8_t ast_blt = (uint8_t)((d[4] >> 4) & 0x03u);
            uint8_t drv_blt = (uint8_t)((d[5] >> 2) & 0x03u);
            uint8_t pas_occ = (uint8_t)((d[5] >> 6) & 0x03u);
            if (drv_blt != 3u) {
                snap->sbr_seen_mask |= (uint8_t)(1u << ZONE_DRV);
                if (drv_blt == 1u) snap->sbr_occ_mask |= (uint8_t)(1u << ZONE_DRV);
            }
            if (ast_blt != 3u || pas_occ != 3u) {
                snap->sbr_seen_mask |= (uint8_t)(1u << ZONE_PAS);
                if (ast_blt == 1u || pas_occ == 1u) snap->sbr_occ_mask |= (uint8_t)(1u << ZONE_PAS);
                else                                snap->sbr_occ_mask &= (uint8_t)~(1u << ZONE_PAS);
            }
        }
    }

    /* ICU_03_200ms (0x412) & CGW1 (0x541) on can1 (TmsFgApp ValetModeCommon) */
    if (is_can1 && id == 0x412u && dlc >= 3) {
        uint8_t drv_occ = (uint8_t)((d[2] >> 2) & 0x07u);
        if (drv_occ != 7u) {
            snap->sbr_seen_mask |= (uint8_t)(1u << ZONE_DRV);
            if (drv_occ == 1u) snap->sbr_occ_mask |= (uint8_t)(1u << ZONE_DRV);
        }
    }
    if (is_can1 && id == 0x541u && dlc >= 2) {
        uint8_t drv_sw = (uint8_t)((d[1] >> 2) & 0x03u);
        uint8_t ast_sw = (uint8_t)((d[1] >> 6) & 0x03u);
        if (drv_sw != 3u) {
            snap->sbr_seen_mask |= (uint8_t)(1u << ZONE_DRV);
            if (drv_sw != 0u) snap->sbr_occ_mask |= (uint8_t)(1u << ZONE_DRV);
        }
        if (ast_sw != 3u) {
            snap->sbr_seen_mask |= (uint8_t)(1u << ZONE_PAS);
            if (ast_sw == 2u) snap->sbr_occ_mask |= (uint8_t)(1u << ZONE_PAS);
        }
    }

    /* 3DHigh / 3DExtend DATC climate frames (0x380..0x384 and 29-bit 0x0E038001..0x0E038401) */
    if ((id == 0x380u || id == 0x0E038001u) && dlc >= 8) {
        snap->has_380 = 1;
        if (id > 0x7FFu) snap->saw_29bit = 1;
        memcpy(snap->d380, d, 8);
        snap->saw_3dhigh = 1;
    } else if ((id == 0x382u || id == 0x0E038201u) && dlc >= 8) {
        snap->has_382 = 1;
        if (id > 0x7FFu) snap->saw_29bit = 1;
        memcpy(snap->d382, d, 8);
        snap->saw_3dhigh = 1;
    } else if ((id == 0x383u || id == 0x0E038301u) && dlc >= 8) {
        snap->has_383 = 1;
        if (id > 0x7FFu) {
            snap->is_29bit_383 = 1;
            snap->saw_29bit = 1;
            snap->saw_3dhigh = 1;
        }
        memcpy(snap->d383, d, 8);
    } else if ((id == 0x384u || id == 0x0E038401u) && dlc >= 8) {
        snap->has_384 = 1;
        if (id > 0x7FFu) {
            snap->is_29bit_384 = 1;
            snap->saw_29bit = 1;
            snap->saw_3dhigh = 1;
        }
        memcpy(snap->d384, d, 8);
    }

    /* 2D SecondeLow climate markers */
    if ((id >= 0x131u && id <= 0x135u) || id == 0x15Eu || id == 0x19Eu) {
        snap->saw_2d = 1;
    }
}

static void parse_can_frame(uint32_t raw_id, int is_eff, uint8_t dlc, const uint8_t d[8], CanSnapshot *snap) {
    parse_can_frame_bus(raw_id, is_eff, 0, dlc, d, snap);
}

static void door_tracker_init(DoorTracker *dt) {
    memset(dt, 0, sizeof(*dt));
}

static void door_tracker_on_ign_edge(DoorTracker *dt, int new_ign_on, int64_t now_ms) {
    if (!new_ign_on) {
        dt->ign_off_ms = now_ms;
        dt->saw_all_locked_since_ign_off = (dt->cur_open_mask == 0 && dt->cur_unlock_mask == 0) ? 1 : 0;
        for (int i = 0; i < NUM_SEATS; i++) {
            dt->pre_ign_boarded_ms[i] = 0;
        }
        dt->live_boarded_mask = 0;
    } else {
        dt->live_boarded_mask = 0;
    }
}

/*
 * Process MICOM 0x834B NotifyTMUBCANCARIFEvent byte[0]:
 *   low nibble  (0x01..0x08) = Unlock DD, AD, RL, RR (0x00 = all locked)
 *   high nibble (0x10..0x80) = Open   DD, AD, RL, RR
 * Returns bitmask (1<<zone) of doors newly opened while ign_on == 1.
 */
static int door_tracker_on_carif(DoorTracker *dt, uint8_t b0, int64_t now_ms, int ign_on) {
    uint8_t open_mask = (uint8_t)((b0 >> 4) & 0x0F);
    uint8_t unlock_mask = (uint8_t)(b0 & 0x0F);
    uint8_t newly_opened = (uint8_t)(open_mask & ~dt->cur_open_mask);

    dt->cur_open_mask = open_mask;
    dt->cur_unlock_mask = unlock_mask;

    if (!ign_on) {
        if (b0 == 0x00) {
            /* All 4 doors closed and locked: clear any prior exit/entry history */
            for (int i = 0; i < NUM_SEATS; i++) dt->pre_ign_boarded_ms[i] = 0;
            dt->saw_all_locked_since_ign_off = 1;
            return 0;
        }
        /* Ignore passenger exit door openings right after IGN OFF if car was not locked yet */
        if (dt->ign_off_ms > 0 && !dt->saw_all_locked_since_ign_off &&
            (now_ms - dt->ign_off_ms) < EXIT_COOLDOWN_MS) {
            return 0;
        }
        for (int i = 0; i < NUM_SEATS; i++) {
            if (open_mask & (1u << i)) {
                dt->pre_ign_boarded_ms[i] = now_ms > 0 ? now_ms : 1;
            }
        }
        return 0;
    }

    int live_new = 0;
    for (int i = 0; i < NUM_SEATS; i++) {
        if ((open_mask & (1u << i)) || (newly_opened & (1u << i))) {
            dt->live_boarded_mask |= (1 << i);
            if (newly_opened & (1u << i)) {
                live_new |= (1 << i);
            }
        }
    }
    return live_new;
}

static int door_zone_is_boarded(const DoorTracker *dt, int zone, int64_t eval_ms) {
    if (zone < 0 || zone >= NUM_SEATS) return 0;
    if (dt->cur_open_mask & (1u << zone)) return 1;
    if (dt->live_boarded_mask & (1 << zone)) return 1;
    int64_t t = dt->pre_ign_boarded_ms[zone];
    if (t > 0 && (eval_ms <= t || (eval_ms - t) <= PRE_IGN_EXPIRE_MS)) {
        return 1;
    }
    return 0;
}

static int zone_is_occupied(const DoorTracker *dt, const CanSnapshot *snap, int zone, int64_t eval_ms) {
    if (zone < 0 || zone >= NUM_SEATS) return 0;
    if (dt && door_zone_is_boarded(dt, zone, eval_ms)) return 1;
    if (snap) {
        if (snap->can_door_open_mask & (1u << zone)) return 1;
        if (snap->sbr_occ_mask & (1u << zone)) return 1;
    }
    return 0;
}

static int any_passenger_occupied(const DoorTracker *dt, const CanSnapshot *snap, int64_t eval_ms) {
    for (int z = ZONE_PAS; z < NUM_SEATS; z++) {
        if (zone_is_occupied(dt, snap, z, eval_ms)) return 1;
    }
    return 0;
}

static void clu_temp_cache_save(double temp_226, int64_t now_ms) {
    if (now_ms <= 0) return;
    char path[PATH_MAX];
    char tmp[PATH_MAX];
    snprintf(path, sizeof(path), "%s/autoheat.clu_temp", run_dir());
    snprintf(tmp, sizeof(tmp), "%s/autoheat.clu_temp.tmp.%d", run_dir(), (int)getpid());
    FILE *fp = fopen(tmp, "w");
    if (!fp) return;
    fprintf(fp, "temp_226=%.1f\nsaved_ms=%lld\n", temp_226, (long long)now_ms);
    fclose(fp);
    chmod(tmp, 0644);
    smack_floor(tmp);
    (void)rename(tmp, path);
    smack_floor(path);
}

static void clu_temp_cache_apply(CanSnapshot *snap, int64_t now_ms) {
    if (!snap || snap->has_226 || !snap->has_31c || now_ms <= 0) return;
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/autoheat.clu_temp", run_dir());
    FILE *fp = fopen(path, "r");
    if (!fp) return;
    int got_t = 0;
    double c_temp = 0.0;
    int64_t saved_ms = -1;
    char line[128];
    while (fgets(line, sizeof(line), fp)) {
        char *eq = strchr(line, '=');
        if (!eq) continue;
        *eq = '\0';
        if (strcmp(line, "temp_226") == 0) {
            c_temp = strtod(eq + 1, NULL);
            got_t = 1;
        } else if (strcmp(line, "saved_ms") == 0) {
            saved_ms = (int64_t)strtoll(eq + 1, NULL, 10);
        }
    }
    fclose(fp);
    if (!got_t || saved_ms <= 0 || now_ms < saved_ms) return;
    if ((now_ms - saved_ms) > CLU_CACHE_EXPIRE_MS) return;
    if (c_temp < -39.0 || c_temp > 100.0) return;
    if (fabs(c_temp - snap->temp_31c) <= CLU_31C_MAX_DIFF_C) {
        snap->used_cached_226 = 1;
        snap->cached_226 = c_temp;
        snap->has_temp = 1;
        snap->temp_c = c_temp;
    }
}

static void door_tracker_save(const DoorTracker *dt, int ign_on, int64_t now_ms) {
    if (!dt) return;
    char path[PATH_MAX];
    char tmp[PATH_MAX];
    snprintf(path, sizeof(path), "%s/autoheat.doors", run_dir());
    snprintf(tmp, sizeof(tmp), "%s/autoheat.doors.tmp.%d", run_dir(), (int)getpid());
    FILE *fp = fopen(tmp, "w");
    if (!fp) return;

    long long ign_off_age = -1;
    if (dt->ign_off_ms > 0 && now_ms >= dt->ign_off_ms) {
        ign_off_age = (long long)(now_ms - dt->ign_off_ms);
    }
    long long pre_age[NUM_SEATS];
    for (int i = 0; i < NUM_SEATS; i++) {
        if (dt->pre_ign_boarded_ms[i] > 0 && now_ms >= dt->pre_ign_boarded_ms[i]) {
            pre_age[i] = (long long)(now_ms - dt->pre_ign_boarded_ms[i]);
        } else {
            pre_age[i] = -1;
        }
    }

    fprintf(fp,
            "ign_on=%d\n"
            "open_mask=%u\n"
            "unlock_mask=%u\n"
            "live_mask=%d\n"
            "saw_locked=%d\n"
            "saved_ms=%lld\n"
            "ign_off_age_ms=%lld\n"
            "pre_age_0=%lld\n"
            "pre_age_1=%lld\n"
            "pre_age_2=%lld\n"
            "pre_age_3=%lld\n",
            ign_on ? 1 : 0,
            (unsigned)dt->cur_open_mask,
            (unsigned)dt->cur_unlock_mask,
            dt->live_boarded_mask,
            dt->saw_all_locked_since_ign_off ? 1 : 0,
            (long long)now_ms,
            ign_off_age,
            pre_age[0], pre_age[1], pre_age[2], pre_age[3]);
    fclose(fp);
    chmod(tmp, 0644);
    smack_floor(tmp);
    (void)rename(tmp, path);
    smack_floor(path);
}

static int door_tracker_load(DoorTracker *dt, int *ign_on_out, int64_t now_ms) {
    if (!dt) return -1;
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/autoheat.doors", run_dir());
    FILE *fp = fopen(path, "r");
    if (!fp) return -1;

    door_tracker_init(dt);
    int ign_on = 0;
    int64_t saved_ms = -1;
    int64_t ign_off_age = -1;
    int64_t pre_age[NUM_SEATS] = { -1, -1, -1, -1 };
    char line[128];
    while (fgets(line, sizeof(line), fp)) {
        char *eq = strchr(line, '=');
        if (!eq) continue;
        *eq = '\0';
        const char *k = line;
        const char *v = eq + 1;
        if (strcmp(k, "ign_on") == 0) ign_on = atoi(v) ? 1 : 0;
        else if (strcmp(k, "open_mask") == 0) dt->cur_open_mask = (uint8_t)(strtoul(v, NULL, 10) & 0x0Fu);
        else if (strcmp(k, "unlock_mask") == 0) dt->cur_unlock_mask = (uint8_t)(strtoul(v, NULL, 10) & 0x0Fu);
        else if (strcmp(k, "live_mask") == 0) dt->live_boarded_mask = atoi(v) & 0x0F;
        else if (strcmp(k, "saw_locked") == 0) dt->saw_all_locked_since_ign_off = atoi(v) ? 1 : 0;
        else if (strcmp(k, "saved_ms") == 0) saved_ms = (int64_t)strtoll(v, NULL, 10);
        else if (strcmp(k, "ign_off_age_ms") == 0) ign_off_age = (int64_t)strtoll(v, NULL, 10);
        else if (strcmp(k, "pre_age_0") == 0) pre_age[0] = (int64_t)strtoll(v, NULL, 10);
        else if (strcmp(k, "pre_age_1") == 0) pre_age[1] = (int64_t)strtoll(v, NULL, 10);
        else if (strcmp(k, "pre_age_2") == 0) pre_age[2] = (int64_t)strtoll(v, NULL, 10);
        else if (strcmp(k, "pre_age_3") == 0) pre_age[3] = (int64_t)strtoll(v, NULL, 10);
    }
    fclose(fp);

    if (saved_ms < 0 || now_ms < saved_ms) return -1;
    int64_t delta = now_ms - saved_ms;
    if (ign_off_age >= 0) {
        int64_t total_off = ign_off_age + delta;
        dt->ign_off_ms = (now_ms > total_off) ? (now_ms - total_off) : 1;
    }
    for (int i = 0; i < NUM_SEATS; i++) {
        if (pre_age[i] >= 0) {
            int64_t total_age = pre_age[i] + delta;
            if (total_age <= PRE_IGN_EXPIRE_MS) {
                dt->pre_ign_boarded_ms[i] = (now_ms > total_age) ? (now_ms - total_age) : 1;
            }
        }
    }
    if (ign_on_out) *ign_on_out = ign_on;
    return 0;
}

static int detect_oem_2d_proc(void) {
    DIR *d = opendir("/proc");
    if (!d) return 0;
    int is_2d = 0;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (de->d_name[0] < '0' || de->d_name[0] > '9') continue;
        char cpath[128];
        snprintf(cpath, sizeof(cpath), "/proc/%s/cmdline", de->d_name);
        int fd = open(cpath, O_RDONLY);
        if (fd < 0) continue;
        char buf[512];
        ssize_t n = read(fd, buf, sizeof(buf) - 1);
        close(fd);
        if (n <= 0) continue;
        buf[n] = '\0';

        /* Check OEM /app/bin/CANService <arg1> <gen_id> where gen_id == "0" means 2D SecondeLow */
        const char *argv0 = buf;
        size_t l0 = strlen(argv0);
        if (l0 >= 10 && strcmp(argv0 + l0 - 10, "CANService") == 0 &&
            strncmp(argv0, "/run/", 5) != 0 && strncmp(argv0, "/tmp/", 5) != 0) {
            const char *p = argv0 + l0 + 1;
            const char *end = buf + n;
            int idx = 1;
            while (p < end) {
                size_t al = strlen(p);
                if (al > 0) {
                    if (idx == 2) {
                        if (strcmp(p, "0") == 0) is_2d = 1;
                        break;
                    }
                    idx++;
                }
                p += al + 1;
            }
            if (is_2d) break;
        }
    }
    closedir(d);
    return is_2d;
}

/* ============================================================================
 * Minimal Raw D-Bus Wire Protocol Client (Zero External Binary Dependencies)
 * ============================================================================ */

#define DBUS_RX_CAP 65536

typedef struct {
    int fd;
    uint32_t next_serial;
    uint8_t rx_buf[DBUS_RX_CAP];
    size_t rx_len;
} DbusConn;

typedef struct {
    uint8_t msg_type;
    uint32_t serial;
    uint32_t reply_serial;
    char interface_name[128];
    char member_name[128];
    char signature[32];
    const uint8_t *body;
    uint32_t body_len;
} DbusMsgView;

static void dbus_conn_init(DbusConn *c) {
    c->fd = -1;
    c->next_serial = 1;
    c->rx_len = 0;
}

static void dbus_conn_close(DbusConn *c) {
    if (c->fd >= 0) {
        close(c->fd);
        c->fd = -1;
    }
    c->rx_len = 0;
}

static int write_full_timeout(int fd, const uint8_t *buf, size_t len, int timeout_ms) {
    size_t off = 0;
    int64_t deadline = monotonic_ms() + timeout_ms;
    while (off < len) {
        int64_t rem = deadline - monotonic_ms();
        if (rem <= 0) return -ETIMEDOUT;
        struct pollfd pfd;
        pfd.fd = fd;
        pfd.events = POLLOUT;
        int rc = poll(&pfd, 1, (int)rem);
        if (rc < 0) {
            if (errno == EINTR) continue;
            return -errno;
        }
        if (rc == 0) return -ETIMEDOUT;
        ssize_t n = write(fd, buf + off, len - off);
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN) continue;
            return -errno;
        }
        if (n == 0) return -EPIPE;
        off += (size_t)n;
    }
    return 0;
}

static size_t pad_to(uint8_t *buf, size_t pos, size_t align) {
    size_t rem = pos % align;
    if (rem == 0) return pos;
    size_t add = align - rem;
    memset(buf + pos, 0, add);
    return pos + add;
}

static void put_u32_le(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xFFu);
    p[1] = (uint8_t)((v >> 8) & 0xFFu);
    p[2] = (uint8_t)((v >> 16) & 0xFFu);
    p[3] = (uint8_t)((v >> 24) & 0xFFu);
}

static uint32_t get_u32_le(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static size_t append_hdr_field(uint8_t *buf, size_t pos, uint8_t code, char sig, const char *str) {
    pos = pad_to(buf, pos, 8);
    buf[pos++] = code;
    buf[pos++] = 1;
    buf[pos++] = (uint8_t)sig;
    buf[pos++] = 0;
    size_t slen = strlen(str);
    if (sig == 'g') {
        buf[pos++] = (uint8_t)slen;
    } else {
        pos = pad_to(buf, pos, 4);
        put_u32_le(buf + pos, (uint32_t)slen);
        pos += 4;
    }
    memcpy(buf + pos, str, slen);
    pos += slen;
    buf[pos++] = 0;
    return pos;
}

static int dbus_send_call(DbusConn *c, const char *dest, const char *path, const char *iface,
                          const char *member, const char *sig, const uint8_t *body, size_t body_len,
                          uint32_t *serial_out) {
    if (c->fd < 0) return -ENOTCONN;
    uint8_t msg[2048];
    if (body_len > 1024) return -EMSGSIZE;

    uint32_t serial = c->next_serial++;
    if (c->next_serial == 0) c->next_serial = 1;

    msg[0] = 'l';
    msg[1] = 1; /* METHOD_CALL */
    msg[2] = 0;
    msg[3] = 1;
    put_u32_le(msg + 4, (uint32_t)body_len);
    put_u32_le(msg + 8, serial);
    put_u32_le(msg + 12, 0);

    size_t pos = 16;
    if (path && *path) pos = append_hdr_field(msg, pos, 1, 'o', path);
    if (iface && *iface) pos = append_hdr_field(msg, pos, 2, 's', iface);
    if (member && *member) pos = append_hdr_field(msg, pos, 3, 's', member);
    if (dest && *dest) pos = append_hdr_field(msg, pos, 6, 's', dest);
    if (sig && *sig) pos = append_hdr_field(msg, pos, 8, 'g', sig);

    put_u32_le(msg + 12, (uint32_t)(pos - 16));
    pos = pad_to(msg, pos, 8);
    if (body && body_len > 0) {
        memcpy(msg + pos, body, body_len);
        pos += body_len;
    }

    if (serial_out) *serial_out = serial;
    return write_full_timeout(c->fd, msg, pos, 2000);
}

/*
 * Try to parse one complete D-Bus message from c->rx_buf.
 * Note: caller MUST finish inspecting `out->body` BEFORE calling dbus_consume_msg().
 * Returns >0 (total message bytes) if complete, 0 if more bytes needed, <0 on protocol error.
 */
static ssize_t dbus_peek_msg(const DbusConn *c, DbusMsgView *out) {
    if (c->rx_len < 16) return 0;
    const uint8_t *h = c->rx_buf;
    if (h[0] != 'l' || h[3] != 1) return -EBADMSG;

    uint32_t body_len = get_u32_le(h + 4);
    uint32_t serial = get_u32_le(h + 8);
    uint32_t fields_len = get_u32_le(h + 12);
    if (body_len > 32768 || fields_len > 16384) return -EBADMSG;

    size_t padded_fields = ((size_t)fields_len + 7u) & ~7u;
    size_t total = 16u + padded_fields + (size_t)body_len;
    if (total > DBUS_RX_CAP) return -EMSGSIZE;
    if (c->rx_len < total) return 0;

    memset(out, 0, sizeof(*out));
    out->msg_type = h[1];
    out->serial = serial;
    out->body = h + 16u + padded_fields;
    out->body_len = body_len;

    const uint8_t *f = h + 16;
    size_t at = 0;
    while (at < (size_t)fields_len) {
        if (at + 4 > (size_t)fields_len) break;
        uint8_t code = f[at];
        uint8_t sig_len = f[at + 1];
        char kind = (char)f[at + 2];
        size_t val_off = at + 2u + (size_t)sig_len + 1u;
        if (val_off > (size_t)fields_len) break;

        size_t end = val_off;
        if (kind == 'u' || kind == 'i' || kind == 'b') {
            val_off = (val_off + 3u) & ~3u;
            if (val_off + 4u > (size_t)fields_len) break;
            if (code == 5) out->reply_serial = get_u32_le(f + val_off);
            end = val_off + 4u;
        } else if (kind == 's' || kind == 'o') {
            val_off = (val_off + 3u) & ~3u;
            if (val_off + 4u > (size_t)fields_len) break;
            uint32_t slen = get_u32_le(f + val_off);
            if (val_off + 4u + (size_t)slen + 1u > (size_t)fields_len) break;
            const char *str = (const char *)(f + val_off + 4u);
            if (code == 2) snprintf(out->interface_name, sizeof(out->interface_name), "%.*s", (int)slen, str);
            else if (code == 3) snprintf(out->member_name, sizeof(out->member_name), "%.*s", (int)slen, str);
            end = val_off + 4u + (size_t)slen + 1u;
        } else if (kind == 'g') {
            if (val_off + 1u > (size_t)fields_len) break;
            uint8_t glen = f[val_off];
            if (val_off + 1u + (size_t)glen + 1u > (size_t)fields_len) break;
            const char *str = (const char *)(f + val_off + 1u);
            if (code == 8) snprintf(out->signature, sizeof(out->signature), "%.*s", (int)glen, str);
            end = val_off + 1u + (size_t)glen + 1u;
        } else if (kind == 'y') {
            end = val_off + 1u;
        } else if (kind == 'n' || kind == 'q') {
            val_off = (val_off + 1u) & ~1u;
            end = val_off + 2u;
        } else if (kind == 'x' || kind == 't' || kind == 'd') {
            val_off = (val_off + 7u) & ~7u;
            end = val_off + 8u;
        } else {
            /* Unhandled header variant type; body bounds remain known, stop header scan cleanly */
            break;
        }
        at = (end + 7u) & ~7u;
    }

    return (ssize_t)total;
}

static void dbus_consume_msg(DbusConn *c, size_t nbytes) {
    if (nbytes >= c->rx_len) {
        c->rx_len = 0;
    } else {
        memmove(c->rx_buf, c->rx_buf + nbytes, c->rx_len - nbytes);
        c->rx_len -= nbytes;
    }
}

static int dbus_fill_once(DbusConn *c, int timeout_ms) {
    if (c->fd < 0) return -ENOTCONN;
    if (c->rx_len >= DBUS_RX_CAP) return -EMSGSIZE;
    if (timeout_ms >= 0) {
        struct pollfd pfd;
        pfd.fd = c->fd;
        pfd.events = POLLIN;
        int rc = poll(&pfd, 1, timeout_ms);
        if (rc < 0) return (errno == EINTR) ? 0 : -errno;
        if (rc == 0) return -ETIMEDOUT;
    }
    ssize_t n = read(c->fd, c->rx_buf + c->rx_len, DBUS_RX_CAP - c->rx_len);
    if (n < 0) {
        if (errno == EINTR || errno == EAGAIN) return 0;
        return -errno;
    }
    if (n == 0) return -EPIPE;
    c->rx_len += (size_t)n;
    return (int)n;
}

static int dbus_wait_reply(DbusConn *c, uint32_t want_serial, int timeout_ms, int32_t *i32_out) {
    int64_t deadline = monotonic_ms() + timeout_ms;
    for (int guard = 0; guard < 128; guard++) {
        DbusMsgView mv;
        ssize_t mlen = dbus_peek_msg(c, &mv);
        if (mlen < 0) return (int)mlen;
        if (mlen > 0) {
            if (mv.reply_serial == want_serial) {
                int rc = (mv.msg_type == 2) ? 0 : -EPROTO;
                if (rc == 0 && i32_out && mv.body_len >= 4) {
                    *i32_out = (int32_t)get_u32_le(mv.body);
                }
                dbus_consume_msg(c, (size_t)mlen);
                return rc;
            }
            dbus_consume_msg(c, (size_t)mlen);
            continue;
        }
        int64_t rem = deadline - monotonic_ms();
        if (rem <= 0) return -ETIMEDOUT;
        int frc = dbus_fill_once(c, (int)rem);
        if (frc < 0) return frc;
    }
    return -EPROTO;
}

static int dbus_auth_and_hello(DbusConn *c) {
    char uid_str[32];
    snprintf(uid_str, sizeof(uid_str), "%u", (unsigned)getuid());
    char auth_cmd[128];
    size_t pos = 0;
    auth_cmd[pos++] = '\0';
    pos += (size_t)snprintf(auth_cmd + pos, sizeof(auth_cmd) - pos, "AUTH EXTERNAL ");
    for (size_t i = 0; uid_str[i] && pos + 4 < sizeof(auth_cmd); i++) {
        pos += (size_t)snprintf(auth_cmd + pos, sizeof(auth_cmd) - pos, "%02x", (unsigned char)uid_str[i]);
    }
    auth_cmd[pos++] = '\r';
    auth_cmd[pos++] = '\n';

    int rc = write_full_timeout(c->fd, (const uint8_t *)auth_cmd, pos, 2000);
    if (rc != 0) return rc;

    char line[512];
    size_t lpos = 0;
    int64_t deadline = monotonic_ms() + 2000;
    while (lpos + 1 < sizeof(line)) {
        int64_t rem = deadline - monotonic_ms();
        if (rem <= 0) return -ETIMEDOUT;
        struct pollfd pfd;
        pfd.fd = c->fd;
        pfd.events = POLLIN;
        int prc = poll(&pfd, 1, (int)rem);
        if (prc < 0) {
            if (errno == EINTR) continue;
            return -errno;
        }
        if (prc == 0) return -ETIMEDOUT;
        char ch = 0;
        ssize_t n = read(c->fd, &ch, 1);
        if (n <= 0) return -EPIPE;
        line[lpos++] = ch;
        if (lpos >= 2 && line[lpos - 2] == '\r' && line[lpos - 1] == '\n') break;
    }
    line[lpos] = '\0';
    if (strncmp(line, "OK ", 3) != 0) return -EACCES;

    rc = write_full_timeout(c->fd, (const uint8_t *)"BEGIN\r\n", 7, 2000);
    if (rc != 0) return rc;

    uint32_t ser = 0;
    rc = dbus_send_call(c, "org.freedesktop.DBus", "/org/freedesktop/DBus",
                        "org.freedesktop.DBus", "Hello", NULL, NULL, 0, &ser);
    if (rc != 0) return rc;
    return dbus_wait_reply(c, ser, 2000, NULL);
}

static int connect_unix_addr(const char *path, int is_abstract) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -errno;
    int fl = fcntl(fd, F_GETFD, 0);
    if (fl >= 0) fcntl(fd, F_SETFD, fl | FD_CLOEXEC);

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    size_t plen = strlen(path);

    if (is_abstract) {
#ifdef __linux__
        if (plen + 1 > sizeof(addr.sun_path)) {
            close(fd);
            return -ENAMETOOLONG;
        }
        addr.sun_path[0] = '\0';
        memcpy(addr.sun_path + 1, path, plen);
        socklen_t alen = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1u + plen);
        if (connect(fd, (struct sockaddr *)&addr, alen) != 0) {
            int e = -errno;
            close(fd);
            return e;
        }
        return fd;
#else
        close(fd);
        return -ENOSYS;
#endif
    }

    if (plen >= sizeof(addr.sun_path)) {
        close(fd);
        return -ENAMETOOLONG;
    }
    memcpy(addr.sun_path, path, plen + 1);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        int e = -errno;
        close(fd);
        return e;
    }
    return fd;
}

static int dbus_connect_system(DbusConn *c) {
    dbus_conn_close(c);
    const char *socks[2] = { "/run/dbus/system_bus_socket", "/var/run/dbus/system_bus_socket" };
    const char *ov = getenv("IONIQAPP_SYSTEM_BUS_PATH");
    if (ov && *ov) {
        socks[0] = ov;
        socks[1] = ov;
    }
    int fd = connect_unix_addr(socks[0], 0);
    if (fd < 0 && socks[1] != socks[0]) fd = connect_unix_addr(socks[1], 0);
    if (fd < 0) return fd;

    c->fd = fd;
    int rc = dbus_auth_and_hello(c);
    if (rc != 0) {
        dbus_conn_close(c);
        return rc;
    }
    return 0;
}

static int read_first_line(const char *path, char *out, size_t cap) {
    out[0] = '\0';
    FILE *fp = fopen(path, "r");
    if (!fp) return -1;
    if (!fgets(out, (int)cap, fp)) {
        fclose(fp);
        return -1;
    }
    fclose(fp);
    size_t l = strlen(out);
    while (l > 0 && (out[l - 1] == '\r' || out[l - 1] == '\n' || out[l - 1] == ' ')) {
        out[--l] = '\0';
    }
    return l > 0 ? 0 : -1;
}

static int discover_session_bus_addr(char *out, size_t cap) {
    const char *env_a = getenv("DBUS_SESSION_BUS_ADDRESS");
    if (env_a && *env_a) {
        snprintf(out, cap, "%s", env_a);
        return 0;
    }
    char line[512];
    if (read_first_line("/tmp/session_appmgr", line, sizeof(line)) == 0) {
        snprintf(out, cap, "%s", line);
        return 0;
    }
    FILE *fp = fopen("/tmp/session_appmgr.env", "r");
    if (fp) {
        while (fgets(line, sizeof(line), fp)) {
            char *p = strstr(line, "DBUS_SESSION_BUS_ADDRESS=");
            if (p) {
                p += strlen("DBUS_SESSION_BUS_ADDRESS=");
                if (*p == '"' || *p == '\'') p++;
                size_t l = strcspn(p, "\"'\r\n");
                if (l > 0) {
                    if (l >= cap) l = cap - 1;
                    memcpy(out, p, l);
                    out[l] = '\0';
                    fclose(fp);
                    return 0;
                }
            }
        }
        fclose(fp);
    }
    return -1;
}

static int dbus_connect_session(DbusConn *c) {
    dbus_conn_close(c);
    char raw[512];
    if (discover_session_bus_addr(raw, sizeof(raw)) != 0) return -ENOENT;

    int is_abs = 0;
    const char *p = NULL;
    if ((p = strstr(raw, "unix:abstract=")) != NULL) {
        p += strlen("unix:abstract=");
        is_abs = 1;
    } else if ((p = strstr(raw, "unix:path=")) != NULL) {
        p += strlen("unix:path=");
        is_abs = 0;
    } else {
        return -EINVAL;
    }

    size_t plen = strcspn(p, ",;\r\n");
    if (plen == 0 || plen >= 256) return -EINVAL;
    char spath[256];
    memcpy(spath, p, plen);
    spath[plen] = '\0';

    int fd = connect_unix_addr(spath, is_abs);
    if (fd < 0) return fd;

    c->fd = fd;
    int rc = dbus_auth_and_hello(c);
    if (rc != 0) {
        dbus_conn_close(c);
        return rc;
    }
    return 0;
}

static int dbus_add_match(DbusConn *c, const char *rule) {
    size_t rlen = strlen(rule);
    if (rlen > 512) return -EMSGSIZE;
    uint8_t body[520];
    put_u32_le(body, (uint32_t)rlen);
    memcpy(body + 4, rule, rlen);
    body[4 + rlen] = 0;
    uint32_t ser = 0;
    int rc = dbus_send_call(c, "org.freedesktop.DBus", "/org/freedesktop/DBus",
                            "org.freedesktop.DBus", "AddMatch", "s", body, 4u + rlen + 1u, &ser);
    if (rc != 0) return rc;
    return dbus_wait_reply(c, ser, 2000, NULL);
}

static int dbus_query_session_ign(DbusConn *sess) {
    uint32_t ser = 0;
    int rc = dbus_send_call(sess, "com.lge.hyundai.avn.appmanager", "/Information",
                            "com.lge.avn.appmanager.info", "ask_ign_status", NULL, NULL, 0, &ser);
    if (rc != 0) return -1;
    int32_t val = -1;
    if (dbus_wait_reply(sess, ser, 1500, &val) != 0) return -1;
    return (val == 0 || val == 1) ? (int)val : -1;
}

#ifdef __linux__
static int micom_prime_initial(DbusConn *sys_bus) {
    uint32_t s1 = 0, s2 = 0, s3 = 0;
    int rc1 = dbus_send_call(sys_bus, "com.lge.car.micom", "/Can",
                             "com.lge.car.micom.can", "SetDATCInitialRequest", NULL, NULL, 0, &s1);
    if (rc1 == 0) (void)dbus_wait_reply(sys_bus, s1, 1200, NULL);
    int rc2 = dbus_send_call(sys_bus, "com.lge.car.micom", "/Can",
                             "com.lge.car.micom.can", "SetUSMInitialRequest", NULL, NULL, 0, &s2);
    if (rc2 == 0) (void)dbus_wait_reply(sys_bus, s2, 1200, NULL);
    int rc3 = dbus_send_call(sys_bus, "com.lge.car.micom", "/Can",
                             "com.lge.car.micom.can", "SetClusterInitialRequest", NULL, NULL, 0, &s3);
    if (rc3 == 0) (void)dbus_wait_reply(sys_bus, s3, 1200, NULL);
    return (rc1 == 0 || rc2 == 0 || rc3 == 0) ? 0 : (rc1 != 0 ? rc1 : rc2);
}
#endif

static int micom_validate_can_11(const uint8_t frame[11]) {
    if (!frame) return -EINVAL;
    /* Closed safety whitelist:
     *   - 0x04A2: SHVU seat heat/vent (d[4..5]) or TmsRemoteApp wheel-only (d[2]=0xDF) + release
     *   - 0x04CA: AppHomeScreen wheel toggle (d[6]=0x7F/0x3F)
     *   - 0x041D: AppHomeScreen Driver Only (d[4]=0xFD/0xFC/0xFF)
     *   - 0x04A1: AppVH HU_CNTL_E_01 steering-wheel heat ONLY: d[0],d[2..7] MUST be 0xFF and
     *             d[1] MUST be in { 0xDF, 0xCF, 0xF7, 0xF3, 0xFF } (never touches window bits!) */
    uint16_t id = (uint16_t)(((uint16_t)frame[0] << 8) | frame[1]);
    if (frame[2] != 8) return -EPERM;
    if (id == 0x04A2u || id == 0x04CAu || id == 0x041Du) return 0;
    if (id == 0x04A1u) {
        const uint8_t *d = frame + 3;
        if (d[0] != 0xFFu || d[2] != 0xFFu || d[3] != 0xFFu ||
            d[4] != 0xFFu || d[5] != 0xFFu || d[6] != 0xFFu || d[7] != 0xFFu) {
            return -EPERM;
        }
        if (d[1] != 0xDFu && d[1] != 0xCFu && d[1] != 0xF7u && d[1] != 0xF3u && d[1] != 0xFFu) {
            return -EPERM;
        }
        return 0;
    }
    return -EPERM;
}

static int micom_send_can_11(DbusConn *sys_bus, const uint8_t frame[11]) {
    int vrc = micom_validate_can_11(frame);
    if (vrc != 0) return vrc;
    if (!sys_bus) return -EINVAL;

    uint8_t body[15];
    put_u32_le(body, 11);
    memcpy(body + 4, frame, 11);
    uint32_t ser = 0;
    int rc = dbus_send_call(sys_bus, "com.lge.car.micom", "/Can",
                            "com.lge.car.micom.can", "SetCANMicomRecv", "ay", body, sizeof(body), &ser);
    if (rc != 0) return rc;
    return dbus_wait_reply(sys_bus, ser, 2000, NULL);
}

/* ============================================================================
 * Live SocketCAN Readback + Mock Readback
 * ============================================================================ */

static void fill_mock_snapshot(CanSnapshot *snap, DoorTracker *dt, int64_t now_ms) {
    memset(snap, 0, sizeof(*snap));
    double mock_t = 2.5;
    const char *env_t = getenv("IONIQAPP_MOCK_TEMP_C");
    if (env_t && *env_t) mock_t = strtod(env_t, NULL);
    snap->has_31c = 1;
    snap->temp_31c = mock_t;
    snap->saw_3dhigh = 1;
    snap->frames_total = 20;

    for (int i = 0; i < NUM_SEATS; i++) {
        snap->seat_seen[i] = 1;
        snap->seat_opt[i] = (i < 2) ? 6 : 2; /* Front 3-step heat+vent, Rear 3-step heat */
        snap->seat_state[i] = 2;             /* Off */
    }
    snap->wheel_seen = 1;
    snap->wheel_on = 0;

    snap->has_380 = 1;
    snap->d380[3] = 16; /* 22.0 C shown */
    snap->has_382 = 1;
    snap->has_383 = 1;
    snap->d383[4] = 1;  /* HVAC running */
    snap->has_384 = 1;
    snap->d384[3] = 3;  /* Blower step 3 */
    snap->d384[4] = 0x20; /* Driver Only = 2 (Off) */
    can_snapshot_finalize(snap);

    if (dt) {
        const char *env_d = getenv("IONIQAPP_MOCK_DOORS");
        uint8_t dmask = env_d && *env_d ? (uint8_t)strtoul(env_d, NULL, 0) : 0x10u;
        door_tracker_on_carif(dt, dmask, now_ms, 0);
    }
}

#ifdef __linux__
static int open_live_can_socket(void) {
    int s = socket(PF_CAN, SOCK_RAW, CAN_RAW);
    if (s < 0) return -errno;
    int fl = fcntl(s, F_GETFD, 0);
    if (fl >= 0) fcntl(s, F_SETFD, fl | FD_CLOEXEC);
    int rcvbuf = 262144;
    (void)setsockopt(s, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof(rcvbuf));

    struct sockaddr_can addr;
    memset(&addr, 0, sizeof(addr));
    addr.can_family = AF_CAN;
    addr.can_ifindex = 0; /* Any CAN interface (can0, can1, can2) */
    if (bind(s, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        int e = -errno;
        close(s);
        return e;
    }
    return s;
}

/*
 * Passive kernel-filtered PF_CAN socket watching:
 *   - CLU_02 (0x226 / 0x08822501) on any bus so cmd_watch() records the cluster's displayed integer C
 *     in /run/ioniqapp/autoheat.clu_temp with near-zero wakeups.
 *   - ICU_02/03/08 & CGW1 (0x411, 0x412, 0x418, 0x541) on can1 so cmd_watch() detects late passenger
 *     seat-pressure / seatbelt transitions during the first 120 s after IGN ON.
 * Mask omits CAN_EFF_FLAG so both standard 11-bit and MICOM SPI EFF-tagged frames match.
 */
static int open_clu_226_can_socket(void) {
    int s = socket(PF_CAN, SOCK_RAW, CAN_RAW);
    if (s < 0) return -errno;
    int fl = fcntl(s, F_GETFD, 0);
    if (fl >= 0) fcntl(s, F_SETFD, fl | FD_CLOEXEC);
    int nb = fcntl(s, F_GETFL, 0);
    if (nb >= 0) fcntl(s, F_SETFL, nb | O_NONBLOCK);

    static const uint32_t kWatchIds[] = {
        0x226u, 0x08822501u, 0x411u, 0x412u, 0x418u, 0x541u
    };
    struct can_filter flt[sizeof(kWatchIds) / sizeof(kWatchIds[0])];
    memset(flt, 0, sizeof(flt));
    for (size_t i = 0; i < sizeof(kWatchIds) / sizeof(kWatchIds[0]); i++) {
        flt[i].can_id = kWatchIds[i];
        flt[i].can_mask = CAN_EFF_MASK | CAN_RTR_FLAG;
    }
    if (setsockopt(s, SOL_CAN_RAW, CAN_RAW_FILTER, flt, (socklen_t)sizeof(flt)) != 0) {
        int e = -errno;
        close(s);
        return e;
    }

    struct sockaddr_can addr;
    memset(&addr, 0, sizeof(addr));
    addr.can_family = AF_CAN;
    addr.can_ifindex = 0;
    if (bind(s, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        int e = -errno;
        close(s);
        return e;
    }
    return s;
}
#endif

static int config_needs_occupancy(const AutoHeatConfig *cfg_opt) {
    if (!cfg_opt) return 0;
    for (int z = ZONE_PAS; z < NUM_SEATS; z++) {
        if (cfg_opt->seat_mode[z] == MODE_DOOR) return 1;
    }
    if (cfg_opt->vent_ign == VENT_DOOR) return 1;
    if (cfg_opt->driver_only_mode == MODE_SOLO) return 1;
    return 0;
}

static int snapshot_has_wanted_frames(const CanSnapshot *snap, const AutoHeatConfig *cfg_opt) {
    if (!(snap->has_31c || snap->has_226)) return 0;
    if (!cfg_opt) {
        return snap->seat_seen[ZONE_DRV] && snap->seat_seen[ZONE_PAS] &&
               snap->wheel_seen && snap->has_384;
    }
    for (int z = 0; z < NUM_SEATS; z++) {
        if (cfg_opt->seat_mode[z] != MODE_OFF && !snap->seat_seen[z]) return 0;
    }
    if (cfg_opt->vent_ign != VENT_OFF) {
        if (!snap->seat_seen[ZONE_DRV]) return 0;
        if ((cfg_opt->vent_ign == VENT_DOOR || cfg_opt->vent_ign == VENT_ALWAYS) &&
            !snap->seat_seen[ZONE_PAS]) {
            return 0;
        }
    }
    if (cfg_opt->wheel_mode != MODE_OFF && !snap->wheel_seen) return 0;
    if (cfg_opt->driver_only_mode != MODE_OFF && !(snap->has_383 && snap->has_384)) return 0;
    return 1;
}

/*
 * Opens and binds PF_CAN *before* calling micom_prime_initial() so MICOM's immediate reply burst
 * (DATC 0x380..0x384/0x31C, USM/SHVU 0x496/0x475/0x438/0x453/0x418, Cluster 0x226) is queued in
 * the kernel socket buffer instead of being missed during D-Bus round-trips.
 */
static int prime_and_read_can_snapshot(DbusConn *prime_bus, const AutoHeatConfig *cfg_opt,
                                       CanSnapshot *snap, int max_ms) {
    memset(snap, 0, sizeof(*snap));
#ifdef __linux__
    int s = open_live_can_socket();
    if (s < 0) return s;
    int can1_ifidx = (int)if_nametoindex("can1");

    if (prime_bus && prime_bus->fd >= 0) {
        (void)micom_prime_initial(prime_bus);
    }

    int64_t start = monotonic_ms();
    int64_t deadline = start + max_ms;
    int reprimed = 0;

    while (!g_stop_flag) {
        /* Drain all queued frames without blocking first */
        for (;;) {
            struct pollfd dfd;
            dfd.fd = s;
            dfd.events = POLLIN;
            if (poll(&dfd, 1, 0) <= 0) break;
            struct can_frame cf;
            struct sockaddr_can src_addr;
            socklen_t src_len = sizeof(src_addr);
            memset(&src_addr, 0, sizeof(src_addr));
            ssize_t n = recvfrom(s, &cf, sizeof(cf), 0, (struct sockaddr *)&src_addr, &src_len);
            if (n != (ssize_t)sizeof(cf)) break;
            if (cf.can_id & (CAN_RTR_FLAG | CAN_ERR_FLAG)) continue;
            int is_eff = (cf.can_id & CAN_EFF_FLAG) ? 1 : 0;
            int is_can1 = (can1_ifidx > 0 && src_addr.can_ifindex == can1_ifidx) ? 1 : 0;
            uint8_t dlc = cf.can_dlc <= 8 ? cf.can_dlc : 8;
            parse_can_frame_bus(cf.can_id, is_eff, is_can1, dlc, cf.data, snap);
        }

        int64_t now = monotonic_ms();
        int64_t elapsed = now - start;
        int64_t rem = deadline - now;
        if (rem <= 0) break;

        int need_sbr_wait = (config_needs_occupancy(cfg_opt) &&
                             snap->can_door_open_mask == 0 && snap->sbr_seen_mask == 0) ? 1 : 0;
        if (elapsed >= 450 && snapshot_has_wanted_frames(snap, cfg_opt) &&
            (snap->has_226 || elapsed >= 850) &&
            (!need_sbr_wait || elapsed >= 1200)) {
            break;
        }
        if (!reprimed && prime_bus && prime_bus->fd >= 0 && elapsed >= 750 &&
            (!snapshot_has_wanted_frames(snap, cfg_opt) || !snap->has_226)) {
            reprimed = 1;
            (void)micom_prime_initial(prime_bus);
            continue;
        }

        struct pollfd pfd;
        pfd.fd = s;
        pfd.events = POLLIN;
        int prc = poll(&pfd, 1, (int)(rem > 80 ? 80 : rem));
        if (prc < 0) {
            if (errno == EINTR) continue;
            break;
        }
    }
    close(s);
    can_snapshot_finalize(snap);
    int64_t fin_ms = monotonic_ms();
    if (snap->has_226) {
        clu_temp_cache_save(snap->temp_226, fin_ms);
    } else {
        clu_temp_cache_apply(snap, fin_ms);
    }
    return 0;
#else
    (void)prime_bus;
    (void)cfg_opt;
    (void)max_ms;
    return -ENOSYS;
#endif
}

/* ============================================================================
 * Core Evaluation & Execution Pass
 * ============================================================================ */

static const char *const kZoneShort[NUM_SEATS] = { "Drv", "Pas", "RL", "RR" };

/* ============================================================================
 * Staged Steering-Wheel Heater TX (#183 Kia EV6 / 3DHigh / 3DExtend)
 * ============================================================================ */

typedef struct {
    int (*send_11)(void *ctx, const uint8_t frame[11]);
    int (*read_wheel)(void *ctx, int *seen_out, int *on_out);
    void (*delay_ms)(void *ctx, int ms);
    void *ctx;
} WheelTxOps;

typedef struct {
    DbusConn *bus;
    const AutoHeatConfig *cfg;
} LiveWheelTxCtx;

static int live_wheel_send_11(void *ctx, const uint8_t frame[11]) {
    LiveWheelTxCtx *lc = (LiveWheelTxCtx *)ctx;
    return micom_send_can_11(lc->bus, frame);
}

static int live_wheel_read(void *ctx, int *seen_out, int *on_out) {
    LiveWheelTxCtx *lc = (LiveWheelTxCtx *)ctx;
    CanSnapshot rb;
    int rc = prime_and_read_can_snapshot(lc->bus, lc->cfg, &rb, 700);
    if (rc != 0) return rc;
    *seen_out = rb.wheel_seen;
    *on_out = rb.wheel_on;
    return 0;
}

static void live_wheel_delay_ms(void *ctx, int ms) {
    (void)ctx;
    sleep_ms(ms);
}

/*
 * Staged steering-wheel activation (returns 1 if readback confirmed wheel_on == 1, 0 otherwise):
 *   Stage 1 (unless skip_4ca != 0): AppHomeScreen 0x04CA toggle (7F -> 300ms -> 3F)
 *   Stage 2: AppVH HU_CNTL_E_01 0x04A1 explicit ON (d[1]=0xDF on 11-bit; on saw_29bit tries
 *            0xF7 first and falls back to 0xDF if still off), 200ms pulse -> neutral 0xFF
 *   Stage 3: TmsRemoteApp TMU_01_200ms 0x04A2 wheel-only (heating1=3, d[2]=0xDF), 300ms -> 0xFF
 */
static int wheel_staged_on(const WheelTxOps *ops, int saw_29bit, const char *reason,
                           double temp_c, int skip_4ca) {
    int seen = 0, on = 0;

    if (!skip_4ca) {
        uint8_t wp[11], wr[11];
        build_wheel_4ca_frames(wp, wr);
        int rc1 = ops->send_11(ops->ctx, wp);
        ops->delay_ms(ops->ctx, 300);
        int rc2 = ops->send_11(ops->ctx, wr);
        ops->delay_ms(ops->ctx, 150);
        if (rc1 == 0 && rc2 == 0) {
            log_msg("TX WHEEL [%s]: temp=%.1f C -> 0x04CA 7F/3F OK", reason, temp_c);
        } else {
            log_msg("WARN WHEEL [%s]: SetCANMicomRecv 0x04CA failed (%d/%d)", reason, rc1, rc2);
        }
        ops->delay_ms(ops->ctx, 400);
        if (ops->read_wheel(ops->ctx, &seen, &on) == 0 && seen && on) {
            return 1;
        }
    }

    /* Stage 2: AppVH HU_CNTL_E_01 (0x04A1) explicit ON */
    int ext_order[2];
    int n_ext = 0;
    if (saw_29bit) {
        ext_order[n_ext++] = 1; /* 3DExtend d[1]=0xF7 first */
        ext_order[n_ext++] = 0; /* 3DHigh   d[1]=0xDF fallback */
    } else {
        ext_order[n_ext++] = 0; /* 3DHigh   d[1]=0xDF */
    }
    for (int i = 0; i < n_ext && !g_stop_flag; i++) {
        uint8_t fp[11], fr[11];
        build_wheel_4a1_frames(1, ext_order[i], fp, fr);
        int rc1 = ops->send_11(ops->ctx, fp);
        ops->delay_ms(ops->ctx, 200);
        int rc2 = ops->send_11(ops->ctx, fr);
        ops->delay_ms(ops->ctx, 400);
        seen = 0; on = 0;
        int rrc = ops->read_wheel(ops->ctx, &seen, &on);
        if (rc1 == 0 && rc2 == 0) {
            log_msg("TX WHEEL_4A1 [%s]: temp=%.1f C -> 0x04A1 d1=0x%02X OK, readback wheel_on=%d",
                    reason, temp_c, (unsigned)fp[4], (rrc == 0 && seen) ? on : -1);
        } else {
            log_msg("WARN WHEEL_4A1 [%s]: SetCANMicomRecv 0x04A1 d1=0x%02X failed (%d/%d)",
                    reason, (unsigned)fp[4], rc1, rc2);
        }
        if (rrc == 0 && seen && on) {
            return 1;
        }
    }

    /* Stage 3: TmsRemoteApp TMU_01_200ms (0x04A2) heating1=3 wheel-only (d[2]=0xDF) */
    if (!g_stop_flag) {
        uint8_t fp[11], fr[11];
        build_wheel_4a2_frames(fp, fr);
        int rc1 = ops->send_11(ops->ctx, fp);
        ops->delay_ms(ops->ctx, 300);
        int rc2 = ops->send_11(ops->ctx, fr);
        ops->delay_ms(ops->ctx, 400);
        seen = 0; on = 0;
        int rrc = ops->read_wheel(ops->ctx, &seen, &on);
        if (rc1 == 0 && rc2 == 0) {
            log_msg("TX WHEEL_4A2 [%s]: temp=%.1f C -> 0x04A2 d2=0xDF OK, readback wheel_on=%d",
                    reason, temp_c, (rrc == 0 && seen) ? on : -1);
        } else {
            log_msg("WARN WHEEL_4A2 [%s]: SetCANMicomRecv 0x04A2 d2=0xDF failed (%d/%d)",
                    reason, rc1, rc2);
        }
        if (rrc == 0 && seen && on) {
            return 1;
        }
    }
    return 0;
}

/*
 * Staged steering-wheel auto-off (#167 + #183, returns 1 if confirmed OFF or TX succeeded):
 *   Stage 1: AppHomeScreen 0x04CA toggle (7F -> 300ms -> 3F)
 *   Stage 2 (if 0x418 readback is still wheel_on == 1): AppVH 0x04A1 explicit OFF
 *            (d[1]=0xCF on 11-bit; on saw_29bit tries 0xF3 then 0xCF), 200ms -> 0xFF
 */
static int wheel_staged_off(const WheelTxOps *ops, int saw_29bit) {
    uint8_t wp[11], wr[11];
    build_wheel_4ca_frames(wp, wr);
    int rc1 = ops->send_11(ops->ctx, wp);
    ops->delay_ms(ops->ctx, 300);
    int rc2 = ops->send_11(ops->ctx, wr);
    ops->delay_ms(ops->ctx, 150);
    if (rc1 == 0 && rc2 == 0) {
        log_msg("AUTO-OFF TX WHEEL: still ON (0x418) -> 0x04CA toggle Off OK");
    } else {
        log_msg("AUTO-OFF WARN WHEEL: SetCANMicomRecv 0x04CA Off failed (%d/%d)", rc1, rc2);
    }

    ops->delay_ms(ops->ctx, 400);
    int seen = 0, on = 1;
    if (ops->read_wheel(ops->ctx, &seen, &on) == 0 && seen && !on) {
        return 1;
    }

    int ext_order[2];
    int n_ext = 0;
    if (saw_29bit) {
        ext_order[n_ext++] = 1; /* 3DExtend d[1]=0xF3 first */
        ext_order[n_ext++] = 0; /* 3DHigh   d[1]=0xCF fallback */
    } else {
        ext_order[n_ext++] = 0; /* 3DHigh   d[1]=0xCF */
    }
    int any_ok = (rc1 == 0 && rc2 == 0) ? 1 : 0;
    for (int i = 0; i < n_ext && !g_stop_flag; i++) {
        uint8_t fp[11], fr[11];
        build_wheel_4a1_frames(0, ext_order[i], fp, fr);
        int a1 = ops->send_11(ops->ctx, fp);
        ops->delay_ms(ops->ctx, 200);
        int a2 = ops->send_11(ops->ctx, fr);
        ops->delay_ms(ops->ctx, 400);
        seen = 0; on = 1;
        int rrc = ops->read_wheel(ops->ctx, &seen, &on);
        if (a1 == 0 && a2 == 0) {
            any_ok = 1;
            log_msg("AUTO-OFF TX WHEEL_4A1: still ON (0x418) -> 0x04A1 d1=0x%02X OK, readback wheel_on=%d",
                    (unsigned)fp[4], (rrc == 0 && seen) ? on : -1);
        } else {
            log_msg("AUTO-OFF WARN WHEEL_4A1: SetCANMicomRecv 0x04A1 d1=0x%02X failed (%d/%d)",
                    (unsigned)fp[4], a1, a2);
        }
        if (rrc == 0 && seen && !on) {
            return 1;
        }
    }
    return any_ok;
}

static int run_autoheat_pass(DbusConn *sys_bus_opt, const AutoHeatConfig *cfg,
                             DoorTracker *dt, const char *reason, int is_manual_test,
                             int zone_done[NUM_SEATS], int *wheel_done, int *drv_only_state,
                             int front_active_out[2],
                             uint8_t heat_applied_out[NUM_SEATS], int *wheel_applied_out,
                             char *summary_out, size_t summary_cap) {
    int64_t now = monotonic_ms();
    int mock = is_mock_mode();
    if (front_active_out) {
        front_active_out[0] = 0;
        front_active_out[1] = 0;
    }
    if (heat_applied_out) {
        memset(heat_applied_out, 0, NUM_SEATS);
    }
    if (wheel_applied_out) {
        *wheel_applied_out = 0;
    }
    CanSnapshot snap;
    DbusConn local_bus;
    dbus_conn_init(&local_bus);
    DbusConn *bus = sys_bus_opt;

    if (!mock) {
        if (!bus || bus->fd < 0) {
            int brc = dbus_connect_system(&local_bus);
            if (brc != 0) {
                snprintf(summary_out, summary_cap, "err:dbus(%d)", brc);
                log_msg("ABORT [%s]: system D-Bus connect failed (%d)", reason, brc);
                write_last_event("D-Bus unavailable");
                return 1;
            }
            bus = &local_bus;
        }
        int crc = prime_and_read_can_snapshot(bus, cfg, &snap, 1600);
        if (crc != 0) {
            snprintf(summary_out, summary_cap, "err:can(%d)", crc);
            log_msg("ABORT [%s]: SocketCAN read failed (%d)", reason, crc);
            write_last_event("CAN unavailable");
            dbus_conn_close(&local_bus);
            return 1;
        }
    } else {
        fill_mock_snapshot(&snap, dt, now);
    }

    if (!mock && (detect_oem_2d_proc() || (snap.saw_2d && !snap.saw_3dhigh))) {
        snprintf(summary_out, summary_cap, "skip:2d_platform");
        log_msg("SKIP [%s]: 2D CAN platform detected (3DHigh 0x04A2/0x04CA/0x041D refused)", reason);
        write_last_event("2D platform unsupported");
        dbus_conn_close(&local_bus);
        return 0;
    }

    int heaters_cfg = config_any_heater_enabled(cfg);
    int thermal_cfg = heaters_cfg || (cfg->vent_ign != VENT_OFF);
    if (!snap.has_temp && (thermal_cfg || cfg->driver_only_mode == MODE_OFF)) {
        if (cfg->driver_only_mode == MODE_OFF || !snap.hvac_seen) {
            snprintf(summary_out, summary_cap, "skip:no_outside_temp");
            log_msg("SKIP [%s]: no valid outside temperature on 0x31C/0x226 (frames=%d)", reason, snap.frames_total);
            write_last_event("no outside temp");
            dbus_conn_close(&local_bus);
            return 0;
        }
        log_msg("WARN [%s]: no outside temp on 0x31C/0x226 (frames=%d) -> skipping heaters/vent, evaluating Driver Only",
                reason, snap.frames_total);
    }

    if (!config_any_enabled(cfg)) {
        if (snap.has_temp) {
            snprintf(summary_out, summary_cap, "%.1f C · all Off", snap.temp_c);
            log_msg("PROBE [%s]: temp=%.1f C (all zones Off)", reason, snap.temp_c);
        } else {
            snprintf(summary_out, summary_cap, "all Off");
            log_msg("PROBE [%s]: all zones Off", reason);
        }
        write_last_event(summary_out);
        dbus_conn_close(&local_bus);
        return 0;
    }

    /* A passenger got in during the drive: only what waits for that door. The driver's seat and the wheel had their turn. */
    int boarding = (strcmp(reason, "door_boarded") == 0);
    int want_wheel = (!boarding && snap.has_temp && cfg->wheel_mode == MODE_AUTO && !(*wheel_done) &&
                      snap.temp_c < (double)cfg->t_wheel) ? 1 : 0;
    int any_heat_wanted = want_wheel;
    int any_vent_wanted = 0;
    int heat_wanted_zone[NUM_SEATS] = {0, 0, 0, 0};

    uint8_t target_seat_state[NUM_SEATS] = {0, 0, 0, 0};
    int seat_sent[NUM_SEATS] = {0, 0, 0, 0};
    int wheel_sent = 0;
    int drv_only_sent = 0;
    int drv_only_want = 0;
    char actions[224] = "";
    size_t apos = 0;

    if (snap.has_temp) {
        for (int z = 0; z < NUM_SEATS; z++) {
            ZoneMode zm = cfg->seat_mode[z];
            if (zm == MODE_OFF || zone_done[z] || (boarding && zm != MODE_DOOR)) continue;

            if (zm == MODE_DOOR) {
                if (!zone_is_occupied(dt, &snap, z, now)) {
                    log_msg("ZONE %s [%s]: unoccupied (no door/SBR for this trip) -> keeping off", kZoneShort[z], reason);
                    continue;
                }
            }

            /* From here, this zone was eligible to be evaluated (auto / always / occupied) */
            int z_lvl = snap.seat_seen[z]
                      ? desired_seat_level_for_opt(snap.temp_c, cfg, z, snap.seat_opt[z])
                      : desired_seat_level_zone(snap.temp_c, cfg, z);
            if (z_lvl <= 0) {
                log_msg("ZONE %s [%s]: temp=%.1f C >= %d C threshold -> keeping off",
                        kZoneShort[z], reason, snap.temp_c, cfg->seat_t1[z]);
                if (!((z == ZONE_DRV || z == ZONE_PAS) && cfg->vent_ign != VENT_OFF)) {
                    zone_done[z] = 1;
                }
                continue;
            }
            any_heat_wanted = 1;
            heat_wanted_zone[z] = 1;
            if (!snap.seat_seen[z]) {
                log_msg("ZONE %s [%s]: SHVU frame not present on CAN -> skipped", kZoneShort[z], reason);
                zone_done[z] = 1;
                continue;
            }
            uint8_t tgt = seat_target_can_state(z_lvl, snap.seat_opt[z]);
            if (tgt == 0) {
                log_msg("ZONE %s [%s]: seat option %u has no heater -> skipped", kZoneShort[z], reason, snap.seat_opt[z]);
                zone_done[z] = 1;
                continue;
            }
            if (snap.seat_state[z] != 2) {
                log_msg("ZONE %s [%s]: already active (state=%u != 2) -> preserving existing state",
                        kZoneShort[z], reason, snap.seat_state[z]);
                if (front_active_out && (z == ZONE_DRV || z == ZONE_PAS)) {
                    front_active_out[z] = 1;
                }
                zone_done[z] = 1;
                continue;
            }

            uint8_t f_press[11], f_rel[11];
            if (build_seat_4a2_frames(z, tgt, f_press, f_rel) == 0) {
                int rc1 = 0, rc2 = 0;
                if (!mock) {
                    rc1 = micom_send_can_11(bus, f_press);
                    sleep_ms(120);
                    rc2 = micom_send_can_11(bus, f_rel);
                    sleep_ms(200);
                }
                if (rc1 == 0 && rc2 == 0) {
                    target_seat_state[z] = tgt;
                    seat_sent[z] = 1;
                    zone_done[z] = 1;
                    if (front_active_out && (z == ZONE_DRV || z == ZONE_PAS)) {
                        front_active_out[z] = 1;
                    }
                    int disp_lvl = (tgt == 6) ? 1 : ((tgt == 7) ? 2 : (seat_heat_steps(snap.seat_opt[z]) == 2 ? 2 : 3));
                    apos += (size_t)snprintf(actions + apos, sizeof(actions) - apos, "%s%s L%d",
                                             apos > 0 ? ", " : "", kZoneShort[z], disp_lvl);
                    log_msg("TX %s [%s]: temp=%.1f C (T=%d/%d/%d) opt=%u -> 0x04A2 state=%u (L%d) OK",
                            kZoneShort[z], reason, snap.temp_c,
                            cfg->seat_t1[z], cfg->seat_t2[z], cfg->seat_t3[z],
                            snap.seat_opt[z], tgt, disp_lvl);
                } else {
                    log_msg("WARN %s [%s]: SetCANMicomRecv 0x04A2 failed (%d/%d)", kZoneShort[z], reason, rc1, rc2);
                }
            }
        }

        if (cfg->vent_ign != VENT_OFF) {
            for (int z = ZONE_DRV; z <= ZONE_PAS; z++) {
                if (heat_wanted_zone[z] || zone_done[z]) continue;
                if (boarding && (z != ZONE_PAS || cfg->vent_ign != VENT_DOOR)) continue;
                /* no cooling needed, but the heating of this seat may still wait for its door */
                int heat_waits = (cfg->seat_mode[z] == MODE_DOOR && !zone_is_occupied(dt, &snap, z, now));

                if (z == ZONE_PAS) {
                    if (cfg->vent_ign == VENT_DRIVER) continue;
                    if (cfg->vent_ign == VENT_DOOR && !(is_manual_test || zone_is_occupied(dt, &snap, z, now))) {
                        log_msg("ZONE %s [%s]: unoccupied (no door/SBR for this trip) -> keeping vent off",
                                kZoneShort[z], reason);
                        continue;
                    }
                }

                if (snap.temp_c < (double)cfg->vent_t1) {
                    log_msg("ZONE %s [%s]: temp=%.1f C < %d C vent threshold -> keeping vent off",
                            kZoneShort[z], reason, snap.temp_c, cfg->vent_t1);
                    if (!heat_waits) zone_done[z] = 1;
                    continue;
                }
                any_vent_wanted = 1;
                uint8_t vst = desired_vent_can_state(snap.temp_c, cfg, snap.seat_seen[z], snap.seat_opt[z]);
                if (vst < 3 || vst > 5) {
                    log_msg("ZONE %s [%s]: seat option %u has no ventilation -> skipped",
                            kZoneShort[z], reason, snap.seat_opt[z]);
                    if (!heat_waits) zone_done[z] = 1;
                    continue;
                }
                if (snap.seat_seen[z] && snap.seat_state[z] != 2) {
                    log_msg("ZONE %s [%s]: already active (state=%u != 2) -> preserving existing state",
                            kZoneShort[z], reason, snap.seat_state[z]);
                    if (front_active_out && (z == ZONE_DRV || z == ZONE_PAS)) {
                        front_active_out[z] = 1;
                    }
                    zone_done[z] = 1;
                    continue;
                }

                uint8_t f_press[11], f_rel[11];
                if (build_seat_4a2_frames(z, vst, f_press, f_rel) == 0) {
                    int rc1 = 0, rc2 = 0;
                    if (!mock) {
                        rc1 = micom_send_can_11(bus, f_press);
                        sleep_ms(120);
                        rc2 = micom_send_can_11(bus, f_rel);
                        sleep_ms(200);
                    }
                    if (rc1 == 0 && rc2 == 0) {
                        target_seat_state[z] = vst;
                        seat_sent[z] = 1;
                        zone_done[z] = 1;
                        if (front_active_out && (z == ZONE_DRV || z == ZONE_PAS)) {
                            front_active_out[z] = 1;
                        }
                        int vsteps = snap.seat_seen[z] ? seat_vent_steps(snap.seat_opt[z]) : 3;
                        int disp_vlvl = (vst == 3) ? 1 : ((vst == 4) ? 2 : (vsteps == 2 ? 2 : 3));
                        apos += (size_t)snprintf(actions + apos, sizeof(actions) - apos, "%s%s:V%d",
                                                 apos > 0 ? ", " : "", kZoneShort[z], disp_vlvl);
                        log_msg("TX %s [%s]: temp=%.1f C (V=%d/%d/%d) opt=%u -> 0x04A2 state=%u (V%d) OK",
                                kZoneShort[z], reason, snap.temp_c,
                                cfg->vent_t1, cfg->vent_t2, cfg->vent_t3,
                                snap.seat_opt[z], vst, disp_vlvl);
                    } else {
                        log_msg("WARN %s [%s]: SetCANMicomRecv 0x04A2 vent failed (%d/%d)",
                                kZoneShort[z], reason, rc1, rc2);
                    }
                }
            }
        }

        if (cfg->wheel_mode == MODE_AUTO && !(*wheel_done) && !boarding) {
            if (!want_wheel) {
                *wheel_done = 1;
            } else if (!snap.wheel_seen) {
                log_msg("WHEEL [%s]: 0x418 not present on CAN -> skipped", reason);
                *wheel_done = 1;
            } else if (snap.wheel_on) {
                log_msg("WHEEL [%s]: already ON (0x418 d1&0x04) -> preserving", reason);
                *wheel_done = 1;
            } else {
                uint8_t w_press[11], w_rel[11];
                build_wheel_4ca_frames(w_press, w_rel);
                int rc1 = 0, rc2 = 0;
                if (!mock) {
                    rc1 = micom_send_can_11(bus, w_press);
                    sleep_ms(300);
                    rc2 = micom_send_can_11(bus, w_rel);
                    sleep_ms(150);
                }
                if (rc1 == 0 && rc2 == 0) {
                    wheel_sent = 1;
                    *wheel_done = 1;
                    apos += (size_t)snprintf(actions + apos, sizeof(actions) - apos, "%sWhl ON",
                                             apos > 0 ? ", " : "");
                    log_msg("TX WHEEL [%s]: temp=%.1f C -> 0x04CA 7F/3F OK", reason, snap.temp_c);
                } else {
                    log_msg("WARN WHEEL [%s]: SetCANMicomRecv 0x04CA failed (%d/%d)", reason, rc1, rc2);
                }
            }
        }
    }

    /*
     * Optional Solo-Driver "Driver Only" Climate (0x041D):
     *   - Solo trip (no passenger/rear occupancy via door or can1 SBR): turns Driver Only ON if HVAC is active.
     *   - Passenger/rear occupied (pre-ignition or at ANY point during the drive): turns Driver Only OFF
     *     if HVAC is active and Driver Only is currently ON, restoring full-cabin airflow automatically.
     */
    if (cfg->driver_only_mode == MODE_SOLO && drv_only_state) {
        int pas_boarded = any_passenger_occupied(dt, &snap, now);
        if (!pas_boarded && *drv_only_state == 0) {
            if (!snap.hvac_seen) {
                log_msg("DRIVER_ONLY [%s]: 0x383/0x384 DATC frame not present -> skipped", reason);
                *drv_only_state = 1;
            } else if (!snap.hvac_active) {
                log_msg("DRIVER_ONLY [%s]: HVAC is Off -> keeping climate off", reason);
                *drv_only_state = 1;
            } else if (snap.driver_only_seen && snap.driver_only_on) {
                log_msg("DRIVER_ONLY [%s]: already ON (0x384) -> preserving", reason);
                *drv_only_state = 1;
            } else {
                uint8_t dp[11], dr[11];
                build_driver_only_41d_frames(1, dp, dr);
                int rc1 = 0, rc2 = 0;
                if (!mock) {
                    rc1 = micom_send_can_11(bus, dp);
                    sleep_ms(150);
                    rc2 = micom_send_can_11(bus, dr);
                }
                if (rc1 == 0 && rc2 == 0) {
                    drv_only_sent = 1;
                    drv_only_want = 1;
                    *drv_only_state = 1;
                    apos += (size_t)snprintf(actions + apos, sizeof(actions) - apos, "%sDrvOnly ON",
                                             apos > 0 ? ", " : "");
                    log_msg("TX DRIVER_ONLY [%s]: solo driver + HVAC active -> 0x041D d4=0xFD/0xFF (ON) OK", reason);
                } else {
                    log_msg("WARN DRIVER_ONLY [%s]: SetCANMicomRecv 0x041D ON failed (%d/%d)", reason, rc1, rc2);
                }
            }
        } else if (pas_boarded && *drv_only_state != 2) {
            if (snap.hvac_seen && snap.hvac_active && snap.driver_only_seen && snap.driver_only_on) {
                uint8_t dp[11], dr[11];
                build_driver_only_41d_frames(0, dp, dr);
                int rc1 = 0, rc2 = 0;
                if (!mock) {
                    rc1 = micom_send_can_11(bus, dp);
                    sleep_ms(150);
                    rc2 = micom_send_can_11(bus, dr);
                }
                if (rc1 == 0 && rc2 == 0) {
                    drv_only_sent = 1;
                    drv_only_want = 0;
                    *drv_only_state = 2;
                    apos += (size_t)snprintf(actions + apos, sizeof(actions) - apos, "%sDrvOnly OFF",
                                             apos > 0 ? ", " : "");
                    log_msg("TX DRIVER_ONLY [%s]: passenger door boarded -> 0x041D d4=0xFC/0xFF (OFF) OK", reason);
                } else {
                    log_msg("WARN DRIVER_ONLY [%s]: SetCANMicomRecv 0x041D OFF failed (%d/%d)", reason, rc1, rc2);
                }
            } else {
                log_msg("DRIVER_ONLY [%s]: passenger door boarded -> keeping Driver Only off", reason);
                *drv_only_state = 2;
            }
        }
    }

    /* Single bounded ACK check + at most 1 retry if an ECU was still waking or busy */
    int any_sent = wheel_sent || drv_only_sent || seat_sent[0] || seat_sent[1] || seat_sent[2] || seat_sent[3];
    (void)is_manual_test;
    if (!mock && any_sent && !g_stop_flag) {
        sleep_ms(850);
        CanSnapshot ack;
        if (prime_and_read_can_snapshot(bus, cfg, &ack, 700) == 0) {
            for (int z = 0; z < NUM_SEATS; z++) {
                if (seat_sent[z] && ack.seat_seen[z] && ack.seat_state[z] == 2) {
                    uint8_t fp[11], fr[11];
                    if (build_seat_4a2_frames(z, target_seat_state[z], fp, fr) == 0) {
                        log_msg("RETRY %s [%s]: still Off on SHVU readback -> 1 bounded retry", kZoneShort[z], reason);
                        (void)micom_send_can_11(bus, fp);
                        sleep_ms(120);
                        (void)micom_send_can_11(bus, fr);
                        sleep_ms(200);
                    }
                }
            }
            if (wheel_sent && ack.wheel_seen && !ack.wheel_on) {
                LiveWheelTxCtx lctx = { bus, cfg };
                WheelTxOps wops = { live_wheel_send_11, live_wheel_read, live_wheel_delay_ms, &lctx };
                log_msg("FALLBACK WHEEL [%s]: still Off on 0x418 after 0x04CA -> trying 0x04A1 / 0x04A2", reason);
                (void)wheel_staged_on(&wops, (snap.saw_29bit || ack.saw_29bit) ? 1 : 0,
                                      reason, snap.temp_c, 1);
            }
            if (drv_only_sent && ack.driver_only_seen && ack.driver_only_on != drv_only_want) {
                uint8_t dp[11], dr[11];
                build_driver_only_41d_frames(drv_only_want, dp, dr);
                log_msg("RETRY DRIVER_ONLY [%s]: 0x384 readback != %d -> 1 bounded retry", reason, drv_only_want);
                (void)micom_send_can_11(bus, dp);
                sleep_ms(150);
                (void)micom_send_can_11(bus, dr);
            }
        }
    }

    if (heat_applied_out) {
        for (int z = 0; z < NUM_SEATS; z++) {
            if (seat_sent[z] && target_seat_state[z] >= 6) {
                heat_applied_out[z] = target_seat_state[z];
            }
        }
    }
    if (wheel_applied_out && wheel_sent) {
        *wheel_applied_out = 1;
    }

    if (apos > 0) {
        if (snap.has_temp) {
            snprintf(summary_out, summary_cap, "%.1f C: %s", snap.temp_c, actions);
        } else {
            snprintf(summary_out, summary_cap, "%s", actions);
        }
    } else if (snap.has_temp && !any_heat_wanted && !any_vent_wanted && thermal_cfg) {
        if (heaters_cfg && cfg->vent_ign != VENT_OFF) {
            snprintf(summary_out, summary_cap, "%.1f C: neutral (off)", snap.temp_c);
        } else if (cfg->vent_ign != VENT_OFF) {
            snprintf(summary_out, summary_cap, "%.1f C: cool (off)", snap.temp_c);
        } else {
            snprintf(summary_out, summary_cap, "%.1f C: warm (off)", snap.temp_c);
        }
        log_msg("SKIP [%s]: temp=%.1f C outside enabled thresholds (no seat heat/vent needed)", reason, snap.temp_c);
    } else if (snap.has_temp) {
        snprintf(summary_out, summary_cap, "%.1f C: no change", snap.temp_c);
    } else {
        snprintf(summary_out, summary_cap, "skip:no_outside_temp");
    }

    write_last_event(summary_out);
    dbus_conn_close(&local_bus);
    return 0;
}

typedef struct {
    int armed;
    int64_t start_ms;
    int64_t due_ms;
    uint8_t seat_expected[NUM_SEATS];
    int wheel_expected;
} AutoOffTracker;

static void autooff_reset(AutoOffTracker *ao) {
    if (!ao) return;
    memset(ao, 0, sizeof(*ao));
}

static void autooff_record_pass(AutoOffTracker *ao, int off_min,
                                const uint8_t seat_heat_sent[NUM_SEATS],
                                int wheel_sent, int64_t now) {
    if (!ao || off_min <= 0) return;
    int any = 0;
    if (seat_heat_sent) {
        for (int z = 0; z < NUM_SEATS; z++) {
            if (seat_heat_sent[z] >= 6 && seat_heat_sent[z] <= 8) {
                ao->seat_expected[z] = seat_heat_sent[z];
                any = 1;
            }
        }
    }
    if (wheel_sent) {
        ao->wheel_expected = 1;
        any = 1;
    }
    if (any && !ao->armed) {
        ao->armed = 1;
        ao->start_ms = now;
        ao->due_ms = now + (int64_t)off_min * 60000LL;
    }
}

static void autooff_reconfig(AutoOffTracker *ao, int off_min) {
    if (!ao || !ao->armed) return;
    if (off_min <= 0) {
        autooff_reset(ao);
        return;
    }
    ao->due_ms = ao->start_ms + (int64_t)off_min * 60000LL;
}

static void autooff_observe_snapshot(AutoOffTracker *ao, const CanSnapshot *snap) {
    if (!ao || !ao->armed || !snap) return;
    int remain = 0;
    for (int z = 0; z < NUM_SEATS; z++) {
        if (ao->seat_expected[z] != 0) {
            if (snap->seat_seen[z] && snap->seat_state[z] != ao->seat_expected[z]) {
                ao->seat_expected[z] = 0;
            } else {
                remain = 1;
            }
        }
    }
    if (ao->wheel_expected) {
        if (snap->wheel_seen && !snap->wheel_on) {
            ao->wheel_expected = 0;
        } else {
            remain = 1;
        }
    }
    if (!remain) {
        autooff_reset(ao);
    }
}

static int autooff_compute_actions(const AutoOffTracker *ao, const CanSnapshot *snap,
                                   int seat_off_out[NUM_SEATS], int *wheel_off_out) {
    int count = 0;
    for (int z = 0; z < NUM_SEATS; z++) seat_off_out[z] = 0;
    *wheel_off_out = 0;
    if (!ao || !ao->armed || !snap) return 0;
    for (int z = 0; z < NUM_SEATS; z++) {
        if (ao->seat_expected[z] != 0 && snap->seat_seen[z] &&
            snap->seat_state[z] == ao->seat_expected[z]) {
            seat_off_out[z] = 1;
            count++;
        }
    }
    if (ao->wheel_expected && snap->wheel_seen && snap->wheel_on) {
        *wheel_off_out = 1;
        count++;
    }
    return count;
}

static void run_autooff_pass(DbusConn *sys_bus_opt, const AutoHeatConfig *cfg, AutoOffTracker *ao) {
    if (!ao || !ao->armed) return;
    int mock = is_mock_mode();
    DbusConn local_bus;
    dbus_conn_init(&local_bus);
    DbusConn *bus = sys_bus_opt;
    if (!mock && (!bus || bus->fd < 0)) {
        if (dbus_connect_system(&local_bus) == 0) bus = &local_bus;
    }

    CanSnapshot snap;
    if (mock) {
        fill_mock_snapshot(&snap, NULL, monotonic_ms());
    } else if (prime_and_read_can_snapshot(bus, cfg, &snap, 1400) != 0) {
        log_msg("AUTO-OFF: CAN readback failed -> disarming without TX");
        autooff_reset(ao);
        dbus_conn_close(&local_bus);
        return;
    }

    if (!mock && (detect_oem_2d_proc() || (snap.saw_2d && !snap.saw_3dhigh))) {
        log_msg("AUTO-OFF: 2D CAN platform detected -> disarming without TX");
        autooff_reset(ao);
        dbus_conn_close(&local_bus);
        return;
    }

    autooff_observe_snapshot(ao, &snap);
    int seat_off[NUM_SEATS] = {0, 0, 0, 0};
    int wheel_off = 0;
    int n_act = autooff_compute_actions(ao, &snap, seat_off, &wheel_off);
    if (n_act == 0) {
        log_msg("AUTO-OFF (%d min): all zones already changed or turned off manually -> skipped", cfg->off_min);
        autooff_reset(ao);
        dbus_conn_close(&local_bus);
        return;
    }

    char actions[160] = "";
    size_t apos = 0;
    for (int z = 0; z < NUM_SEATS; z++) {
        if (!seat_off[z]) continue;
        uint8_t fp[11], fr[11];
        if (build_seat_4a2_frames(z, 2, fp, fr) == 0) {
            int rc1 = 0, rc2 = 0;
            if (!mock) {
                rc1 = micom_send_can_11(bus, fp);
                sleep_ms(120);
                rc2 = micom_send_can_11(bus, fr);
                sleep_ms(200);
            }
            if (rc1 == 0 && rc2 == 0) {
                apos += (size_t)snprintf(actions + apos, sizeof(actions) - apos, "%s%s Off",
                                         apos > 0 ? ", " : "", kZoneShort[z]);
                log_msg("AUTO-OFF TX %s: unchanged at state=%u -> 0x04A2 state=2 (Off) OK",
                        kZoneShort[z], ao->seat_expected[z]);
            } else {
                log_msg("AUTO-OFF WARN %s: SetCANMicomRecv 0x04A2 Off failed (%d/%d)",
                        kZoneShort[z], rc1, rc2);
            }
        }
    }
    if (wheel_off) {
        if (mock) {
            apos += (size_t)snprintf(actions + apos, sizeof(actions) - apos, "%sWhl Off",
                                     apos > 0 ? ", " : "");
            log_msg("AUTO-OFF TX WHEEL: still ON (0x418) -> 0x04CA toggle Off OK");
        } else {
            LiveWheelTxCtx lctx = { bus, cfg };
            WheelTxOps wops = { live_wheel_send_11, live_wheel_read, live_wheel_delay_ms, &lctx };
            if (wheel_staged_off(&wops, snap.saw_29bit)) {
                apos += (size_t)snprintf(actions + apos, sizeof(actions) - apos, "%sWhl Off",
                                         apos > 0 ? ", " : "");
            }
        }
    }

    if (apos > 0) {
        char ev[224];
        snprintf(ev, sizeof(ev), "auto-off (%dm): %s", cfg->off_min, actions);
        write_last_event(ev);
    }
    autooff_reset(ao);
    dbus_conn_close(&local_bus);
}

/* ============================================================================
 * Probe & Event-Driven Daemon (`watch`)
 * ============================================================================ */

static int cmd_probe(void) {
    CanSnapshot snap;
    if (is_mock_mode()) {
        fill_mock_snapshot(&snap, NULL, monotonic_ms());
    } else {
        DbusConn sys_bus;
        dbus_conn_init(&sys_bus);
        (void)dbus_connect_system(&sys_bus);
        int rc = prime_and_read_can_snapshot(&sys_bus, NULL, &snap, 1600);
        dbus_conn_close(&sys_bus);
        if (rc != 0) {
            printf("{\"ok\":false,\"error\":\"can_open_failed\",\"rc\":%d}\n", rc);
            return 1;
        }
    }
    const char *plat = (detect_oem_2d_proc() || (snap.saw_2d && !snap.saw_3dhigh))
                       ? "2d" : (snap.saw_3dhigh ? "3dhigh" : "unknown");
    printf("{\"ok\":true,\"has_temp\":%s,\"temp_c\":%.1f,\"platform\":\"%s\",\"frames\":%d,"
           "\"has_31c\":%s,\"temp_31c\":%.1f,\"has_226\":%s,\"temp_226\":%.1f,\"clu_cached\":%s,"
           "\"occupancy\":{\"can_doors\":%u,\"sbr_seen\":%u,\"sbr_occ\":%u},"
           "\"hvac\":{\"seen\":%s,\"active\":%s,\"driver_only_seen\":%s,\"driver_only\":%s,"
           "\"ac_seen\":%s,\"ac\":%s,\"auto_seen\":%s,\"auto\":%s,\"recirc_seen\":%s,\"recirc\":%s,"
           "\"blower_seen\":%s,\"blower\":%d,\"target_seen\":%s,\"target_c\":%.1f},"
           "\"wheel\":{\"seen\":%s,\"on\":%s},\"seats\":[",
           snap.has_temp ? "true" : "false", snap.temp_c, plat, snap.frames_total,
           snap.has_31c ? "true" : "false", snap.temp_31c,
           snap.has_226 ? "true" : "false", snap.has_226 ? snap.temp_226 : (snap.used_cached_226 ? snap.cached_226 : 0.0),
           snap.used_cached_226 ? "true" : "false",
           (unsigned)snap.can_door_open_mask, (unsigned)snap.sbr_seen_mask, (unsigned)snap.sbr_occ_mask,
           snap.hvac_seen ? "true" : "false", snap.hvac_active ? "true" : "false",
           snap.driver_only_seen ? "true" : "false", snap.driver_only_on ? "true" : "false",
           snap.ac_seen ? "true" : "false", snap.ac_on ? "true" : "false",
           snap.auto_seen ? "true" : "false", snap.auto_on ? "true" : "false",
           snap.recirc_seen ? "true" : "false", snap.recirc_on ? "true" : "false",
           snap.blower_seen ? "true" : "false", snap.blower_step,
           snap.target_seen ? "true" : "false", snap.target_c,
           snap.wheel_seen ? "true" : "false", snap.wheel_on ? "true" : "false");
    for (int i = 0; i < NUM_SEATS; i++) {
        printf("%s{\"zone\":\"%s\",\"seen\":%s,\"opt\":%u,\"steps\":%d,\"state\":%u}",
               i > 0 ? "," : "", kZoneShort[i], snap.seat_seen[i] ? "true" : "false",
               snap.seat_opt[i], seat_heat_steps(snap.seat_opt[i]), snap.seat_state[i]);
    }
    printf("]}\n");
    return 0;
}

static int cmd_trigger(const char *reason) {
    AutoHeatConfig cfg;
    config_load(&cfg);
    DoorTracker dt;
    door_tracker_init(&dt);
    int64_t now = monotonic_ms();
    if (!is_mock_mode()) {
        int live_ign = 0;
        if (door_tracker_load(&dt, &live_ign, now) == 0 &&
            (live_ign || dt.cur_open_mask != 0 || dt.live_boarded_mask != 0 ||
             any_passenger_occupied(&dt, NULL, now))) {
            /* Preserve live passenger/rear door boarding state tracked by watch daemon while
             * always treating the driver seat as occupied during an interactive UI Test. */
            dt.live_boarded_mask |= (1 << ZONE_DRV);
        } else {
            dt.cur_open_mask = (cfg.driver_only_mode == MODE_SOLO) ? (1u << ZONE_DRV) : 0x0Fu;
        }
    }
    int zone_done[NUM_SEATS] = {0, 0, 0, 0};
    int wheel_done = 0;
    int drv_only_state = 0;
    char summary[256] = "";
    int rc = run_autoheat_pass(NULL, &cfg, &dt, reason ? reason : "manual_test", 1,
                               zone_done, &wheel_done, &drv_only_state, NULL, NULL, NULL,
                               summary, sizeof(summary));
    printf("%s\n", summary[0] ? summary : "err");
    return rc;
}

static void write_pidfile(char *out_path, size_t cap) {
    snprintf(out_path, cap, "%s/autoheat.pgid", run_dir());
    FILE *fp = fopen(out_path, "w");
    if (fp) {
        fprintf(fp, "%d\n", (int)getpid());
        fclose(fp);
        chmod(out_path, 0644);
        smack_floor(out_path);
    }
}

static int cmd_watch(void) {
    (void)setpgid(0, 0);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_term_sig;
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);
    sa.sa_handler = on_hup_sig;
    sigaction(SIGHUP, &sa, NULL);
    signal(SIGPIPE, SIG_IGN);

    AutoHeatConfig cfg;
    config_load(&cfg);
    if (!config_any_enabled(&cfg)) {
        return 0;
    }

    char lock_path[PATH_MAX];
    snprintf(lock_path, sizeof(lock_path), "%s/autoheat.lock", run_dir());
    int lock_fd = open(lock_path, O_RDWR | O_CREAT | O_CLOEXEC, 0644);
    if (lock_fd >= 0) {
        smack_floor(lock_path);
        if (flock(lock_fd, LOCK_EX | LOCK_NB) != 0) {
            close(lock_fd);
            return 0;
        }
    }

    char pgf[PATH_MAX];
    write_pidfile(pgf, sizeof(pgf));
    log_msg("==== autoheat watcher started (pid=%d drv=%s[%d/%d/%d] pas=%s[%d/%d/%d] rl=%s[%d/%d/%d] rr=%s[%d/%d/%d] wheel=%s[%d] vent_ign=%s[%d/%d/%d] drv_only=%s off_min=%d) ====",
            (int)getpid(),
            mode_to_str(cfg.seat_mode[ZONE_DRV]), cfg.seat_t1[ZONE_DRV], cfg.seat_t2[ZONE_DRV], cfg.seat_t3[ZONE_DRV],
            mode_to_str(cfg.seat_mode[ZONE_PAS]), cfg.seat_t1[ZONE_PAS], cfg.seat_t2[ZONE_PAS], cfg.seat_t3[ZONE_PAS],
            mode_to_str(cfg.seat_mode[ZONE_RL]),  cfg.seat_t1[ZONE_RL],  cfg.seat_t2[ZONE_RL],  cfg.seat_t3[ZONE_RL],
            mode_to_str(cfg.seat_mode[ZONE_RR]),  cfg.seat_t1[ZONE_RR],  cfg.seat_t2[ZONE_RR],  cfg.seat_t3[ZONE_RR],
            mode_to_str(cfg.wheel_mode), cfg.t_wheel,
            vent_ign_to_str(cfg.vent_ign), cfg.vent_t1, cfg.vent_t2, cfg.vent_t3,
            mode_to_str(cfg.driver_only_mode), cfg.off_min);

    if (is_mock_mode()) {
        DoorTracker mdt;
        door_tracker_init(&mdt);
        int zd[NUM_SEATS] = {0, 0, 0, 0}, wd = 0, dos = 0, mfa[2] = {0, 0};
        char sum[256] = "";
        (void)run_autoheat_pass(NULL, &cfg, &mdt, "mock_boot", 0, zd, &wd, &dos, mfa, NULL, NULL, sum, sizeof(sum));
        write_ign_seats_state(0, mfa[0], mfa[1]);
        while (!g_stop_flag) {
            if (g_reload_flag) {
                g_reload_flag = 0;
                config_load(&cfg);
                if (!config_any_enabled(&cfg)) break;
            }
            sleep_ms(1000);
        }
        clear_ign_seats_state();
        unlink(pgf);
        return 0;
    }

    DbusConn sys_bus, sess_bus;
    dbus_conn_init(&sys_bus);
    dbus_conn_init(&sess_bus);
    int clu_can_fd = -1;
    int watch_can1_ifidx = 0;
#ifdef __linux__
    clu_can_fd = open_clu_226_can_socket();
    watch_can1_ifidx = (int)if_nametoindex("can1");
#else
    (void)watch_can1_ifidx;
#endif

    DoorTracker dt;
    door_tracker_init(&dt);

    int ign_on = 0;
    int loaded_ign = 0;
    if (door_tracker_load(&dt, &loaded_ign, monotonic_ms()) == 0) {
        /* Preserve any pre-ignition or mid-trip door boarding across watcher reload/restart */
        (void)loaded_ign;
    }
    int synced_initial_ign = 0;
    int64_t ign_on_ms = 0;
    uint8_t sbr_watch_occ = 0;
    int64_t eval_due_ms = 0;
    const char *eval_reason = "ign_on";
    int initial_pass_done = 0;
    int zone_done[NUM_SEATS] = {0, 0, 0, 0};
    int front_ign_active[2] = {0, 0};
    int wheel_done = 0;
    int drv_only_state = 0;
    AutoOffTracker auto_off;
    autooff_reset(&auto_off);
    int64_t last_sess_try_ms = 0;

    while (!g_stop_flag) {
        if (g_reload_flag) {
            g_reload_flag = 0;
            config_load(&cfg);
            autooff_reconfig(&auto_off, cfg.off_min);
            log_msg("reloaded autoheat.conf (drv=%s[%d/%d/%d] pas=%s[%d/%d/%d] rl=%s[%d/%d/%d] rr=%s[%d/%d/%d] wheel=%s[%d] vent_ign=%s[%d/%d/%d] drv_only=%s off_min=%d)",
                    mode_to_str(cfg.seat_mode[ZONE_DRV]), cfg.seat_t1[ZONE_DRV], cfg.seat_t2[ZONE_DRV], cfg.seat_t3[ZONE_DRV],
                    mode_to_str(cfg.seat_mode[ZONE_PAS]), cfg.seat_t1[ZONE_PAS], cfg.seat_t2[ZONE_PAS], cfg.seat_t3[ZONE_PAS],
                    mode_to_str(cfg.seat_mode[ZONE_RL]),  cfg.seat_t1[ZONE_RL],  cfg.seat_t2[ZONE_RL],  cfg.seat_t3[ZONE_RL],
                    mode_to_str(cfg.seat_mode[ZONE_RR]),  cfg.seat_t1[ZONE_RR],  cfg.seat_t2[ZONE_RR],  cfg.seat_t3[ZONE_RR],
                    mode_to_str(cfg.wheel_mode), cfg.t_wheel,
                    vent_ign_to_str(cfg.vent_ign), cfg.vent_t1, cfg.vent_t2, cfg.vent_t3,
                    mode_to_str(cfg.driver_only_mode), cfg.off_min);
            if (!config_any_enabled(&cfg)) break;
        }

        int64_t now = monotonic_ms();

        if (sys_bus.fd < 0) {
            if (dbus_connect_system(&sys_bus) == 0) {
                (void)dbus_add_match(&sys_bus, "type='signal',interface='com.lge.car.micom.tmu'");
            } else {
                sleep_ms(2000);
                continue;
            }
        }

        if (sess_bus.fd < 0 && (last_sess_try_ms == 0 || (now - last_sess_try_ms) >= 3000)) {
            last_sess_try_ms = now;
            if (dbus_connect_session(&sess_bus) == 0) {
                (void)dbus_add_match(&sess_bus,
                    "type='signal',interface='com.lge.avn.appmanager.info',member='ign_status'");
                if (!synced_initial_ign) {
                    int q = dbus_query_session_ign(&sess_bus);
                    if (q >= 0) {
                        synced_initial_ign = 1;
                        if (q == 1 && !ign_on) {
                            ign_on = 1;
                            ign_on_ms = now;
                            sbr_watch_occ = 0;
                            initial_pass_done = 0;
                            memset(zone_done, 0, sizeof(zone_done));
                            front_ign_active[0] = 0;
                            front_ign_active[1] = 0;
                            wheel_done = 0;
                            drv_only_state = 0;
                            autooff_reset(&auto_off);
                            eval_due_ms = now + IGN_SETTLE_MS;
                            eval_reason = "boot_ign_on";
                            write_ign_seats_state(1, 0, 0);
                            door_tracker_save(&dt, ign_on, now);
                            log_msg("initial ask_ign_status=1 -> scheduling auto-heat in %lld ms",
                                    (long long)IGN_SETTLE_MS);
                        }
                    }
                }
            }
        }

        now = monotonic_ms();
        if (eval_due_ms > 0 && now >= eval_due_ms) {
            eval_due_ms = 0;
            if (ign_on) {
                config_load(&cfg);
                if (!config_any_enabled(&cfg)) break;
                char sum[256] = "";
                int pass_front[2] = {0, 0};
                uint8_t pass_heat[NUM_SEATS] = {0, 0, 0, 0};
                int pass_wheel = 0;
                (void)run_autoheat_pass(&sys_bus, &cfg, &dt, eval_reason, 0,
                                        zone_done, &wheel_done, &drv_only_state, pass_front,
                                        pass_heat, &pass_wheel, sum, sizeof(sum));
                front_ign_active[0] |= pass_front[0];
                front_ign_active[1] |= pass_front[1];
                write_ign_seats_state(0, front_ign_active[0], front_ign_active[1]);
                if (cfg.off_min > 0) {
                    int was_armed = auto_off.armed;
                    autooff_record_pass(&auto_off, cfg.off_min, pass_heat, pass_wheel, monotonic_ms());
                    if (!was_armed && auto_off.armed) {
                        log_msg("AUTO-OFF armed for %d min", cfg.off_min);
                    }
                }
                initial_pass_done = 1;
            }
            continue;
        }

        if (auto_off.armed && ign_on && now >= auto_off.due_ms) {
            config_load(&cfg);
            if (cfg.off_min > 0) {
                run_autooff_pass(&sys_bus, &cfg, &auto_off);
            } else {
                autooff_reset(&auto_off);
            }
            continue;
        }

        int timeout_ms = (sess_bus.fd < 0) ? 3000 : -1;
        if (eval_due_ms > 0) {
            int64_t rem = eval_due_ms - now;
            if (rem < 0) rem = 0;
            if (timeout_ms < 0 || rem < timeout_ms) timeout_ms = (int)rem;
        }
        if (auto_off.armed && ign_on) {
            int64_t rem = auto_off.due_ms - now;
            if (rem < 0) rem = 0;
            if (timeout_ms < 0 || rem < timeout_ms) timeout_ms = (int)rem;
        }

        struct pollfd pfds[3];
        int nfds = 0;
        int sess_pidx = -1;
        int clu_pidx = -1;
        pfds[nfds].fd = sys_bus.fd;
        pfds[nfds].events = POLLIN;
        nfds++;
        if (sess_bus.fd >= 0) {
            sess_pidx = nfds;
            pfds[nfds].fd = sess_bus.fd;
            pfds[nfds].events = POLLIN;
            nfds++;
        }
        if (clu_can_fd >= 0) {
            clu_pidx = nfds;
            pfds[nfds].fd = clu_can_fd;
            pfds[nfds].events = POLLIN;
            nfds++;
        }

        int prc = poll(pfds, (nfds_t)nfds, timeout_ms);
        if (prc < 0) {
            if (errno == EINTR) continue;
            sleep_ms(500);
            continue;
        }
        if (prc == 0) continue;

        now = monotonic_ms();

#ifdef __linux__
        if (clu_pidx >= 0 && (pfds[clu_pidx].revents & (POLLIN | POLLHUP | POLLERR))) {
            for (;;) {
                struct can_frame cf;
                struct sockaddr_can src_addr;
                socklen_t src_len = sizeof(src_addr);
                memset(&src_addr, 0, sizeof(src_addr));
                ssize_t cn = recvfrom(clu_can_fd, &cf, sizeof(cf), 0,
                                      (struct sockaddr *)&src_addr, &src_len);
                if (cn != (ssize_t)sizeof(cf)) {
                    if (cn < 0 && (errno == EAGAIN || errno == EINTR)) break;
                    close(clu_can_fd);
                    clu_can_fd = -1;
                    break;
                }
                if (cf.can_id & (CAN_RTR_FLAG | CAN_ERR_FLAG)) continue;
                uint32_t cid = cf.can_id & 0x1FFFFFFFu;
                if ((cid == 0x226u || cid == 0x08822501u) && cf.can_dlc >= 4 &&
                    cf.data[3] >= 1 && cf.data[3] <= 140) {
                    clu_temp_cache_save((double)cf.data[3] - 40.0, now);
                } else if (ign_on && initial_pass_done && ign_on_ms > 0 &&
                           (now - ign_on_ms) <= 120000 &&
                           watch_can1_ifidx > 0 && src_addr.can_ifindex == watch_can1_ifidx &&
                           (cid == 0x411u || cid == 0x412u || cid == 0x418u || cid == 0x541u)) {
                    CanSnapshot sbr_tmp;
                    memset(&sbr_tmp, 0, sizeof(sbr_tmp));
                    uint8_t dlc = cf.can_dlc <= 8 ? cf.can_dlc : 8;
                    parse_can_frame_bus(cf.can_id, (cf.can_id & CAN_EFF_FLAG) ? 1 : 0, 1, dlc, cf.data, &sbr_tmp);
                    uint8_t seen_pas = (uint8_t)(sbr_tmp.sbr_seen_mask & 0x0Eu);
                    uint8_t occ_pas  = (uint8_t)(sbr_tmp.sbr_occ_mask & 0x0Eu);
                    uint8_t new_occ  = (uint8_t)(occ_pas & ~sbr_watch_occ);
                    sbr_watch_occ = (uint8_t)((sbr_watch_occ & ~seen_pas) | occ_pas);
                    if (new_occ != 0) {
                        int need_sbr_eval = 0;
                        for (int z = ZONE_PAS; z < NUM_SEATS; z++) {
                            if (new_occ & (1u << z)) {
                                dt.live_boarded_mask |= (uint8_t)(1u << z);
                                if (cfg.seat_mode[z] == MODE_DOOR && !zone_done[z]) need_sbr_eval = 1;
                                if (z == ZONE_PAS && cfg.vent_ign == VENT_DOOR && !zone_done[ZONE_PAS]) need_sbr_eval = 1;
                                if (cfg.driver_only_mode == MODE_SOLO && drv_only_state != 2) need_sbr_eval = 1;
                            }
                        }
                        door_tracker_save(&dt, ign_on, now);
                        if (need_sbr_eval && eval_due_ms == 0) {
                            eval_due_ms = now + 400;
                            eval_reason = "sbr_board";
                            log_msg("can1 SBR/buckle occupancy detected within 120s of IGN ON (mask=0x%X) -> evaluating",
                                    new_occ);
                        }
                    }
                }
            }
        }
#else
        (void)clu_pidx;
        (void)ign_on_ms;
        (void)sbr_watch_occ;
#endif

        /* Drain System D-Bus signals (0x8340 power & 0x834B per-door CAR_IF) */
        if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
            if (dbus_fill_once(&sys_bus, 0) < 0) {
                dbus_conn_close(&sys_bus);
            } else {
                for (;;) {
                    DbusMsgView mv;
                    ssize_t mlen = dbus_peek_msg(&sys_bus, &mv);
                    if (mlen < 0) { dbus_conn_close(&sys_bus); break; }
                    if (mlen == 0) break;

                    if (mv.msg_type == 4 && strcmp(mv.interface_name, "com.lge.car.micom.tmu") == 0 &&
                        strcmp(mv.signature, "ay") == 0 && mv.body_len >= 5) {
                        uint32_t alen = get_u32_le(mv.body);
                        if (alen >= 1 && 4u + alen <= mv.body_len) {
                            uint8_t b0 = mv.body[4];
                            if (strcmp(mv.member_name, "NotifyTMUPowerConditionEvent") == 0) {
                                int new_ign = (b0 >> 1) & 1;
                                synced_initial_ign = 1;
                                if (new_ign != ign_on) {
                                    ign_on = new_ign;
                                    door_tracker_on_ign_edge(&dt, ign_on, now);
                                    door_tracker_save(&dt, ign_on, now);
                                    if (ign_on) {
                                        ign_on_ms = now;
                                        sbr_watch_occ = 0;
                                        initial_pass_done = 0;
                                        memset(zone_done, 0, sizeof(zone_done));
                                        front_ign_active[0] = 0;
                                        front_ign_active[1] = 0;
                                        wheel_done = 0;
                                        drv_only_state = 0;
                                        autooff_reset(&auto_off);
                                        eval_due_ms = now + IGN_SETTLE_MS;
                                        eval_reason = "ign_on";
                                        write_ign_seats_state(1, 0, 0);
                                        log_msg("MICOM 0x8340 IGN 0 -> 1 (open=0x%X) -> scheduling auto-heat in 5s",
                                                dt.cur_open_mask);
                                    } else {
                                        ign_on_ms = 0;
                                        sbr_watch_occ = 0;
                                        eval_due_ms = 0;
                                        initial_pass_done = 0;
                                        front_ign_active[0] = 0;
                                        front_ign_active[1] = 0;
                                        autooff_reset(&auto_off);
                                        clear_ign_seats_state();
                                        log_msg("MICOM 0x8340 IGN 1 -> 0 -> disarmed & armed for next ignition");
                                    }
                                }
                            } else if (strcmp(mv.member_name, "NotifyTMUBCANCARIFEvent") == 0) {
                                int live_new = door_tracker_on_carif(&dt, b0, now, ign_on);
                                door_tracker_save(&dt, ign_on, now);
                                if (ign_on && initial_pass_done && live_new != 0) {
                                    int need_board_eval = 0;
                                    for (int z = ZONE_PAS; z < NUM_SEATS; z++) {
                                        if (live_new & (1 << z)) {
                                            if (cfg.seat_mode[z] == MODE_DOOR && !zone_done[z]) {
                                                need_board_eval = 1;
                                            }
                                            if (z == ZONE_PAS && cfg.vent_ign == VENT_DOOR && !zone_done[ZONE_PAS]) {
                                                need_board_eval = 1;
                                            }
                                            if (cfg.driver_only_mode == MODE_SOLO && drv_only_state != 2) {
                                                need_board_eval = 1;
                                            }
                                        }
                                    }
                                    if (need_board_eval && eval_due_ms == 0) {
                                        eval_due_ms = now + BOARDING_SETTLE_MS;
                                        eval_reason = "door_boarded";
                                        log_msg("mid-trip passenger door opened (mask=0x%X) -> evaluating in 1.5s",
                                                live_new);
                                    }
                                }
                            }
                        }
                    }
                    dbus_consume_msg(&sys_bus, (size_t)mlen);
                }
            }
        }

        /* Drain Session D-Bus signals (ApplicationManager ign_status) */
        if (sess_pidx >= 0 && (pfds[sess_pidx].revents & (POLLIN | POLLHUP | POLLERR))) {
            if (dbus_fill_once(&sess_bus, 0) < 0) {
                dbus_conn_close(&sess_bus);
            } else {
                for (;;) {
                    DbusMsgView mv;
                    ssize_t mlen = dbus_peek_msg(&sess_bus, &mv);
                    if (mlen < 0) { dbus_conn_close(&sess_bus); break; }
                    if (mlen == 0) break;

                    if (mv.msg_type == 4 &&
                        strcmp(mv.interface_name, "com.lge.avn.appmanager.info") == 0 &&
                        strcmp(mv.member_name, "ign_status") == 0 &&
                        mv.body_len >= 4) {
                        int32_t v = (int32_t)get_u32_le(mv.body);
                        if (v == 0 || v == 1) {
                            synced_initial_ign = 1;
                            if (v != ign_on) {
                                ign_on = (int)v;
                                door_tracker_on_ign_edge(&dt, ign_on, now);
                                door_tracker_save(&dt, ign_on, now);
                                if (ign_on) {
                                    ign_on_ms = now;
                                    sbr_watch_occ = 0;
                                    initial_pass_done = 0;
                                    memset(zone_done, 0, sizeof(zone_done));
                                    front_ign_active[0] = 0;
                                    front_ign_active[1] = 0;
                                    wheel_done = 0;
                                    drv_only_state = 0;
                                    autooff_reset(&auto_off);
                                    eval_due_ms = now + IGN_SETTLE_MS;
                                    eval_reason = "ign_status";
                                    write_ign_seats_state(1, 0, 0);
                                    log_msg("Session ign_status 0 -> 1 -> scheduling auto-heat in 5s");
                                } else {
                                    ign_on_ms = 0;
                                    sbr_watch_occ = 0;
                                    eval_due_ms = 0;
                                    initial_pass_done = 0;
                                    front_ign_active[0] = 0;
                                    front_ign_active[1] = 0;
                                    autooff_reset(&auto_off);
                                    clear_ign_seats_state();
                                    log_msg("Session ign_status 1 -> 0 -> armed for next ignition");
                                }
                            }
                        }
                    }
                    dbus_consume_msg(&sess_bus, (size_t)mlen);
                }
            }
        }
    }

    dbus_conn_close(&sys_bus);
    dbus_conn_close(&sess_bus);
    if (clu_can_fd >= 0) close(clu_can_fd);
    clear_ign_seats_state();
    unlink(pgf);
    if (lock_fd >= 0) close(lock_fd);
    log_msg("watcher stopped cleanly");
    return 0;
}

/* ============================================================================
 * Raw SocketCAN ID Inventory (`candump [secs]`, #28)
 * ============================================================================ */

#define CANDUMP_MAX_IDS 256

typedef struct {
    int ifindex;
    uint32_t raw_id;
    uint8_t dlc;
    uint32_t count;
    uint8_t first[8];
    uint8_t last[8];
    uint8_t minb[8];
    uint8_t maxb[8];
} CanIdStat;

static int can_id_needs_payload_redact(uint32_t raw_id) {
    uint32_t id = raw_id & 0x1FFFFFFFu;
    /* Redact CAN-TP navigation street-name frames (0x6E7, 0x49B) and OBD/UDS (0x7DF, 0x7E0..0x7EF) */
    if (id == 0x6E7u || id == 0x49Bu || id == 0x7DFu || (id >= 0x7E0u && id <= 0x7EFu)) {
        return 1;
    }
    return 0;
}

static void candump_record_stat(CanIdStat *tab, int max_n, int *cur_n,
                                int ifindex, uint32_t raw_id, uint8_t dlc, const uint8_t *data) {
    uint8_t clen = dlc > 8 ? 8 : dlc;
    for (int i = 0; i < *cur_n; i++) {
        if (tab[i].ifindex == ifindex && tab[i].raw_id == raw_id) {
            tab[i].count++;
            if (clen > tab[i].dlc) tab[i].dlc = clen;
            memset(tab[i].last, 0, 8);
            for (uint8_t b = 0; b < clen; b++) {
                tab[i].last[b] = data[b];
                if (data[b] < tab[i].minb[b]) tab[i].minb[b] = data[b];
                if (data[b] > tab[i].maxb[b]) tab[i].maxb[b] = data[b];
            }
            return;
        }
    }
    if (*cur_n >= max_n) return;
    CanIdStat *st = &tab[(*cur_n)++];
    memset(st, 0, sizeof(*st));
    st->ifindex = ifindex;
    st->raw_id = raw_id;
    st->dlc = clen;
    st->count = 1;
    for (uint8_t b = 0; b < clen; b++) {
        st->first[b] = data[b];
        st->last[b] = data[b];
        st->minb[b] = data[b];
        st->maxb[b] = data[b];
    }
}

#ifdef __linux__
static int cmp_can_id_stat(const void *a, const void *b) {
    const CanIdStat *sa = (const CanIdStat *)a;
    const CanIdStat *sb = (const CanIdStat *)b;
    if (sa->ifindex != sb->ifindex) return (sa->ifindex < sb->ifindex) ? -1 : 1;
    uint32_t ida = sa->raw_id & 0x1FFFFFFFu;
    uint32_t idb = sb->raw_id & 0x1FFFFFFFu;
    if (ida != idb) return (ida < idb) ? -1 : 1;
    return (sa->raw_id < sb->raw_id) ? -1 : (sa->raw_id > sb->raw_id ? 1 : 0);
}
#endif

static int cmd_candump(int secs) {
    if (secs < 1) secs = 3;
    if (secs > 30) secs = 30;
#ifdef __linux__
    int s = open_live_can_socket();
    if (s < 0) {
        printf("# Raw SocketCAN unavailable (err=%d)\n", -s);
        return 0;
    }
#ifdef CAN_RAW_FD_FRAMES
    int en_fd = 1;
    (void)setsockopt(s, SOL_CAN_RAW, CAN_RAW_FD_FRAMES, &en_fd, sizeof(en_fd));
#endif

    static CanIdStat stats[CANDUMP_MAX_IDS];
    int n_ids = 0;
    uint32_t total_frames = 0;
    int64_t deadline = monotonic_ms() + (int64_t)secs * 1000;

    for (;;) {
        int64_t now = monotonic_ms();
        if (now >= deadline) break;
        int wait_ms = (int)(deadline - now);
        if (wait_ms > 250) wait_ms = 250;

        struct pollfd pfd;
        pfd.fd = s;
        pfd.events = POLLIN;
        pfd.revents = 0;
        int pr = poll(&pfd, 1, wait_ms);
        if (pr <= 0) continue;

        for (;;) {
            uint8_t raw_buf[72];
            struct sockaddr_can raddr;
            socklen_t rlen = sizeof(raddr);
            memset(&raddr, 0, sizeof(raddr));
            ssize_t n = recvfrom(s, raw_buf, sizeof(raw_buf), MSG_DONTWAIT,
                                 (struct sockaddr *)&raddr, &rlen);
            if (n < (ssize_t)sizeof(struct can_frame)) break;

            uint32_t cid = 0;
            memcpy(&cid, raw_buf, sizeof(cid));
            if (cid & (CAN_RTR_FLAG | CAN_ERR_FLAG)) continue;
            uint8_t dlc = raw_buf[4];
            if (dlc > 8) dlc = 8;
            total_frames++;
            candump_record_stat(stats, CANDUMP_MAX_IDS, &n_ids,
                                raddr.can_ifindex, cid, dlc, raw_buf + 8);
        }
    }
    close(s);

    if (n_ids > 1) {
        qsort(stats, (size_t)n_ids, sizeof(stats[0]), cmp_can_id_stat);
    }

    printf("# Raw SocketCAN inventory (%ds, %u frames, %d unique IDs)\n",
           secs, total_frames, n_ids);
    for (int i = 0; i < n_ids; i++) {
        const CanIdStat *st = &stats[i];
        char ifname[IF_NAMESIZE];
        memset(ifname, 0, sizeof(ifname));
        if (!if_indextoname((unsigned int)st->ifindex, ifname)) {
            snprintf(ifname, sizeof(ifname), "if%d", st->ifindex);
        }
        uint32_t clean_id = st->raw_id & 0x1FFFFFFFu;
        const char *flag = (st->raw_id & CAN_EFF_FLAG) ? "EFF" : "SFF";
        if (can_id_needs_payload_redact(st->raw_id)) {
            printf("%-5s 0x%08X %s dlc=%u n=%-5u <CANTP/UDS-REDACTED>\n",
                   ifname, clean_id, flag, (unsigned)st->dlc, st->count);
            continue;
        }
        printf("%-5s 0x%08X %s dlc=%u n=%-5u first=[",
               ifname, clean_id, flag, (unsigned)st->dlc, st->count);
        for (uint8_t b = 0; b < st->dlc; b++) {
            printf("%s%02x", b ? " " : "", st->first[b]);
        }
        printf("] last=[");
        for (uint8_t b = 0; b < st->dlc; b++) {
            printf("%s%02x", b ? " " : "", st->last[b]);
        }
        printf("] range=[");
        for (uint8_t b = 0; b < st->dlc; b++) {
            if (st->minb[b] == st->maxb[b]) {
                printf("%s%02x", b ? " " : "", st->minb[b]);
            } else {
                printf("%s%02x..%02x", b ? " " : "", st->minb[b], st->maxb[b]);
            }
        }
        printf("]\n");
    }
    return 0;
#else
    printf("# Raw SocketCAN not available on non-Linux host (%ds)\n", secs);
    return 0;
#endif
}

/* ============================================================================
 * Recording of can1 while a CAN log runs (`canrec <max_bytes>`)
 *
 * ioniq-canlog.sh reads the head unit's trace, which holds can0 only. can1 has hundreds of frames a
 * second, so a frame is written only when its data differs from the last one written for that ID, and
 * at most twice a second per ID. Lines look like those of the trace: "HH:MM:SS.mmm  RX   0x2B0  .."
 * ============================================================================ */

#define CANREC_MAX_IDS 256
#define CANREC_GAP_MS  500

typedef struct {
    uint32_t raw_id;
    uint8_t dlc;
    uint8_t data[8];
    int64_t at_ms;
} CanRecId;

/* 1 = write this frame. A full table drops new IDs, never known ones. */
static int canrec_wanted(CanRecId *tab, int max_n, int *cur_n, uint32_t raw_id, uint8_t dlc,
                         const uint8_t *data, int64_t now_ms) {
    if (can_id_needs_payload_redact(raw_id)) return 0;
    if (dlc > 8) dlc = 8;
    CanRecId *e = NULL;
    for (int i = 0; i < *cur_n && !e; i++) {
        if (tab[i].raw_id == raw_id) e = &tab[i];
    }
    if (!e) {
        if (*cur_n >= max_n) return 0;
        e = &tab[(*cur_n)++];
        e->raw_id = raw_id;
    } else if ((e->dlc == dlc && memcmp(e->data, data, dlc) == 0) || now_ms - e->at_ms < CANREC_GAP_MS) {
        return 0;
    }
    e->dlc = dlc;
    memcpy(e->data, data, dlc);
    e->at_ms = now_ms;
    return 1;
}

static int cmd_canrec(long max_bytes) {
#ifdef __linux__
    prctl(PR_SET_PDEATHSIG, SIGTERM); /* never outlive the logger */
    unsigned int ifidx = if_nametoindex("can1");
    if (!ifidx) {
        printf("# can1 not found\n");
        return 1;
    }
    int s = socket(PF_CAN, SOCK_RAW | SOCK_CLOEXEC, CAN_RAW);
    struct sockaddr_can addr;
    memset(&addr, 0, sizeof(addr));
    addr.can_family = AF_CAN;
    addr.can_ifindex = (int)ifidx;
    if (s < 0 || bind(s, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        printf("# can1 cannot be read (err=%d)\n", errno);
        if (s >= 0) close(s);
        return 1;
    }
    int rcvbuf = 262144;
    (void)setsockopt(s, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof(rcvbuf));
    signal(SIGTERM, on_term_sig);
    signal(SIGINT, on_term_sig);

    static CanRecId tab[CANREC_MAX_IDS];
    int n_ids = 0;
    long written = 0;
    while (!g_stop_flag && written < max_bytes) {
        struct pollfd pfd = {.fd = s, .events = POLLIN};
        if (poll(&pfd, 1, 1000) <= 0) continue;
        struct can_frame f;
        while (recv(s, &f, sizeof(f), MSG_DONTWAIT) == (ssize_t)sizeof(f)) {
            if (f.can_id & (CAN_RTR_FLAG | CAN_ERR_FLAG)) continue;
            if (!canrec_wanted(tab, CANREC_MAX_IDS, &n_ids, f.can_id, f.can_dlc, f.data, monotonic_ms())) continue;
            struct timespec ts;
            struct tm tmv;
            clock_gettime(CLOCK_REALTIME, &ts);
            localtime_r(&ts.tv_sec, &tmv);
            int n = printf("%02d:%02d:%02d.%03ld  RX   0x%x  ", tmv.tm_hour, tmv.tm_min, tmv.tm_sec,
                           ts.tv_nsec / 1000000L, f.can_id & CAN_EFF_MASK);
            if (n > 0) written += n;
            for (int b = 0; b < f.can_dlc && b < 8; b++) {
                n = printf("%s%02x", b ? " " : "", f.data[b]);
                if (n > 0) written += n;
            }
            putchar('\n');
            written++;
        }
        if (fflush(stdout) != 0) break; /* storage full */
        usleep(40000);                  /* one wake-up for many frames */
    }
    if (written >= max_bytes) printf("# size cap reached - can1 stopped\n");
    fflush(stdout);
    close(s);
    return 0;
#else
    (void)max_bytes;
    printf("# can1 not found\n");
    return 1;
#endif
}

/* ============================================================================
 * Passive E-GMP DC / HPC Fast-Charging Snapshot on can1 (`evchg [ms]`)
 * ============================================================================
 * Decodes TmsRemoteApp-verified 29-bit CAN-FD & 11-bit E-GMP BMS/VCMS/CCM
 * frames passively (zero TX) for Split-Screen EV Dashboard (#62):
 *   0x0C030A01 / 0x30B (VCMS_02_1): VCMS_PDStatus=(d[3]>>2)&3, VCMS_ChgFinished=(d[3]>>4)&3,
 *                                   VCMS_EvseRdyStat=(d[7]>>4)&3
 *   0x0C030A04 / 0x30E (VCMS_02_4): VCMS_EvsePwrDis  = ((d[7]&1)<<8)|d[6] (1 kW)
 *   0x0CC33A01 / 0x33B (CCM_01_1):  evmaxv = u16le(d[3..4])*0.1 V, emaxa = u16le(d[5..6])*0.1 A
 *   0x0CC33A02 / 0x33C (CCM_01_2):  ev = u16le(d[0..1])*0.1 V, ea = u16le(d[2..3])*0.1 A
 *   0x0CC33A03 / 0x33D (CCM_01_3):  CCM_EvseMainsPwr = (d[6]<<1)|(d[5]>>7) (1 kW),
 *                                   evse_pwr_x100    = u16le(d[3..4])*0.01 kW (live EVSE limit)
 *   0x0C030A02 / 0x30C (VCMS_02_2): VCMS_ChgPwrDerating = d[0]&3, emv = u16le(d[6..7])*0.1 V
 *   0x0C832003 / 0x323 (BMS):       bmsv = u16le(d[0..1])*0.1 V, bmsa = u16le(d[2..3])*0.1 A
 *   0x08C23502 / 0x237 (BMS_01_2):  pv = u16le(d[5..6])*0.1 V, soc = d[2]*0.5%
 *   0x0EC3BA01 / 0x3BB (BMS):       pa = s16le(d[4..5])*0.1 A (negative = charging)
 *   0x09425A02 / 0x25C (BMS_04_2):  EV_FstChrgSta = (d[0]>>4)&3
 *   0x07C1F502 / 0x1F7 (BMS_08_2):  VCRM_QckChrgRmnTimeVal = u16le(d[0..1]) (min)
 *   0x0CC33004 / 0x334 (BMS_05_4):  CHRG_QcChgTargetSOCSync = d[0]*0.5%
 */
typedef struct {
    int has_plug;   int plug;
    int has_evrdy;  int evrdy;
    int has_ckw;    int ckw;
    int has_ev;     int ev_x10;
    int has_ea;     int ea_x10;
    int has_emax;   int emax_x100;
    int has_emaxa;  int emaxa_x10;
    int has_evmaxv; int evmaxv_x10;
    int has_emains; int emains_kw;
    int has_emv;    int emv_x10;
    int has_cdrt;   int cdrt;
    int has_bmsv;   int bmsv_x10;
    int has_bmsa;   int bmsa_x10;
    int has_pv;     int pv_x10;
    int has_pa;     int pa_x10;
    int has_soc;    int soc_x2;
    int has_dc;     int dc;
    int has_qmin;   int qmin;
    int has_tsoc;   int tsoc_x2;
} EvChgSnap;

/* Single source of truth shared between evchg_parse_frame(), cmd_evchg() CAN_RAW_FILTER, and --selftest */
static const uint32_t kEvchgIds[] = {
    0x0C030A01u, 0x30Bu, /* VCMS_02_100MS_1: plug / evrdy / finished */
    0x0C030A04u, 0x30Eu, /* VCMS_04: EVSE power display */
    0x0CC33A01u, 0x33Bu, /* CCM_01_1: EVSE max V / max A */
    0x0CC33A02u, 0x33Cu, /* CCM_01_2: EVSE live V / A */
    0x0CC33A03u, 0x33Du, /* CCM_01_3: EVSE max kW / mains */
    0x0C030A02u, 0x30Cu, /* VCMS_02_2: charger derating / max V */
    0x0C832003u, 0x323u, /* BMS demand V / A */
    0x08C23502u, 0x237u, /* BMS pack V / SoC */
    0x0EC3BA01u, 0x3BBu, /* BMS pack A */
    0x09425A02u, 0x25Cu, /* DC charging state */
    0x07C1F502u, 0x1F7u, /* Quick-charge remaining min */
    0x0CC33004u, 0x334u  /* Target SoC */
};

static int evchg_id_in_filter(uint32_t raw_id) {
    if (raw_id & 0x60000000u) return 0;
    uint32_t id = raw_id & 0x1FFFFFFFu;
    for (size_t i = 0; i < sizeof(kEvchgIds) / sizeof(kEvchgIds[0]); i++) {
        if (id == kEvchgIds[i]) return 1;
    }
    return 0;
}

static void evchg_parse_frame(uint32_t raw_id, uint8_t dlc, const uint8_t *d, EvChgSnap *s) {
    if ((raw_id & 0x60000000u) || dlc < 8) return;
    uint32_t id = raw_id & 0x1FFFFFFFu;
    if (id == 0x0C030A01u || id == 0x30Bu) {
        int pd = (int)((d[3] >> 2) & 0x03u);
        int fin = (int)((d[3] >> 4) & 0x03u);
        int rdy = (int)((d[7] >> 4) & 0x03u);
        s->has_plug = 1;
        s->plug = (pd > 0 || rdy == 1) ? 1 : 0;
        s->has_evrdy = 1;
        s->evrdy = (rdy == 1 && fin == 0) ? 1 : 0;
    } else if (id == 0x0C030A04u || id == 0x30Eu) {
        int kw = ((int)(d[7] & 0x01u) << 8) | (int)d[6];
        if (kw <= 450) { s->has_ckw = 1; s->ckw = kw; }
    } else if (id == 0x0CC33A01u || id == 0x33Bu) {
        int mv = (int)d[3] | ((int)d[4] << 8);
        int ma = (int)d[5] | ((int)d[6] << 8);
        if (mv >= 1500 && mv <= 10500) { s->has_evmaxv = 1; s->evmaxv_x10 = mv; }
        if (ma > 0 && ma <= 6000)      { s->has_emaxa = 1; s->emaxa_x10 = ma; }
    } else if (id == 0x0CC33A02u || id == 0x33Cu) {
        int v = (int)d[0] | ((int)d[1] << 8);
        int a = (int)d[2] | ((int)d[3] << 8);
        if (v <= 10500) { s->has_ev = 1; s->ev_x10 = v; }
        if (a <= 6000)  { s->has_ea = 1; s->ea_x10 = a; }
    } else if (id == 0x0CC33A03u || id == 0x33Du) {
        int mains = ((int)d[6] << 1) | ((int)d[5] >> 7);
        int p100 = (int)d[3] | ((int)d[4] << 8);
        if (mains <= 450) { s->has_emains = 1; s->emains_kw = mains; }
        if (p100 > 0 && p100 <= 45000) {
            s->has_emax = 1;
            s->emax_x100 = p100;
        }
    } else if (id == 0x0C030A02u || id == 0x30Cu) {
        int emv = (int)d[6] | ((int)d[7] << 8);
        s->has_cdrt = 1;
        s->cdrt = (int)(d[0] & 0x03u);
        if (emv >= 1500 && emv <= 10500) { s->has_emv = 1; s->emv_x10 = emv; }
    } else if (id == 0x0C832003u || id == 0x323u) {
        int bv = (int)d[0] | ((int)d[1] << 8);
        int ba = (int)d[2] | ((int)d[3] << 8);
        if (bv >= 2000 && bv <= 10500) { s->has_bmsv = 1; s->bmsv_x10 = bv; }
        if (ba <= 6000)                { s->has_bmsa = 1; s->bmsa_x10 = ba; }
    } else if (id == 0x08C23502u || id == 0x237u) {
        int pv = (int)d[5] | ((int)d[6] << 8);
        if (pv >= 2000 && pv <= 9500) { s->has_pv = 1; s->pv_x10 = pv; }
        if (d[2] > 0 && d[2] <= 200)  { s->has_soc = 1; s->soc_x2 = (int)d[2]; }
    } else if (id == 0x0EC3BA01u || id == 0x3BBu) {
        int16_t pa = (int16_t)((uint16_t)d[4] | ((uint16_t)d[5] << 8));
        if (pa > -6000 && pa < 6000) { s->has_pa = 1; s->pa_x10 = (int)pa; }
    } else if (id == 0x09425A02u || id == 0x25Cu) {
        s->has_dc = 1;
        s->dc = (((d[0] >> 4) & 0x03u) == 1u) ? 1 : 0;
    } else if (id == 0x07C1F502u || id == 0x1F7u) {
        int qm = (int)d[0] | ((int)d[1] << 8);
        if (qm > 0 && qm < 6000) { s->has_qmin = 1; s->qmin = qm; }
    } else if (id == 0x0CC33004u || id == 0x334u) {
        if (d[0] > 0 && d[0] <= 200) { s->has_tsoc = 1; s->tsoc_x2 = (int)d[0]; }
    }
}

static void evchg_format(const EvChgSnap *s, char *out, size_t cap) {
    size_t pos = 0;
    out[0] = '\0';
#define EVCHG_APPEND(...) do { \
        if (pos < cap) { \
            int _w = snprintf(out + pos, cap - pos, __VA_ARGS__); \
            if (_w > 0) pos += ((size_t)_w < cap - pos) ? (size_t)_w : (cap - pos - 1); \
        } \
    } while (0)
    if (s->has_plug) EVCHG_APPEND("%splug=%d", pos ? " " : "", s->plug);
    if (s->has_evrdy) EVCHG_APPEND("%sevrdy=%d", pos ? " " : "", s->evrdy);
    if (s->has_ckw) EVCHG_APPEND("%sckw=%d", pos ? " " : "", s->ckw);
    if (s->has_ev && s->ev_x10 > 0) EVCHG_APPEND("%sev=%.1f", pos ? " " : "", s->ev_x10 / 10.0);
    if (s->has_ea && s->ea_x10 > 0) EVCHG_APPEND("%sea=%.1f", pos ? " " : "", s->ea_x10 / 10.0);
    if (s->has_emax) EVCHG_APPEND("%semax=%.1f", pos ? " " : "", s->emax_x100 / 100.0);
    else if (s->has_emains && s->emains_kw > 0) EVCHG_APPEND("%semax=%d", pos ? " " : "", s->emains_kw);
    if (s->has_emaxa && s->emaxa_x10 > 0) EVCHG_APPEND("%semaxa=%.1f", pos ? " " : "", s->emaxa_x10 / 10.0);
    if (s->has_emv) EVCHG_APPEND("%semv=%.0f", pos ? " " : "", s->emv_x10 / 10.0);
    else if (s->has_evmaxv) EVCHG_APPEND("%semv=%.0f", pos ? " " : "", s->evmaxv_x10 / 10.0);
    if (s->has_cdrt) EVCHG_APPEND("%scdrt=%d", pos ? " " : "", s->cdrt);
    if (s->has_bmsv && s->bmsv_x10 > 0) EVCHG_APPEND("%sbmsv=%.1f", pos ? " " : "", s->bmsv_x10 / 10.0);
    if (s->has_bmsa && s->bmsa_x10 > 0) EVCHG_APPEND("%sbmsa=%.1f", pos ? " " : "", s->bmsa_x10 / 10.0);
    if (s->has_pv) EVCHG_APPEND("%spv=%.1f", pos ? " " : "", s->pv_x10 / 10.0);
    if (s->has_pa) EVCHG_APPEND("%spa=%.1f", pos ? " " : "", s->pa_x10 / 10.0);
    if (s->has_pv && s->has_pa && s->pa_x10 < 0) {
        double pkw = (s->pv_x10 / 10.0) * (-s->pa_x10 / 10.0) / 1000.0;
        EVCHG_APPEND("%spnet=%.1f", pos ? " " : "", pkw);
    }
    if (s->has_qmin) EVCHG_APPEND("%sqmin=%d", pos ? " " : "", s->qmin);
    if (s->has_tsoc) EVCHG_APPEND("%stsoc_c=%d", pos ? " " : "", s->tsoc_x2 / 2);
    if (s->has_dc) {
        int dc_active = 0;
        if (s->dc) {
            if (s->has_evrdy) {
                dc_active = (s->evrdy || (s->has_ckw && s->ckw > 0) || (s->has_ea && s->ea_x10 >= 5)) ? 1 : 0;
            } else if (s->has_plug) {
                dc_active = (s->plug && ((s->has_ckw && s->ckw > 0) || (s->has_ea && s->ea_x10 >= 5))) ? 1 : 0;
            } else {
                dc_active = 1;
            }
        }
        EVCHG_APPEND("%sdc1=%d", pos ? " " : "", dc_active);
    }
#undef EVCHG_APPEND
}

static int cmd_evchg(int window_ms) {
#ifdef __linux__
    if (window_ms < 100) window_ms = 100;
    if (window_ms > 2000) window_ms = 2000;
    unsigned int ifidx = if_nametoindex("can1");
    if (!ifidx) return 1;
    int s = socket(PF_CAN, SOCK_RAW | SOCK_CLOEXEC, CAN_RAW);
    if (s < 0) return 1;
    struct can_filter flt[sizeof(kEvchgIds) / sizeof(kEvchgIds[0])];
    for (size_t i = 0; i < sizeof(kEvchgIds) / sizeof(kEvchgIds[0]); i++) {
        flt[i].can_id = kEvchgIds[i];
        flt[i].can_mask = CAN_EFF_MASK;
    }
    (void)setsockopt(s, SOL_CAN_RAW, CAN_RAW_FILTER, flt, (socklen_t)sizeof(flt));
    struct sockaddr_can addr;
    memset(&addr, 0, sizeof(addr));
    addr.can_family = AF_CAN;
    addr.can_ifindex = (int)ifidx;
    if (bind(s, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(s);
        return 1;
    }
    EvChgSnap snap;
    memset(&snap, 0, sizeof(snap));
    int64_t end_ms = monotonic_ms() + (int64_t)window_ms;
    for (;;) {
        int64_t rem = end_ms - monotonic_ms();
        if (rem <= 0) break;
        struct pollfd pfd = {.fd = s, .events = POLLIN};
        if (poll(&pfd, 1, (int)rem) <= 0) break;
        struct can_frame f;
        while (recv(s, &f, sizeof(f), MSG_DONTWAIT) == (ssize_t)sizeof(f)) {
            evchg_parse_frame(f.can_id, f.can_dlc, f.data, &snap);
        }
    }
    close(s);
    char line[256];
    evchg_format(&snap, line, sizeof(line));
    if (line[0]) printf("%s\n", line);
    return 0;
#else
    (void)window_ms;
    return 1;
#endif
}

/* ============================================================================
 * Built-In Deterministic Self-Test (`--selftest`)
 * ============================================================================ */

#define CHECK(cond, msg) do { \
    if (!(cond)) { \
        fprintf(stderr, "SELFTEST FAIL (%s:%d): %s\n", __FILE__, __LINE__, msg); \
        return 1; \
    } \
} while (0)

typedef struct {
    int wheel_on;
    int accept_4ca;
    uint8_t accept_4a1_on_d1;   /* 0 = ignore 0x04A1 ON, else match d[1] (0xDF or 0xF7) */
    uint8_t accept_4a1_off_d1;  /* 0 = ignore 0x04A1 OFF, else match d[1] (0xCF or 0xF3) */
    int accept_4a2;
    int tx_count;
    uint8_t tx_frames[16][11];
} WheelSimCtx;

static int sim_wheel_send_11(void *ctx, const uint8_t frame[11]) {
    WheelSimCtx *sc = (WheelSimCtx *)ctx;
    int vrc = micom_validate_can_11(frame);
    if (vrc != 0) return vrc;
    if (sc->tx_count < 16) {
        memcpy(sc->tx_frames[sc->tx_count], frame, 11);
    }
    sc->tx_count++;
    uint16_t id = (uint16_t)(((uint16_t)frame[0] << 8) | frame[1]);
    if (id == 0x04CAu && frame[3 + 6] == 0x7Fu && sc->accept_4ca) {
        sc->wheel_on = sc->wheel_on ? 0 : 1;
    } else if (id == 0x04A1u) {
        if (sc->accept_4a1_on_d1 != 0 && frame[3 + 1] == sc->accept_4a1_on_d1) {
            sc->wheel_on = 1;
        } else if (sc->accept_4a1_off_d1 != 0 && frame[3 + 1] == sc->accept_4a1_off_d1) {
            sc->wheel_on = 0;
        }
    } else if (id == 0x04A2u && frame[3 + 2] == 0xDFu && sc->accept_4a2) {
        sc->wheel_on = 1;
    }
    return 0;
}

static int sim_wheel_read(void *ctx, int *seen_out, int *on_out) {
    WheelSimCtx *sc = (WheelSimCtx *)ctx;
    *seen_out = 1;
    *on_out = sc->wheel_on;
    return 0;
}

static void sim_wheel_delay(void *ctx, int ms) {
    (void)ctx;
    (void)ms;
}

static int run_selftest(void) {
    /* 1. Config parsing & monotonic threshold clamping (t_lvl3 <= t_lvl2 <= t_lvl1) */
    AutoHeatConfig cfg;
    config_parse_text(&cfg, "drv=auto\nwheel=auto\npas=door\nrl=always\nrr=off\ndriver_only=solo\nt_lvl1=8\nt_lvl2=12\nt_lvl3=15\nt_wheel=9\n");
    CHECK(cfg.seat_mode[ZONE_DRV] == MODE_AUTO, "drv=auto");
    CHECK(cfg.wheel_mode == MODE_AUTO, "wheel=auto");
    CHECK(cfg.seat_mode[ZONE_PAS] == MODE_DOOR, "pas=door");
    CHECK(cfg.seat_mode[ZONE_RL] == MODE_ALWAYS, "rl=always");
    CHECK(cfg.seat_mode[ZONE_RR] == MODE_OFF, "rr=off");
    CHECK(cfg.driver_only_mode == MODE_SOLO, "driver_only=solo");
    CHECK(cfg.t_lvl1 == 8 && cfg.t_lvl2 == 8 && cfg.t_lvl3 == 8, "threshold ordering clamp");
    CHECK(cfg.t_wheel == 9, "t_wheel=9");

    config_parse_text(&cfg, "driver_only=solo\n");
    CHECK(config_any_enabled(&cfg) == 1 && config_any_heater_enabled(&cfg) == 0, "driver_only standalone enable");

    /* Warm seat-ventilation config, non-overlapping vent_t1 >= max(drv_t1, pas_t1) + 2 clamping, & desired_vent_can_state */
    config_parse_text(&cfg, "vent_ign=auto\n");
    CHECK(cfg.vent_ign == VENT_DOOR, "vent_ign=auto alias for door");
    CHECK(cfg.vent_t1 == 22 && cfg.vent_t2 == 26 && cfg.vent_t3 == 30, "vent_t1..3 defaults 22/26/30");
    CHECK(config_any_enabled(&cfg) == 1 && config_any_heater_enabled(&cfg) == 0, "vent_ign standalone enable");

    config_parse_text(&cfg, "vent_ign=driver\ndrv_t1=25\npas_t1=12\nvent_t1=22\nvent_t2=26\nvent_t3=30\n");
    CHECK(cfg.vent_ign == VENT_DRIVER, "vent_ign=driver");
    CHECK(cfg.vent_t1 == 27 && cfg.vent_t2 == 27 && cfg.vent_t3 == 30, "vent_t1 clamped >= drv_t1(25)+2=27 and vent_t2>=vent_t1");

    config_parse_text(&cfg, "vent_ign=always\ndrv_t1=10\npas_t1=24\nvent_t1=20\nvent_t2=22\nvent_t3=25\n");
    CHECK(cfg.vent_ign == VENT_ALWAYS, "vent_ign=always");
    CHECK(cfg.vent_t1 == 26 && cfg.vent_t2 == 26 && cfg.vent_t3 == 26, "vent_t1..3 clamped >= pas_t1(24)+2=26");

    config_parse_text(&cfg, "vent_ign=door\nvent_t1=22\nvent_t2=26\nvent_t3=30\n");
    CHECK(desired_vent_can_state(21.5, &cfg, 1, 6) == 0, "21.5 C < vent_t1 -> 0");
    CHECK(desired_vent_can_state(22.0, &cfg, 1, 6) == 3, "22.0 C -> Vent Low (3)");
    CHECK(desired_vent_can_state(26.0, &cfg, 1, 6) == 4, "26.0 C -> Vent Med (4)");
    CHECK(desired_vent_can_state(30.0, &cfg, 1, 6) == 5, "30.0 C -> Vent High (5)");
    CHECK(desired_vent_can_state(27.0, &cfg, 1, 5) == 5, "2-step vent opt=5 maps Med to High (5)");
    CHECK(desired_vent_can_state(27.0, &cfg, 0, 0) == 4, "unseen seat_seen=0 treats opt=0 as 3-step (4)");
    CHECK(desired_vent_can_state(32.0, &cfg, 1, 2) == 0, "heat-only opt=2 rejected for ventilation");
    CHECK(desired_vent_can_state(32.0, &cfg, 1, 1) == 0, "heat-only opt=1 rejected for ventilation");

    config_parse_text(&cfg, "drv=auto\nt_lvl1=10\nt_lvl2=5\nt_lvl3=0\nt_wheel=10\n");
    CHECK(desired_seat_level(10.0, &cfg) == 0, "10.0 C -> off");
    CHECK(desired_seat_level(9.5, &cfg) == 1, "9.5 C -> L1");
    CHECK(desired_seat_level(5.0, &cfg) == 1, "5.0 C -> L1");
    CHECK(desired_seat_level(4.5, &cfg) == 2, "4.5 C -> L2");
    CHECK(desired_seat_level(0.0, &cfg) == 2, "0.0 C -> L2");
    CHECK(desired_seat_level(-0.5, &cfg) == 3, "-0.5 C -> L3");

    /* Per-seat granular thresholds (@blfarkas example: Driver 10/5/0 C, Passenger 7/3/-2 C, Rear independent) */
    config_parse_text(&cfg,
        "drv=auto\npas=door\nrl=door\nrr=door\n"
        "drv_t1=10\ndrv_t2=5\ndrv_t3=0\n"
        "pas_t1=7\npas_t2=3\npas_t3=-2\n"
        "rl_t1=6\nrl_t2=2\nrl_t3=-4\n"
        "rr_t1=8\nrr_t2=4\nrr_t3=-1\n");
    CHECK(desired_seat_level_zone(8.0, &cfg, ZONE_DRV) == 1, "8.0 C -> Drv L1 (<10)");
    CHECK(desired_seat_level_zone(8.0, &cfg, ZONE_PAS) == 0, "8.0 C -> Pas Off (>=7)");
    CHECK(desired_seat_level_zone(4.0, &cfg, ZONE_DRV) == 2, "4.0 C -> Drv L2 (<5)");
    CHECK(desired_seat_level_zone(4.0, &cfg, ZONE_PAS) == 1, "4.0 C -> Pas L1 (<7)");
    CHECK(desired_seat_level_zone(-1.0, &cfg, ZONE_DRV) == 3, "-1.0 C -> Drv L3 (<0)");
    CHECK(desired_seat_level_zone(-1.0, &cfg, ZONE_PAS) == 2, "-1.0 C -> Pas L2 (<3, >=-2)");
    CHECK(desired_seat_level_zone(-2.5, &cfg, ZONE_PAS) == 3, "-2.5 C -> Pas L3 (<-2)");
    CHECK(desired_seat_level_zone(5.5, &cfg, ZONE_RL) == 1 && desired_seat_level_zone(6.5, &cfg, ZONE_RL) == 0, "RL 6/2/-4");
    CHECK(desired_seat_level_zone(-1.5, &cfg, ZONE_RR) == 3 && desired_seat_level_zone(-0.5, &cfg, ZONE_RR) == 2, "RR 8/4/-1");

    /* 2. 2-step vs 3-step vs vent-only seat option mapping */
    CHECK(seat_target_can_state(2, 0) == 0, "opt 0 has no heater");
    CHECK(seat_target_can_state(2, 3) == 0, "opt 3 vent-only has no heater");
    CHECK(seat_target_can_state(2, 4) == 0, "opt 4 vent-only has no heater");
    CHECK(seat_target_can_state(1, 1) == 6, "2-step L1 -> 6");
    CHECK(seat_target_can_state(2, 1) == 8, "2-step L2 -> 8 (High)");
    CHECK(seat_target_can_state(3, 5) == 8, "2-step heat+vent L3 -> 8");
    CHECK(seat_target_can_state(1, 6) == 6, "3-step L1 -> 6");
    CHECK(seat_target_can_state(2, 6) == 7, "3-step L2 -> 7");
    CHECK(seat_target_can_state(3, 2) == 8, "3-step L3 -> 8");
    CHECK(desired_seat_level_for_opt(1.0, &cfg, ZONE_RL, 1) == 1, "2-step rear uses Low (t1) until High (t3)");
    CHECK(desired_seat_level_for_opt(-4.5, &cfg, ZONE_RL, 1) == 3, "2-step rear uses High below t3");
    CHECK(desired_seat_level_for_opt(1.0, &cfg, ZONE_RL, 6) == 2, "3-step seat uses Med below t2");

    /* 3. Exact 0x04A2 (all 4 seats) and 0x04CA (wheel) frame bytes vs AppHomeScreen */
    uint8_t fp[11], fr[11];
    const uint8_t want_rel[11] = { 0x04, 0xA2, 0x08, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF };
    CHECK(build_seat_4a2_frames(ZONE_DRV, 7, fp, fr) == 0, "drv 4a2");
    CHECK(fp[0] == 0x04 && fp[1] == 0xA2 && fp[2] == 0x08 && fp[7] == 0x7F && fp[8] == 0xFF, "drv d4=0x7F");
    CHECK(memcmp(fr, want_rel, 11) == 0, "4a2 release all FF");

    CHECK(build_seat_4a2_frames(ZONE_PAS, 6, fp, fr) == 0, "pas 4a2");
    CHECK(fp[7] == 0xF6 && fp[8] == 0xFF, "pas d4=0xF6");

    CHECK(build_seat_4a2_frames(ZONE_RL, 8, fp, fr) == 0, "rl 4a2");
    CHECK(fp[7] == 0xFF && fp[8] == 0x8F, "rl d5=0x8F");

    CHECK(build_seat_4a2_frames(ZONE_RR, 7, fp, fr) == 0, "rr 4a2");
    CHECK(fp[7] == 0xFF && fp[8] == 0xF7, "rr d5=0xF7");

    CHECK(build_seat_4a2_frames(ZONE_DRV, 4, fp, fr) == 0 && fp[7] == 0x4F, "drv vent Med d4=0x4F");
    CHECK(build_seat_4a2_frames(ZONE_PAS, 3, fp, fr) == 0 && fp[7] == 0xF3, "pas vent Low d4=0xF3");
    CHECK(build_seat_4a2_frames(ZONE_DRV, 2, fp, fr) == 0 && fp[7] == 0x2F && fp[8] == 0xFF, "drv Off d4=0x2F");
    CHECK(build_seat_4a2_frames(ZONE_PAS, 2, fp, fr) == 0 && fp[7] == 0xF2 && fp[8] == 0xFF, "pas Off d4=0xF2");
    CHECK(build_seat_4a2_frames(ZONE_RL,  2, fp, fr) == 0 && fp[7] == 0xFF && fp[8] == 0x2F, "rl Off d5=0x2F");
    CHECK(build_seat_4a2_frames(ZONE_RR,  2, fp, fr) == 0 && fp[7] == 0xFF && fp[8] == 0xF2, "rr Off d5=0xF2");

    /* 3b. Auto-off timer config & manual-override preservation (#167) */
    config_parse_text(&cfg, "drv=auto\noff_min=15\n");
    CHECK(cfg.off_min == 15, "off_min=15 parsed");
    config_parse_text(&cfg, "drv=auto\nAUTOHEAT_OFF_MIN=20\n");
    CHECK(cfg.off_min == 20, "AUTOHEAT_OFF_MIN=20 parsed");
    config_parse_text(&cfg, "drv=auto\noff_min=7\n");
    CHECK(cfg.off_min == 0, "invalid off_min clamped to 0");
    AutoOffTracker ao;
    autooff_reset(&ao);
    uint8_t h_sent[NUM_SEATS] = { 8, 7, 0, 0 };
    autooff_record_pass(&ao, 10, h_sent, 1, 1000);
    CHECK(ao.armed == 1 && ao.due_ms == 601000 && ao.seat_expected[ZONE_DRV] == 8 &&
          ao.seat_expected[ZONE_PAS] == 7 && ao.wheel_expected == 1, "auto-off armed with settled levels");
    CanSnapshot ao_snap;
    memset(&ao_snap, 0, sizeof(ao_snap));
    ao_snap.seat_seen[ZONE_DRV] = 1; ao_snap.seat_state[ZONE_DRV] = 6; /* driver manually lowered High->Low */
    ao_snap.seat_seen[ZONE_PAS] = 1; ao_snap.seat_state[ZONE_PAS] = 7; /* passenger unchanged at Med */
    ao_snap.wheel_seen = 1; ao_snap.wheel_on = 1;                      /* wheel still ON */
    autooff_observe_snapshot(&ao, &ao_snap);
    int ao_seats[NUM_SEATS] = {0, 0, 0, 0};
    int ao_whl = 0;
    int ao_n = autooff_compute_actions(&ao, &ao_snap, ao_seats, &ao_whl);
    CHECK(ao_n == 2 && ao_seats[ZONE_DRV] == 0 && ao_seats[ZONE_PAS] == 1 && ao_whl == 1,
          "auto-off skips manually adjusted DRV, turns off unchanged PAS + wheel");
    ao_snap.wheel_on = 0;
    autooff_observe_snapshot(&ao, &ao_snap);
    ao_n = autooff_compute_actions(&ao, &ao_snap, ao_seats, &ao_whl);
    CHECK(ao_n == 1 && ao_whl == 0, "auto-off never toggles wheel when already manually turned off");

    build_wheel_4ca_frames(fp, fr);
    CHECK(fp[0] == 0x04 && fp[1] == 0xCA && fp[2] == 0x08 && fp[9] == 0x7F, "wheel press 04 CA .. 7F FF");
    CHECK(fr[0] == 0x04 && fr[1] == 0xCA && fr[2] == 0x08 && fr[9] == 0x3F, "wheel rel 04 CA .. 3F FF");

    /* 3c. #183 Kia EV6 0x04A1 / 0x04A2 wheel builders + strict closed safety whitelist */
    const uint8_t want_4a1_rel[11] = { 0x04, 0xA1, 0x08, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF };
    build_wheel_4a1_frames(1, 0, fp, fr);
    CHECK(fp[0] == 0x04 && fp[1] == 0xA1 && fp[2] == 0x08 && fp[3] == 0xFF && fp[4] == 0xDF &&
          fp[5] == 0xFF && fp[6] == 0xFF && fp[7] == 0xFF && fp[8] == 0xFF && fp[9] == 0xFF && fp[10] == 0xFF,
          "4a1 3DHigh ON d1=0xDF");
    CHECK(memcmp(fr, want_4a1_rel, 11) == 0, "4a1 3DHigh ON release all FF");
    CHECK(micom_validate_can_11(fp) == 0 && micom_validate_can_11(fr) == 0, "4a1 3DHigh ON/rel whitelisted");

    build_wheel_4a1_frames(0, 0, fp, fr);
    CHECK(fp[4] == 0xCF && memcmp(fr, want_4a1_rel, 11) == 0, "4a1 3DHigh OFF d1=0xCF");
    CHECK(micom_validate_can_11(fp) == 0, "4a1 3DHigh OFF whitelisted");

    build_wheel_4a1_frames(1, 1, fp, fr);
    CHECK(fp[4] == 0xF7 && memcmp(fr, want_4a1_rel, 11) == 0, "4a1 3DExtend ON d1=0xF7");
    CHECK(micom_validate_can_11(fp) == 0, "4a1 3DExtend ON whitelisted");

    build_wheel_4a1_frames(0, 1, fp, fr);
    CHECK(fp[4] == 0xF3 && memcmp(fr, want_4a1_rel, 11) == 0, "4a1 3DExtend OFF d1=0xF3");
    CHECK(micom_validate_can_11(fp) == 0, "4a1 3DExtend OFF whitelisted");

    build_wheel_4a2_frames(fp, fr);
    CHECK(fp[0] == 0x04 && fp[1] == 0xA2 && fp[2] == 0x08 && fp[3] == 0xFF && fp[4] == 0xFF &&
          fp[5] == 0xDF && fp[6] == 0xFF && fp[7] == 0xFF && fp[8] == 0xFF && fp[9] == 0xFF && fp[10] == 0xFF,
          "4a2 wheel-only heating1=3 d2=0xDF (bit7=1 rear defogger untouched)");
    CHECK(memcmp(fr, want_rel, 11) == 0, "4a2 wheel release all FF");
    CHECK(micom_validate_can_11(fp) == 0 && micom_validate_can_11(fr) == 0, "4a2 wheel whitelisted");

    /* Strict closed whitelist rejection checks: non-whitelisted 0x04A1 patterns MUST return -EPERM */
    const uint8_t bad_4a1_d0[11]  = { 0x04, 0xA1, 0x08, 0xDF, 0xDF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF };
    const uint8_t bad_4a1_d3[11]  = { 0x04, 0xA1, 0x08, 0xFF, 0xDF, 0xFF, 0xDF, 0xFF, 0xFF, 0xFF, 0xFF };
    const uint8_t bad_4a1_d1a[11] = { 0x04, 0xA1, 0x08, 0xFF, 0x3F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF };
    const uint8_t bad_4a1_d1b[11] = { 0x04, 0xA1, 0x08, 0xFF, 0xEF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF };
    const uint8_t bad_4a1_dlc[11] = { 0x04, 0xA1, 0x07, 0xFF, 0xDF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF };
    const uint8_t bad_4a0_id[11]  = { 0x04, 0xA0, 0x08, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF };
    CHECK(micom_send_can_11(NULL, bad_4a1_d0)  == -EPERM, "reject 0x04A1 with d[0] != 0xFF");
    CHECK(micom_send_can_11(NULL, bad_4a1_d3)  == -EPERM, "reject 0x04A1 with d[3] != 0xFF");
    CHECK(micom_send_can_11(NULL, bad_4a1_d1a) == -EPERM, "reject 0x04A1 with d[1]=0x3F");
    CHECK(micom_send_can_11(NULL, bad_4a1_d1b) == -EPERM, "reject 0x04A1 with d[1]=0xEF");
    CHECK(micom_send_can_11(NULL, bad_4a1_dlc) == -EPERM, "reject 0x04A1 with dlc != 8");
    CHECK(micom_send_can_11(NULL, bad_4a0_id)  == -EPERM, "reject non-whitelisted 0x04A0");

    /* 3d. Staged wheel fallback simulations (#183 ON & #167 Auto-Off) */
    {
        WheelSimCtx sim;
        WheelTxOps ops = { sim_wheel_send_11, sim_wheel_read, sim_wheel_delay, &sim };

        /* Case A: 0x04CA succeeds immediately (IONIQ 5/6) -> neither 0x04A1 nor 0x04A2 sent */
        memset(&sim, 0, sizeof(sim));
        sim.accept_4ca = 1;
        CHECK(wheel_staged_on(&ops, 0, "selftest_4ca", 2.0, 0) == 1, "staged ON: 0x04CA succeeds");
        CHECK(sim.wheel_on == 1 && sim.tx_count == 2 && sim.tx_frames[0][1] == 0xCA && sim.tx_frames[1][1] == 0xCA,
              "staged ON: 0x04CA only (no 0x04A1/0x04A2)");

        /* Case B: 0x04CA ignored -> 0x04A1 3DHigh (d1=0xDF) succeeds (Kia EV6) -> no 0x04A2 sent */
        memset(&sim, 0, sizeof(sim));
        sim.accept_4a1_on_d1 = 0xDFu;
        CHECK(wheel_staged_on(&ops, 0, "selftest_4a1", 2.0, 0) == 1, "staged ON: 0x04A1 succeeds");
        CHECK(sim.wheel_on == 1 && sim.tx_count == 4 &&
              sim.tx_frames[0][1] == 0xCA && sim.tx_frames[2][1] == 0xA1 && sim.tx_frames[2][4] == 0xDF &&
              sim.tx_frames[3][1] == 0xA1 && sim.tx_frames[3][4] == 0xFF,
              "staged ON: 0x04CA then 0x04A1 d1=0xDF/0xFF (no 0x04A2)");

        /* Case C: 0x04CA + 0x04A1 ignored -> 0x04A2 wheel-only (d2=0xDF) succeeds */
        memset(&sim, 0, sizeof(sim));
        sim.accept_4a2 = 1;
        CHECK(wheel_staged_on(&ops, 0, "selftest_4a2", 2.0, 0) == 1, "staged ON: 0x04A2 succeeds");
        CHECK(sim.wheel_on == 1 && sim.tx_count == 6 &&
              sim.tx_frames[0][1] == 0xCA && sim.tx_frames[2][1] == 0xA1 &&
              sim.tx_frames[4][1] == 0xA2 && sim.tx_frames[4][5] == 0xDF &&
              sim.tx_frames[5][1] == 0xA2 && sim.tx_frames[5][5] == 0xFF,
              "staged ON: 0x04CA -> 0x04A1 -> 0x04A2 d2=0xDF/0xFF");

        /* Case D: saw_29bit=1 tries 0xF7 first, then 0xDF if 0xF7 ignored */
        memset(&sim, 0, sizeof(sim));
        sim.accept_4a1_on_d1 = 0xDFu;
        CHECK(wheel_staged_on(&ops, 1, "selftest_29bit", 2.0, 0) == 1, "staged ON 29-bit: 0xF7 -> 0xDF succeeds");
        CHECK(sim.wheel_on == 1 && sim.tx_count == 6 &&
              sim.tx_frames[2][1] == 0xA1 && sim.tx_frames[2][4] == 0xF7 &&
              sim.tx_frames[4][1] == 0xA1 && sim.tx_frames[4][4] == 0xDF,
              "staged ON 29-bit: tries 0xF7 then 0xDF (no 0x04A2)");

        /* Case E: Auto-Off (#167): 0x04CA succeeds -> no 0x04A1 OFF */
        memset(&sim, 0, sizeof(sim));
        sim.wheel_on = 1;
        sim.accept_4ca = 1;
        CHECK(wheel_staged_off(&ops, 0) == 1 && sim.wheel_on == 0 && sim.tx_count == 2,
              "staged OFF: 0x04CA only when accepted");

        /* Case F: Auto-Off (#167 + #183): 0x04CA ignored -> 0x04A1 explicit OFF (0xCF) turns wheel off */
        memset(&sim, 0, sizeof(sim));
        sim.wheel_on = 1;
        sim.accept_4a1_off_d1 = 0xCFu;
        CHECK(wheel_staged_off(&ops, 0) == 1 && sim.wheel_on == 0 && sim.tx_count == 4 &&
              sim.tx_frames[2][1] == 0xA1 && sim.tx_frames[2][4] == 0xCF &&
              sim.tx_frames[3][1] == 0xA1 && sim.tx_frames[3][4] == 0xFF,
              "staged OFF: 0x04CA ignored -> 0x04A1 d1=0xCF/0xFF turns wheel OFF");
    }

    const uint8_t want_41d_rel[11] = { 0x04, 0x1D, 0x08, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF };
    build_driver_only_41d_frames(1, fp, fr);
    CHECK(fp[0] == 0x04 && fp[1] == 0x1D && fp[2] == 0x08 && fp[7] == 0xFD && fp[8] == 0xFF, "41d ON d4=0xFD");
    CHECK(memcmp(fr, want_41d_rel, 11) == 0, "41d ON release all FF");
    build_driver_only_41d_frames(0, fp, fr);
    CHECK(fp[0] == 0x04 && fp[1] == 0x1D && fp[2] == 0x08 && fp[7] == 0xFC && fp[8] == 0xFF, "41d OFF d4=0xFC");
    CHECK(memcmp(fr, want_41d_rel, 11) == 0, "41d OFF release all FF");

    /* 4. Outside temperature decoding, CAN_EFF_FLAG-tagged 11-bit frames (can0 SPI), and 0x383/0x384 */
    CanSnapshot s;
    memset(&s, 0, sizeof(s));
    uint8_t zero8[8] = {0};
    parse_can_frame(0x31Cu, 0, 8, zero8, &s); /* d[0]=0 invalid */
    parse_can_frame(0x226u, 0, 8, zero8, &s); /* d[3]=0 uninitialized -40 C */
    can_snapshot_finalize(&s);
    CHECK(!s.has_temp, "reject uninitialized 0x00 (-40 C)");

    uint8_t d31c_m40[8] = { 2, 0, 0, 0, 0, 0, 0, 0 };
    parse_can_frame(0x31Cu, 0, 8, d31c_m40, &s);
    can_snapshot_finalize(&s);
    CHECK(!s.has_temp, "reject unconfirmed d[0]=2 (-40 C) without 0x226 confirmation");

    /* Replay Gen5W_L MICOM SPI can0 frames carrying CAN_EFF_FLAG (0x80000000) on 11-bit IDs */
    memset(&s, 0, sizeof(s));
    uint8_t d31c_eff[8] = { 91, 0, 0, 0, 0, 0, 0, 0 };        /* 91*0.5 - 41 = 4.5 C */
    uint8_t d226_eff[8] = { 0, 0, 0, 44, 0, 0, 0, 0 };        /* 44 - 40 = 4.0 C */
    uint8_t shvu_drv[8] = { (uint8_t)((2u << 3) | 6u), 0 };   /* state=2 Off, opt=6 */
    uint8_t icu_418[8] = { 0, 0x04, 0 };                      /* wheel ON */
    uint8_t datc_380[8] = { 0, 0, 0, 16, 0, 16, 0, 0 };       /* 22.0 C */
    uint8_t datc_383[8] = { 0, 0, 0, 0x10, 0x01, 0, 0, 0 };   /* run=1 */
    uint8_t datc_384[8] = { 0, 0, 0, 0x03, 0x10, 0, 0, 0 };   /* blower=3, driver_only=1 (ON) */
    parse_can_frame(0x8000031Cu, 1, 8, d31c_eff, &s);
    parse_can_frame(0x80000226u, 1, 8, d226_eff, &s);
    parse_can_frame(0x80000496u, 1, 8, shvu_drv, &s);
    parse_can_frame(0x80000418u, 1, 8, icu_418, &s);
    parse_can_frame(0x80000380u, 1, 8, datc_380, &s);
    parse_can_frame(0x80000383u, 1, 8, datc_383, &s);
    parse_can_frame(0x80000384u, 1, 8, datc_384, &s);
    can_snapshot_finalize(&s);
    CHECK(s.has_31c && fabs(s.temp_31c - 4.5) < 0.01, "EFF-tagged 11-bit 0x8000031C -> 4.5 C");
    CHECK(s.saw_29bit == 0, "EFF-tagged 11-bit frames do NOT set saw_29bit");
    CHECK(s.has_226 && fabs(s.temp_226 - 4.0) < 0.01, "EFF-tagged 11-bit 0x80000226 -> 4.0 C");
    CHECK(s.has_temp && fabs(s.temp_c - 4.0) < 0.01, "prefers cluster 0x226 (4.0 C) when within 2.0 C of 0x31C (4.5 C)");

    /* #24 regression: cluster 0x08822501 reports 15 C while DATC 0x0C431A02 reports 14.0 C -> matches cluster 15.0 C */
    CanSnapshot s24;
    memset(&s24, 0, sizeof(s24));
    uint8_t d31c_14[8] = { 110, 0, 0, 0, 0, 0, 0, 0 }; /* 110*0.5 - 41 = 14.0 C */
    uint8_t d226_15[8] = { 0, 0, 0, 55, 0, 0, 0, 0 };  /* 55 - 40 = 15.0 C */
    parse_can_frame(0x0C431A02u, 1, 8, d31c_14, &s24);
    parse_can_frame(0x08822501u, 1, 8, d226_15, &s24);
    can_snapshot_finalize(&s24);
    CHECK(s24.has_temp && fabs(s24.temp_c - 15.0) < 0.01, "#24 cluster 15 C preferred over DATC 14.0 C");

    /* Stale 0x226 guard: if cached/stale 0x226 (15 C) diverges > 2.0 C from live 0x31C (2.0 C), trust live 0x31C */
    memset(&s24, 0, sizeof(s24));
    uint8_t d31c_02[8] = { 86, 0, 0, 0, 0, 0, 0, 0 };  /* 86*0.5 - 41 = 2.0 C */
    parse_can_frame(0x0C431A02u, 1, 8, d31c_02, &s24);
    parse_can_frame(0x08822501u, 1, 8, d226_15, &s24);
    can_snapshot_finalize(&s24);
    CHECK(s24.has_temp && fabs(s24.temp_c - 2.0) < 0.01, "divergent stale 0x226 (>2 C) rejected in favor of live 0x31C");
    CHECK(s.seat_seen[ZONE_DRV] && s.seat_opt[ZONE_DRV] == 6 && s.seat_state[ZONE_DRV] == 2, "EFF-tagged 0x496 decode");
    CHECK(s.wheel_seen && s.wheel_on == 1, "EFF-tagged 0x418 wheel ON decode");
    CHECK(s.hvac_seen && s.hvac_active == 1, "EFF-tagged 0x383/0x384 HVAC active");
    CHECK(s.driver_only_seen && s.driver_only_on == 1, "EFF-tagged 0x384 Driver Only ON");
    config_parse_text(&cfg, "drv=auto\nwheel=auto\ndriver_only=solo\n");
    CHECK(snapshot_has_wanted_frames(&s, &cfg) == 1, "snapshot_has_wanted_frames satisfied");
    CHECK(config_needs_occupancy(&cfg) == 1, "config_needs_occupancy true for driver_only=solo");
    AutoHeatConfig cfg_noocc;
    config_parse_text(&cfg_noocc, "drv=auto\npas=off\nrl=off\nrr=off\nvent_ign=off\ndriver_only=off\n");
    CHECK(config_needs_occupancy(&cfg_noocc) == 0, "config_needs_occupancy false when no occupancy mode");

    /* Also verify 29-bit CAN-FD sub-frame IDs */
    memset(&s, 0, sizeof(s));
    uint8_t d31c_ok[8] = { 89, 0, 0, 0, 0, 0, 0, 0 }; /* 89*0.5 - 41 = 3.5 C */
    uint8_t datc_384_off[8] = { 0, 0, 0, 0x00, 0x20, 0, 0, 0 }; /* blower=0, driver_only=2 (OFF) */
    uint8_t datc_383_off[8] = { 0, 0, 0, 0x00, 0x02, 0, 0, 0 }; /* run=2 (OFF) */
    parse_can_frame(0x0C431A02u, 1, 8, d31c_ok, &s);
    parse_can_frame(0x0E038301u, 1, 8, datc_383_off, &s);
    parse_can_frame(0x0E038401u, 1, 8, datc_384_off, &s);
    can_snapshot_finalize(&s);
    CHECK(s.has_temp && fabs(s.temp_c - 3.5) < 0.01, "29-bit 0x0C431A02 -> 3.5 C");
    CHECK(s.saw_29bit == 1, "29-bit CAN-FD frames set saw_29bit=1");
    CHECK(s.hvac_seen && s.hvac_active == 0, "29-bit 0x0E038301 HVAC Off");
    CHECK(s.driver_only_seen && s.driver_only_on == 0, "29-bit 0x0E038401 Driver Only Off");

    /* 5. Door boarding, lock-reset, 90s exit cooldown, and 60s post-ignition window */
    DoorTracker dt;
    door_tracker_init(&dt);
    /* Driver & Passenger board at t=10s, then car is locked (b0=0x00) at t=15s -> wiped! */
    (void)door_tracker_on_carif(&dt, 0x33u, 10000, 0);
    CHECK(door_zone_is_boarded(&dt, ZONE_PAS, 12000) == 1, "pas boarded pre-lock");
    (void)door_tracker_on_carif(&dt, 0x00u, 15000, 0);
    CHECK(door_zone_is_boarded(&dt, ZONE_PAS, 16000) == 0, "all-locked b0=0x00 clears prior doors");

    /* Next morning t=100s: unlock all (0x0F), only Driver opens door (0x1F -> 0x0F) */
    (void)door_tracker_on_carif(&dt, 0x0Fu, 100000, 0);
    (void)door_tracker_on_carif(&dt, 0x1Fu, 101000, 0);
    (void)door_tracker_on_carif(&dt, 0x0Fu, 104000, 0);
    CHECK(door_zone_is_boarded(&dt, ZONE_DRV, 110000) == 1, "driver boarded");
    CHECK(door_zone_is_boarded(&dt, ZONE_PAS, 110000) == 0, "passenger NOT boarded");
    CHECK(any_passenger_occupied(&dt, NULL, 110000) == 0, "solo driver -> no passenger boarded");

    /* IGN ON at t=110s; Rear Left passenger opens door 15 minutes into trip (t=1010s) -> full-trip boarding! */
    door_tracker_on_ign_edge(&dt, 1, 110000);
    int lnew = door_tracker_on_carif(&dt, 0x4Fu, 1010000, 1);
    CHECK((lnew & (1 << ZONE_RL)) != 0, "mid-trip boarding RL detected without 60s cap");
    CHECK(door_zone_is_boarded(&dt, ZONE_RL, 1011500) == 1, "RL marked boarded mid-trip");
    CHECK(any_passenger_occupied(&dt, NULL, 1011500) == 1, "mid-trip boarding cancels solo state");

    /* Verify can0 3M 0x411 door switches (from real 2021 IONIQ 5 capture) vs can1 SBR/seatbelt signals */
    CanSnapshot s_occ;
    memset(&s_occ, 0, sizeof(s_occ));
    /* Real 2021 IONIQ 5 can0 0x411 frames: 00 02 40 50 00 00 10 00 -> RL door open, Pas/RR closed */
    uint8_t c0_411_rl[8] = { 0x00, 0x02, 0x40, 0x50, 0x00, 0x00, 0x10, 0x00 };
    parse_can_frame_bus(0x80000411u, 1, 0, 8, c0_411_rl, &s_occ);
    CHECK(s_occ.can_door_open_mask == (1u << ZONE_RL) && s_occ.sbr_occ_mask == 0, "can0 3M 0x411 RL door");
    uint8_t c0_411_closed[8] = { 0x00, 0x02, 0x40, 0x50, 0x00, 0x00, 0x00, 0x00 };
    parse_can_frame_bus(0x80000411u, 1, 0, 8, c0_411_closed, &s_occ);
    CHECK(s_occ.can_door_open_mask == 0, "can0 3M 0x411 all doors closed");

    /* can1 ValetModeCommon SBR pressure mat (Warn_PassStOccSta=1 on 0x411, Warn_RrRhtSBRMATSwSta=1 on 0x418) */
    uint8_t c1_411_pas[8] = { 0x00, 0x00, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00 }; /* d[5] bits 7:6 = 1 */
    uint8_t c1_418_rr[8]  = { 0x00, 0x00, 0x10, 0x00, 0x00, 0x00, 0x00, 0x00 }; /* d[2] bits 5:4 = 1 */
    parse_can_frame_bus(0x411u, 0, 1, 8, c1_411_pas, &s_occ);
    parse_can_frame_bus(0x418u, 0, 1, 8, c1_418_rr, &s_occ);
    DoorTracker empty_dt;
    door_tracker_init(&empty_dt);
    CHECK(zone_is_occupied(&empty_dt, &s_occ, ZONE_PAS, 200000) == 1, "can1 PassStOccSta marks Pas occupied");
    CHECK(zone_is_occupied(&empty_dt, &s_occ, ZONE_RR, 200000) == 1, "can1 RrRhtSBRMAT marks RR occupied");
    CHECK(zone_is_occupied(&empty_dt, &s_occ, ZONE_RL, 200000) == 0, "can1 RrLftSBRMAT=0 stays unoccupied");
    CHECK(any_passenger_occupied(&empty_dt, &s_occ, 200000) == 1, "can1 SBR cancels solo Driver Only");

    /* End of trip: IGN OFF at t=500s, passenger opens door at t=510s to exit without locking */
    (void)door_tracker_on_carif(&dt, 0x0Fu, 499000, 1);
    door_tracker_on_ign_edge(&dt, 0, 500000);
    (void)door_tracker_on_carif(&dt, 0x2Fu, 510000, 0); /* within 90s exit cooldown */
    (void)door_tracker_on_carif(&dt, 0x0Fu, 515000, 0);
    CHECK(door_zone_is_boarded(&dt, ZONE_PAS, 550000) == 0, "90s exit cooldown ignores passenger exit");

    /* 6. autoheat.doors save/load persistence across cmd_watch & cmd_trigger */
    char prev_rd[PATH_MAX] = "";
    const char *erd = getenv("IONIQAPP_RUNDIR");
    if (erd) snprintf(prev_rd, sizeof(prev_rd), "%s", erd);
    char test_rd[128];
    snprintf(test_rd, sizeof(test_rd), "/tmp/ioniq-ah-selftest-%d", (int)getpid());
    mkdir(test_rd, 0755);
    setenv("IONIQAPP_RUNDIR", test_rd, 1);
    {
        DoorTracker sdt, ldt;
        door_tracker_init(&sdt);
        (void)door_tracker_on_carif(&sdt, 0x3Fu, 200000, 0); /* Drv+Pas pre-ign */
        door_tracker_on_ign_edge(&sdt, 1, 205000);
        (void)door_tracker_on_carif(&sdt, 0x4Fu, 210000, 1); /* RL mid-trip */
        door_tracker_save(&sdt, 1, 210000);

        int lign = 0;
        CHECK(door_tracker_load(&ldt, &lign, 215000) == 0, "door_tracker_load ok");
        CHECK(lign == 1, "loaded ign_on=1");
        CHECK(door_zone_is_boarded(&ldt, ZONE_PAS, 215000) == 1, "loaded pre-ign Pas boarding");
        CHECK(door_zone_is_boarded(&ldt, ZONE_RL, 215000) == 1, "loaded live RL boarding");
        CHECK(door_zone_is_boarded(&ldt, ZONE_RR, 215000) == 0, "loaded RR stays unboarded");

        /* Verify recent cluster 0x226 tmpfs cache bridges IGN OFF -> Bluelink IGN3=1 when CLU is dark */
        clu_temp_cache_save(15.0, 210000);
        CanSnapshot s_ign3;
        memset(&s_ign3, 0, sizeof(s_ign3));
        uint8_t f31c_14[8] = { 110, 0, 0, 0, 0, 0, 0, 0 }; /* 14.0 C */
        parse_can_frame(0x0C431A02u, 1, 8, f31c_14, &s_ign3);
        can_snapshot_finalize(&s_ign3);
        clu_temp_cache_apply(&s_ign3, 230000); /* 20 s after IGN OFF */
        CHECK(s_ign3.used_cached_226 == 1 && fabs(s_ign3.temp_c - 15.0) < 0.01,
              "recent cluster 15 C cache applied during Bluelink IGN3 when 0x31C=14.0 C");

        /* Expired (> 30 min) cluster cache must NOT override live 0x31C */
        memset(&s_ign3, 0, sizeof(s_ign3));
        parse_can_frame(0x0C431A02u, 1, 8, f31c_14, &s_ign3);
        can_snapshot_finalize(&s_ign3);
        clu_temp_cache_apply(&s_ign3, 210000 + CLU_CACHE_EXPIRE_MS + 1000);
        CHECK(s_ign3.used_cached_226 == 0 && fabs(s_ign3.temp_c - 14.0) < 0.01,
              "expired cluster cache (>30m) ignored in favor of live 0x31C");

        /* Verify per-ignition front-seat ownership marker for ioniq-rclimate.sh handoff (#24) */
        write_ign_seats_state(1, 0, 0);
        char isp[PATH_MAX];
        snprintf(isp, sizeof(isp), "%s/autoheat.ign_seats", test_rd);
        FILE *isf = fopen(isp, "r");
        CHECK(isf != NULL, "autoheat.ign_seats created");
        char isbuf[128] = "";
        size_t isn = fread(isbuf, 1, sizeof(isbuf) - 1, isf);
        isbuf[isn] = '\0';
        fclose(isf);
        CHECK(strcmp(isbuf, "pending=1\ndrv=0\npas=0\n") == 0, "autoheat.ign_seats pending=1");
        write_ign_seats_state(0, 1, 0);
        isf = fopen(isp, "r");
        CHECK(isf != NULL, "autoheat.ign_seats updated");
        isn = fread(isbuf, 1, sizeof(isbuf) - 1, isf);
        isbuf[isn] = '\0';
        fclose(isf);
        CHECK(strcmp(isbuf, "pending=0\ndrv=1\npas=0\n") == 0, "autoheat.ign_seats pending=0 drv=1 pas=0");
        clear_ign_seats_state();
        CHECK(access(isp, F_OK) != 0, "autoheat.ign_seats cleared on IGN OFF");

        /* Verify 0x380 / 0x382 / 0x384 DATC A/C, AUTO, Recirc, Blower, and Target readback (#24) */
        CanSnapshot s_datc;
        memset(&s_datc, 0, sizeof(s_datc));
        uint8_t f380[8] = { 0, 0, 0, 12, 0, 12, 0, 1 }; /* 20.0 C */
        uint8_t f382[8] = { 0, 0, 0, 2, 0, 0x04, 0x01, 0 }; /* AUTO=1 (d5>>2=1), A/C=1 (d6&3=1), Fresh (d6>>2=0) */
        uint8_t f384[8] = { 0, 0, 0, 5, 0, 0, 0, 0 }; /* raw blower 5 -> panel step 4 */
        parse_can_frame(0x380u, 0, 8, f380, &s_datc);
        parse_can_frame(0x382u, 0, 8, f382, &s_datc);
        parse_can_frame(0x384u, 0, 8, f384, &s_datc);
        can_snapshot_finalize(&s_datc);
        CHECK(s_datc.target_seen && fabs(s_datc.target_c - 20.0) < 0.01, "0x380 target_c 20.0 C");
        CHECK(s_datc.auto_seen && s_datc.auto_on == 1, "0x382 AUTO=1");
        CHECK(s_datc.ac_seen && s_datc.ac_on == 1, "0x382 AC=1");
        CHECK(s_datc.recirc_seen && s_datc.recirc_on == 0, "0x382 Fresh Air");
        CHECK(s_datc.blower_seen && s_datc.blower_step == 4, "0x384 blower step 4");
        f382[5] = 0x08; /* AUTO=2 (OFF) */
        f382[6] = 0x06; /* A/C=2 (OFF), Recirc=1 (ON) */
        parse_can_frame(0x382u, 0, 8, f382, &s_datc);
        can_snapshot_finalize(&s_datc);
        CHECK(s_datc.auto_seen && s_datc.auto_on == 0, "0x382 AUTO=0");
        CHECK(s_datc.ac_seen && s_datc.ac_on == 0, "0x382 AC=0");
        CHECK(s_datc.recirc_seen && s_datc.recirc_on == 1, "0x382 Recirc=1");

        /* Verify raw SocketCAN inventory privacy redaction & range tracker (#28) */
        CHECK(can_id_needs_payload_redact(0x6E7u) == 1, "redact 0x6E7 CAN-TP road name");
        CHECK(can_id_needs_payload_redact(0x49Bu) == 1, "redact 0x49B 2D CAN-TP road name");
        CHECK(can_id_needs_payload_redact(0x7E8u) == 1, "redact 0x7E8 UDS OBD response");
        CHECK(can_id_needs_payload_redact(0x410u) == 0, "keep 0x410 ICU 12V SoC");
        CHECK(can_id_needs_payload_redact(0x09425502u) == 0, "keep 0x09425502 LDC 100ms");
        CanIdStat st_tab[4];
        int st_n = 0;
        uint8_t d_a[8] = { 0, 0, 84, 0x23, 0, 0, 0, 0 };
        uint8_t d_b[8] = { 0, 0, 86, 0x25, 0, 0, 0, 0 };
        candump_record_stat(st_tab, 4, &st_n, 2, 0x80000410u, 8, d_a);
        candump_record_stat(st_tab, 4, &st_n, 2, 0x80000410u, 8, d_b);
        CHECK(st_n == 1 && st_tab[0].count == 2 && st_tab[0].minb[2] == 84 && st_tab[0].maxb[2] == 86,
              "candump_record_stat aggregates min/max per byte");

        CanRecId rt[2];
        int rn = 0;
        CHECK(canrec_wanted(rt, 2, &rn, 0x2B0u, 8, d_a, 1000), "canrec writes the first frame of an ID");
        CHECK(!canrec_wanted(rt, 2, &rn, 0x2B0u, 8, d_a, 9000), "canrec leaves out unchanged data");
        CHECK(canrec_wanted(rt, 2, &rn, 0x2B0u, 8, d_b, 9000), "canrec writes changed data");
        CHECK(!canrec_wanted(rt, 2, &rn, 0x2B0u, 8, d_a, 9499), "canrec holds an ID to two lines a second");
        CHECK(canrec_wanted(rt, 2, &rn, 0x2B0u, 8, d_a, 9500), "canrec writes again after the gap");
        CHECK(!canrec_wanted(rt, 2, &rn, 0x7E8u, 8, d_a, 9500) && rn == 1, "canrec leaves out diagnostics");
        CHECK(canrec_wanted(rt, 2, &rn, 0x386u, 8, d_a, 9500), "canrec second ID");
        CHECK(!canrec_wanted(rt, 2, &rn, 0x100u, 8, d_a, 9500) && rn == 2, "canrec table full");

        /* whole passes on a cold day: who gets warm at the start, and who when a passenger gets in later */
        setenv("IONIQAPP_MOCK", "1", 1);
        setenv("IONIQAPP_MOCK_TEMP_C", "-3", 1);
        setenv("IONIQAPP_MOCK_DOORS", "0x10", 1);
        for (int v = 0; v < 2; v++) {
            AutoHeatConfig bc;
            DoorTracker bt;
            int zd[NUM_SEATS] = {0, 0, 0, 0}, wd = 0, dos = 0, fr[2];
            char sum[256] = "";
            door_tracker_init(&bt);
            config_parse_text(&bc, v ? "pas=door\nvent_ign=always\n" : "pas=door\nvent_ign=door\n");
            (void)run_autoheat_pass(NULL, &bc, &bt, "ign_on", 0, zd, &wd, &dos, fr, NULL, NULL, sum, sizeof(sum));
            CHECK(!zd[ZONE_PAS], "pas=door waits for its door, also with seat cooling on");
            /* the driver switches on more in the app, then the passenger gets in */
            config_parse_text(&bc, "drv=auto\nwheel=auto\npas=door\n");
            bt.live_boarded_mask |= 1 << ZONE_PAS;
            (void)run_autoheat_pass(NULL, &bc, &bt, "door_boarded", 0, zd, &wd, &dos, fr, NULL, NULL, sum, sizeof(sum));
            CHECK(strstr(sum, "Pas") != NULL, "the passenger who got in is warmed");
            CHECK(!strstr(sum, "Drv") && !strstr(sum, "Whl"), "and nobody else");
        }
        unsetenv("IONIQAPP_MOCK_TEMP_C");
        unsetenv("IONIQAPP_MOCK_DOORS");
        unsetenv("IONIQAPP_MOCK");

        /* #62 real-car E-GMP DC fast-charging can1 decode (IONIQ 6 2023 @ 400V 50 kW DC stall) */
        EvChgSnap es;
        memset(&es, 0, sizeof(es));
        static const uint8_t f_30e[8] = {0x00, 0x00, 0x20, 0x06, 0x21, 0x00, 0x31, 0x0a};
        static const uint8_t f_33c[8] = {0x03, 0x11, 0x6f, 0x04, 0x30, 0x01, 0x00, 0x00};
        static const uint8_t f_33d[8] = {0x00, 0x00, 0x00, 0x88, 0x13, 0x01, 0x18, 0x48};
        static const uint8_t f_30c[8] = {0x00, 0x19, 0x76, 0x00, 0x25, 0x01, 0xf2, 0x12};
        static const uint8_t f_237[8] = {0x00, 0x35, 0x5f, 0x00, 0x00, 0x19, 0x1c, 0x00};
        static const uint8_t f_3bb[8] = {0xef, 0x00, 0xb7, 0x01, 0x76, 0xfd, 0x00, 0x00};
        static const uint8_t f_25c[8] = {0x50, 0x00, 0x42, 0x00, 0x75, 0x3b, 0x13, 0x00};
        static const uint8_t f_1f7[8] = {0x42, 0x00, 0xc0, 0x08, 0xc9, 0x03, 0x00, 0x00};
        static const uint8_t f_334[8] = {0xc8, 0x10, 0x00, 0x00, 0xab, 0x87, 0xab, 0x87};
        CHECK(evchg_id_in_filter(0x8C030A04u) && evchg_id_in_filter(0x30Eu), "evchg filter has 0x0C030A04/0x30E");
        CHECK(evchg_id_in_filter(0x8CC33A02u) && evchg_id_in_filter(0x33Cu), "evchg filter has 0x0CC33A02/0x33C");
        CHECK(evchg_id_in_filter(0x8CC33A03u) && evchg_id_in_filter(0x33Du), "evchg filter has 0x0CC33A03/0x33D");
        CHECK(evchg_id_in_filter(0x8C030A02u) && evchg_id_in_filter(0x30Cu), "evchg filter has 0x0C030A02/0x30C");
        CHECK(evchg_id_in_filter(0x88C23502u) && evchg_id_in_filter(0x237u), "evchg filter has 0x08C23502/0x237");
        CHECK(evchg_id_in_filter(0x8EC3BA01u) && evchg_id_in_filter(0x3BBu), "evchg filter has 0x0EC3BA01/0x3BB");
        CHECK(evchg_id_in_filter(0x89425A02u) && evchg_id_in_filter(0x25Cu), "evchg filter has 0x09425A02/0x25C");
        CHECK(evchg_id_in_filter(0x87C1F502u) && evchg_id_in_filter(0x1F7u), "evchg filter has 0x07C1F502/0x1F7");
        CHECK(evchg_id_in_filter(0x8CC33004u) && evchg_id_in_filter(0x334u), "evchg filter has 0x0CC33004/0x334");
        evchg_parse_frame(0x8C030A04u, 8, f_30e, &es);
        evchg_parse_frame(0x8CC33A02u, 8, f_33c, &es);
        evchg_parse_frame(0x8CC33A03u, 8, f_33d, &es);
        evchg_parse_frame(0x8C030A02u, 8, f_30c, &es);
        evchg_parse_frame(0x88C23502u, 8, f_237, &es);
        evchg_parse_frame(0x8EC3BA01u, 8, f_3bb, &es);
        evchg_parse_frame(0x89425A02u, 8, f_25c, &es);
        evchg_parse_frame(0x87C1F502u, 8, f_1f7, &es);
        evchg_parse_frame(0x8CC33004u, 8, f_334, &es);
        CHECK(es.has_ckw && es.ckw == 49, "evchg VCMS_EvsePwrDis 49 kW");
        CHECK(es.has_ev && es.ev_x10 == 4355 && es.has_ea && es.ea_x10 == 1135, "evchg CCM_01_2 435.5V 113.5A");
        CHECK(es.has_emax && es.emax_x100 == 5000 && es.has_emv && es.emv_x10 == 4850, "evchg EVSE max 50.0 kW / 485V");
        CHECK(es.has_pv && es.pv_x10 == 7193 && es.has_pa && es.pa_x10 == -650, "evchg BMS pack 719.3V -65.0A");
        CHECK(es.has_dc && es.dc == 1 && es.has_qmin && es.qmin == 66 && es.has_tsoc && es.tsoc_x2 == 200, "evchg dc=1 qmin=66 tsoc=100%");
        char eline[256];
        evchg_format(&es, eline, sizeof(eline));
        CHECK(strstr(eline, "ckw=49") && strstr(eline, "emax=50.0") && strstr(eline, "emv=485") && strstr(eline, "pnet=46.8"),
              "evchg formatted line matches real IONIQ 6 HPC trace");

        /* Issue #62: Cold 800V BMS target current (0x0C832003), live EVSE max A (0x0CC33A01),
         * dynamic Alpitronic emax step-down (250 -> 200 -> 150 kW), and 0x0C030A01 plug/evrdy gating. */
        EvChgSnap es8;
        memset(&es8, 0, sizeof(es8));
        static const uint8_t f_30b_on[8]  = {0x79, 0x9c, 0x1e, 0x08, 0x54, 0x00, 0x04, 0x15};
        static const uint8_t f_30e_64[8]  = {0x00, 0x00, 0x18, 0x06, 0x21, 0x00, 0x40, 0x00};
        static const uint8_t f_33b_200[8] = {0xe2, 0x63, 0x02, 0x79, 0x23, 0xb3, 0x0a, 0x00};
        static const uint8_t f_33c_64[8]  = {0x84, 0x1c, 0x6d, 0x03, 0x30, 0x01, 0x00, 0x06};
        static const uint8_t f_33d_250[8] = {0x00, 0x10, 0x27, 0xa8, 0x61, 0x01, 0x26, 0x6c};
        static const uint8_t f_33d_200[8] = {0x00, 0x10, 0x27, 0x20, 0x4e, 0x81, 0x1f, 0x6c};
        static const uint8_t f_33d_150[8] = {0x00, 0x10, 0x27, 0x98, 0x3a, 0x81, 0x1f, 0x6c};
        static const uint8_t f_323_64[8]  = {0x40, 0x20, 0x6d, 0x03, 0x00, 0x00, 0x00, 0x00};
        CHECK(evchg_id_in_filter(0x8C030A01u) && evchg_id_in_filter(0x30Bu), "evchg filter has 0x0C030A01/0x30B (#62)");
        CHECK(evchg_id_in_filter(0x8CC33A01u) && evchg_id_in_filter(0x33Bu), "evchg filter has 0x0CC33A01/0x33B (#62)");
        CHECK(evchg_id_in_filter(0x8C832003u) && evchg_id_in_filter(0x323u), "evchg filter has 0x0C832003/0x323 (#62)");
        evchg_parse_frame(0x8C030A01u, 8, f_30b_on, &es8);
        evchg_parse_frame(0x8C030A04u, 8, f_30e_64, &es8);
        evchg_parse_frame(0x8CC33A01u, 8, f_33b_200, &es8);
        evchg_parse_frame(0x8CC33A02u, 8, f_33c_64, &es8);
        evchg_parse_frame(0x8CC33A03u, 8, f_33d_250, &es8);
        evchg_parse_frame(0x8CC33A03u, 8, f_33d_200, &es8);
        evchg_parse_frame(0x8CC33A03u, 8, f_33d_150, &es8);
        evchg_parse_frame(0x8C832003u, 8, f_323_64, &es8);
        evchg_parse_frame(0x89425A02u, 8, f_25c, &es8);
        CHECK(es8.has_plug && es8.plug == 1 && es8.has_evrdy && es8.evrdy == 1, "evchg 0x30B active plug=1 evrdy=1");
        CHECK(es8.has_bmsv && es8.bmsv_x10 == 8256 && es8.has_bmsa && es8.bmsa_x10 == 877, "evchg 0x0C832003 825.6V 87.7A");
        CHECK(es8.has_emaxa && es8.emaxa_x10 == 2739 && es8.has_evmaxv && es8.evmaxv_x10 == 9081, "evchg 0x0CC33A01 908.1V 273.9A");
        CHECK(es8.has_emax && es8.emax_x100 == 15000, "evchg live emax steps down 250 -> 200 -> 150 kW");
        evchg_format(&es8, eline, sizeof(eline));
        CHECK(strstr(eline, "plug=1") && strstr(eline, "evrdy=1") && strstr(eline, "bmsa=87.7") &&
              strstr(eline, "emaxa=273.9") && strstr(eline, "emax=150.0") && strstr(eline, "dc1=1"),
              "evchg 800V formatted line includes real BMS demand and live EVSE limits");

        /* Unplugged / stopped 0x0C030A01 suppresses stale 0x25C dc1=1 when ckw=0 and ea=0 */
        EvChgSnap es_off;
        memset(&es_off, 0, sizeof(es_off));
        static const uint8_t f_30b_unplug[8] = {0x2e, 0xcd, 0x26, 0x10, 0x14, 0x00, 0x04, 0x04};
        static const uint8_t f_30e_0[8]      = {0x00, 0x00, 0x20, 0x06, 0x21, 0x00, 0x00, 0x0a};
        static const uint8_t f_25c_stale[8]  = {0x10, 0x00, 0x25, 0x00, 0xbb, 0x4e, 0x36, 0x00};
        evchg_parse_frame(0x8C030A01u, 8, f_30b_unplug, &es_off);
        evchg_parse_frame(0x8C030A04u, 8, f_30e_0, &es_off);
        evchg_parse_frame(0x89425A02u, 8, f_25c_stale, &es_off);
        evchg_format(&es_off, eline, sizeof(eline));
        CHECK(es_off.plug == 0 && es_off.evrdy == 0 && strstr(eline, "plug=0") && strstr(eline, "evrdy=0") && strstr(eline, "dc1=0"),
              "evchg unplugged 0x30B gates stale 0x25C to dc1=0");

        char dp[PATH_MAX];
        snprintf(dp, sizeof(dp), "%s/autoheat.doors", test_rd);
        unlink(dp);
        snprintf(dp, sizeof(dp), "%s/autoheat.clu_temp", test_rd);
        unlink(dp);
        rmdir(test_rd);
    }
    if (prev_rd[0]) setenv("IONIQAPP_RUNDIR", prev_rd, 1);
    else unsetenv("IONIQAPP_RUNDIR");

    printf("SELFTEST OK\n");
    return 0;
}

int main(int argc, char **argv) {
    const char *cmd = (argc > 1) ? argv[1] : "probe";
    if (strcmp(cmd, "--selftest") == 0 || strcmp(cmd, "selftest") == 0) {
        return run_selftest();
    }
    if (strcmp(cmd, "probe") == 0) {
        return cmd_probe();
    }
    if (strcmp(cmd, "candump") == 0) {
        int secs = (argc > 2) ? atoi(argv[2]) : 3;
        return cmd_candump(secs);
    }
    if (strcmp(cmd, "canrec") == 0) {
        long cap = (argc > 2) ? atol(argv[2]) : 0;
        return cmd_canrec(cap > 0 ? cap : 20971520L);
    }
    if (strcmp(cmd, "evchg") == 0) {
        int ms = (argc > 2) ? atoi(argv[2]) : 450;
        return cmd_evchg(ms);
    }
    if (strcmp(cmd, "trigger") == 0) {
        return cmd_trigger((argc > 2) ? argv[2] : "manual_test");
    }
    if (strcmp(cmd, "watch") == 0) {
        return cmd_watch();
    }
    fprintf(stderr, "Usage: %s {watch|trigger [reason]|probe|candump [secs]|canrec [max_bytes]|evchg [ms]|--selftest}\n", argv[0]);
    return 2;
}
