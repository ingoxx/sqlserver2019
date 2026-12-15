#!/bin/bash

source ./val.sh

server=$1
spath=$2
tpath=$3

if [ $# != 3 ];then
        echo "usage:参数1:aaa 参数2:test.txt 参数2:/var"
        exit 1
fi

if [ ! -f "$PEM" ];then
	echo "请先上传秘钥"
	exit 1
fi

for s in $server
	do
		echo "###################### $s ######################"
		if [[ -d "$spath" ]];then
			scp -O -r -P$PORT -i $PEM  $spath $USER@$s:$tpath
		else
			scp -O -P$PORT -i $PEM  $spath $USER@$s:$tpath
		fi
	done

