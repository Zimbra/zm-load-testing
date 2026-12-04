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
