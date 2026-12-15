-- 这个要在副本2上执行(所有)-把副节点加入到AG-请认真看好每一步再执行
--Add_Secondary1
USE [master]

--Create login for AG
-- It should match the password from the primary script
CREATE LOGIN ag_login2 WITH PASSWORD = 'MyC0am9l&xP@sFsw0rd';
CREATE USER ag_user2 FOR LOGIN ag_login2;


-- Create from copied cert - the password must match the primary-这里如果提示证书已存在的报错，也可以忽略这个报错，不影响后面的部署
CREATE CERTIFICATE ag_certificate2
    AUTHORIZATION ag_user2
    FROM FILE = '/var/opt/mssql/ag2_certificate.cert'
    WITH PRIVATE KEY (
    FILE = '/var/opt/mssql/ag2_certificate.key',
    DECRYPTION BY PASSWORD = 'MyC0am9l&xP@sFsw0rd'
)
-- GO


--create HADR endpoint-再创建ag的时候这里会报错AG_endpoint已存在，这个报错可以忽略，不影响后面的部署
CREATE ENDPOINT [AG_endpoint]
STATE=STARTED
AS TCP (
    LISTENER_PORT = 5022,
    LISTENER_IP = ALL
)
FOR DATA_MIRRORING (
    ROLE = ALL,
    AUTHENTICATION = CERTIFICATE ag_certificate2,
    ENCRYPTION = REQUIRED ALGORITHM AES
)
GRANT CONNECT ON ENDPOINT::AG_endpoint TO [ag_login2];
-- GO


--add current node to the availability group
ALTER AVAILABILITY GROUP [ClusterAG2] JOIN WITH (CLUSTER_TYPE = NONE)
ALTER AVAILABILITY GROUP [ClusterAG2] GRANT CREATE ANY DATABASE
-- GO
