#!/bin/bash

# 引入外部全局变量配置文件 val.sh
if [ ! -f "../val.sh" ]; then
    log_err "未找到配置文件 ../val.sh，请确认文件是否存在！"
    exit 1
fi
source ../val.sh

#m=`free -h|awk -F'[ G]+' 'NR==2{mem=$2-2;if(mem<=0){print int($2/2*1024)}else{print int(mem*1024)}}'`
images="gotec007/sqlserver-2019:v2"

# MSSQL_MEMORY_LIMIT_MB
docker run --name mssql-1 \
   -e "ACCEPT_EULA=Y" \
   -e "MSSQL_SA_PASSWORD=$SA_PASS" \
   -v /data/mssql/data:/var/opt/mssql/data \
   -v /data/mssql/log:/var/opt/mssql/log \
   -v /data/mssql/secrets:/var/opt/mssql/secrets \
   -v /nas/dbbak/$DB_BAK_PREFIX-db-1:/db \
   --net mnt --ip 172.100.100.11 \
   -p 1433:1433 \
   --add-host mssql-2:172.100.100.12  \
   --add-host mssql-3:172.100.100.13 \
   --add-host mssql-4:172.100.100.14 \
   --hostname mssql-1 \
   --privileged=true \
   --restart=always \
   -d ${images}

docker ps
