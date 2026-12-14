#!/bin/ash -ex

if [ -n "$*" ]; then
	exec "$@"
fi

# k8s sets this to false, Reloader rolls the pods there
if [ "${BIND_RELOAD_ON_CHANGE:-true}" = true ]; then
	/usr/local/bin/reload-on-change.sh &
fi

exec named -c /etc/bind/named.conf -g -u named
