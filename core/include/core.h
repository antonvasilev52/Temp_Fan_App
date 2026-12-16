/*
 * Temperature & Fan App - C ABI between the Swift shell and the Zig core.
 *
 * The caller (Swift shell) owns all buffers; no allocation crosses the
 * boundary. Values at the boundary are floats in display units
 * (RPM, degC, W, MiB); scaled integers stay internal to the core.
 *
 * Every core_* function may be called from any thread: the core is
 * internally synchronized with one mutex. Functions never trap; on any
 * error they return 0 points or an unavailable flag.
 */
#ifndef CORE_H
#define CORE_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    SERIES_FAN_LEFT = 0,
    SERIES_FAN_RIGHT = 1,
    SERIES_CPU_TEMP = 2,
    SERIES_GPU_TEMP = 3,
    SERIES_POWER = 4,
    SERIES_MEM_USED = 5,
    SERIES_COUNT = 6
} CoreSeries;

typedef struct {
    uint8_t available[SERIES_COUNT]; /* 0 = no valid source */
    float   value[SERIES_COUNT];     /* latest, display units: RPM, degC, W, MiB */
    float   fan_max_rpm[2];          /* F0Mx, F1Mx; 0 if unknown */
    float   mem_total_mib;
    int64_t ts;                      /* unix seconds of the latest sample */
} CoreSnapshot;

typedef struct {
    int64_t ts;
    float mn, av, mx; /* raw tier: mn == av == mx */
} CorePoint;

typedef struct {
    int64_t from_ts, to_ts; /* [from_ts, to_ts) */
    uint8_t kind;           /* 1 = Mac asleep (gray), 2 = no data (lighter) */
} CoreSpan;

/* 0 = ok; some sensors may still be unavailable.
 * THERMO_MOCK=1 in the environment switches to synthetic sensor data
 * (including a fake sleep gap) for UI/database development and testing. */
int    core_init(const char *db_path);

/* Flush, write app-quit event (4), close the database. */
void   core_shutdown(void);

/* Sample all sensors and append one timestamped record to the write buffer. */
void   core_tick(int64_t now_unix);

/* Buffer -> SQLite (one transaction), rollups, retention (at most hourly). */
void   core_flush(int64_t now_unix);

/* Flush + will-sleep event (1). Synchronous, fast (milliseconds). */
void   core_on_will_sleep(int64_t now_unix);

/* Did-wake event (2) + immediate tick. */
void   core_on_did_wake(int64_t now_unix);

void   core_snapshot(CoreSnapshot *out);

/* Points of one series in [from_ts, to_ts), ascending ts. Picks the finest
 * tier covering the range (raw <= 48 h, min1 <= 35 d, else hour1), buckets in
 * SQL so at most ~max_points rows come back, and merges the unflushed write
 * buffer. Returns the number of points written (never more than cap). */
size_t core_query(CoreSeries s, int64_t from_ts, int64_t to_ts, size_t max_points,
                  CorePoint *out, size_t cap);

/* Gap spans in [from_ts, to_ts): 1 = asleep (from the events table),
 * 2 = any other data gap longer than 2.5x the sample interval
 * (e.g. the app was not running). Returns the number of spans written. */
size_t core_gaps(int64_t from_ts, int64_t to_ts, CoreSpan *out, size_t cap);

#ifdef __cplusplus
}
#endif

#endif /* CORE_H */
