# NGINX Performance & TLS Test Scripts

Two Bash helpers for monitoring and soak-testing an NGINX server (e.g. the one fronting Zimbra).

| Script | Purpose |
|---|---|
| `nginx_perf_monitor.sh` | Samples NGINX process, socket and `stub_status` metrics into a CSV |
| `test_tls_resumption.sh` | Soak-tests TLS 1.3/1.2 full handshakes vs. session resumption, optionally with periodic reloads |

Make them executable first: `chmod +x nginx_perf_monitor.sh test_tls_resumption.sh`

---

## 1. `nginx_perf_monitor.sh`

Every interval it records worker count/PIDs, aggregate worker CPU and RSS, open file descriptors, TCP socket states, and `stub_status` counters. It prints an `ALERT` when the worker PID set changes (reload or crash) and a warning if the master process isn't found. Stop with `Ctrl+C`.

### Usage

```bash
./nginx_perf_monitor.sh [OUTPUT_CSV] [INTERVAL_SECS] [STUB_STATUS_URL]
```

| Argument | Default | Description |
|---|---|---|
| `OUTPUT_CSV` | `nginx_metrics_<timestamp>.csv` | Output file |
| `INTERVAL_SECS` | `2` | Sampling interval |
| `STUB_STATUS_URL` | `http://127.0.0.1:8080/nginx_status` | NGINX `stub_status` endpoint |

```bash
./nginx_perf_monitor.sh                                   # defaults
./nginx_perf_monitor.sh nginx.csv 5                       # 5s interval
./nginx_perf_monitor.sh nginx.csv 1 http://127.0.0.1:8080/nginx_status
```

### CSV columns

`timestamp, master_pid, worker_count, worker_pids, total_worker_cpu_pct, total_worker_rss_kb, max_worker_rss_kb, total_worker_fds, tcp_estab, tcp_timewait, tcp_closewait, stub_active, stub_reading, stub_writing, stub_waiting, stub_handled_reqs`

### Requirements

- **Linux** (uses `/proc`, `ss`, and GNU `ps --no-headers`); not macOS-compatible
- `pgrep`, `ps`, `ss`, `awk`, `curl`
- Run as root (or the nginx user) to read worker `/proc/<pid>/fd`
- `stub_status` enabled in NGINX, e.g.:

```nginx
server {
    listen 127.0.0.1:8080;
    location /nginx_status { stub_status; allow 127.0.0.1; deny all; }
}
```

If `stub_status` is unreachable, those fields are recorded as `0`.

---

## 2. `test_tls_resumption.sh`

Each iteration runs four `openssl s_time` probes of `CYCLE_TIME` seconds: TLS 1.3 resumed (`-reuse`), TLS 1.3 full (`-new`), TLS 1.2 resumed, TLS 1.2 full. Comparing connections/sec shows the benefit of session resumption and how it holds up across NGINX reloads.

### Usage

```bash
./test_tls_resumption.sh [TARGET] [CYCLE_TIME_SECS] [TOTAL_DURATION_SECS] [RELOAD_INTERVAL_SECS] [CSV_FILE]
```

| Argument | Default | Description |
|---|---|---|
| `TARGET` | `127.0.0.1:443` | `host:port` to test |
| `CYCLE_TIME_SECS` | `10` | Length of each probe |
| `TOTAL_DURATION_SECS` | `3600` | Total test length |
| `RELOAD_INTERVAL_SECS` | `0` | Run `sudo nginx -s reload` this often (`0` = disabled) |
| `CSV_FILE` | `tls_resumption_metrics_<timestamp>.csv` | Output file |

```bash
# 1 hour, 10s probes, reload NGINX every 5 minutes
./test_tls_resumption.sh 127.0.0.1:443 10 3600 300 tls_resumption_1hr.csv

# Quick 2-minute check, no reloads
./test_tls_resumption.sh mail.example.com:443 10 120
```

### CSV columns

`timestamp, iteration, elapsed_sec, tls_ver, mode, connections, time_sec, conns_per_user_sec`

Failed probes are logged with zeros.

### Requirements

- `openssl` with `s_time` and TLS 1.3 support
- `sudo` access to `nginx -s reload` (only if reloads are enabled) and run on the NGINX host
- `Ctrl+C` aborts cleanly

---

## Running together

Run both in separate terminals for a correlated view of resource usage during TLS load and reloads:

```bash
./nginx_perf_monitor.sh nginx_metrics.csv 2 &
./test_tls_resumption.sh 127.0.0.1:443 10 3600 300 tls.csv
kill %1
```

Compare the CSV timestamps to see worker PID changes (reloads) against resumption rates.

---

# DB Performance Stats Collection Scripts

## 1. `db_perf_test_stats.sh`

Captures and compares MySQL/MariaDB global status metrics and sharded `cred_store` activity (`mboxgroup1..100`) before and after a load test, or summarizes `/opt/zimbra/zmstat/mysql.csv` over a recent or explicit UTC time window.

### Usage

```bash
./db_perf_test_stats.sh before
./db_perf_test_stats.sh after
./db_perf_test_stats.sh last [MINUTES]
./db_perf_test_stats.sh range <START_UTC_HH:MM:SS> <END_UTC_HH:MM:SS>


# Zimbra DB Stats Scripts

Two Bash helpers for inspecting the sharded `cred_store` table (`mboxgroup1..100`) and MySQL activity on a Zimbra mailstore node. Intended for performance runs (e.g. JMeter) against token/refresh-token workloads.

## Prerequisites

- Run as the `zimbra` user on a mailstore node.
- `mysql` and `zmlocalconfig` on `PATH` (`/opt/zimbra/bin`).
- Connection: the scripts first try `mysql zimbra`. If that fails, they fall back to the socket and password from `zmlocalconfig` (`mysql_socket`, `zimbra_mysql_password`, or `mysql_root_password`).
- `db_perf_test_stats.sh last|range` also needs zmstat data in `/opt/zimbra/zmstat/mysql.csv`.

---

## 2. `gather_cred_store_stats.sh`

One-off snapshot of `cred_store` analytics and global DB activity.

```bash
./gather_cred_store_stats.sh [output_file]
```

Default output file: `cred_store_db_stats_<YYYYmmdd_HHMMSS>.txt`. Output is also printed to the console.

| Section | Content |
|---|---|
| 1/6 | Footprint across all shards: shard count, estimated rows, data/index size, fragmented space |
| 2/6 | Token profile: total tokens, distinct devices and mailboxes, min/max/avg token version |
| 3/6 | Rotation distribution tiers (version 0, 1, 2-5, 6-20, >20) with percentages |
| 4/6 | Active vs. expired tokens, oldest created and latest updated times |
| 5/6 | Top 10 most-rotated ("hot") device rows |
| 6/6 | Global counters: `Com_*`, `Innodb_rows_*`, data reads/writes, fsyncs |

How it works: discovers every `mboxgroup*` schema that has a `cred_store` table, copies the rows into one in-memory temporary table, and runs the analytics against it. Timestamps in seconds or milliseconds are detected automatically.

Exits with an error if MySQL is unreachable or no shard has `cred_store`.

Note: it reads every `cred_store` row, so it can be heavy on very large tables. Section 6/6 counters are cumulative since MySQL start, not per-test deltas.

Captures before/after snapshots and reports deltas, or summarises historic zmstat data.

```bash
./db_perf_test_stats.sh before                 # baseline, before the test
./db_perf_test_stats.sh after                  # snapshot + delta report
./db_perf_test_stats.sh last <minutes>         # e.g. last 60 (default 60)
./db_perf_test_stats.sh range <start> <end>    # UTC HH:MM:SS, e.g. 05:30:00 07:30:00
```

### Modes

- **`before` / `after`**: snapshots are stored in `/tmp/zm_perf_snapshots/` (`db_snapshot_before.txt`, `db_snapshot_after.txt`). `after` requires a prior `before` and prints a delta report.
- **`last <minutes>`**: summarises the most recent N minutes from `mysql.csv`.
- **`range <start> <end>`**: summarises the zmstat rows between two UTC times of day.

### Metrics reported

- **Throughput:** queries, updates, inserts, selects and commits, with per-second rates.
- **Concurrency and locks:** running and connected threads, row lock waits, average lock wait.
- **Buffer pool and I/O:** redo log fsyncs/sec, buffer pool hit ratio, physical reads (`before`/`after` mode only).
- **cred_store (before/after only):** total tokens, distinct devices, max and avg token version, active and expired tokens, table data and index size.


### Notes

- `last` and `range` assume zmstat samples every 30 seconds (duration = samples x 30s) and report peak threads and the other metrics from the selected window. `last` uses the last `minutes x 2` rows.
- `range` compares times of day only (no date), so it is not suitable for windows crossing midnight.
- Both need the `mysql.csv` columns `timestamp`, `Questions`, `Com_update`, `Innodb_row_lock_*`, `Innodb_os_log_fsyncs`, `Innodb_buffer_pool_*` and `Threads_*`.
- `IO_CSV` is defined in the script but not used.

---


