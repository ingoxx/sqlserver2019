select * from sys.dm_hadr_availability_replica_cluster_nodes
ALTER EVENT SESSION AlwaysOn_health ON SERVER WITH (STARTUP_STATE=ON);
SELECT name, state_desc FROM sys.database_mirroring_endpoints;
select endpoint_url from sys.availability_replicas
