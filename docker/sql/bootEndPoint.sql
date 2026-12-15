--- 先检查端点状态telnet mssql-{id} 5022 1433 docker info等
--- 在对应的辅助副本上执行
--- 如果辅助副本断开，重启进程都无效请尝试如下操作
SELECT state_desc FROM sys.database_mirroring_endpoints
--- 如果是stop执行如下sql
ALTER ENDPOINT Endpoint_Mirroring  STATE = STARTED  AS TCP (LISTENER_PORT = 5022)  FOR database_mirroring (ROLE = ALL);  

--- 如上面都无效请执行如下sql
ALTER ENDPOINT [Endpoint_Mirroring] STATE = STOPPED
ALTER ENDPOINT [Endpoint_Mirroring] STATE = STARTED
