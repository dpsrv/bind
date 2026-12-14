#!/bin/bash -e
#
# rc-refresh turns every file under rc/secrets/bind/ into its own secret, e.g. bind/zones/maxf.net
# becomes secret bind-zones-maxf-net with key maxf.net. This maps them all back into one /etc/bind
# volume. Re-run it after adding a zone file, so the new secret gets mounted.

SWD=$(dirname $0)

export BIND_CONF_SOURCES=$(kubectl -n dpsrv get secrets -o json | jq -r '
	.items[]
	| select(.metadata.name | startswith("bind-"))
	| .metadata.name as $name
	| ($name | if startswith("bind-zones-") then "zones/" else "" end) as $dir
	| "              - secret:\n                  name: \($name)\n                  items:"
	  + ([.data | keys[] | "\n                    - key: \(.)\n                      path: \($dir)\(.)"] | join(""))
')

if ! grep -q '^              - secret:' <<< "$BIND_CONF_SOURCES"; then
	echo "No bind-* secrets in namespace dpsrv, add rc/secrets/bind/ to the rc-refresh configmap first" >&2
	exit 1
fi

for yaml in $SWD/*.yaml; do
	cat $yaml | envsubst '$BIND_CONF_SOURCES' | kubectl apply -f -
done
