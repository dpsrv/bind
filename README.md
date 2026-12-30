# bind

### K8s Deployment
Do not apply yaml files directly, run `k8s/apply.sh`.

The config lives in `rc/secrets/bind/` (`named.conf*` and `zones/*`). The `rc-refresh` cronjob turns every file
into its own secret in the `dpsrv` namespace, e.g. `bind/zones/maxf.net` becomes secret `bind-zones-maxf-net`
with key `maxf.net`. `k8s/apply.sh` finds all `bind-*` secrets and mounts them as a single `/etc/bind` volume,
with `bind-zones-*` going under `zones/`.

- Editing a zone or `named.conf*`: commit it (`update-serial.sh` bumps the serial). Once rc-refresh updates the
  secret, [Reloader](https://github.com/stakater/Reloader) rolls the pods. rc-refresh updates the secrets one
  at a time, so a pod can start before the last one lands; `reload-on-change.sh` then sends named a HUP within
  `BIND_RELOAD_INTERVAL` seconds once kubelet updates the mounted files.
- Adding a zone: add the file and the `named.conf.zones` entry, wait for rc-refresh, then re-run `k8s/apply.sh`
  so the new secret is mounted. That changes the pod template, so the pods roll and start with every file.

`bind` runs as a DaemonSet on the `DPSRV_REGION`s listed in `k8s/02-ds.yaml` (cnt-use1, hc-ash) on the host network (not hostPort, which would
hijack the node's own resolver on 127.0.0.53), so each node answers DNS on its own IPs. The `bind` service is for in-cluster clients.

### ACME challenge zone
`acme.dpsrv.me` is a dynamic zone for Let's Encrypt DNS challenges (see `../certbot-dns`). Each certificate zone has
`_acme-challenge.<zone> CNAME <zone>.acme.dpsrv.me.`, and `dpsrv.me` delegates `acme` to the node in
`BIND_DYNAMIC_NODE` (`k8s/02-ds.yaml`). Only that node includes `named.conf.dynamic`: any other server hosting the zone
would answer from its own copy, which never gets the updates. Its file lives in `/var/bind`, seeded from
`zones/acme.dpsrv.me`, and updates must be signed with `acme.key`. Moving it to another node means changing
`BIND_DYNAMIC_NODE` and the `acme NS` record together.

### Docker
`cd docker && docker compose up -d` mounts `rc/secrets/bind/` as `/etc/bind`. `reload-on-change.sh` checks it every
`BIND_RELOAD_INTERVAL` seconds (default 60) and sends named a HUP when anything changes and `named-checkconf`
passes.

### Git hooks
Run `git config core.hooksPath .githooks` once per clone. After that, creating a git tag builds the docker image with that tag.

### Building
`docker/build.sh` builds and pushes the image tag set in `k8s/02-ds.yaml`, clears it from the nodes' image
cache and restarts the DaemonSet. Bump the tag first.

### Tests
`test/integration.sh` runs the image against a config dir laid out like a k8s secret volume and resolves a
record from it, checks reloads with a plain docker bind mount, and renders `k8s/apply.sh` against a fake kubectl to check the generated mounts.
