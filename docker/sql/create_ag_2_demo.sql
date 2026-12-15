-- 这个要在主副本2上执行-创建AG-请认真看好每一步再执行
-- Create AG test database
USE [master]

--create logins for AG
CREATE LOGIN ag_login2 WITH PASSWORD = 'MyC0am9l&xP@sFsw0rd';
CREATE USER ag_user2 FOR LOGIN ag_login2;


CREATE CERTIFICATE ag_certificate2 WITH SUBJECT = 'ag_certificate2';


-- Copy these two files to the same directory on secondary replicas
BACKUP CERTIFICATE ag_certificate2
TO FILE = '/var/opt/mssql/ag2_certificate.cert'
WITH PRIVATE KEY (
        FILE = '/var/opt/mssql/ag2_certificate.key',
        ENCRYPTION BY PASSWORD = 'MyC0am9l&xP@sFsw0rd'
    );



-- Create AG endpoint on port 5022-再创建ag的时候这里会报错AG_endpoint已存在，这个报错可以忽略，不影响再次创建AG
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


--Create AG primary replica
CREATE AVAILABILITY GROUP [ClusterAG2]
WITH (
    CLUSTER_TYPE = NONE
)
FOR REPLICA ON
N'mssql-111' WITH
(
    ENDPOINT_URL = N'tcp://mssql-111:5022',
    AVAILABILITY_MODE = SYNCHRONOUS_COMMIT,
    SEEDING_MODE = AUTOMATIC,
    FAILOVER_MODE = MANUAL,
    SECONDARY_ROLE (ALLOW_CONNECTIONS = ALL)
),
N'mssql-222' WITH
(
    ENDPOINT_URL = N'tcp://mssql-222:5022',
    AVAILABILITY_MODE = SYNCHRONOUS_COMMIT_222,
    SEEDING_MODE = AUTOMATIC,
    FAILOVER_MODE = MANUAL,
    SECONDARY_ROLE (ALLOW_CONNECTIONS = ALL)
);

-- Add database to AG-这里把对应的db加入到AG组-别完全copy上去执行
-- USE [master]
-- GO
-- ALTER AVAILABILITY GROUP [ClusterAG2] ADD DATABASE [MGUsers]
-- GO

