#!/usr/bin/env bash
# nginx_perf_monitor.sh
# Usage: ./nginx_perf_monitor.sh [OUTPUT_CSV] [INTERVAL_SECS] [STUB_STATUS_URL]

OUTPUT_CSV="${1:-nginx_metrics_$(date +%Y%m%d_%H%M%S).csv}"
INTERVAL="${2:-2}"
STATUS_URL="${3:-http://127.0.0.1:8080/nginx_status}"

# Header for metrics CSV
echo "timestamp,master_pid,worker_count,worker_pids,total_worker_cpu_pct,total_worker_rss_kb,max_worker_rss_kb,total_worker_fds,tcp_estab,tcp_timewait,tcp_closewait,stub_active,stub_reading,stub_writing,stub_waiting,stub_handled_reqs" > "$OUTPUT_CSV"

echo "Logging NGINX performance metrics to $OUTPUT_CSV (Sampling every ${INTERVAL}s)..."
echo "Press [CTRL+C] to stop."

PREV_PIDS=""

while true; do
    TS=$(date +"%Y-%m-%d %H:%M:%S")

    # Find master PID
    MASTER_PID=$(pgrep -f "nginx: master process" | head -n 1)
    if [ -z "$MASTER_PID" ]; then
        echo "$TS: NGINX master process not found!"
        sleep "$INTERVAL"
        continue
    fi

    # Find worker PIDs
    WORKER_PIDS=$(pgrep -P "$MASTER_PID")
    WORKER_COUNT=$(echo "$WORKER_PIDS" | grep -c '^[0-9]')
    FORMATTED_PIDS=$(echo $WORKER_PIDS | tr '\n' ' ')

    # Detect worker restarts/crashes
    if [ -n "$PREV_PIDS" ] && [ "$FORMATTED_PIDS" != "$PREV_PIDS" ]; then
        echo "[$TS] ALERT: Worker PID change detected! Previous: [$PREV_PIDS] -> Current: [$FORMATTED_PIDS]"
    fi
    PREV_PIDS="$FORMATTED_PIDS"

    # Worker CPU & Memory aggregation
    TOTAL_CPU=0
    TOTAL_RSS=0
    MAX_RSS=0
    TOTAL_FDS=0

    if [ "$WORKER_COUNT" -gt 0 ]; then
        # Aggregate CPU & RSS via ps (RSS in KB)
        STATS=$(ps -p $(echo "$WORKER_PIDS" | tr '\n' ',') -o %cpu,rss --no-headers 2>/dev/null)
        while read -r cpu rss; do
            [ -z "$cpu" ] && continue
            TOTAL_CPU=$(awk "BEGIN {print $TOTAL_CPU + $cpu}")
            TOTAL_RSS=$((TOTAL_RSS + rss))
            if [ "$rss" -gt "$MAX_RSS" ]; then
                MAX_RSS="$rss"
            fi
        done <<< "$STATS"

        # Count open file descriptors across workers
        for pid in $WORKER_PIDS; do
            if [ -d "/proc/$pid/fd" ]; then
                FDS=$(ls -1 "/proc/$pid/fd" 2>/dev/null | wc -l)
                TOTAL_FDS=$((TOTAL_FDS + FDS))
            fi
        done
    fi

    # TCP socket statistics
    TCP_ESTAB=$(ss -tan state established | grep -c '^[0-9a-z]')
    TCP_TW=$(ss -tan state time-wait | grep -c '^[0-9a-z]')
    TCP_CW=$(ss -tan state close-wait | grep -c '^[0-9a-z]')

    # Fetch NGINX stub_status
    STUB_DATA=$(curl -s --max-time 1 "$STATUS_URL" 2>/dev/null)
    STUB_ACTIVE=$(echo "$STUB_DATA" | awk '/Active connections:/ {print $3}')
    STUB_READING=$(echo "$STUB_DATA" | awk '/Reading:/ {print $2}')
    STUB_WRITING=$(echo "$STUB_DATA" | awk '/Writing:/ {print $4}')
    STUB_WAITING=$(echo "$STUB_DATA" | awk '/Waiting:/ {print $6}')
    STUB_HANDLED=$(echo "$STUB_DATA" | awk 'NR==3 {print $3}')

    # Default missing stub fields
    STUB_ACTIVE=${STUB_ACTIVE:-0}
    STUB_READING=${STUB_READING:-0}
    STUB_WRITING=${STUB_WRITING:-0}
    STUB_WAITING=${STUB_WAITING:-0}
    STUB_HANDLED=${STUB_HANDLED:-0}

    # Write line
    echo "$TS,$MASTER_PID,$WORKER_COUNT,\"$FORMATTED_PIDS\",$TOTAL_CPU,$TOTAL_RSS,$MAX_RSS,$TOTAL_FDS,$TCP_ESTAB,$TCP_TW,$TCP_CW,$STUB_ACTIVE,$STUB_READING,$STUB_WRITING,$STUB_WAITING,$STUB_HANDLED" >> "$OUTPUT_CSV"

    sleep "$INTERVAL"
done
