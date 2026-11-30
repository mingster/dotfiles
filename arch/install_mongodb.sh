#!/bin/bash

# https://wiki.archlinux.org/title/MongoDB
yay -S mongodb-bin

yay -S mongodb-compass

su -V
# replication
#sudo nano /etc/mongodb.conf
MONGOD_CONF="${MONGOD_CONF:-/etc/mongodb.conf}"
# Write through sudo tee (a plain redirect runs as the normal user). Append once.
if ! grep -Eq '^[[:space:]]*replSetName:' "$MONGOD_CONF" 2>/dev/null; then
  printf 'replication:\n    replSetName: rs0\n' | sudo tee -a "$MONGOD_CONF" >/dev/null
fi

#replication:
#replSetName: rs0

# https://www.mongodb.com/docs/manual/tutorial/deploy-replica-set/
# in mongosh, execute rs.initiate()
# in mongosh, execute rs.config() to review

systemctl start mongodb
ps aux | grep -v grep | grep mongo

systemctl status mongodb
