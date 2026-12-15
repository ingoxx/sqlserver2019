#!/bin/bash
#desc: ubuntu安装docker

apt-get update -y

apt-get install apt-transport-https ca-certificates curl software-properties-common -y

curl -fsSL https://download.docker.com/linux/ubuntu/gpg | sudo gpg --dearmor -o /usr/share/keyrings/docker-archive-keyring.gpg

echo "deb [arch=amd64 signed-by=/usr/share/keyrings/docker-archive-keyring.gpg] https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable" | sudo tee /etc/apt/sources.list.d/docker.list > /dev/null

apt-get update -y

apt-get install docker-ce docker-ce-cli containerd.io -y

# sed -i "s#ExecStart=/usr/bin/dockerd.*#& --data-root=/log/docker#g" /usr/lib/systemd/system/docker.service
cp /root/db/docker/dockercompose/daemon.json /etc/docker/
host=`hostname`
#if [ "$host" == "mssql-2" ];then
#sed -i "s#/data/docker#/log/docker#g" /etc/docker/daemon.json
#fi

systemctl daemon-reload
systemctl enable --now docker
systemctl restart docker
docker info

