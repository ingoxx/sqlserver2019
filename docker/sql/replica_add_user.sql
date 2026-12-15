--在主节点数据库执行：找到对应的db用户比如：MGGame的web，复制对应用户的sid
SELECT sid FROM [MGGame]..sysusers where name = "game";
SELECT sid FROM [MGGame]..sysusers where name = "web";
SELECT sid FROM [MGGame]..sysusers where name = "readweb";

--在从节点数据库执行, 并映射到对应db-在副本1,2上都要执行
CREATE LOGIN web WITH PASSWORD = 'Okasdj1asdjk10asd0KJF91',
SID = 复制的对应用户的sid,                           
DEFAULT_DATABASE = MGGame,    
CHECK_EXPIRATION = OFF,          
CHECK_POLICY = OFF 