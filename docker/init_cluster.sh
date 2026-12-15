#!/bin/bash
#desc: inin cluster

master_ip="$1"

if [ $# != 1 ];then
	echo "usage: input master ip"
	exit 1
fi

bash install_docker.sh

docker swarm init --advertise-addr $master_ip
docker network create --driver=overlay --attachable  mnt --subnet=172.100.100.0/24 2>&1 | tee output.log
