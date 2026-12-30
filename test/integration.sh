#!/bin/bash -e
#
# Runs the bind image in docker against a config dir laid out like a k8s projected secret volume
# (files are symlinks into ..data), and checks that named serves zones from it. Runs it again with a
# plain bind mount, like docker-compose, and checks that it reloads on config changes. Also renders
# k8s/apply.sh against a fake kubectl and checks the generated secret mounts.
#
# Usage: test/integration.sh [test ...]
#
# Environment:
#   KEEP=1           leave the container running after the tests

SWD=$( cd $(dirname $0); pwd )

PREFIX=dpsrv-bind-test
TIMEOUT=${TIMEOUT:-30}
WORK=$(mktemp -d /tmp/$PREFIX.XXXXXX)
CONF=$WORK/conf
GEN=0
INTERVAL=2

ALL_TESTS="render_manifests serves_zone reloads_k8s_volume reloads_zone adds_zone ignores_invalid_config no_reload_when_disabled dynamic_zone no_dynamic_zone_elsewhere"
TESTS=${*:-$ALL_TESTS}

function log() {
	echo "$(date +%H:%M:%S) $*" >&2
}

function cleanup() {
	if [ "$KEEP" = "1" ]; then
		log "Keeping container $PREFIX, work dir $WORK"
		return
	fi
	docker rm -f $PREFIX >/dev/null 2>&1 || true
	rm -rf $WORK
}
trap cleanup EXIT

# zone <name> <serial> <www ip>
function zone() {
	cat <<-EOF
	\$TTL 60
	@	IN	SOA	ns1.$1. admin.$1. ( $2 ; serial
				60 60 60 60 )
	@	NS	ns1.$1.
	ns1	A	127.0.0.1
	www	A	$3
	EOF
}

# Copies $WORK/src into a ..data generation and links to it, the way kubelet mounts secrets
function publish() {
	GEN=$(( GEN + 1 ))
	local gen=..gen_$GEN
	mkdir -p $CONF
	cp -R $WORK/src $CONF/$gen
	chmod -R go+rX $CONF/$gen
	ln -sfn $gen $CONF/..data # kubelet renames atomically; BSD mv would move into the old target
	local f
	for f in $(ls -A $WORK/src); do
		[ -L $CONF/$f ] || ln -s ..data/$f $CONF/$f
	done
}

function setup_fixtures() {
	mkdir -p $WORK/src/zones
	cat > $WORK/src/named.conf <<-EOF
	include "/etc/bind/named.conf.options";
	include "/etc/bind/named.conf.zones";
	EOF
	cat > $WORK/src/named.conf.options <<-EOF
	options {
		directory "/var/bind";
		pid-file "/var/run/named/named.pid";
		listen-on { any; };
		recursion no;
		allow-query { any; };
	};
	EOF
	cat > $WORK/src/named.conf.zones <<-EOF
	zone "one.test" { type master; file "/etc/bind/zones/one.test"; };
	EOF
	zone one.test 1 10.0.0.1 > $WORK/src/zones/one.test
	# Dynamic zone, loaded only where NODE_NAME matches BIND_DYNAMIC_NODE
	cat > $WORK/src/named.conf.dynamic <<-EOF
	include "/etc/bind/acme.key";
	zone "acme.test" { type master; file "/var/bind/acme.test"; update-policy { grant acme zonesub TXT; }; };
	EOF
	printf '$TTL 60\n@ IN SOA ns1.acme.test. admin.acme.test. ( 1 60 60 60 60 )\n@ NS ns1.acme.test.\nns1 A 127.0.0.1\n' > $WORK/src/zones/acme.test
	publish
}

function build_image() {
	log "Building image"
	docker build -q -t $PREFIX $SWD/../docker >/dev/null
	docker run --rm --entrypoint tsig-keygen $PREFIX acme > $WORK/src/acme.key
	publish
}

# start <conf dir> [docker run args ...]
function start() {
	local dir=$1
	shift
	docker rm -f $PREFIX >/dev/null 2>&1 || true
	docker run -d --name $PREFIX -e BIND_RELOAD_INTERVAL=$INTERVAL "$@" \
		-v $dir:/etc/bind:ro $PREFIX >/dev/null
}

# lookup <name>
function lookup() {
	docker exec $PREFIX dig +short @127.0.0.1 $1 A 2>/dev/null
}

# wait_for <description> <expected> <command ...>
function wait_for() {
	local desc=$1
	local expected=$2
	shift 2
	local actual
	local deadline=$(( $(date +%s) + TIMEOUT ))
	while [ $(date +%s) -lt $deadline ]; do
		actual=$("$@" || true)
		[ "$actual" = "$expected" ] && return 0
		sleep 1
	done
	log "FAIL: $desc: expected '$expected', got '$actual'"
	return 1
}

function assert_eq() {
	if [ "$3" != "$2" ]; then
		log "FAIL: $1: expected '$2', got '$3'"
		return 1
	fi
}

### Tests

function test_render_manifests() {
	yq . $SWD/../k8s/*.yaml >/dev/null # templates must parse as-is, build.sh reads them with yq
	local bin=$WORK/bin
	mkdir -p $bin
	cat > $bin/kubectl <<-'EOF'
	#!/bin/bash
	if [ "$3" = get ]; then
		cat <<-JSON
		{ "items": [
			{ "metadata": { "name": "bind-named-conf" }, "data": { "named.conf": "" } },
			{ "metadata": { "name": "bind-zones-maxf-net" }, "data": { "maxf.net": "" } },
			{ "metadata": { "name": "mongo-conf-dbs" }, "data": { "dbs": "" } }
		] }
		JSON
	else
		cat >> $RENDERED
		echo "---" >> $RENDERED
	fi
	EOF
	chmod +x $bin/kubectl
	export RENDERED=$WORK/rendered.yaml
	PATH=$bin:$PATH $SWD/../k8s/apply.sh

	local items=$(yq -r 'select(.kind == "DaemonSet") | .spec.template.spec.volumes[] | select(.name == "bind-conf")
		| .projected.sources[] | .secret.name + ":" + (.secret.items[] | .key + ">" + .path)' $RENDERED | xargs)
	assert_eq "projected sources" "bind-named-conf:named.conf>named.conf bind-zones-maxf-net:maxf.net>zones/maxf.net" "$items"
	assert_eq "service ports" "53/UDP 53/TCP" "$(yq -r 'select(.kind == "Service") | .spec.ports[] | (.port|tostring) + "/" + .protocol' $RENDERED | xargs)"
	assert_eq "no istio sidecar" false "$(yq -r 'select(.kind == "DaemonSet") | .spec.template.metadata.annotations["sidecar.istio.io/inject"]' $RENDERED)"
	assert_eq "reloader annotation" true "$(yq -r 'select(.kind == "DaemonSet") | .metadata.annotations["reloader.stakater.com/auto"]' $RENDERED)"
	assert_eq "watcher on in k8s" true "$(yq -r 'select(.kind == "DaemonSet") | .spec.template.spec.containers[0].env[] | select(.name == "BIND_RELOAD_ON_CHANGE") | .value' $RENDERED)"
}

function test_serves_zone() {
	start $CONF
	wait_for "www.one.test" 10.0.0.1 lookup www.one.test
}

# k8s: kubelet writes a new ..data generation and swaps the symlink
function test_reloads_k8s_volume() {
	zone one.test 2 10.0.0.2 > $WORK/src/zones/one.test
	publish
	wait_for "www.one.test after secret update" 10.0.0.2 lookup www.one.test
	zone one.test 1 10.0.0.1 > $WORK/src/zones/one.test # the docker tests below start from serial 1
}

# docker-compose: plain bind mount of rc/secrets/bind, edited in place
function test_reloads_zone() {
	start $WORK/src
	wait_for "www.one.test" 10.0.0.1 lookup www.one.test
	zone one.test 2 10.0.0.2 > $WORK/src/zones/one.test
	wait_for "www.one.test after update" 10.0.0.2 lookup www.one.test
}

function test_adds_zone() {
	echo 'zone "two.test" { type master; file "/etc/bind/zones/two.test"; };' >> $WORK/src/named.conf.zones
	zone two.test 1 10.0.1.1 > $WORK/src/zones/two.test
	wait_for "www.two.test" 10.0.1.1 lookup www.two.test
	assert_eq "www.one.test still served" 10.0.0.2 "$(lookup www.one.test)"
}

function test_ignores_invalid_config() {
	cp $WORK/src/named.conf.zones $WORK/named.conf.zones.good
	echo 'zone "broken" {' >> $WORK/src/named.conf.zones
	wait_for "invalid config reported" yes sh -c "docker logs $PREFIX 2>&1 | grep -q 'invalid, not reloading' && echo yes"
	assert_eq "still serving" 10.0.0.2 "$(lookup www.one.test)"
	assert_eq "named still running" true "$(docker inspect -f '{{.State.Running}}' $PREFIX)"
	cp $WORK/named.conf.zones.good $WORK/src/named.conf.zones
}

# BIND_RELOAD_ON_CHANGE=false turns the watcher off
function test_no_reload_when_disabled() {
	start $WORK/src -e BIND_RELOAD_ON_CHANGE=false
	wait_for "www.one.test" 10.0.0.2 lookup www.one.test
	assert_eq "no watcher" "" "$(docker exec $PREFIX pgrep -f reload-on-change)"
	zone one.test 3 10.0.0.3 > $WORK/src/zones/one.test
	sleep $(( INTERVAL * 3 ))
	assert_eq "not reloaded" 10.0.0.2 "$(lookup www.one.test)"
}

# txt <name>
function txt() {
	docker exec $PREFIX dig +short @127.0.0.1 $1 TXT 2>/dev/null
}

function test_dynamic_zone() {
	start $CONF -e NODE_NAME=node-1 -e BIND_DYNAMIC_NODE=node-1
	wait_for "acme.test loaded" 127.0.0.1 lookup ns1.acme.test
	docker exec -i $PREFIX nsupdate -k /etc/bind/acme.key <<-EOF
	server 127.0.0.1
	update add one.test.acme.test 60 TXT "challenge-1"
	send
	EOF
	wait_for "TXT added" '"challenge-1"' txt one.test.acme.test
	docker exec -i $PREFIX nsupdate -k /etc/bind/acme.key <<-EOF
	server 127.0.0.1
	update delete one.test.acme.test TXT "challenge-1"
	send
	EOF
	wait_for "TXT removed" "" txt one.test.acme.test
	assert_eq "unsigned update refused" REFUSED "$(printf 'server 127.0.0.1\nupdate add x.acme.test 60 TXT "x"\nsend\n' \
		| docker exec -i $PREFIX nsupdate 2>&1 | grep -oE 'REFUSED|NOERROR' | head -1)"
}

# Any other server must not load it, or it would answer from its own, never updated, copy
function test_no_dynamic_zone_elsewhere() {
	start $CONF -e NODE_NAME=node-2 -e BIND_DYNAMIC_NODE=node-1
	wait_for "one.test served" 127.0.0.1 lookup ns1.one.test
	assert_eq "acme.test not loaded" REFUSED "$(docker exec $PREFIX dig @127.0.0.1 acme.test SOA | grep -oE 'status: [A-Z]+' | cut -d' ' -f2)"
}

### Main

setup_fixtures
build_image

passed=0
failed=0
for t in $TESTS; do
	log "=== $t"
	set +e
	( set -e; test_$t )
	rc=$?
	set -e
	if [ $rc = 0 ]; then
		log "PASS: $t"
		passed=$(( passed + 1 ))
	else
		failed=$(( failed + 1 ))
		docker logs $PREFIX 2>&1 | tail -20 >&2 || true
		log "FAIL: $t"
		break
	fi
done

log "$passed passed, $failed failed"
[ $failed = 0 ]
