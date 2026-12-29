#!/bin/ash -ex

if [ -n "$*" ]; then
	exec "$@"
fi

if [ "${BIND_RELOAD_ON_CHANGE:-true}" = true ]; then
	/usr/local/bin/reload-on-change.sh &
fi

exec named -c /etc/bind/named.conf -g -u named
