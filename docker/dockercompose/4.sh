#!/bin/bash

# 引入外部全局变量配置文件 val.sh
if [ ! -f "../val.sh" ]; then
    log_err "未找到配置文件 ../val.sh，请确认文件是否存在！"
    exit 1
fi
source ../val.sh

images="gotec007/sqlserver-2019:v2"
docker run -e "ACCEPT_EULA=Y" -e "MSSQL_SA_PASSWORD=$SA_PASS" \
   --net mnt --ip 172.100.100.14 \
   --name mssql-4 \
   -p 1433:1433 \
   -v /nas/dbbak/$DB_BAK_PREFIX-db-4:/db \
   -v /log:/log \
   -v /data/mssql/data:/var/opt/mssql/data \
   -v /data/mssql/log:/var/opt/mssql/log \
   -v /data/mssql/secrets:/var/opt/mssql/secrets \
   --add-host mssql-1:172.100.100.11  \
   --add-host mssql-2:172.100.100.12 \
   --add-host mssql-3:172.100.100.13 \
   --hostname mssql-4 \
   --privileged=true \
   --restart=always \
   -d ${images}
    
docker ps
