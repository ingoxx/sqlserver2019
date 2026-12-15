#!/bin/bash
#yum -y install msodbcsql unixODBC mssql-tools
source ./val.sh

server=$1
sqlfile=$2

chmod +x /root/db/docker/tools/sqlCmd
/root/db/docker/tools/sqlCmd --host "$server" --user "$DBUSER" --password "$DBPASSWD" --port "$DBPORT" --sqlfile "$sqlfile"
