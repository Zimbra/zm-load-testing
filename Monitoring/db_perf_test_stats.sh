#!/bin/bash
# ==============================================================================
# Script: db_perf_test_stats.sh
# Purpose: Capture & compare DB metrics, sharded cred_store activity (mboxgroup1..100),
#          and OS I/O for Performance Runs.
# Run as: zimbra user on mailstore nodes
# Usage:
#   1. ./db_perf_test_stats.sh before
#      (Run JMeter test)
#      ./db_perf_test_stats.sh after
#   2. ./db_perf_test_stats.sh last <minutes>                (e.g., ./db_perf_test_stats.sh last 60)
#   3. ./db_perf_test_stats.sh range <start_UTC> <end_UTC>   (e.g., 05:30:00 07:30:00)
# ==============================================================================

STATE_DIR="/tmp/zm_perf_snapshots"
mkdir -p "$STATE_DIR"
BEFORE_FILE="$STATE_DIR/db_snapshot_before.txt"
AFTER_FILE="$STATE_DIR/db_snapshot_after.txt"
MYSQL_CSV="/opt/zimbra/zmstat/mysql.csv"
IO_CSV="/opt/zimbra/zmstat/io.csv"

# ------------------------------------------------------------------------------
# MySQL connection resolver
# ------------------------------------------------------------------------------
get_mysql_auth() {
    if mysql zimbra -e "SELECT 1;" >/dev/null 2>&1; then
        echo ""
    else
        local sock=$(zmlocalconfig -m nokey mysql_socket 2>/dev/null)
        local pwd=$(zmlocalconfig -m nokey zimbra_mysql_password 2>/dev/null)
        [ -z "$pwd" ] && pwd=$(zmlocalconfig -m nokey mysql_root_password 2>/dev/null)
        if [ -n "$sock" ] && [ -n "$pwd" ]; then
            echo "--socket=${sock} -u zimbra -p${pwd}"
        else
            echo "ERROR: Unable to connect to MySQL as zimbra user." >&2
            exit 1
        fi
    fi
}
MYSQL_AUTH=$(get_mysql_auth)
MYSQL_RUN="mysql ${MYSQL_AUTH} -N -s"

# Discover active mboxgroup shards that contain cred_store
get_shards() {
    $MYSQL_RUN -e "
        SELECT DISTINCT table_schema 
        FROM information_schema.tables 
        WHERE table_schema LIKE 'mboxgroup%' AND table_name = 'cred_store'
        ORDER BY CAST(SUBSTRING(table_schema, 10) AS UNSIGNED);
    " 2>/dev/null
}

take_snapshot() {
    local target_file="$1"
    local now_epoch=$(date +%s)
    local now_human=$(date '+%Y-%m-%d %H:%M:%S %Z')
    local shard_dbs=$(get_shards)

    echo "Taking snapshot to $target_file at $now_human..."

    {
        echo "EPOCH $now_epoch"
        echo "TIMESTAMP $now_human"
        
        # 1. Global status metrics
        $MYSQL_RUN zimbra -e "
        SHOW GLOBAL STATUS WHERE Variable_name IN (
            'Questions', 'Com_select', 'Com_insert', 'Com_update', 'Com_delete', 'Com_commit', 'Com_rollback',
            'Threads_connected', 'Threads_running', 'Max_used_connections',
            'Innodb_row_lock_waits', 'Innodb_row_lock_time', 'Innodb_row_lock_current_waits',
            'Innodb_os_log_fsyncs', 'Innodb_data_fsyncs',
            'Innodb_buffer_pool_read_requests', 'Innodb_buffer_pool_reads',
            'Innodb_rows_read', 'Innodb_rows_updated', 'Innodb_rows_inserted'
        );"

        # 2. Table Footprint across all mboxgroup shards
        $MYSQL_RUN zimbra -e "
        SELECT 'cred_store_data_mb', IFNULL(ROUND(SUM(data_length) / 1048576, 2), 0)
        FROM information_schema.TABLES WHERE table_schema LIKE 'mboxgroup%' AND table_name='cred_store';
        SELECT 'cred_store_index_mb', IFNULL(ROUND(SUM(index_length) / 1048576, 2), 0)
        FROM information_schema.TABLES WHERE table_schema LIKE 'mboxgroup%' AND table_name='cred_store';
        "

        # 3. Stream sharded cred_store metrics via a single in-memory temporary table
        {
            cat << 'EOF'
CREATE TEMPORARY TABLE tmp_cs (
    client_instance_id VARCHAR(255),
    refresh_token_version INT,
    refresh_token_expires_at BIGINT,
    created_at BIGINT
) ENGINE=MEMORY;
EOF
            for db in $shard_dbs; do
                echo "INSERT INTO tmp_cs SELECT client_instance_id, refresh_token_version, refresh_token_expires_at, created_at FROM ${db}.cred_store;"
            done

            cat << 'EOF'
SET @ts_mult = (SELECT IF(IFNULL(MAX(created_at), 0) > 100000000000, 1000, 1) FROM tmp_cs);

SELECT 'cred_store_total_rows', COUNT(*) FROM tmp_cs;
SELECT 'cred_store_distinct_devices', COUNT(DISTINCT client_instance_id) FROM tmp_cs;
SELECT 'cred_store_max_version', IFNULL(MAX(refresh_token_version), 0) FROM tmp_cs;
SELECT 'cred_store_avg_version', IFNULL(ROUND(AVG(refresh_token_version), 2), 0) FROM tmp_cs;
SELECT 'cred_store_active_tokens', IFNULL(SUM(CASE WHEN refresh_token_expires_at > UNIX_TIMESTAMP() * @ts_mult THEN 1 ELSE 0 END), 0) FROM tmp_cs;
SELECT 'cred_store_expired_tokens', IFNULL(SUM(CASE WHEN refresh_token_expires_at <= UNIX_TIMESTAMP() * @ts_mult THEN 1 ELSE 0 END), 0) FROM tmp_cs;
EOF
        } | $MYSQL_RUN zimbra

    } > "$target_file"

    echo "Snapshot saved."
}

compare_snapshots() {
    local b_file="$1"
    local a_file="$2"

    if [ ! -f "$b_file" ] || [ ! -f "$a_file" ]; then
        echo "Error: Both snapshots ($b_file and $a_file) are required."
        exit 1
    fi

    awk '
    FNR==NR {
        val_before[$1] = $2;
        next;
    }
    {
        val_after[$1] = $2;
    }
    END {
        duration = val_after["EPOCH"] - val_before["EPOCH"];
        if (duration <= 0) duration = 1;

        # Helper calculation functions
        delta_q   = val_after["Questions"] - val_before["Questions"];
        delta_u   = val_after["Com_update"] - val_before["Com_update"];
        delta_i   = val_after["Com_insert"] - val_before["Com_insert"];
        delta_s   = val_after["Com_select"] - val_before["Com_select"];
        delta_c   = val_after["Com_commit"] - val_before["Com_commit"];
        delta_fs  = val_after["Innodb_os_log_fsyncs"] - val_before["Innodb_os_log_fsyncs"];
        
        delta_lw  = val_after["Innodb_row_lock_waits"] - val_before["Innodb_row_lock_waits"];
        delta_lt  = val_after["Innodb_row_lock_time"] - val_before["Innodb_row_lock_time"];
        avg_lock  = (delta_lw > 0) ? (delta_lt / delta_lw) : 0;

        delta_req = val_after["Innodb_buffer_pool_read_requests"] - val_before["Innodb_buffer_pool_read_requests"];
        delta_rd  = val_after["Innodb_buffer_pool_reads"] - val_before["Innodb_buffer_pool_reads"];
        bp_hit    = (delta_req > 0) ? (1.0 - (delta_rd / delta_req)) * 100.0 : 100.0;

        # cred_store deltas across all shards
        new_rows  = val_after["cred_store_total_rows"] - val_before["cred_store_total_rows"];
        new_devs  = val_after["cred_store_distinct_devices"] - val_before["cred_store_distinct_devices"];

        printf "\n===============================================================================\n";
        printf "                 TEST EXECUTION PERFORMANCE DELTA REPORT                       \n";
        printf "===============================================================================\n";
        printf "Start Time              : %s\n", val_before["TIMESTAMP"];
        printf "End Time                : %s\n", val_after["TIMESTAMP"];
        printf "Duration                : %d seconds (~%.2f hours)\n", duration, duration/3600;
        printf "-------------------------------------------------------------------------------\n";
        printf "--- THROUGHPUT & TRANSACTIONS ---\n";
        printf "Total Queries (QPS)     : %-10d | Rate: %8.2f /sec\n", delta_q, delta_q/duration;
        printf "Com_update (Token writes): %-10d | Rate: %8.2f /sec\n", delta_u, delta_u/duration;
        printf "Com_insert              : %-10d | Rate: %8.2f /sec\n", delta_i, delta_i/duration;
        printf "Com_select              : %-10d | Rate: %8.2f /sec\n", delta_s, delta_s/duration;
        printf "Com_commit              : %-10d | Rate: %8.2f /sec\n", delta_c, delta_c/duration;
        printf "\n--- CONCURRENCY & LOCK CONTENTION ---\n";
        printf "Peak Running Threads    : %-10s\n", val_after["Threads_running"];
        printf "Active Connected Threads: %-10s | Max Used: %s\n", val_after["Threads_connected"], val_after["Max_used_connections"];
        printf "Row Lock Waits          : %-10d | Total Wait Time: %d ms\n", delta_lw, delta_lt;
        printf "Avg Row Lock Wait Time  : %8.2f ms\n", avg_lock;
        printf "\n--- BUFFER POOL & DISK I/O ---\n";
        printf "Redo Log Fsyncs (Commits): %-10d | Rate: %8.2f /sec\n", delta_fs, delta_fs/duration;
        printf "Buffer Pool Hit Ratio   : %8.4f %%\n", bp_hit;
        printf "Physical Disk Reads     : %-10d\n", delta_rd;
        printf "\n--- CRED_STORE SHARDED TABLE ACTIVITY (mboxgroup1..100) ---\n";
        printf "Total Persisted Tokens  : Before: %-8s After: %-8s (Net Change: %+d)\n", val_before["cred_store_total_rows"], val_after["cred_store_total_rows"], new_rows;
        printf "Distinct Devices        : Before: %-8s After: %-8s (Net Change: %+d)\n", val_before["cred_store_distinct_devices"], val_after["cred_store_distinct_devices"], new_devs;
        printf "Max Token Version       : Before: %-8s After: %-8s\n", val_before["cred_store_max_version"], val_after["cred_store_max_version"];
        printf "Avg Token Version       : Before: %-8s After: %-8s\n", val_before["cred_store_avg_version"], val_after["cred_store_avg_version"];
        printf "Active Tokens (Current) : %-8s | Expired Tokens: %s\n", val_after["cred_store_active_tokens"], val_after["cred_store_expired_tokens"];
        printf "Table Size (Data/Index) : %s MB / %s MB\n", val_after["cred_store_data_mb"], val_after["cred_store_index_mb"];
        printf "===============================================================================\n\n";
    }' "$b_file" "$a_file"
}

# Mode selection
case "$1" in
    before)
        take_snapshot "$BEFORE_FILE"
        printf "\n[OK] Baseline recorded. Start your JMeter test now.\n"
        printf "When the test completes, run: $0 after\n\n"
        ;;
    after)
        if [ ! -f "$BEFORE_FILE" ]; then
            echo "Error: Baseline snapshot not found at $BEFORE_FILE. Did you run '$0 before' first?"
            exit 1
        fi
        take_snapshot "$AFTER_FILE"
        compare_snapshots "$BEFORE_FILE" "$AFTER_FILE"
        ;;
    last)
        MINUTES=${2:-60}
        SAMPLES=$(( MINUTES * 2 )) # 30s per sample
        echo "Analyzing last $MINUTES minutes ($SAMPLES zmstat samples)..."
        (head -n 1 "$MYSQL_CSV"; tail -n "$SAMPLES" "$MYSQL_CSV") | awk -F',' '
        NR==1 { for(i=1; i<=NF; i++) { gsub(/^[ \t]+|[ \t]+$/, "", $i); col[$i] = i; } next }
        {\
            if (count == 0) {
                first_time    = $col["timestamp"];
                first_q       = $col["Questions"];
                first_u       = $col["Com_update"];
                first_l_waits = $col["Innodb_row_lock_waits"];
                first_l_time  = $col["Innodb_row_lock_time"];
                first_fsync   = $col["Innodb_os_log_fsyncs"];
                first_bp_req  = $col["Innodb_buffer_pool_read_requests"];
                first_bp_phys = $col["Innodb_buffer_pool_reads"];
            }
            last_time    = $col["timestamp"];
            last_q       = $col["Questions"];
            last_u       = $col["Com_update"];
            last_l_waits = $col["Innodb_row_lock_waits"];
            last_l_time  = $col["Innodb_row_lock_time"];
            last_fsync   = $col["Innodb_os_log_fsyncs"];
            last_bp_req  = $col["Innodb_buffer_pool_read_requests"];
            last_bp_phys = $col["Innodb_buffer_pool_reads"];
            if ($col["Threads_running"] > peak_tr) peak_tr = $col["Threads_running"];
            if ($col["Threads_connected"] > peak_tc) peak_tc = $col["Threads_connected"];
            count++;
        }
        END {
            if (count < 2) { print "Not enough zmstat rows."; exit; }
            dur = count * 30;
            d_q = last_q - first_q; d_u = last_u - first_u;
            d_lw = last_l_waits - first_l_waits; d_lt = last_l_time - first_l_time;
            d_fs = last_fsync - first_fsync;
            d_req = last_bp_req - first_bp_req; d_rd = last_bp_phys - first_bp_phys;
            avg_lock = (d_lw > 0) ? (d_lt / d_lw) : 0;
            bp_hit = (d_req > 0) ? (1.0 - (d_rd / d_req)) * 100.0 : 100.0;
            printf "\n================ ZMSTAT SUMMARY (Last %d min: %s to %s) ================\n", dur/60, first_time, last_time;
            printf "QPS Rate             : %8.2f /sec (Total: %d)\n", d_q/dur, d_q;
            printf "Com_update Rate      : %8.2f /sec (Total: %d)\n", d_u/dur, d_u;
            printf "Peak Running Threads : %d | Peak Connected: %d\n", peak_tr, peak_tc;
            printf "Row Lock Waits       : %d (Avg Wait: %.2f ms)\n", d_lw, avg_lock;
            printf "Redo Log Fsyncs      : %8.2f /sec (Total: %d)\n", d_fs/dur, d_fs;
            printf "Buffer Pool Hit Ratio: %.4f %%\n", bp_hit;
            printf "=========================================================================\n\n";
        }'
        ;;
    range)
        START_UTC="$2"
        END_UTC="$3"
        if [ -z "$START_UTC" ] || [ -z "$END_UTC" ]; then
            echo "Usage: $0 range <START_UTC_HH:MM:SS> <END_UTC_HH:MM:SS>"
            echo "Example: $0 range 04:30:00 06:30:00"
            exit 1
        fi
        awk -F',' -v start="$START_UTC" -v end="$END_UTC" '
        NR==1 { for(i=1; i<=NF; i++) { gsub(/^[ \t]+|[ \t]+$/, "", $i); col[$i] = i; } next }
        {\
            t = $col["timestamp"];
            sub(/^.* /, "", t);
            if (t >= start && t <= end) {
                if (count == 0) {
                    first_time    = $col["timestamp"];
                    first_q       = $col["Questions"];
                    first_u       = $col["Com_update"];
                    first_l_waits = $col["Innodb_row_lock_waits"];
                    first_l_time  = $col["Innodb_row_lock_time"];
                    first_fsync   = $col["Innodb_os_log_fsyncs"];
                    first_bp_req  = $col["Innodb_buffer_pool_read_requests"];
                    first_bp_phys = $col["Innodb_buffer_pool_reads"];
                }
                last_time    = $col["timestamp"];
                last_q       = $col["Questions"];
                last_u       = $col["Com_update"];
                last_l_waits = $col["Innodb_row_lock_waits"];
                last_l_time  = $col["Innodb_row_lock_time"];
                last_fsync   = $col["Innodb_os_log_fsyncs"];
                last_bp_req  = $col["Innodb_buffer_pool_read_requests"];
                last_bp_phys = $col["Innodb_buffer_pool_reads"];
                if ($col["Threads_running"] > peak_tr) peak_tr = $col["Threads_running"];
                if ($col["Threads_connected"] > peak_tc) peak_tc = $col["Threads_connected"];
                count++;
            }
        }
        END {
            if (count < 2) { print "No rows matched time range " start " to " end; exit; }
            dur = count * 30;
            d_q = last_q - first_q; d_u = last_u - first_u;
            d_lw = last_l_waits - first_l_waits; d_lt = last_l_time - first_l_time;
            d_fs = last_fsync - first_fsync;
            d_req = last_bp_req - first_bp_req; d_rd = last_bp_phys - first_bp_phys;
            avg_lock = (d_lw > 0) ? (d_lt / d_lw) : 0;
            bp_hit = (d_req > 0) ? (1.0 - (d_rd / d_req)) * 100.0 : 100.0;
            printf "\n================ ZMSTAT RANGE SUMMARY (%s to %s) ================\n", first_time, last_time;
            printf "Duration             : %d sec (~%.2f hours across %d samples)\n", dur, dur/3600, count;
            printf "QPS Rate             : %8.2f /sec (Total: %d)\n", d_q/dur, d_q;
            printf "Com_update Rate      : %8.2f /sec (Total: %d)\n", d_u/dur, d_u;
            printf "Peak Running Threads : %d | Peak Connected: %d\n", peak_tr, peak_tc;
            printf "Row Lock Waits       : %d (Avg Wait: %.2f ms)\n", d_lw, avg_lock;
            printf "Redo Log Fsyncs      : %8.2f /sec (Total: %d)\n", d_fs/dur, d_fs;
            printf "Buffer Pool Hit Ratio: %.4f %%\n", bp_hit;
            printf "=========================================================================\n\n";
        }' "$MYSQL_CSV"
        ;;
    *)
        echo "Usage:"
        echo "  $0 before                 # Run right before starting test"
        echo "  $0 after                  # Run right after test finishes"
        echo "  $0 last <minutes>         # Inspect last N minutes (e.g. $0 last 60)"
        echo "  $0 range <HH:MM:SS> <HH:MM:SS> # Inspect explicit UTC range"
        exit 1
        ;;
esac
