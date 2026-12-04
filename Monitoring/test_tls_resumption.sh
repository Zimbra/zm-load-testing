#!/usr/bin/env bash
# test_tls_resumption.sh
# Usage:
#   ./test_tls_resumption.sh [TARGET] [CYCLE_TIME_SECS] [TOTAL_DURATION_SECS] [RELOAD_INTERVAL_SECS] [CSV_FILE]
# Example (1 hour test against 127.0.0.1:443 with 10s cycles):
#   ./test_tls_resumption.sh 127.0.0.1:443 10 3600 300 tls_resumption_1hr.csv

TARGET="${1:-127.0.0.1:443}"
CYCLE_TIME="${2:-10}"               # Duration of each openssl s_time sampling window in seconds
TOTAL_DURATION="${3:-3600}"         # Total test duration (3600s = 1 hour)
RELOAD_INTERVAL="${4:-0}"           # Seconds between NGINX reloads (0 = disabled)
CSV_FILE="${5:-tls_resumption_metrics_$(date +%Y%m%d_%H%M%S).csv}"

START_TIME=$SECONDS
END_TIME=$((SECONDS + TOTAL_DURATION))
LAST_RELOAD=$SECONDS
ITERATION=0

# Initialize CSV output
echo "timestamp,iteration,elapsed_sec,tls_ver,mode,connections,time_sec,conns_per_user_sec" > "$CSV_FILE"

echo "================================================================================"
echo " Starting TLS Handshake & Resumption Soak Test"
echo " Target           : $TARGET"
echo " Sampling Cycle   : ${CYCLE_TIME}s per probe"
echo " Total Duration   : ${TOTAL_DURATION}s ($(( TOTAL_DURATION / 60 )) minutes)"
echo " Reload Interval  : ${RELOAD_INTERVAL}s (0 = disabled)"
echo " Metrics Log      : $CSV_FILE"
echo "================================================================================"

trap 'echo -e "\n[!] Test aborted by user. Exiting..."; exit 0' SIGINT SIGTERM

run_probe() {
    local tls_flag="$1"
    local mode_flag="$2"
    local label_ver="$3"
    local label_mode="$4"

    local ts
    ts=$(date +"%Y-%m-%d %H:%M:%S")

    # Run openssl s_time
    local raw_output
    raw_output=$(openssl s_time -connect "$TARGET" "$tls_flag" "$mode_flag" -time "$CYCLE_TIME" 2>&1)

    # Extract connection metrics
    # Typical line: "5423 connections in 1.42s; 3819.01 connections/user sec, bytes read 0"
    local summary_line
    summary_line=$(echo "$raw_output" | grep "connections/user sec" | head -n 1)

    if [ -n "$summary_line" ]; then
        local conns
        local elapsed_t
        local rate

        conns=$(echo "$summary_line" | awk '{print $1}')
        elapsed_t=$(echo "$summary_line" | awk '{print $4}' | tr -d 's;')
        rate=$(echo "$summary_line" | awk '{print $5}')

        echo "$ts,$ITERATION,$((SECONDS - START_TIME)),$label_ver,$label_mode,$conns,$elapsed_t,$rate" >> "$CSV_FILE"
        printf "  %-7s | %-8s | %-6s conns | %-6ss | %-10s conns/user sec\n" "$label_ver" "$label_mode" "$conns" "$elapsed_t" "$rate"
    else
        echo "$ts,$ITERATION,$((SECONDS - START_TIME)),$label_ver,$label_mode,0,0,0" >> "$CSV_FILE"
        printf "  %-7s | %-8s | ERROR / CONNECTION FAILED\n" "$label_ver" "$label_mode"
    fi
}

while [ $SECONDS -lt $END_TIME ]; do
    ITERATION=$((ITERATION + 1))
    ELAPSED=$((SECONDS - START_TIME))
    REMAINING=$((END_TIME - SECONDS))

    echo ""
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] Iteration $ITERATION (Elapsed: ${ELAPSED}s / ${TOTAL_DURATION}s | Remaining: ${REMAINING}s)"

    # Check and trigger periodic graceful NGINX reload if configured
    if [ "$RELOAD_INTERVAL" -gt 0 ] && [ $((SECONDS - LAST_RELOAD)) -ge "$RELOAD_INTERVAL" ]; then
        echo "  --> Triggering periodic NGINX reload (Graceful worker rollover)..."
        sudo nginx -s reload 2>/dev/null || true
        LAST_RELOAD=$SECONDS
    fi

    # 1. TLS 1.3 - Resumed vs Full
    run_probe "-tls1_3" "-reuse" "TLS1.3" "Resumed"
    run_probe "-tls1_3" "-new"   "TLS1.3" "Full"

    # 2. TLS 1.2 - Resumed vs Full
    run_probe "-tls1_2" "-reuse" "TLS1.2" "Resumed"
    run_probe "-tls1_2" "-new"   "TLS1.2" "Full"
done

echo ""
echo "================================================================================"
echo " Soak Test Complete!"
echo " Total Elapsed Time : $((SECONDS - START_TIME)) seconds"
echo " Total Iterations   : $ITERATION"
echo " Output Log File    : $CSV_FILE"
echo "================================================================================"
