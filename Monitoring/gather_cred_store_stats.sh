#!/bin/bash
# ==============================================================================
# Script: gather_cred_store_stats.sh
# Purpose: Gathers sharded cred_store analytics (mboxgroup1..100) and global DB stats
# Usage: ./gather_cred_store_stats.sh [optional_output_file]
# Run as: zimbra user on mailstore nodes
# ==============================================================================

OUTPUT_FILE=${1:-"cred_store_db_stats_$(date +%Y%m%d_%H%M%S).txt"}

# ------------------------------------------------------------------------------
# 1. Connection & Authentication Setup
# ------------------------------------------------------------------------------
MYSQL_AUTH=""

if ! mysql zimbra -e "SELECT 1;" >/dev/null 2>&1; then
    MYSQL_SOCK=$(zmlocalconfig -m nokey mysql_socket 2>/dev/null)
    MYSQL_PWD=$(zmlocalconfig -m nokey zimbra_mysql_password 2>/dev/null)
    [ -z "$MYSQL_PWD" ] && MYSQL_PWD=$(zmlocalconfig -m nokey mysql_root_password 2>/dev/null)
    
    if [ -n "$MYSQL_SOCK" ] && [ -n "$MYSQL_PWD" ]; then
        MYSQL_AUTH="--socket=${MYSQL_SOCK} -u zimbra -p${MYSQL_PWD}"
    else
        echo "ERROR: Unable to connect to MySQL as zimbra user. Check permissions." >&2
        exit 1
    fi
fi

# Clean output for internal variable discovery (NO borders, NO headers)
MYSQL_RAW="mysql ${MYSQL_AUTH} -B -N"

# Formatted table output for reports
MYSQL_TABLE="mysql ${MYSQL_AUTH} -t"

# ------------------------------------------------------------------------------
# 2. Discover Active Shards
# ------------------------------------------------------------------------------
SHARD_DBS=$($MYSQL_RAW -e "
    SELECT DISTINCT table_schema 
    FROM information_schema.tables 
    WHERE table_schema LIKE 'mboxgroup%' AND table_name = 'cred_store'
    ORDER BY CAST(SUBSTRING(table_schema, 10) AS UNSIGNED);
" 2>/dev/null)

if [ -z "$SHARD_DBS" ]; then
    echo "ERROR: No mboxgroup databases found with 'cred_store' table on $(hostname -f)." >&2
    exit 1
fi

TOTAL_SHARDS=$(echo "$SHARD_DBS" | wc -w)

# Header
{
  echo "======================================================================="
  echo "      ZIMBRA CRED_STORE & DATABASE PERFORMANCE SNAPSHOT               "
  echo "  Timestamp: $(date '+%Y-%m-%d %H:%M:%S %Z')                           "
  echo "  Host:      $(hostname -f)                                            "
  echo "  Shards:    mboxgroup1 .. mboxgroup100 (Active: ${TOTAL_SHARDS} shards)"
  echo "======================================================================="
} | tee "$OUTPUT_FILE"

# ------------------------------------------------------------------------------
# 3. [1/6] Table Footprint & Storage Sizing Across All Shards
# ------------------------------------------------------------------------------
printf "\n[1/6] Table Footprint & Storage Sizing (Aggregated across all mboxgroups)\n" | tee -a "$OUTPUT_FILE"
echo "-----------------------------------------------------------------------" | tee -a "$OUTPUT_FILE"
$MYSQL_TABLE -e "
SELECT 
    COUNT(table_schema) AS 'Shards with cred_store',
    SUM(table_rows) AS 'Estimated Total Rows',
    ROUND(SUM(data_length) / (1024 * 1024), 2) AS 'Total Data Size (MB)',
    ROUND(SUM(index_length) / (1024 * 1024), 2) AS 'Total Index Size (MB)',
    ROUND(SUM(data_length + index_length) / (1024 * 1024), 2) AS 'Total Footprint (MB)',
    ROUND(SUM(data_free) / (1024 * 1024), 2) AS 'Fragmented Space (MB)'
FROM information_schema.TABLES
WHERE table_schema LIKE 'mboxgroup%' AND table_name = 'cred_store';
" | tee -a "$OUTPUT_FILE"

# ------------------------------------------------------------------------------
# 4. [2/6 - 5/6] Single Session Analytics (No Subquery Table Reopen)
# ------------------------------------------------------------------------------
{
    # Session-scoped temporary table
    cat << 'EOF'
CREATE TEMPORARY TABLE tmp_cred_store_snapshot (
    shard_db VARCHAR(32),
    client_instance_id VARCHAR(255),
    mailbox_id INT,
    refresh_token_version INT,
    refresh_token_expires_at BIGINT,
    created_at BIGINT,
    updated_at BIGINT
) ENGINE=MEMORY;
EOF

    # Dynamically inject inserts across all discovered shards
    for db in $SHARD_DBS; do
        echo "INSERT INTO tmp_cred_store_snapshot SELECT '${db}', client_instance_id, mailbox_id, refresh_token_version, refresh_token_expires_at, created_at, updated_at FROM ${db}.cred_store;"
    done

    # Run analytical sections safely using session variables
    cat << 'EOF'
-- Store total tokens and time multipliers in session variables (avoids Error 1137)
SET @total_tokens = (SELECT COUNT(*) FROM tmp_cred_store_snapshot);
SET @ts_mult = (SELECT IF(MAX(created_at) > 100000000000, 1000, 1) FROM tmp_cred_store_snapshot);
SET @ts_div  = (SELECT IF(MAX(created_at) > 100000000000, 1000, 1) FROM tmp_cred_store_snapshot);

-- [2/6] Session & Token Rotation Profile
SELECT 
    COUNT(*) AS total_persisted_tokens,
    COUNT(DISTINCT client_instance_id) AS distinct_devices,
    COUNT(DISTINCT mailbox_id) AS distinct_mailboxes,
    IFNULL(MIN(refresh_token_version), 0) AS min_token_version,
    IFNULL(MAX(refresh_token_version), 0) AS max_token_version,
    ROUND(IFNULL(AVG(refresh_token_version), 0), 2) AS avg_token_version
FROM tmp_cred_store_snapshot;

-- [3/6] Token Rotation Distribution (Uses @total_tokens variable instead of subquery)
SELECT 
    CASE 
        WHEN refresh_token_version = 0 THEN 'Version 0 (Unrotated Initial Token)'
        WHEN refresh_token_version = 1 THEN 'Version 1 (Initial / First Rotation)'
        WHEN refresh_token_version BETWEEN 2 AND 5 THEN 'Version 2-5 (Light Rotation)'
        WHEN refresh_token_version BETWEEN 6 AND 20 THEN 'Version 6-20 (Moderate Rotation)'
        ELSE 'Version > 20 (Heavy Rotation)'
    END AS rotation_tier,
    COUNT(*) AS token_count,
    CONCAT(ROUND(COUNT(*) * 100.0 / NULLIF(@total_tokens, 0), 2), '%') AS percentage
FROM tmp_cred_store_snapshot
GROUP BY rotation_tier
ORDER BY MIN(refresh_token_version) ASC;

-- [4/6] Active vs. Expired Token Counts
SELECT 
    SUM(CASE WHEN refresh_token_expires_at > UNIX_TIMESTAMP() * @ts_mult THEN 1 ELSE 0 END) AS active_tokens,
    SUM(CASE WHEN refresh_token_expires_at <= UNIX_TIMESTAMP() * @ts_mult THEN 1 ELSE 0 END) AS expired_tokens,
    FROM_UNIXTIME(MIN(created_at) / @ts_div) AS oldest_token_created,
    FROM_UNIXTIME(MAX(updated_at) / @ts_div) AS latest_token_updated
FROM tmp_cred_store_snapshot;

-- [5/6] Most Actively Updated Devices (Top 10 Hot Rows)
SELECT 
    shard_db,
    mailbox_id,
    client_instance_id,
    refresh_token_version,
    FROM_UNIXTIME(updated_at / @ts_div) AS last_updated
FROM tmp_cred_store_snapshot
ORDER BY refresh_token_version DESC, updated_at DESC
LIMIT 10;
EOF
} | $MYSQL_TABLE zimbra | tee -a "$OUTPUT_FILE"

# ------------------------------------------------------------------------------
# 5. [6/6] Global DB Read vs. Write Activity
# ------------------------------------------------------------------------------
printf "\n[6/6] Global DB Read vs. Write Activity\n" | tee -a "$OUTPUT_FILE"
echo "-----------------------------------------------------------------------" | tee -a "$OUTPUT_FILE"
$MYSQL_TABLE zimbra -e "
SHOW GLOBAL STATUS WHERE Variable_name IN (
    'Com_select',
    'Com_insert',
    'Com_update',
    'Com_delete',
    'Com_commit',
    'Com_rollback',
    'Innodb_rows_read',
    'Innodb_rows_inserted',
    'Innodb_rows_updated',
    'Innodb_rows_deleted',
    'Innodb_data_reads',
    'Innodb_data_writes',
    'Innodb_data_read',
    'Innodb_data_written',
    'Innodb_os_log_fsyncs',
    'Innodb_data_fsyncs'
);
" | tee -a "$OUTPUT_FILE"

printf "\n=======================================================================\n" | tee -a "$OUTPUT_FILE"
echo " Snapshot completed successfully! Output saved to: $OUTPUT_FILE" | tee -a "$OUTPUT_FILE"
echo "=======================================================================\n" | tee -a "$OUTPUT_FILE"
