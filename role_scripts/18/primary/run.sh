#!/usr/bin/env bash

# Copyright AppsCode Inc. and Contributors
#
# Licensed under the AppsCode Free Trial License 1.0.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     https://github.com/appscode/licenses/raw/1.0.0/AppsCode-Free-Trial-1.0.0.md
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

set -e

echo "Running as Primary"
BOOTSTRAP="false"

# set password ENV
export PGPASSWORD=${POSTGRES_PASSWORD:-postgres}

export PGWAL="$PGDATA/pg_wal"

export ARCHIVE=${ARCHIVE:-}
if [ ! -e "$PGDATA/PG_VERSION" ]; then
    if [[ ! -e "/var/pv/IGNORE_FILESYSTEM_MOUNT_CHECK" ]]; then
      pv_df_output=$(cat /proc/mounts)
      # Ensure /var/pv is actually mounted (present in df output)
      pv_mounted=false
      while IFS= read -r line; do
        last_field=$(echo "$line" | awk '{print $2}')
        if [[ "$last_field" == "/var/pv" ]]; then
          pv_mounted=true
          break
        fi
      done <<< "$pv_df_output"
      if [[ "$pv_mounted" != "true" ]]; then
          echo "ERROR: /var/pv is not mounted (not listed in df)."
          exit 1
      fi
      # Ensure the mountpoint is accessible
      if ! ls /var/pv >/dev/null 2>&1; then
          echo "ERROR: /var/pv is not accessible."
          exit 1
      fi
    fi
    # DC-DR: the coordinator drops this marker whenever it stages the role scripts without
    # having allowed initdb (its initdb gate). Running initdb here would start a second,
    # empty database lineage, so stop and let the coordinator decide again.
    if [[ -e /run_scripts/role/DCDR_NO_INITDB ]]; then
        echo "ERROR: no PG_VERSION in $PGDATA, but the DC-DR coordinator did not allow initdb on this pod. Not touching the data directory."
        exit 1
    fi
    mkdir -p "$PGDATA"
    rm -rf "$PGDATA"/*
    chmod 0700 "$PGDATA"
    /scripts/initdb.sh
    BOOTSTRAP="true"
fi

/run_scripts/role/start.sh $BOOTSTRAP

if [[ -e /var/pv/data/postgresql.conf ]]; then
  cp /var/pv/data/postgresql.conf /var/pv/postgresql.conf
fi

exec postgres
