/*
 * ioniq-drivedata.h - "Drive data (beta)": acceleration, 0-100 and 80-120 km/h, and fuel, from decoded CAN frames.
 * Part of ioniq-carinfo.c ("ioniq-carinfo drive"), which includes it. Never sends. Runs only while the switch is on.
 *
 * Frames on can1, the same signal places as in the published Hyundai/Kia CAN tables. Checked on one recording of a
 * drive (Inster); not confirmed on other cars:
 *   0x220  sideways acceleration 0|11, forward acceleration 13|11 (0.01 m/s2 - 10.23), brake pressure 24|12 (0.1 bar),
 *          turn rate 40|13 (0.01 deg/s - 40.95)
 *   0x386  four wheel speeds, 14 bits each, 0.03125 km/h
 *   0x2B0  steering angle, signed 16 bits, 0.1 deg
 *   0x200  petrol cars only: fuel flow, 16 bits, 0.0128 ml/s. An estimate. Another frame on electric cars.
 *
 * Result: $IONIQAPP_RUNDIR/drive-data, key=value lines, replaced as a whole at most once a second. A key that is not
 * known is left out. addioCable reads this file too: do not rename the keys.
 */

#ifndef DD_GAP_MS
#define DD_GAP_MS      500LL      /* a longer hole between two wheel speeds ends a measurement */
#endif
#define DD_LIVE_MS     2000LL     /* older than this is no longer "now" */
#define DD_SILENT_MS   10000LL    /* the bus sleeps: stop writing, so that "up" grows old */
#define DD_STAND_KMH   0.5
#define DD_STAND_MS    1000LL     /* this long without moving is a real standstill */
#define DD_RUN_MS      30000LL    /* slower than this is no measurement, only traffic */
#define DD_LIFT_KMH    3.0        /* this much below the highest speed: the driver lifted off */
#define DD_SMOOTH_MS   200.0
#define DD_OFFSET_MS   30000.0
#define DD_BRAKE       3.5        /* m/s2, hard braking */
#define DD_ACCEL       3.0        /* m/s2, hard acceleration */
#define DD_EVENT_MS    250LL
#define DD_FLOW_MAX    4000       /* raw; 51 ml/s is more than any of these engines can burn */
#define DD_FILE        "drive-data"

typedef struct {               /* one measurement from lo to hi km/h */
    int on;
    double from, top;          /* ms, km/h */
} DdRun;

typedef struct {               /* counts once per hard braking or acceleration */
    int64_t since;             /* NEVER = below the limit */
    int counted, n;
} DdEvent;

typedef struct {
    int fuel;                  /* a petrol car: 0x200 is fuel flow */

    /* 0x220 */
    int64_t dyn_t;
    double lon, lat, yaw, bar; /* as sent */
    double ax, ay;             /* smoothed, offset taken off */
    int ax_ok;

    /* Offset: what the sensor shows beyond the change of speed (a slope, or a sensor that is not at zero) */
    double b_lon, b_lat, b_yaw;
    int b_n, yaw_n;
    int64_t w_t;               /* the second that is being compared; NEVER = none */
    double w_v, w_lon, w_lat, w_yaw;
    int w_n;

    /* 0x386 */
    int64_t spd_t;
    double v, wheel[4];
    int odd;                   /* impossible jumps in a row */
    int64_t stand_t, zero_t;   /* standing since, NEVER = moving; last time at 0 */
    int armed;
    DdRun r100, r120;
    int guess;                 /* the exact start of r100 is not worked out yet */
    int64_t first_t;
    double first_v;

    int64_t steer_t;
    double steer;

    /* 0x200, 0x316 */
    int64_t rpm_t, flow_t;
    double rpm, flow, flow_s;  /* ml/s, now and smoothed */
    long good, bad;

    /* this drive */
    int64_t active_t;
    int peak;
    double axmax, axmin, aymax, t100, t120, ml;   /* t100, t120: 0 = none yet */
    DdEvent brake, accel;
} Dd;

static void dd_new_drive(Dd *d) {
    d->peak = 0;
    d->axmax = d->axmin = d->aymax = d->t100 = d->t120 = d->ml = 0;
    memset(&d->brake, 0, sizeof(d->brake));
    memset(&d->accel, 0, sizeof(d->accel));
    d->brake.since = d->accel.since = NEVER;
}

static void dd_init(Dd *d, int fuel) {
    memset(d, 0, sizeof(*d));
    d->fuel = fuel;
    d->dyn_t = d->w_t = d->spd_t = d->stand_t = d->zero_t = d->steer_t = d->rpm_t = d->flow_t = d->active_t = NEVER;
    dd_new_drive(d);
}

/* Moving or the engine runs. After ten minutes without either, it is the next drive. */
static void dd_active(Dd *d, int64_t t) {
    if (d->active_t != NEVER && t - d->active_t >= NEW_TRIP_MS) dd_new_drive(d);
    d->active_t = t;
}

/* Compares one second of the sensor with what the wheels did, both on the move and standing still. The average of the
 * difference is the offset; a hill counts as offset as well, so ax is the real change of speed. Slow forward driving
 * is left out, because it could be backwards. */
static void dd_offset(Dd *d, int64_t t) {
    if (d->w_t == NEVER || t - d->w_t > 2 * DD_LIVE_MS) {
        d->w_n = 0;
    } else if (t - d->w_t < 1000) {
        return;
    } else if (d->w_n > 0) {
        double dt = (double)(t - d->w_t), n = d->w_n;
        int still = d->w_v < 0.1 && d->v < 0.1;
        double yaw = d->w_yaw / n;
        if (still && fabs(yaw) < 3) {
            d->yaw_n++;
            d->b_yaw += (yaw - d->b_yaw) * fmax(dt / DD_OFFSET_MS, 1.0 / d->yaw_n);
        }
        double lon = d->w_lon / n - (d->v - d->w_v) / 3.6 / (dt / 1000.0);
        double lat = d->w_lat / n - (d->v + d->w_v) / 7.2 * (yaw - d->b_yaw) * 0.017453292519943295;
        if ((still || (d->w_v > 15 && d->v > 15)) && fabs(lon) < 3 && fabs(lat) < 3) {
            double k = fmax(dt / DD_OFFSET_MS, 1.0 / ++d->b_n);
            d->b_lon += (lon - d->b_lon) * k;
            d->b_lat += (lat - d->b_lat) * k;
        }
    }
    d->w_t = t;
    d->w_v = d->v;
    d->w_lon = d->w_lat = d->w_yaw = 0;
    d->w_n = 0;
}

static void dd_event(DdEvent *e, double a, double limit, int64_t t) {
    if (a < limit / 2) e->counted = 0;
    if (a < limit) {
        e->since = NEVER;
        return;
    }
    if (e->since == NEVER) e->since = t;
    if (!e->counted && t - e->since >= DD_EVENT_MS) {
        e->counted = 1;
        e->n++;
    }
}

static void dd_motion(Dd *d, uint64_t v, int64_t t) {
    unsigned lat = v & 0x7ff, lon = v >> 13 & 0x7ff, yaw = v >> 40 & 0x1fff;
    if (lat == 0 || lat == 0x7ff || lon == 0 || lon == 0x7ff || yaw == 0x1fff) return;   /* end of the scale: not measured */
    double dt = (double)(t - d->dyn_t);
    d->lat = lat * 0.01 - 10.23;
    d->lon = lon * 0.01 - 10.23;
    d->yaw = yaw * 0.01 - 40.95;
    d->bar = (v >> 24 & 0xfff) * 0.1;
    d->dyn_t = t;
    d->w_lon += d->lon;
    d->w_lat += d->lat;
    d->w_yaw += d->yaw;
    d->w_n++;
    if (d->b_n < 2 || t - d->spd_t > DD_LIVE_MS) {      /* nothing to compare it with */
        d->ax_ok = 0;
        return;
    }
    double x = d->lon - d->b_lon, y = d->lat - d->b_lat;
    double k = !d->ax_ok || dt > DD_LIVE_MS ? 1 : 1 - exp(-dt / DD_SMOOTH_MS);
    d->ax += (x - d->ax) * k;
    d->ay += (y - d->ay) * k;
    int hole = !d->ax_ok || dt > DD_GAP_MS;
    d->ax_ok = 1;
    if (hole) d->brake.since = d->accel.since = NEVER;
    if (d->v < 5) {                                     /* a door that is slammed is not driving */
        d->brake.since = d->accel.since = NEVER;
        return;
    }
    d->peak = 1;
    if (d->ax > d->axmax) d->axmax = d->ax;
    if (d->ax < d->axmin) d->axmin = d->ax;
    if (fabs(d->ay) > d->aymax) d->aymax = fabs(d->ay);
    dd_event(&d->brake, -d->ax, DD_BRAKE, t);
    dd_event(&d->accel, d->ax, DD_ACCEL, t);
}

/* When the speed passed `to`, between the last frame and this one */
static double dd_cross(const Dd *d, double to, double v, int64_t t) {
    return (double)d->spd_t + (to - d->v) / (v - d->v) * (double)(t - d->spd_t);
}

static void dd_run(Dd *d, DdRun *r, double to, double v, int64_t t, double *out) {
    if (!r->on) return;
    if (v > r->top) r->top = v;
    if (v < r->top - DD_LIFT_KMH || (double)t - r->from > (double)DD_RUN_MS) {
        r->on = 0;
    } else if (v >= to) {
        *out = (dd_cross(d, to, v, t) - r->from) / 1000.0;
        r->on = 0;
    }
}

static void dd_speed(Dd *d, const uint8_t *b, int64_t t) {
    double w[4], lo = 1e9, lo2 = 1e9;
    for (int i = 0; i < 4; i++) {
        w[i] = ((b[2 * i] | (unsigned)b[2 * i + 1] << 8) & 0x3fff) * 0.03125;
        if (w[i] > 350) return;                         /* 511.97 = not measured */
        if (w[i] < lo) { lo2 = lo; lo = w[i]; }
        else if (w[i] < lo2) lo2 = w[i];
    }
    /* The two slowest wheels: the driven ones may spin */
    double v = (lo + lo2) / 2;
    int64_t dt = t - d->spd_t;
    if (dt <= 0) return;
    int hole = dt > DD_GAP_MS;
    if (!hole && fabs(v - d->v) > 3 + 0.06 * (double)dt) {
        if (++d->odd < 3) return;
        hole = 1;                                       /* it stays like that, so it is true */
    }
    d->odd = 0;
    memcpy(d->wheel, w, sizeof(w));
    if (hole) {
        d->r100.on = d->r120.on = d->armed = 0;
        d->stand_t = NEVER;
    }
    if (v < DD_STAND_KMH) {
        if (d->stand_t == NEVER) d->stand_t = t;
        if (v < 0.1) d->zero_t = t;
        d->armed = t - d->stand_t >= DD_STAND_MS;
        d->r100.on = d->r120.on = 0;
    } else {
        if (d->armed) {
            d->armed = 0;
            d->r100.on = d->guess = 1;
            d->r100.from = (double)(t - d->zero_t <= DD_STAND_MS ? d->zero_t : d->spd_t);
            d->r100.top = v;
            d->first_t = t;
            d->first_v = v;
        } else if (d->r100.on && d->guess && v >= 3) {
            /* Back along the line of the first speeds to 0, but not before the last frame at 0 */
            if (v > d->first_v) {
                double at = (double)d->first_t - d->first_v * (double)(t - d->first_t) / (v - d->first_v);
                if (at > d->r100.from) d->r100.from = at;
            }
            d->guess = 0;
        }
        dd_run(d, &d->r100, 100, v, t, &d->t100);
        if (!hole && d->v < 80 && v >= 80) {
            d->r120.on = 1;
            d->r120.from = dd_cross(d, 80, v, t);
            d->r120.top = v;
        }
        if (v < 80) d->r120.on = 0;
        dd_run(d, &d->r120, 120, v, t, &d->t120);
        d->stand_t = NEVER;
        dd_active(d, t);
    }
    d->v = v;
    d->spd_t = t;
    dd_offset(d, t);
}

static void dd_flow(Dd *d, unsigned raw, int64_t t) {
    if (raw > DD_FLOW_MAX) {
        d->bad++;
        return;
    }
    d->good++;
    double dt = (double)(t - d->flow_t);
    double f = t - d->rpm_t <= DD_LIVE_MS && d->rpm >= RUN_RPM ? raw * 0.0128 : 0;    /* stop-start: engine off, no fuel */
    if (dt > 0 && dt <= 1000) {
        d->ml += (d->flow + f) / 2 * dt / 1000.0;
        d->flow_s += (f - d->flow_s) * (1 - exp(-dt / 1500.0));
    } else {
        d->flow_s = f;                                  /* nothing is made up for the hole */
    }
    d->flow = f;
    d->flow_t = t;
}

static void dd_frame(Dd *d, int bus, uint32_t id, int dlc, const uint8_t *b, int64_t t) {
    if (bus != 1) return;
    id &= 0x1FFFFFFFu;
    if (id == 0x220 && dlc >= 7) {
        uint64_t v = 0;
        for (int i = dlc > 8 ? 7 : dlc - 1; i >= 0; i--) v = v << 8 | b[i];
        dd_motion(d, v, t);
    } else if (id == 0x386 && dlc >= 8) {
        dd_speed(d, b, t);
    } else if (id == 0x2B0 && dlc >= 2) {
        d->steer = (int16_t)(b[0] | b[1] << 8) * 0.1;
        d->steer_t = t;
    } else if (id == 0x316 && dlc >= 4 && d->fuel) {
        unsigned r = b[2] | (unsigned)b[3] << 8;
        if (r == 0xFFFF) return;
        d->rpm = r * 0.25;
        d->rpm_t = t;
        if (d->rpm >= RUN_RPM) dd_active(d, t);
    } else if (id == 0x200 && dlc >= 2 && d->fuel) {
        dd_flow(d, b[0] | (unsigned)b[1] << 8, t);
    }
}

static void dd_sink(void *ctx, int bus, uint32_t id, int dlc, const uint8_t *b, int64_t t) {
    dd_frame(ctx, bus, id, dlc, b, t);
}

static void dd_add(Out *o, const char *key, int dec, double v) {
    if (fabs(v) < 0.5 * pow(10, -dec)) v = 0;           /* no "-0.0" */
    add(o, "%s=%.*f\n", key, dec, v);
}

static void dd_format(const Dd *d, const Conf *c, int64_t now, char *buf, size_t cap) {
    Out o = { buf, cap };
    add(&o, "up=%lld\n", (long long)(now / 10));
    if (d->ax_ok && now - d->dyn_t <= DD_LIVE_MS && now - d->spd_t <= DD_LIVE_MS) {
        dd_add(&o, "ax", 1, d->ax);
        dd_add(&o, "ay", 1, d->ay);
    }
    if (d->peak) {
        dd_add(&o, "axmax", 1, d->axmax);
        dd_add(&o, "axmin", 1, d->axmin);
        dd_add(&o, "aymax", 1, d->aymax);
    }
    if (d->t100 > 0) dd_add(&o, "t100", 1, d->t100);
    if (d->t120 > 0) dd_add(&o, "t80120", 1, d->t120);
    /* Mostly impossible values: 0x200 is something else in this car. No engine speed: no way to tell. */
    if (d->fuel && d->good > d->bad && d->rpm_t != NEVER) {
        int off = now - d->rpm_t <= DD_LIVE_MS && d->rpm < RUN_RPM;
        if (off || (now - d->flow_t <= DD_LIVE_MS && now - d->rpm_t <= DD_LIVE_MS)) {
            double lh = off ? 0 : d->flow_s * 3.6;
            dd_add(&o, "lh", 1, lh);
            if (now - d->spd_t <= DD_LIVE_MS && d->v >= 5) dd_add(&o, "l100", 1, fmin(lh / d->v * 100, 99.9));
        }
        dd_add(&o, "trip_l", 2, d->ml / 1000.0);
        if (c->price > 0) {
            dd_add(&o, "trip_cost", 2, d->ml / 1000.0 * c->price);
            add(&o, "cur=%s\n", c->cur);
        }
    }
    if (d->b_n >= 2) add(&o, "brakes=%d\naccels=%d\n", d->brake.n, d->accel.n);
}

static const uint32_t dd_ids[] = { 0x220, 0x386, 0x2B0, 0x316, 0x200 };

static void dd_source(Source *s, Dd *d) {
    source_init(s);
    s->ids = dd_ids;
    s->nids = d->fuel ? 5 : 3;
    s->stamps = 1;
    s->sink = dd_sink;
    s->ctx = d;
}

static int dd_dir(void) {
    return open(env_or("IONIQAPP_RUNDIR", "/run/ioniqapp"), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
}

static void dd_remove(void) {
    int dfd = dd_dir();
    if (dfd < 0) return;
    (void)unlinkat(dfd, DD_FILE, 0);
    (void)unlinkat(dfd, DD_FILE ".n", 0);
    close(dfd);
}

static int cmd_drive(int fuel) {
    static Dd d;
    Source src;
    Conf conf;
    char buf[512];
    int64_t wrote = NEVER, heard = NEVER;
    int woke = 0, more = 0;

    catch_signals();
    dd_init(&d, fuel);
    dd_source(&src, &d);
    conf_init(&conf);
    dd_remove();
    while (!g_stop) {
        int64_t now = now_ms();
        int n = source_drain(&src, now);
        if (n > 0) heard = now = now_ms();
        /* Once more after the last frame, without the live values */
        int live = heard != NEVER && now - heard < DD_SILENT_MS;
        if ((live || more) && now - wrote >= 1000) {
            settings_reload(&conf);
            int dfd = dd_dir();
            if (dfd >= 0) {
                dd_format(&d, &conf, now, buf, sizeof(buf));
                (void)write_at(dfd, DD_FILE, "*", buf, 0);
                close(dfd);
            }
            wrote = now;
            more = live;
        }
        /* Woken for nothing (socket error): plain sleep this time, so it can never spin */
        int fd = (n == 0 && !woke) ? src.fd : -1;
        woke = nap(fd, live ? 500 : 5000);
    }
    dd_remove();
    return 0;
}

/* For the log export: what the frames of three seconds say, to compare it with the car */
static int cmd_drive_once(int fuel) {
    static Dd d;
    Source src;
    Conf conf;
    char buf[512];
    dd_init(&d, fuel);
    dd_source(&src, &d);
    conf_init(&conf);
    settings_reload(&conf);
    int64_t now = now_ms(), end = now + 3000;
    int n = 0;
    do {
        now = now_ms();
        n += source_drain(&src, now);
        (void)nap(-1, 250);
    } while (now < end);
    dd_format(&d, &conf, now, buf, sizeof(buf));
    printf("frames=%d\n%s", n, buf);
    if (d.dyn_t != NEVER) printf("0x220 lon=%.2f lat=%.2f yaw=%.2f brake=%.1f offset=%.2f,%.2f,%.2f\n",
                                 d.lon, d.lat, d.yaw, d.bar, d.b_lon, d.b_lat, d.b_yaw);
    if (d.spd_t != NEVER) printf("0x386 %.2f %.2f %.2f %.2f km/h\n", d.wheel[0], d.wheel[1], d.wheel[2], d.wheel[3]);
    if (d.steer_t != NEVER) printf("0x2B0 %.1f deg\n", d.steer);
    if (fuel) printf("0x200 flow=%.3f ml/s good=%ld bad=%ld rpm=%.0f\n", d.flow, d.good, d.bad, d.rpm);
    return 0;
}
