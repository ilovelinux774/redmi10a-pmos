#!/bin/sh
# Shell spawned by telnetd. Keep it small: just set up the environment.
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
export HOME=/root
export TERM=xterm
export PS1='dandelion:\w\$ '

cd /root 2>/dev/null || cd /
[ -r /etc/banner ] && cat /etc/banner 2>/dev/null

exec /bin/sh -i
