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
| Optional | backups: the database with pgBackRest, restorable to any moment, and the midPoint home with restic, both encrypted, to an S3 bucket or a mounted share, with a restore test that runs every week (see *Backups*) |
| For the day a disk fills up | three playbooks: a report that changes nothing, one that frees space taken by logs, one that deletes audit records older than the retention (see *When a disk fills up*) |

```text
/dev/sda1                  /                    operating system, /opt/midpoint (the software)
/dev/mapper/vg0-midpoint   /opt/midpoint/var    midPoint home: config.xml, keystore, log/
/dev/mapper/vg0-pgsql      /var/lib/pgsql       PostgreSQL
```

## Layout of the repository

```text
infra/      OpenTofu for Hetzner Cloud: server, data volume, firewall; writes ansible/inventory.yml
ansible/    site.yml and six roles that install; playbooks for a disk that is filling up and for the backups
  roles/storage       volume group, logical volumes, XFS, mounts
  roles/postgresql    PostgreSQL server
  roles/midpoint      Java, the distribution, database and schema, config.xml, systemd unit
  roles/proxy         optional: nginx with TLS in front of midPoint (off by default)
  roles/monitoring    optional: node_exporter, midpoint-exporter and a Prometheus agent (off by default)
  roles/backup        optional: pgBackRest, restic, their timers, the restore test (off by default)
  roles/disk_space    what disk-report.yml, disk-free-logs.yml and disk-free-audit.yml do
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

## Backups

Off by default. Switched on, the server backs itself up to somewhere that is not the server: an
S3 bucket, or a directory that is a share mounted from elsewhere.

| What | With what | How often |
|---|---|---|
| The database | [pgBackRest](https://pgbackrest.org/): a full backup on Sunday, a differential one on the other nights | nightly |
| The write-ahead log of the database | pgBackRest, called by PostgreSQL for every finished segment | at least every 5 minutes |
| The midPoint home (keystore, `config.xml`, the database password, schema extensions, connectors; not the logs) | [restic](https://restic.net/), right after the database | nightly |

- **Any moment, not only last night.** With the log, the database can be restored to any point
  of the last 14 days (`backup_retention_days`). What is lost when the server dies is what has
  not been shipped yet: five minutes at most (`backup_archive_timeout`).
- **The keystore is half of the backup.** midPoint encrypts the passwords and other secrets it
  stores with the key in `keystore.jceks`. A database restored without that keystore starts,
  and cannot read them. That is why the two are backed up one after the other by one script.
- **Encrypted before it leaves.** Both tools encrypt on the server; the bucket holds nothing
  readable. The two passphrases are therefore as important as the backups: keep them
  somewhere that is not this server, and do not change them once the first backup exists.
- **Read from the repository, not from "the script ran".** The metrics and the report list what
  is in the repositories. A backup that cannot be listed does not count.

Switch it on in the inventory (or in `ansible_vars` of `infra/terraform.tfvars`):

```yaml
backup_enabled: true
backup_repository: s3                              # or: directory
backup_s3_endpoint: fsn1.your-objectstorage.com    # any S3: the host name only
backup_s3_bucket: my-midpoint-backups              # has to exist
backup_s3_region: fsn1
# backup_directory: /mnt/backup                    # for "directory": a share mounted from elsewhere
```

and give the secrets in the environment of one run; later runs need nothing:

```sh
BACKUP_S3_KEY=... BACKUP_S3_KEY_SECRET=... \
BACKUP_CIPHER_PASS=... BACKUP_RESTIC_PASSWORD=... \
  ansible-playbook site.yml
```

That run creates the two repositories, switches the shipping of the log on, checks that a
segment arrives, makes the first backup and shows the state. **It restarts PostgreSQL once**,
because `archive_mode` cannot be changed any other way; midPoint is not restarted and reconnects
by itself (it logged warnings from its connection pool and nothing else). To choose the moment
yourself, run it with `-e backup_postgresql_restart=false`: it then stops and says so.

### The restore test

A backup nobody has restored is a hope. Every Monday (`backup_restore_test_calendar`) the server
proves its own backups by restoring them:

1. The newest database backup and the log after it are fetched into a directory aside, on
   another file system than the database, and a second PostgreSQL is started on them. It has no
   network port, only a socket in a directory nobody else can enter, and it cannot ship a log
   of its own.
2. It has to replay the log to its end and open. Then: how old is the newest change in it
   (more than 30 minutes fails the test: the log is not arriving), is midPoint's data in it, and
   does PostgreSQL's own corruption check (`pg_amcheck`) pass on every table and index.
3. The keystore is fetched from restic and has to hold every key that the *restored database*
   names in its encrypted values. That is the question "could midPoint read its secrets after a
   restore", answered without starting a midPoint.
4. Everything is removed. The running database and midPoint are only read.

It ends with lines for a ticket:

```text
RESTORE TEST PASSED on idm.example.com, 2026-12-29 11:33 UTC, in 8 s.
Getting the database back took 5 s; on a new server add the time to install it.
A restore at that moment would have lost the last 69 s.
```

The same script gives **a copy of the database as it was at a chosen moment**, for the day
somebody deletes the wrong objects and the answer is not "restore everything":

```sh
midpoint-restore-test --time "2026-12-29 14:00" --keep   # the copy stays up, reachable by its socket only
midpoint-restore-test --clean                            # stop it and remove it
```

### Playbooks and scripts

| Playbook | Script on the server | |
|---|---|---|
| `backup-report.yml` | `midpoint-backup-report` | which backups there are and how old, whether the log keeps arriving, the last restore test, the next runs. Changes nothing |
| `backup-now.yml` | `midpoint-backup full\|diff\|incr` | a backup now: before an upgrade, before a risky change, after the keystore changed |
| `backup-restore-test.yml` | `midpoint-restore-test` | the restore test, now |
| | `midpoint-restic ...` | restic with this server's repository and keys, for a person |

Four timers do the regular work: `midpoint-backup-full`, `midpoint-backup-diff`,
`midpoint-restore-test` and `midpoint-backup-metrics`. None of the three playbooks needs a
secret, so they run from AWX or Ascender as they are.

### Watching them

With the monitoring role on the same server, the state of the backups travels with the other
metrics (the scripts write it into the textfile directory of node_exporter):
`midpoint_backup_last_success_timestamp_seconds{part="database"|"home"}`,
`midpoint_backup_count`, `midpoint_backup_repository_up`, `midpoint_backup_wal_pending_files`,
`midpoint_backup_wal_archived_timestamp_seconds`, `midpoint_backup_restore_test_success` and a
few more. [midpoint-grafana-dashboards](https://github.com/lukas-pastva/midpoint-grafana-dashboards)
has seven alerts on them (a backup older than 26 hours, no backup at all, a repository that
cannot be read, a log that is not shipped, a restore test that failed or has not passed for 8
days, a state that is no longer reported) and a *Backups* row on the *Server* dashboard.

**When the bucket cannot be reached**, PostgreSQL keeps the unsent log next to the database and
tries again; an alert fires after half an hour. Past 1 GB (`backup_archive_queue_max`) pgBackRest
drops the unsent log instead of letting it fill the file system and stop the database: midPoint
stays up, restoring to a moment inside the gap is lost, and the next backup starts a new
unbroken stretch.

### Restoring for real

Not a playbook yet, and not rehearsed on a second server (see *Tested*). On a server installed
by this playbook with the same settings and secrets, in this order: stop midPoint, stop
PostgreSQL, `pgbackrest --stanza=midpoint --delta restore` (add `--type=time --target=...` for a
moment), `midpoint-restic restore latest --tag midpoint-home --target /` for the keystore, `config.xml` and the
database password, start PostgreSQL and wait until it has replayed the log, start midPoint.

## When a disk fills up

Two things on a midPoint server grow all the time and cause nearly every "disk full" incident:
its log files, and the audit records in the database. The usual runbook for a disk usage alert
is: find out which file system is full, free space in the logs or in the audit data, check that
everything works, then find the cause. Three playbooks do the first three steps and collect the
facts for the fourth. They can be run by hand, or as jobs in AWX or Ascender with an approval
in front of the two that change something.

| Playbook | What it does | Changes |
|---|---|---|
| `disk-report.yml` | file systems; biggest directories of the midPoint home; rotated logs and what a clean-up would take; log levels and loudest components in the live log; heap dumps, exports and traces; deleted files a process still holds open; transaction log; ten biggest tables; audit events by month, per day and by who produced them; the Cleanup task. Ends with which playbook to run | nothing |
| `disk-free-logs.yml` | deletes (or compresses) rotated log files older than 3 days; a live log over 1 GB is emptied in place after its last 200 000 lines are saved on another file system | log files |
| `disk-free-audit.yml` | deletes audit events older than the retention (3 months) in batches of 20 000 with a pause, optionally after exporting them with ninja; then a plain `VACUUM` | audit records |

```bash
cd ansible
ansible-playbook disk-report.yml
ansible-playbook disk-free-logs.yml --check      # the plan, nothing changes
ansible-playbook disk-free-logs.yml
ansible-playbook disk-free-audit.yml --check
ansible-playbook disk-free-audit.yml -e disk_space_audit_export_dir=/mnt/archive
```

midPoint keeps running through all of it and is never restarted. Both clean-ups end with a check
(both services, midPoint's health, tasks that are suspended or ended with an error) and with a
few lines to paste into the ticket: what was removed and the file system before and after.

What the playbooks refuse to do is the point of them:

- **The live log is never deleted,** only emptied in place: midPoint has it open, and a deleted
  file keeps its space until the process restarts. It is emptied only after its end has been
  saved on another file system and the saved copy reads back.
- **A log file that some process still has open is left alone,** whatever its name is.
- **Nothing in the PostgreSQL data directory is touched.** Space in the database is freed with
  SQL only. When PostgreSQL is not running, the playbook stops and says what not to do.
- **No audit record younger than the retention is deleted.** A cut-off date inside the retention
  is refused; to go further somebody has to lower `disk_space_audit_retention_months` on purpose.
- **It stops when the space is not taken by audit:** when the biggest table is not an audit
  table, or the transaction log is more than twice `max_wal_size` (something holds it back, and
  deleting rows would only add to it).
- **It stops deleting when the free space falls** under half of what it was at the start.
- **With an export asked for, nothing is deleted unless the export file is there.**
- **No `VACUUM FULL`:** it needs as much free space as the table and blocks midPoint.

After audit records are deleted the file system does not have to get emptier. PostgreSQL keeps
the freed space inside the table files and fills it with new records, so the tables stop growing
for as long as it took to produce what was deleted. That ends the incident; getting the space
back to the file system is a job for a maintenance window.

The settings are in `ansible/roles/disk_space/defaults/main.yml`; the ones changed most often:

| Variable | Default | |
|---|---|---|
| `disk_space_rotated_keep_days` | `3` | rotated logs older than this go; `1` when 3 does not free enough |
| `disk_space_rotated_action` | `delete` | `compress` for logs of an incident that is still being investigated |
| `disk_space_live_log_max_mb` | `1024` | the live log is cut only over this size |
| `disk_space_saved_dir` | `/var/tmp` | where the end of the live log is saved; another file system than the logs |
| `disk_space_audit_retention_months` | `3` | what was agreed with the customer; midPoint's default clean-up policy is 3 months |
| `disk_space_audit_cutoff` | today minus the retention | an older date, `YYYY-MM-DD`, to delete less |
| `disk_space_audit_export_dir` | not set | export the events there first; another file system than the database, writable for `midpoint` |
| `disk_space_target_percent` | `70` | under this a file system counts as fine again |

### From AWX or Ascender

The same three playbooks run as jobs, with nothing changed in the repository:

- **Project:** this repository. The playbooks show up as `ansible/disk-report.yml` and so on;
  the role and `group_vars` are found because they sit next to them. `ansible/ansible.cfg` is
  not read there (a job starts in the root of the repository) and nothing in it is needed.
- **Inventory:** a group `midpoint` with the server in it and the variables of `inventory.yml`,
  without the path of the key.
- **Credential:** a Machine credential with the SSH key of `root`.
- **Job templates:** one for each playbook. The two that change something prompt for the job
  type, so *Check* gives the plan, for variables (`disk_space_…`) and for the limit.
- **A workflow** for each of the two: the job as *Check* → an approval → the job as *Run*.
  Whoever approves reads the plan in the output of the first step. Variables given when the
  workflow starts reach both jobs. A plan that fails (nothing old enough to delete, a guard that
  refuses) ends the workflow before anybody is asked.
- **Started by the alert:** name the hosts of the inventory as the monitoring names the servers
  (the label `instance`), and whatever receives the disk alert can start the right workflow for
  that one server: `POST /api/v2/workflow_job_templates/<id>/launch/` with
  `{"limit": "<instance>"}`, the workflow chosen by the alert's `mountpoint`. Give it the token of
  a user whose only right is *Execute* on the two workflows; such a user cannot approve. The
  alert then prepares the plan and a person decides.

The stock execution environment is enough: the playbooks use `ansible.builtin` only.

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
- **Keys of the bucket and the two passphrases of the backups**: given in the environment of
  one run of the playbook, kept on the server in `/etc/pgbackrest/conf.d/secrets.conf` (root and
  `postgres`) and in `/etc/midpoint-backup/` (root only). The passphrases have to exist somewhere
  else too, a password manager for example: they are what makes the bucket readable after the
  server is gone.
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
`X-Forwarded-*` headers, a playbook for a full restore onto a new server (the steps are under
*Restoring for real*), a bucket that even a compromised server cannot empty (versioning or an
object lock on the bucket), upgrades of midPoint or PostgreSQL (the playbook installs, it does
not migrate), more than one midPoint node, tuning of PostgreSQL.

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

The three disk playbooks, on the same server and the same day, with midPoint running:

| What | Result |
|---|---|
| Report | names the file system over the target and the playbook to run; with PostgreSQL stopped it says so, and that nothing in the data directory may be deleted |
| Logs, `--check` | lists the two files and the cut of the live log; nothing on the server changed |
| Logs, for real | file system at 77 %: two rotated files older than 3 days deleted (500 MB), the live log of 1.1 GB emptied after its last 200 000 lines were saved to `/var/tmp`; 20 % after, the run took 12 seconds |
| midPoint after its log was emptied | not restarted; its next message landed at the start of the file (15 kB long, 16 kB on disk: no hole), because it holds the file open for appending |
| Logs, other paths | `compress` gzips instead of deleting; a later run with `delete` takes the compressed file; a repeated run changes nothing; a place for the saved copy on the file system of the logs is refused |
| Audit, `--check` | 240 000 events older than the cut-off, by month; nothing changed |
| Audit, for real | 761 MB of audit tables: the 240 000 events from January to August exported by ninja first (305 MB of XML, a 10 MB zip, about a minute), then deleted in 12 batches in about two minutes |
| Database after | the 480 000 deltas and 240 000 references of those events gone with them, no orphans; the 20 000 events inside the retention and the 404 real ones untouched; audit tables 761 MB before and after, as described above |
| Guards | refused: a server where the biggest table is not audit; a cut-off inside the retention; a second run with nothing old left (ends with whom to ask); PostgreSQL stopped. A run whose export file could not be found stopped before deleting anything |
| PostgreSQL stopped for a few seconds | midPoint logged warnings from its connection pool and answered `UP` again as soon as the database was back, without a restart |
| Started by the alert | the file system of the logs filled to 91 % with made-up rotated logs: `MidpointHostDiskAlmostFull` fired after its 5 minutes; a webhook of Alertmanager started the workflow for logs, for that server only, with the token of a user who may start the two workflows and nothing else (approving with that token: refused); the plan listed 11 files, 2640 MB; an e-mail said that it waits for an approval; after the approval the run deleted them (91 % → 3 %) and the alert cleared. Under ten minutes from the full disk to the empty one, six of them the alert's own waiting |
| As jobs in Ascender 25.7.3 | from a Kubernetes cluster elsewhere, with its stock execution environment (ansible-core 2.16): the report ran; the workflow for logs showed the plan (one made-up file of 200 MB, nothing changed), waited, and after the approval deleted the file (10 % → 3 %); a denied approval left the file where it was; a variable given at the start (`disk_space_rotated_keep_days`) showed in the plan; the workflow for audit, with nothing old on the server, stopped at its plan and asked nobody |

The old logs and audit records of the disk test were made up for it (files with the names midPoint's
default log configuration produces, events marked as synthetic) and removed afterwards.

Not tested there: a file system that is really full (77 % was the most; compressing needs room
for the compressed copy), a database file system anywhere near full, the stop on falling free
space, audit tables of a real size (the batch size and pause are the runbook's, the timing on
hundreds of millions of rows is not known), partitioned audit tables (there dropping a partition
is the way), and a database on a host of its own. In Ascender: the workflow for audit beyond its
plan, the time-out of an approval, a login other than `root`, and AWX itself (Ascender is a fork
of it), and approving by hand in the web interface (a job was started there; the approvals were
given through the API).

The backups, on the same server on 29 December 2026, with midPoint running: pgBackRest 2.60.2,
restic 0.20.0, a database of 164 MB. First with the repository in a directory on the server (a
stand-in for a mounted share), where things could be broken on purpose, then in an S3 bucket in
another location than the server (Hetzner Object Storage, path-style addressing).

| What | Result |
|---|---|
| First run with backups switched on | 118 tasks, none failed: both repositories created, PostgreSQL restarted once, a log segment seen in the repository, first full backup (164 MB of database, 32 MB in the repository) and first snapshot made, four timers running; a second and third run change nothing |
| midPoint during the restart of PostgreSQL | not restarted (same process as the day before); warnings from its connection pool, no `ERROR`, health `UP` again within the run |
| The log | a segment every five minutes or sooner, up to 130 kB each after compression |
| `backup-now.yml` | a differential backup in two seconds and a second snapshot; the report lists both |
| Restore test | passed in 8 to 9 seconds: backup fetched and verified, PostgreSQL replayed the log and opened in 5 seconds, 208 objects and the schema number of the running database, `pg_amcheck` clean, the one key the database names found in the restored keystore |
| The copy | no TCP listener, `archive_mode` off, on a timeline of its own; no trace of it in the repository afterwards |
| Restore to a moment | a row written three seconds before the chosen moment was in the copy, one written three seconds after was not; `--keep` left the copy up, `--clean` removed it |
| A damaged backup | 64 bytes overwritten in one file of the backup: the restore test failed on the checksum of that file and the metric went to 0; with the file put back it passed |
| A keystore that does not fit | a snapshot with a different keystore (made in a private mount namespace, the real home untouched): the test failed with "1 of the 1 keys the restored database names are NOT in the restored keystore" |
| The repository gone | directory moved away: the backup unit failed, both `midpoint_backup_repository_up` went to 0, PostgreSQL counted failed shipments and kept the segment; directory back: the segment was shipped within a minute, by itself |
| Guards of the restore test | refused: a working directory on the file system of the database, a path that does not look like its own, a moment in the future |
| Metrics | 17 series arrived in the Prometheus that already receives this server, under the same `instance` |
| The log not shipped, for real | `archive_command` made to fail for 45 minutes: after 35 minutes seven segments waited and the restore test failed with "the newest change in the restored database is 38 min older than the start of the test (limit 30 min)". `MidpointBackupLogNotShipped` fired 37 minutes after the stop, `MidpointBackupRestoreTestFailed` five minutes after the failed test; both arrived by e-mail. Put back: the seven segments were shipped within a minute and a half, the test passed, both alerts resolved |
| Moved to the S3 bucket | one run of the playbook with the keys in its environment: both repositories created in the bucket, first full backup and snapshot made, PostgreSQL not restarted again; a second run changes nothing |
| Restore test from the bucket | passed in 15 seconds: backup fetched and verified in 4, the database open in 8, keystore fetched and matched |
| As jobs in Ascender 25.7.3 | the report, a differential backup and the restore test, each from its own template, without any secret given to Ascender |

Not tested there: a restore onto a second server with midPoint started on the result, the expiry
of old backups after the retention, the limit on unsent log (`backup_archive_queue_max`), a
database of a real size (the timings above are for 164 MB), an S3 service of another provider
and host-style addressing, a share that is really mounted from elsewhere, a keystore with a
changed password, and the nightly and weekly timers firing by themselves (they were set up the
same day).

Not tested: RHEL-family 9 (the playbook has a step for it that did not run here), Java 21,
the default 2 GB heap on a larger server, other clouds, a login and work in midPoint
through the ingress (only the login page was loaded that way), the monitoring role on arm64, and
its path for a midPoint whose administrator password has already been changed (it then stops and
says what to do by hand). The image used has SELinux in
permissive mode, so neither the labelling step nor the SELinux switch for nginx has been proven
under enforcing.

## Licence

MIT, see [LICENSE](LICENSE).
