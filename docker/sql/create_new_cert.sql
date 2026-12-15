1.---主副本执行---
create certificate ag_certificate_new_3 with subject = 'ag_certificate_1', start_date='2025-01-01', expiry_date='2099-12-01';

---这一步操作完就把证书拷贝到从副本---
BACKUP CERTIFICATE ag_certificate_new_3
TO FILE = '/var/opt/mssql/ag_certificate_3.cert'
WITH PRIVATE KEY (
    FILE = '/var/opt/mssql/ag_certificate_3.key',
    ENCRYPTION BY PASSWORD = 'MyC0am9l&xP@sFsw0rd'
);

ALTER ENDPOINT [AG_endpoint] STATE = STOPPED;

ALTER ENDPOINT [AG_endpoint]
FOR DATA_MIRRORING (
    AUTHENTICATION = CERTIFICATE ag_certificate_new_3
);

ALTER ENDPOINT [AG_endpoint] STATE = STARTED;

2.---从副本执行---

---将主副本中的证书拷贝到从副本再执行下面步骤---
CREATE CERTIFICATE ag_certificate_new_3 
FROM FILE = '/var/opt/mssql/ag_certificate_3.cert'
WITH PRIVATE KEY (
    FILE = '/var/opt/mssql/ag_certificate_3.key',
    DECRYPTION BY PASSWORD = 'MyC0am9l&xP@sFsw0rd'
);

ALTER ENDPOINT [AG_endpoint] STATE = STOPPED;

ALTER ENDPOINT [AG_endpoint]
FOR DATA_MIRRORING (
    AUTHENTICATION = CERTIFICATE ag_certificate_new_3
);

ALTER ENDPOINT [AG_endpoint] STATE = STARTED;

3.---检查---

---查看所有副本的端点状态---
SELECT * FROM sys.database_mirroring_endpoints;

---所有副本证书，状态是否都正常---
SELECT e.name AS EndpointName, e.state_desc, c.name AS CertificateName, c.subject, c.start_date, c.expiry_date
FROM sys.database_mirroring_endpoints e
LEFT JOIN sys.certificates c ON e.certificate_id = c.certificate_id;

---确认所有副本是否绑定新的证书---
SELECT e.name AS EndpointName, e.state_desc, c.name AS CertificateName, c.subject, c.expiry_date
FROM sys.database_mirroring_endpoints e
LEFT JOIN sys.certificates c ON e.certificate_id = c.certificate_id;

