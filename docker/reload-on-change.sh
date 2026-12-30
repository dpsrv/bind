#!/bin/ash
#
# Sends SIGHUP to named (pid 1) whenever anything under /etc/bind changes, so named
# re-reads named.conf* and every zone file. Works with a plain bind mount (docker) and with k8s
# secret volumes, where kubelet swaps a ..data symlink when a secret changes.

CONF_DIR=${BIND_CONF_DIR:-/etc/bind}
INTERVAL=${BIND_RELOAD_INTERVAL:-60}

checksum() {
	find $CONF_DIR -follow ! -type d ! -path '*/..*' | sort | xargs cat 2>/dev/null | md5sum
}

last=$(checksum)
while true; do
	sleep $INTERVAL
	latest=$(checksum)
	[ "$latest" != "$last" ] || continue
	last=$latest
	if named-checkconf ${BIND_CONF:-$CONF_DIR/named.conf} >/tmp/named-checkconf.log 2>&1; then
		echo "$(date) config changed, reloading named"
		kill -HUP 1
	else
		echo "$(date) config changed but is invalid, not reloading:"
		cat /tmp/named-checkconf.log
	fi
done
