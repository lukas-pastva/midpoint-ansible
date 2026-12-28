# midpoint-ansible

[midPoint](https://midpoint.evolveum.com/) on a plain Linux server: OpenTofu creates the server,
Ansible installs PostgreSQL and midPoint on it.

It is the counterpart of a [Helm chart](https://github.com/lukas-pastva/midpoint-helm) for the
many midPoints that do not run in Kubernetes. The server is laid out the way an operations
runbook expects to find one, with the things that grow (logs, database) on file systems of their
own, so that procedures such as "disk space is running out" can be rehearsed on it and later
automated against it.

## What you get

| | |
|---|---|
| midPoint | 4.11.2 from the binary distribution in `/opt/midpoint`, service `midpoint`, user `midpoint` |
| midPoint home | `/opt/midpoint/var` (configuration, keystore, **logs**) on its own file system |
| Database | PostgreSQL 16 from the PostgreSQL project's packages, service `postgresql-16`, data in `/var/lib/pgsql/16/data` on its own file system |
| Repository | native PostgreSQL repository with audit and scheduler tables, in the schema of the role `midpoint`, which is not a superuser |
| Storage | one LVM volume group (`vg0`) on a separate disk: 3 GB for the midPoint home, 5 GB for PostgreSQL, the rest left free so that a file system can be grown |
| Network | only SSH is reachable, and only from the networks you name; midPoint through an SSH tunnel |
| Optional | a TLS proxy on port 8443 for one named caller, for example a reverse proxy or an ingress somewhere else (see *Behind a reverse proxy*) |
| Optional | monitoring: metrics of midPoint and of the server, pushed to a Prometheus elsewhere (see *Monitoring*) |

```text
/dev/sda1                  /                    operating system, /opt/midpoint (the software)
/dev/mapper/vg0-midpoint   /opt/midpoint/var    midPoint home: config.xml, keystore, log/
/dev/mapper/vg0-pgsql      /var/lib/pgsql       PostgreSQL
```

## Layout of the repository

```text
infra/      OpenTofu for Hetzner Cloud: server, data volume, firewall; writes ansible/inventory.yml
ansible/    site.yml and five roles
  roles/storage       volume group, logical volumes, XFS, mounts
  roles/postgresql    PostgreSQL server
  roles/midpoint      Java, the distribution, database and schema, config.xml, systemd unit
  roles/proxy         optional: nginx with TLS in front of midPoint (off by default)
  roles/monitoring    optional: node_exporter, midpoint-exporter and a Prometheus agent (off by default)
```

The two halves are independent. Any RHEL-family 9 or 10 server with one empty extra disk will do
for the playbook: copy `ansible/inventory.example.yml` to `ansible/inventory.yml` and skip `infra/`.

## Use

You need [OpenTofu](https://opentofu.org/) (or Terraform), Ansible with the collections
`community.general` and `ansible.posix` (the full `ansible` package has them), a Hetzner Cloud
project with an API token and an SSH key in it.

```bash
# 1. the server
cd infra
cp terraform.tfvars.example terraform.tfvars     # SSH key name, who may reach SSH
export HCLOUD_TOKEN=...                           # from your password manager, never from a file here
tofu init
tofu apply                                        # also writes ../ansible/inventory.yml

# 2. midPoint
cd ../ansible
ansible-playbook site.yml

# 3. log in
ssh -L 8080:localhost:8080 root@<address>         # `tofu output ssh` prints the line
# browse to http://localhost:8080/midpoint, user "administrator"
ssh root@<address> cat /root/midpoint-administrator-initial-password
```

The playbook can be run again at any time; it changes only what differs. It ends by printing what
an operator looks at first: the file systems, the two services and midPoint's health.

midPoint gets a 2 GB heap by default, which wants a server with 8 GB of memory. On a smaller one
give it less: variables that belong to one server go to `ansible_vars` in `terraform.tfvars` (see
the example file) and from there to the inventory.

To remove everything: `tofu destroy` in `infra/`. The data volume goes with it.

## Behind a reverse proxy

midPoint answers plain HTTP, so port 8080 should not be opened to another machine. When a reverse
proxy or an ingress elsewhere has to reach it, switch on the proxy role: nginx listens on 8443
with a certificate made on the server and passes requests to midPoint on the loopback.

```hcl
# infra/terraform.tfvars
midpoint_from = ["203.0.113.20/32"]   # the one address that may connect
midpoint_port = 8443
ansible_vars = {
  midpoint_proxy_enabled = "true"
}
```

The certificate is signed by itself on purpose. The caller is given that very certificate
(`/etc/nginx/tls/midpoint.crt`, it is not a secret) and checks the server against it and against
the name in it, which is the name of the host in the inventory. That is stricter than trusting
every public authority, needs no DNS name and no renewal for ten years. The private key stays on
the server.

For ingress-nginx in Kubernetes the other side is a Service of type `ExternalName`, a Secret with
the certificate as `ca.crt`, and these annotations on the Ingress:

```yaml
nginx.ingress.kubernetes.io/backend-protocol: "HTTPS"
nginx.ingress.kubernetes.io/proxy-ssl-secret: "<namespace>/<secret>"
nginx.ingress.kubernetes.io/proxy-ssl-verify: "on"
nginx.ingress.kubernetes.io/proxy-ssl-name: "midpoint-vm"      # the name in the certificate
nginx.ingress.kubernetes.io/proxy-ssl-server-name: "on"
```

Two things cost time here and are worth knowing:

- `externalName` must be a DNS name. With a bare IP address ingress-nginx accepts the Service
  and then answers 503, because its balancer looks the address up in DNS.
- The `proxy-ssl-*` settings apply to the whole host, including the request that
  `auth-url` makes. If the Ingress also uses external authentication over HTTPS (oauth2-proxy,
  for example), that request fails and the Ingress answers 500. Point `auth-url` at the
  authentication service inside the cluster over HTTP instead.

## Monitoring

Everything on this server runs directly under systemd, without containers, and so does its
monitoring. The role installs three small services that listen on the loopback only:

| Service | What it does |
|---|---|
| `node_exporter` | metrics of the server, above all the file systems of the midPoint home and of the database |
| `midpoint-exporter` | metrics of midPoint, read over its REST API and actuator ([midpoint-exporter](https://github.com/lukas-pastva/midpoint-exporter)) |
| `prometheus-agent` | Prometheus in agent mode: scrapes the two and sends the samples out by remote write |

Nothing has to reach in: the server opens connections to the receiver, which is any Prometheus
remote write endpoint (Prometheus with the remote write receiver switched on, Mimir,
VictoriaMetrics, Thanos). The binaries come from the releases of their projects and are checked
against the checksums published with them.

```hcl
# infra/terraform.tfvars
ansible_vars = {
  monitoring_enabled               = true
  monitoring_remote_write_url      = "https://prometheus.example.com/api/v1/write"
  monitoring_remote_write_username = "midpoint-vm"
  monitoring_instance              = "midpoint.example.com"     # the name on dashboards and in alerts
  monitoring_labels                = { env = "test", country = "sk" }
}
```

```bash
# the password of the receiver travels in the environment, once; later runs need nothing
MONITORING_REMOTE_WRITE_PASSWORD='...' ansible-playbook site.yml
```

The series of midPoint arrive as `job="midpoint"` and those of the server as
`job="midpoint-host"`, both with the same `instance` and labels. That is what the dashboards and
alert rules in
[midpoint-grafana-dashboards](https://github.com/lukas-pastva/midpoint-grafana-dashboards) expect:
this midPoint shows up next to the others, the *Server* dashboard shows its file systems, and
the alerts `MidpointHostDiskUsageHigh` (80 % full), `MidpointHostDiskAlmostFull` (90 %) and
`MidpointHostDiskFullWithinDay` watch them.

The exporter does not get the administrator. The role creates a user `exporter` in midPoint with
the read-only role that comes with the exporter, through the REST API, with the initial password
of `administrator`. That works on a fresh installation. Once that password has been changed the
playbook cannot create the user any more; if it then finds that the exporter cannot log in, it
stops and says what to do by hand.

## Passwords

Nothing secret is in this repository, and the playbook keeps secrets on the server.

- **Hetzner API token**: read by OpenTofu from the environment variable `HCLOUD_TOKEN`.
- **Database password**: generated on the server on the first run, in
  `/opt/midpoint/var/db-password` (readable by `midpoint` only). PostgreSQL gets it through a
  pipe, midPoint reads it through `jdbcPassword_FILE` in `config.xml`. It never travels to the
  machine that runs Ansible.
- **First password of `administrator`**: midPoint generates it on the first start and writes it
  to its log once. The playbook copies it to `/root/midpoint-administrator-initial-password`
  (readable by root only), because the log is rotated away after a few days. Change it after the
  first login.
- **Password of the user `exporter`** (monitoring): generated on the server, in
  `/etc/midpoint-exporter/midpoint-password`, readable by the exporter only. Never leaves the server.
- **Password of the remote write receiver** (monitoring): given in the environment of one run of
  the playbook, kept on the server in `/etc/prometheus-agent/remote-write-password`, readable
  by the agent only. You may also put it there yourself.
- **Keystore password**: the distribution's default. Change it before you store anything that
  matters in this midPoint.

## Choices worth knowing

- **The systemd unit comes from midPoint itself.** `bin/midpoint.sh generate` knows which Java
  options this version needs. A unit kept in this repository would be a copy that ages. What is
  local (start after the database, time to stop) is in a drop-in next to it.
- **The database is set up with plain `psql`,** with the very commands of the
  [documentation](https://docs.evolveum.com/midpoint/reference/repository/native-postgresql/usage/),
  not with Ansible's PostgreSQL modules. An operator can read and repeat them, and nothing has
  to be installed on the server for Ansible's sake. Each step first checks whether it is done.
- **The schema is loaded as the role `midpoint`,** from the SQL files of the distribution being
  installed, so that the tables land in that role's own schema and belong to it. The role is not
  a superuser; on PostgreSQL 13 and newer it may create the extensions midPoint needs itself.
- **Small file systems on purpose.** This is a test server meant to be filled up. The sizes are
  in `ansible/group_vars/all.yml`, and the volume group keeps free space to grow them.
- **Java 21** by default (`midpoint_java_version`), because every supported system has it.
  midPoint 4.11 supports 21 and recommends 25; set 25 where the system offers it.
- **The home directory is closed to other users** (mode 0750) after the unpacking, not before:
  the archive carries a `var` directory of its own and would reset the mode.

## Not covered

A certificate from a public authority and publishing midPoint to the internet directly (the
proxy role is meant for one caller that is given the certificate), telling midPoint about
`X-Forwarded-*` headers, backups, upgrades of midPoint or PostgreSQL (the playbook installs, it
does not migrate), more than one midPoint node, tuning of PostgreSQL.

## Tested

One run from nothing, on 28 December 2026: Hetzner Cloud `cx23` (2 vCPU, 4 GB) in Helsinki,
Rocky Linux 10.3, OpenTofu 1.13, ansible-core 2.21, PostgreSQL 16.16, OpenJDK 25.0.5,
midPoint 4.11.2 with a 1536 MB heap.

| What | Result |
|---|---|
| `tofu apply` | server, volume, firewall and inventory in under a minute |
| First run of the playbook | 38 tasks, none failed, 3 min 50 s; midPoint answered `{"status":"UP"}` about a minute and a half after its first start |
| Second run | changes nothing |
| File systems | `/opt/midpoint/var` 3 GB and `/var/lib/pgsql` 5 GB on `vg0`, 2 GB free in the group |
| Database | 107 tables in the schema `midpoint`, owned by the role `midpoint`, which is not a superuser; extensions `intarray`, `pg_trgm`, `fuzzystrmatch` |
| midPoint log after the first start | no `ERROR` line |
| Login | `administrator` with the password the playbook saved, through the REST API on the server |
| From outside | ports 8080 and 5432 closed, SSH open to the named networks only |
| Proxy role | midPoint answers on 8443 with the certificate verified; the port is closed to everybody but the named caller |
| Behind an ingress | ingress-nginx 1.15 in a Kubernetes cluster elsewhere, with the certificate verified and a Google sign-in in front: the login page of midPoint loads in a browser, with its styles and scripts |
| Reboot of the server | file systems mounted, PostgreSQL and then midPoint started by themselves, midPoint up again in about a minute and a half |
| Memory on the 4 GB server | midPoint about 1.5 GB, 1.5 GB still available |
| Monitoring role, first run | node_exporter 1.13.1, midpoint-exporter 0.2.1 and Prometheus 3.17.0 as an agent installed; role and user `exporter` created in midPoint; all six collectors of the exporter read midPoint; the receiver (Prometheus behind an ingress with HTTP Basic) accepted the samples, none refused; a second run changes nothing |
| What arrives | about 150 series of midPoint and 680 of the server, under one `instance`; the three services together take about 140 MB of memory |
| Disk alert, for real | the 3 GB file system of the midPoint home filled to 87 %: `MidpointHostDiskUsageHigh` fired after its 10 minutes and was delivered by e-mail; filled to 93 %: `MidpointHostDiskAlmostFull` fired after its 5 minutes; files removed: both resolved. midPoint stayed up, no error in its log |

Not tested: RHEL-family 9 (the playbook has a step for it that did not run here), Java 21,
the default 2 GB heap on a larger server, other clouds, a login and work in midPoint
through the ingress (only the login page was loaded that way), the monitoring role on arm64, and
its path for a midPoint whose administrator password has already been changed (it then stops and
says what to do by hand). The image used has SELinux in
permissive mode, so neither the labelling step nor the SELinux switch for nginx has been proven
under enforcing.

## Licence

MIT, see [LICENSE](LICENSE).
