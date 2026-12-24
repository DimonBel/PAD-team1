#!/bin/sh
# Runs once, when warehouse-db starts with an empty volume (docker-entrypoint-initdb.d).
# Creates the read-only role dashboards and analysts use, so only etl-service can write:
#   dw_reader  SELECT on the star schema (dw) and the ETL's run history (etl), nothing else.
# The schemas are created here so the grants can be set up front; etl-service's migrations
# create the tables in them later, and the default privileges cover those tables.
set -eu
if [ -z "${WAREHOUSE_READER_PASSWORD:-}" ]; then
  echo "01-reader.sh: WAREHOUSE_READER_PASSWORD is empty, dw_reader not created" >&2
  exit 0
fi
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" \
  -v reader_password="$WAREHOUSE_READER_PASSWORD" -v owner="$POSTGRES_USER" <<'SQL'
CREATE ROLE dw_reader LOGIN PASSWORD :'reader_password';
CREATE SCHEMA IF NOT EXISTS dw;
CREATE SCHEMA IF NOT EXISTS etl;
GRANT CONNECT ON DATABASE :"owner" TO dw_reader;
GRANT USAGE ON SCHEMA dw, etl TO dw_reader;
ALTER DEFAULT PRIVILEGES FOR ROLE :"owner" IN SCHEMA dw GRANT SELECT ON TABLES TO dw_reader;
ALTER DEFAULT PRIVILEGES FOR ROLE :"owner" IN SCHEMA etl GRANT SELECT ON TABLES TO dw_reader;
ALTER ROLE dw_reader SET default_transaction_read_only = on;
SQL
echo "01-reader.sh: dw_reader created"
