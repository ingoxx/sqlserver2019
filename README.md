# SQL Server 2019 高可用部署工具

项目提供两套隔离的部署方案，通过根目录 `deploy.sh` 选择：

- `docker/`：现有 Docker/Swarm 部署脚本、SQL 模板、节点状态和工具。节点上的目录为 `/root/db/docker`，详细说明见 [docker/README.md](docker/README.md)。
- `baremetal/`：Ubuntu 20.04 裸机 SQL Server 2019 部署和运维，详细说明见 [baremetal/README.md](baremetal/README.md)。
- `docker/pem/`：Docker 和裸机方案默认共用的 SSH 密钥目录；裸机方案也可通过 `SSH_KEY` 指定其他路径。

从项目根目录启动方案选择器：

```bash
sudo bash deploy.sh
```

选择 Docker 方案时会调用 `docker/init.sh`，原有 Docker 实现保留在 `docker/` 内。也可直接运行 `cd docker && sudo bash init.sh`。选择裸机方案时调用 `baremetal/install.sh`，不会调用 Docker，也不会改写 Docker 节点清单或 AG 状态。

不要将 SQL Server 产品密钥、数据库密码或 SSH 私钥提交到版本库。Docker 配置中如仍有真实明文凭据，建议轮换并迁移到受限权限的秘密管理方式。节点清单、AG 状态和部署日志也应纳入适当的访问控制与备份策略。
