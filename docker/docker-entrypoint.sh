#!/bin/ash -ex

if [ -n "$*" ]; then
	exec "$@"
fi

# Dynamic zones (ACME challenges) are loaded only where they are delegated to, see k8s/02-ds.yaml.
# Any other server hosting them would answer from its own, never updated, copy.
export BIND_CONF=/etc/bind/named.conf
if [ -n "$BIND_DYNAMIC_NODE" ] && [ "$BIND_DYNAMIC_NODE" = "$NODE_NAME" ] && [ -f /etc/bind/named.conf.dynamic ]; then
	BIND_CONF=/var/bind/named.conf
	printf 'include "/etc/bind/named.conf";\ninclude "/etc/bind/named.conf.dynamic";\n' > $BIND_CONF
	# Their files have to be writable, seed them from zones/ on first start
	grep -o 'file "/var/bind/[^"]*"' /etc/bind/named.conf.dynamic | cut -d'"' -f2 | while read f; do
		[ -e "$f" ] || cp /etc/bind/zones/${f##*/} "$f"
	done
	chown -R named /var/bind
fi

if [ "${BIND_RELOAD_ON_CHANGE:-true}" = true ]; then
	/usr/local/bin/reload-on-change.sh &
fi

exec named -c $BIND_CONF -g -u named
