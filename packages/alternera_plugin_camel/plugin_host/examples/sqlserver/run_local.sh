#!/usr/bin/env bash
# Starts SQL Server 2022 in Docker on localhost:14330 with the demo table
# local.yaml reads (dbo.customer in alternera_demo). The sa password is the test
# value in local.properties. The image is amd64 only; on Apple silicon it
# runs under Rosetta.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
password="$(grep '^mssql.password=' "$here/local.properties" | cut -d= -f2-)"
sqlcmd=(docker exec alternera-mssql /opt/mssql-tools18/bin/sqlcmd -C -S localhost -U sa -P "$password")

if ! docker ps --format '{{.Names}}' | grep -qx alternera-mssql; then
  docker rm -f alternera-mssql >/dev/null 2>&1 || true
  docker run -d --name alternera-mssql --platform linux/amd64 -e ACCEPT_EULA=Y \
    -e "MSSQL_SA_PASSWORD=$password" -p 14330:1433 \
    mcr.microsoft.com/mssql/server:2022-latest >/dev/null
fi

for _ in $(seq 1 60); do
  "${sqlcmd[@]}" -Q "select 1" >/dev/null 2>&1 && break
  sleep 3
done

"${sqlcmd[@]}" -Q "if db_id('alternera_demo') is null create database alternera_demo"
"${sqlcmd[@]}" -d alternera_demo -Q "
if object_id('dbo.customer') is null begin
  create table dbo.customer (id varchar(16) primary key, name nvarchar(100), tier varchar(16));
  insert into dbo.customer values ('C-1', 'Ada Lovelace', 'gold'), ('C-2', 'Alan Turing', 'silver'), ('C-3', 'Grace Hopper', 'gold');
end"
echo "SQL Server is up on localhost:14330 (database alternera_demo)"
