#!/bin/bash

LOG_DIR="$PGDATA"/log
LOG_FILE_PATTERN="postgresql-*.log"
# bash sets HOSTNAME itself; the hostname binary is absent from the RHEL/CentOS
# Stream based images, and without it every pod would take the replica path below.
HOST="$HOSTNAME"
mkdir -p $PGDATA
chmod 0700 "$PGDATA"

# remove raft wal
rm -rf /var/pv/raftwal && rm -rf /var/pv/raftsnapshot

if [[ "${WALG_BASE_BACKUP_NAME:-0}" != "0" ]]; then
    echo "starting to restore from basebackup $WALG_BASE_BACKUP_NAME ..."
    wal-g backup-fetch $PGDATA $WALG_BASE_BACKUP_NAME
fi

# check postgresql veriosn
if [[ "$PITR_LSN" != "" ]]; then
  echo "Trying to restore upto lsn: $PITR_LSN commit-time: $PITR_TIME"
else
  echo "Trying to restore in time: "$PITR_TIME
fi

if [[ "$PG_MAJOR" == "11" ]]; then
    # ****************** Recovery config 11 **************************
    touch /tmp/recovery.conf
    echo "restore_command = 'wal-g wal-fetch %f %p'" >>/tmp/recovery.conf
    echo "standby_mode = on" >>/tmp/recovery.conf
    echo "trigger_file = '/run_scripts/tmp/pg-failover-trigger'" >>/tmp/recovery.conf # [ name whose presence ends recovery]
    if [[ "${PITR_TIME:-0}" != "latest" ]]; then
        echo "recovery_target_time = '$PITR_TIME'" >>/tmp/recovery.conf
    else
        echo "recovery_target_timeline = 'latest'" >>/tmp/recovery.conf
    fi
    if [[ "$HOST" =~ -0$ ]]; then
      echo "recovery_target_action = 'promote'" >>/tmp/recovery.conf
    else
      echo "recovery_target_action = 'pause'" >>/tmp/recovery.conf
    fi
    mv /tmp/recovery.conf "$PGDATA/recovery.conf"

    # setup postgresql.conf
    touch /tmp/postgresql.conf
    echo "wal_level = replica" >>/tmp/postgresql.conf
    echo "max_wal_senders = 90" >>/tmp/postgresql.conf # default is 10.  value must be less than max_connections minus superuser_reserved_connections. ref: https://www.postgresql.org/docs/11/runtime-config-replication.html#GUC-MAX-WAL-SENDERS

    echo "wal_keep_segments = 160" >>/tmp/postgresql.conf
    echo "wal_log_hints = on" >>/tmp/postgresql.conf
else
    # ****************** Recovery config 12, 13, 14 **************************
    touch $PGDATA/recovery.signal

    # setup postgresql.conf
    touch /tmp/postgresql.conf
    if [[ "${TDE_ENABLED:-false}" == "true" && "${TDE_ENCRYPT_WAL:-false}" == "true" ]] && command -v pg_tde_restore_encrypt >/dev/null 2>&1; then
      # archived WAL is plaintext (see archive_command); encrypt it with this server's own WAL key while replaying.
      # pg_tde_restore_encrypt stages every segment in a fresh directory under /dev/shm (64Mi in a pod) and wal-g
      # prefetches the next segments next to its destination file. Left alone, each call leaks up to a concurrency
      # worth of prefetched segments in its own staging directory and /dev/shm fills after a few segments. Use one
      # shared prefetch directory on the same tmpfs (wal-g consumes prefetched files with rename(), so it cannot
      # be on the data volume) and prefetch a single segment ahead.
      export WALG_PREFETCH_DIR=/dev/shm/wal-prefetch
      export WALG_DOWNLOAD_CONCURRENCY=1
      mkdir -p "$WALG_PREFETCH_DIR"
      echo "restore_command = 'pg_tde_restore_encrypt %f %p \"wal-g wal-fetch %%f %%p\"'" >>/tmp/postgresql.conf
    else
      echo "restore_command = 'wal-g wal-fetch %f %p'" >>/tmp/postgresql.conf
    fi
    if [[ "${PITR_TIME:-0}" != "latest" ]]; then
      if [[ "$PITR_LSN" != "" ]]; then
        echo "recovery_target_lsn = '$PITR_LSN'" >>/tmp/postgresql.conf
      else
        echo "recovery_target_time = '$PITR_TIME'" >>/tmp/postgresql.conf
      fi
    else
        echo "recovery_target_timeline = 'latest'" >>/tmp/postgresql.conf
    fi
    if [[ "$HOST" =~ -0$ ]]; then
      echo "recovery_target_action = 'promote'" >>/tmp/postgresql.conf
    else
      echo "recovery_target_action = 'pause'" >>/tmp/postgresql.conf
    fi
    echo "wal_level = replica" >>/tmp/postgresql.conf
    echo "max_wal_senders = 90" >>/tmp/postgresql.conf # default is 10.  value must be less than max_connections minus superuser_reserved_connections. ref: https://www.postgresql.org/docs/11/runtime-config-replication.html#GUC-MAX-WAL-SENDERS

    if [[ "$PG_MAJOR" == "12" ]]; then
      echo "wal_keep_segments = 160" >>/tmp/postgresql.conf
    else
      echo "wal_keep_size = 2560" >>/tmp/postgresql.conf
    fi
    echo "hot_standby = on" >>/tmp/postgresql.conf
    echo "wal_log_hints = on" >>/tmp/postgresql.conf
fi

# ****************** Recovery config 12 **************************
# we are not doing any archiving by default but it's better to have this config in our postgresql.conf file in case of customization.
echo "archive_mode = always" >>/tmp/postgresql.conf
echo "archive_command = '/bin/true'" >>/tmp/postgresql.conf
echo "logging_collector = on" >>/tmp/postgresql.conf
# pg_tde must be preloaded during recovery/restore or an encrypted
# cluster corrupts. Compose the list with pg_tde first when enabled.
PRELOAD="pg_stat_statements"
if [[ "${TDE_ENABLED:-false}" == "true" ]]; then
    PRELOAD="${TDE_EXTENSION:-pg_tde},${PRELOAD}"
fi
echo "shared_preload_libraries = '${PRELOAD}'" >>/tmp/postgresql.conf
if [[ "${TDE_ENABLED:-false}" == "true" ]]; then
    [[ "${TDE_ENCRYPT_WAL:-false}" == "true" ]] && echo "pg_tde.wal_encrypt = on" >>/tmp/postgresql.conf
    [[ "${TDE_ENFORCE:-false}" == "true" ]] && echo "pg_tde.enforce_encryption = on" >>/tmp/postgresql.conf
    echo "pg_tde.cipher = '${TDE_CIPHER:-aes_128}'" >>/tmp/postgresql.conf
fi
cat /run_scripts/role/postgresql.conf >>/tmp/postgresql.conf

# Hot-standby recovery refuses to start (and replay then never ends) when any of these settings is
# lower than on the server that took the base backup. The sidekick has no /etc/config, so raise each
# one to at least the value recorded in pg_control.
raise_to_controldata() {
    local guc="$1" label="$2" ctl cur
    ctl=$(pg_controldata "$PGDATA" 2>/dev/null | sed -n "s/^${label} setting:[[:space:]]*//p" | head -1)
    [[ "$ctl" =~ ^[0-9]+$ ]] || return 0
    cur=$(grep -E "^[[:space:]]*${guc}[[:space:]]*=" /tmp/postgresql.conf | tail -1 | sed -E "s/^[^=]*=[[:space:]]*'?([0-9]+).*/\1/")
    if [[ ! "$cur" =~ ^[0-9]+$ ]] || ((cur < ctl)); then
        echo "${guc} = ${ctl}" >>/tmp/postgresql.conf
    fi
}
raise_to_controldata max_connections max_connections
raise_to_controldata max_worker_processes max_worker_processes
raise_to_controldata max_wal_senders max_wal_senders
raise_to_controldata max_prepared_transactions max_prepared_xacts
raise_to_controldata max_locks_per_transaction max_locks_per_xact
mv /tmp/postgresql.conf "$PGDATA/postgresql.conf"
echo "max_replication_slots = 90" >>/tmp/postgresql.conf
# setup pg_hba.conf for initial start. this one is just for initialization
touch /tmp/pg_hba.conf
{ echo '#TYPE      DATABASE        USER            ADDRESS                 METHOD'; } >>/tmp/pg_hba.conf
{ echo '# "local" is for Unix domain socket connections only'; } >>/tmp/pg_hba.conf
{ echo 'local      all             all                                     trust'; } >>/tmp/pg_hba.conf
{ echo '# IPv4 local connections:'; } >>/tmp/pg_hba.conf
{ echo 'host         all             all             127.0.0.1/32            trust'; } >>/tmp/pg_hba.conf
mv /tmp/pg_hba.conf "$PGDATA/pg_hba.conf"

# start postgres
pg_ctl -D "$PGDATA" -w start

until pg_isready -U postgres; do
  echo "Waiting for pg_isready"
  sleep 3
  if [[ ! -f "$PGDATA/postmaster.pid" ]];then
    pg_ctl -D "$PGDATA" -w start
    for log_file in "$LOG_DIR"/$LOG_FILE_PATTERN; do
        cat "$log_file"
        echo "---------------------------------------"
        echo "---------------------------------------"
    done
  fi
done

if [[ "$HOST" =~ -0$ ]]; then
  echo "Primary restore mode"

  while true; do
    IN_RECOVERY=$(psql -U postgres -Atqc "SELECT pg_is_in_recovery();")

    if [[ "$IN_RECOVERY" == "f" ]]; then
      echo "Promotion completed"
      break
    fi
    echo "primary not promoted yet, in_recovery: "$IN_RECOVERY
    sleep 2
  done

else
  echo "Replica restore mode"

  while true; do
    PAUSED=$(psql -U postgres -Atqc "SELECT pg_is_wal_replay_paused();")

    if [[ "$PAUSED" == "t" ]]; then
      echo "Reached recovery target and paused"
      break
    fi
    echo "wal replay not paused yet, paused: "$PAUSED
    sleep 2
  done
fi

pg_ctl stop -D "$PGDATA" -m fast -w
rm -rf /dev/shm/wal-prefetch
# Find and output all log files matching the pattern
for log_file in "$LOG_DIR"/$LOG_FILE_PATTERN; do
    echo "---------------------------------------"
    echo "Outputting contents of: $log_file"
    cat "$log_file"
    echo "---------------------------------------"
done

if [[ -f "$PGDATA/recovery.signal" ]]; then
    rm "$PGDATA/recovery.signal"
fi
