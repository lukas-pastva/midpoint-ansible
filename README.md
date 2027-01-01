# midpoint-ansible

[midPoint](https://midpoint.evolveum.com/) on a plain Linux server, with Ansible. One playbook
installs PostgreSQL and midPoint on a server you already have; the others are for the days
after: backups, a restore, an upgrade, a disk that fills up. They run from a laptop or as jobs
in Ascender.

It is the counterpart of a [Helm chart](https://github.com/lukas-pastva/midpoint-helm) for the
many midPoints that do not run in Kubernetes. The server is laid out the way an operations
runbook expects to find one, with the things that grow (logs, database) on file systems of their
own, so that procedures such as "disk space is running out" can be rehearsed on it and later
automated against it.

Every section below says the essential; the lines marked ▸ open the rest.

## What you get

| | |
|---|---|
| midPoint | 4.11.2 from the binary distribution in `/opt/midpoint`, service `midpoint`, user `midpoint` |
| midPoint home | `/opt/midpoint/var` (configuration, keystore, **logs**) on its own file system |
| Database | PostgreSQL 16 from the PostgreSQL project's packages, service `postgresql-16`, data in `/var/lib/pgsql/16/data` on its own file system |
| Repository | native PostgreSQL repository with audit and scheduler tables, in the schema of the role `midpoint`, which is not a superuser |
| Storage | one LVM volume group (`vg0`) on a separate disk: 3 GB for the midPoint home, 5 GB for PostgreSQL, the rest left free so that a file system can be grown |
| Network | midPoint is reached through an SSH tunnel, PostgreSQL listens on the loopback only. Keeping everybody else out is the job of the firewall in front of the server, which is yours (see *The server*) |
| Optional | a TLS proxy on port 8443 for one named caller, for example a reverse proxy or an ingress somewhere else (see *Behind a reverse proxy*) |
| Optional | monitoring: metrics of midPoint and of the server, pushed to a Prometheus elsewhere (see *Monitoring*) |
| Optional | logs: the log of midPoint, of PostgreSQL and of nginx and the journal of the server, pushed to a Loki elsewhere (see *Logs*) |
| Optional | backups: the database with pgBackRest, restorable to any moment, and the midPoint home with restic, both encrypted, to an S3 bucket or a mounted share, with a restore test that runs every week (see *Backups*) |
| For the day the server is lost | `restore.yml`: a new server, installed by the same playbook, gets the database and the midPoint home back from the backups and starts midPoint on them. Also the way to a copy for a rehearsal (see *Restoring onto another server*) |
| For a new release | `upgrade.yml`: a maintenance release of midPoint, with ninja and in the order of the upgrade guide, checked before and after (see *Upgrading midPoint*) |
| For the day a disk fills up | three playbooks: a report that changes nothing, one that frees space taken by logs, one that deletes audit records older than the retention (see *When a disk fills up*) |

```text
/dev/sda1                  /                    operating system, /opt/midpoint (the software)
/dev/mapper/vg0-midpoint   /opt/midpoint/var    midPoint home: config.xml, keystore, log/
/dev/mapper/vg0-pgsql      /var/lib/pgsql       PostgreSQL
```

<details>
<summary><b>Layout of the repository</b></summary>

```text
ansible/
  site.yml            installs: the six roles below, in this order
  roles/storage       volume group, logical volumes, XFS, mounts
  roles/postgresql    PostgreSQL server
  roles/midpoint      Java, the distribution, database and schema, config.xml, systemd unit
  roles/proxy         optional: nginx with TLS in front of midPoint (off by default)
  roles/monitoring    optional: node_exporter, midpoint-exporter and a Prometheus agent; Grafana Alloy
                      for the logs (off by default)
  roles/backup        optional: pgBackRest, restic, their timers, the restore test (off by default)
  backup-*.yml        a report of the backups, a backup now, the restore test
  restore.yml         a restore onto another server
  upgrade.yml         an upgrade of midPoint
  disk-*.yml          a disk that is filling up: report, free the logs, free the audit
  roles/disk_space    what the three disk playbooks do
  group_vars/all.yml  every setting and its default
  inventory.example.yml
```

</details>

## The server

The playbooks do not create the server. Bring one, from any provider or of your own:

| | |
|---|---|
| System | RHEL family 9 or 10 (Rocky Linux, AlmaLinux). Tested on Rocky Linux 10.3 |
| Size | 2 vCPU and 4 GB of memory will do for a test; the default heap wants 8 GB (see *Use*) |
| Disks | the system disk and one more, empty and unformatted, of 10 GB or more. It gets the volume group |
| Login | SSH as `root` with a key |
| Firewall | in front of the server: SSH from your own networks and from whatever will run the playbooks, and nothing else |
| Outgoing | the server fetches what it installs itself: packages, the midPoint distribution, the binaries of the optional roles |

The firewall matters. midPoint answers plain HTTP on port 8080 on every address of the server,
and the playbooks set up no firewall on the server itself.

## Use

You need Ansible with the collections `community.general` and `ansible.posix` (the full
`ansible` package has them).

```bash
# 1. say where the server is
cd ansible
cp inventory.example.yml inventory.yml            # its address, the login, the empty disk

# 2. midPoint
ansible-playbook site.yml

# 3. log in
ssh -L 8080:localhost:8080 root@<address>
# browse to http://localhost:8080/midpoint, user "administrator"
ssh root@<address> cat /root/midpoint-administrator-initial-password
```

The playbook can be run again at any time; it changes only what differs. It ends by printing what
an operator looks at first: the file systems, the two services and midPoint's health.

midPoint gets a 2 GB heap by default, which wants a server with 8 GB of memory. On a smaller one
give it less. Whatever belongs to one server goes under its name in the inventory, as the example
file shows; `inventory.yml` is not committed.

## Behind a reverse proxy

midPoint answers plain HTTP, so port 8080 should not be opened to another machine. When a reverse
proxy or an ingress elsewhere has to reach it, switch on the proxy role: nginx listens on 8443
with a certificate made on the server and passes requests to midPoint on the loopback.

```yaml
# ansible/inventory.yml, under the server
midpoint_proxy_enabled: true
```

In the firewall, open port 8443 to the one address that may connect and to nobody else.

<details>
<summary><b>The certificate, and the other side in Kubernetes</b></summary>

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

</details>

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

<details>
<summary><b>Switching it on, what arrives, and the user the exporter gets</b></summary>

```yaml
# ansible/inventory.yml, under the server
monitoring_enabled: true
monitoring_remote_write_url: https://prometheus.example.com/api/v1/write
monitoring_remote_write_username: midpoint-vm
monitoring_instance: midpoint.example.com        # the name on dashboards and in alerts
monitoring_labels: {env: test, country: sk}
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

</details>

### Logs

With an address to send them to, the same role installs a fourth service,
[Grafana Alloy](https://grafana.com/docs/alloy/latest/), which reads the logs of the server and
pushes them to [Loki](https://grafana.com/oss/loki/). Again nothing has to reach in.

```yaml
# ansible/inventory.yml, next to the monitoring_* lines above
monitoring_logs_url: https://logs.example.com/loki/api/v1/push
```

<details>
<summary><b>What is read, how a record is labelled, and what is worth knowing</b></summary>

| Source | What is read | What a record is |
|---|---|---|
| `midpoint` | `/opt/midpoint/var/log/midpoint.log` | a line that starts with a date, with the lines of a stack trace under it |
| `postgresql` | the log files in the data directory | a line with a time and a level, with the `DETAIL`, `HINT`, `CONTEXT` and `STATEMENT` lines under it |
| `nginx` | `access.log` and `error.log`, when the proxy is on | a line |
| `journal` | everything systemd keeps: the services, the backups, sshd and sudo, the kernel | a message, with its unit as a label |

Every record carries the `instance` and the labels of the metrics, so a dashboard can put the
log of a midPoint under its graphs, and a `source`. Where the record states a level, it becomes
a label in the same five words whatever the source (`DEBUG`, `INFO`, `WARN`, `ERROR`, `FATAL`:
PostgreSQL's `LOG` is `INFO`, the journal's `err` is `ERROR`), so that
`{instance="midpoint.example.com", level=~"ERROR|FATAL"}` is everything that went wrong on that
server. The time of a record is the time written in it, not the time it was read: what is sent
late (the first run, a receiver that was away) still lands where it happened.

Worth knowing:

- **The same user and password as the metrics.** The collector reads the password file of the
  agent; put the push path of Loki behind the same login as the remote write path and one
  credential per server covers both.
- **The collector may read every file and change none.** It runs as its own user `alloy` with
  one capability, `CAP_DAC_READ_SEARCH`, on a file system that is read-only for it. The log of
  PostgreSQL lies inside the data directory, where PostgreSQL lets nobody but `postgres` in, so
  membership in a few groups would not have been enough.
- **A receiver that is away loses nothing for about an hour.** A batch is retried that long
  and reading waits meanwhile; the logs stay on the disk and the collector remembers how far
  it got (`/var/lib/alloy`).
- **Loki has to be asked for old records that arrived late.** By default a query for anything
  older than three hours does not ask the ingester, so a backlog stays invisible until it is
  written to storage. `query_ingesters_within: 0` on the Loki side shows it at once.
- **Alloy is 1.22.1 on purpose.** The journal reader of 1.23.0 crashes on Enterprise Linux 10
  ([grafana/alloy#8046](https://github.com/grafana/alloy/issues/8046)); it did here.
- **What the disk playbooks delete stays readable in Loki** for as long as Loki keeps it, which
  makes the decision to free space taken by old logs an easier one.

</details>

## Backups

Off by default. Switched on, the server backs itself up to somewhere that is not the server: an
S3 bucket, or a directory that is a share mounted from elsewhere.

| What | With what | How often |
|---|---|---|
| The database | [pgBackRest](https://pgbackrest.org/): a full backup on Sunday, a differential one on the other nights | nightly |
| The write-ahead log of the database | pgBackRest, called by PostgreSQL for every finished segment | at least every 5 minutes |
| The midPoint home (keystore, `config.xml`, the database password, schema extensions, connectors; not the logs) | [restic](https://restic.net/), right after the database | nightly |

<details>
<summary><b>Why it is built this way</b></summary>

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

</details>

<details>
<summary><b>Switching it on</b></summary>

Switch it on in the inventory, under the server:

```yaml
backup_enabled: true
backup_repository: s3                              # or: directory
backup_s3_endpoint: fsn1.your-objectstorage.com    # any S3: the host name only
backup_s3_bucket: my-midpoint-backups              # has to exist
backup_s3_region: fsn1
# backup_directory: /mnt/backup                    # for "directory": a share mounted from elsewhere
```

(`backup_read_only: true` is for a server that restores from these backups and must not write
into them; see *Restoring onto another server*)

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

</details>

### The restore test

A backup nobody has restored is a hope. Every Monday (`backup_restore_test_calendar`) the server
proves its own backups by restoring them.

<details>
<summary><b>What the test does, what it reports, and a copy of the database at a chosen moment</b></summary>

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

</details>

### Playbooks and scripts

Four timers do the regular work: `midpoint-backup-full`, `midpoint-backup-diff`,
`midpoint-restore-test` and `midpoint-backup-metrics`. The three `backup-*.yml` playbooks
need no secret, so they run from Ascender as they are.

<details>
<summary><b>The playbooks and the scripts behind them</b></summary>

| Playbook | Script on the server | |
|---|---|---|
| `backup-report.yml` | `midpoint-backup-report` | which backups there are and how old, whether the log keeps arriving, the last restore test, the next runs. Changes nothing |
| `backup-now.yml` | `midpoint-backup full\|diff\|incr` | a backup now: before an upgrade, before a risky change, after the keystore changed |
| `backup-restore-test.yml` | `midpoint-restore-test` | the restore test, now |
| `restore.yml` | `midpoint-restore --plan \| --onto NAME` | the database and the midPoint home back from the backups, on a server that only reads them (see *Restoring onto another server*) |
| | `midpoint-restic ...` | restic with this server's repository and keys, for a person |

</details>

### Watching them

With the monitoring role on the same server, the state of the backups travels with the other
metrics. [midpoint-grafana-dashboards](https://github.com/lukas-pastva/midpoint-grafana-dashboards)
has seven alerts on them and a *Backups* row on the *Server* dashboard.

<details>
<summary><b>The metrics, the seven alerts, and a bucket that cannot be reached</b></summary>

The scripts write the state into the textfile directory of node_exporter:
`midpoint_backup_last_success_timestamp_seconds{part="database"|"home"}`,
`midpoint_backup_count`, `midpoint_backup_repository_up`, `midpoint_backup_wal_pending_files`,
`midpoint_backup_wal_archived_timestamp_seconds`, `midpoint_backup_restore_test_success` and a
few more.

The seven alerts: a backup older than 26 hours, no backup at all, a repository that cannot be
read, a log that is not shipped, a restore test that failed, one that has not passed for 8
days, a state that is no longer reported.

**When the bucket cannot be reached**, PostgreSQL keeps the unsent log next to the database and
tries again; an alert fires after half an hour. Past 1 GB (`backup_archive_queue_max`) pgBackRest
drops the unsent log instead of letting it fill the file system and stop the database: midPoint
stays up, restoring to a moment inside the gap is lost, and the next backup starts a new
unbroken stretch.

</details>

### Restoring onto another server

`restore.yml` puts the database and the midPoint home back from the backups and starts midPoint
on them. It is for a server that `site.yml` has just installed: the one that stands in for a
lost server, or a copy next to the original, to rehearse the restore or an upgrade on real data.

<details>
<summary><b>How the copy is kept from harming the original, the commands, and what the playbook does</b></summary>

The server it restores onto **only reads the repository**:

- `backup_read_only: true`, with `backup_enabled` and the same `backup_*` settings and secrets
  as the original, installs the tools and nothing else: no shipping of the log, no timers, no
  backup. `midpoint-backup` refuses to run there, and `midpoint-restic` allows only the commands
  that read and leaves no lock behind.
- The restored PostgreSQL is told twice not to ship its log (pgBackRest writes it, and the
  script overwrites the setting that came along from the original) and is stopped at once if
  it comes up otherwise. Two servers that write their history into one repository leave it
  with two, and a later restore could follow the wrong one.
- `midpoint_scheduler_initially_stopped: true` starts midPoint with its task scheduler stopped,
  so that a copy does not run the reconciliations of the original against the same systems.
  Start it under *Server tasks > Nodes* when the server is to take over. It does not stop a
  person who logs in: a copy holds the same accounts and the same passwords of resources.

```sh
# a second server, in an inventory file of its own, so that no run meant for the copy can
# reach the original: the host midpoint-copy with its address and disk, the backup_* settings
# of the original, backup_read_only: true and midpoint_scheduler_initially_stopped: true
cd ansible
cp inventory.example.yml inventory-copy.yml
ansible-playbook -i inventory-copy.yml site.yml          # with the backup secrets in the environment, once
ansible-playbook -i inventory-copy.yml restore.yml -l midpoint-copy --check     # what would be restored
ansible-playbook -i inventory-copy.yml restore.yml -l midpoint-copy -e restore_onto=midpoint-copy
```

What the playbook does:

1. It shows the plan: which backup and which snapshot, what is on the server now, whether there
   is room. With `--check` that is all.
2. It wants the name of the server once more (`restore_onto`), and a server that does not ship
   a log of its own. Then midPoint and PostgreSQL are stopped, the database directory is moved
   aside (kept as `data.before-restore-<time>`; `-e restore_keep_old=false` drops it) and
   pgBackRest restores into its place. PostgreSQL replays the log and has to open with
   midPoint's data in it.
3. The midPoint home comes from the restic snapshot: the keystore, `config.xml`, the database
   password and what else it holds. The three that were on the server are kept in a tar file
   in `/root`. Then two questions: does the restored database accept midPoint's login with the
   restored password file, and does the keystore hold every key the database names.
4. `config.xml` is written for this server, midPoint is started and has to answer. The run ends
   with the services, the health, whether the database ships a log (it must not), the state of
   the scheduler and the errors in midPoint's log since the start.

For the database as it was at a moment, add `-e 'restore_time="2026-12-29 12:50:00"'` (the
server's time zone). The midPoint home then comes from the newest snapshot that is not younger
than that moment.

**Not automated: making the restored server the owner of the backups.** When the original is
gone for good, the clean way is a new repository (another bucket or folder) and the old one
kept as history: PostgreSQL has to forget the `archive_mode = off` that the restore wrote
(`ALTER SYSTEM RESET archive_mode`), then `backup_read_only: false` with the new destination
and `site.yml`. Switching `backup_read_only` off against the old repository would work too,
because the restored database is a physical copy and the repository takes it for the same
server. That is the very danger while the original lives. Neither was rehearsed here.

</details>

## Upgrading midPoint

`upgrade.yml` takes one server from one maintenance release to a newer one (4.11.2 to 4.11.3),
with ninja and in the order of the
[upgrade guide](https://docs.evolveum.com/midpoint/reference/upgrade/upgrade-guide/).

```sh
ansible-playbook upgrade.yml -l midpoint-copy -e upgrade_to=4.11.3 -e upgrade_only_check=true    # steps 1 and 2
ansible-playbook upgrade.yml -l midpoint-copy -e upgrade_to=4.11.3 -e upgrade_host=midpoint-copy
```

Rehearse it on a copy first: that is what `restore.yml` is for. Afterwards set
`midpoint_version` for the server to the new release, so that `site.yml` describes what is
installed (`site.yml` itself never upgrades: it unpacks the distribution only where there is none).

<details>
<summary><b>The five steps</b></summary>

1. The ninja of the **installed** release checks what is there, while midPoint runs: every node
   on one version, the schema of the database the one that release expects
   (`pre-upgrade-check`), nothing deprecated or removed in the objects (`verify`; its report
   stays in `/var/tmp/midpoint-upgrade-<release>/`).
2. The new distribution is downloaded and unpacked beside the installation, and has to answer
   as the release that was asked for.
3. midPoint is stopped. A server that owns its backups makes one now.
4. The ninja of the **new** release runs the upgrade scripts of the repository and of the audit
   (`run-sql --upgrade`; they add only what is missing) and replaces the installation
   (`upgrade-installation`, with the replaced files kept). The new start script writes the
   systemd unit again.
5. The initial objects of the new release are merged in (`initial-objects`, a dry run first),
   midPoint is started and has to answer, and `pre-upgrade-check` of the new ninja has to pass:
   the node now reports the new version, and the schema is the one the new release expects.

</details>

<details>
<summary><b>Worth knowing, all of it found by doing it</b></summary>

- **`pre-upgrade-check` belongs to the installed release.** The one of 4.11.3 refuses a
  repository whose node reports 4.11.2 ("versions [4.11.2] that doesn't match supported version
  for upgrade (4.11.3)"): it asks whether a server is ready to *leave* its release. So the
  check is made before by the old ninja and after by the new one.
- **`upgrade-installation` stops half way at a directory that is not midPoint's own**, after it
  has replaced the jars. The archive of the distribution leaves one behind: tar makes
  `doc/samples` as root, because the archive does not list it. The midpoint role now gives the
  whole installation to midPoint, and the playbook does it again before this step.
- **A run that fails after step 3 began can be started again** with the same arguments. It
  goes on from step 3 (every step from there can be repeated) and midPoint stays stopped until
  it gets through.
- **The way back.** ninja keeps the installation it replaced in `/opt/midpoint/.backup-<number>`
  (about 260 MB each time; remove it when the upgrade is accepted). Stop midPoint, copy its
  content, all but the empty `var`, back over `/opt/midpoint` and run `site.yml` with the old
  `midpoint_version`. When
  the release changed the schema of the database, the database has to go back as well, to the
  moment before the upgrade: that is what the backup of step 3 and the log are for.
- **Another feature release** (4.11 to 4.12) is refused unless the run says
  `upgrade_feature_release=true`. The guide asks for more there: be on the last maintenance
  release first, read what was removed, act on the report of `verify`.

</details>

## When a disk fills up

Two things on a midPoint server grow all the time and cause nearly every "disk full" incident:
its log files, and the audit records in the database. The usual runbook for a disk usage alert
is: find out which file system is full, free space in the logs or in the audit data, check that
everything works, then find the cause. Three playbooks do the first three steps and collect the
facts for the fourth. They can be run by hand, or as jobs in Ascender with an approval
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

After audit records are deleted the file system does not have to get emptier. PostgreSQL keeps
the freed space inside the table files and fills it with new records, so the tables stop growing
for as long as it took to produce what was deleted. That ends the incident; getting the space
back to the file system is a job for a maintenance window.

<details>
<summary><b>What the playbooks refuse to do, which is the point of them</b></summary>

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

</details>

<details>
<summary><b>The settings changed most often</b></summary>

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

</details>

### From Ascender

The same three playbooks run as jobs, with nothing changed in the repository.
The stock execution environment is enough: the playbooks use `ansible.builtin` only.

<details>
<summary><b>What to set up in Ascender</b></summary>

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

</details>

## Passwords

Nothing secret is in this repository, and the playbook keeps secrets on the server.

<details>
<summary><b>Where each secret lives</b></summary>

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
  by the agent and, when the logs are sent out too, by the log collector, which uses the same
  one. You may also put it there yourself.
- **Keys of the bucket and the two passphrases of the backups**: given in the environment of
  one run of the playbook, kept on the server in `/etc/pgbackrest/conf.d/secrets.conf` (root and
  `postgres`) and in `/etc/midpoint-backup/` (root only). The passphrases have to exist somewhere
  else too, a password manager for example: they are what makes the bucket readable after the
  server is gone.
- **Keystore password**: the distribution's default. Change it before you store anything that
  matters in this midPoint.

</details>

## Choices worth knowing

Where the playbooks do something another way than one might expect, and why.

<details>
<summary><b>The six choices</b></summary>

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

</details>

## Not covered

Creating the server and the firewall in front of it (see *The server*), a firewall on the
server itself, a certificate from a public authority and publishing midPoint to the internet directly (the
proxy role is meant for one caller that is given the certificate), telling midPoint about
`X-Forwarded-*` headers, making a restored server the owner of the backups (see *Restoring onto
another server*), a bucket that even a compromised server cannot empty (versioning or an
object lock on the bucket), an upgrade of midPoint to another feature release or of several
nodes, upgrades of PostgreSQL, more than one midPoint node, tuning of PostgreSQL.

## Tested

Everything here was run for real in the last days of December 2026, on one server and on a
second one beside it. Each part says what was done and what was measured, and ends with what
was not tested.

<details>
<summary><b>Installation, the server, monitoring and logs</b></summary>

One run from nothing, on 28 December 2026: Hetzner Cloud `cx23` (2 vCPU, 4 GB) in Helsinki with
a second disk of 10 GB and the provider's firewall in front, Rocky Linux 10.3, ansible-core 2.21,
PostgreSQL 16.16, OpenJDK 25.0.5, midPoint 4.11.2 with a 1536 MB heap.

| What | Result |
|---|---|
| First run of the playbook | 38 tasks, none failed, 3 min 50 s; midPoint answered `{"status":"UP"}` about a minute and a half after its first start |
| Second run | changes nothing |
| File systems | `/opt/midpoint/var` 3 GB and `/var/lib/pgsql` 5 GB on `vg0`, 2 GB free in the group |
| Database | 107 tables in the schema `midpoint`, owned by the role `midpoint`, which is not a superuser; extensions `intarray`, `pg_trgm`, `fuzzystrmatch` |
| midPoint log after the first start | no `ERROR` line |
| Login | `administrator` with the password the playbook saved, through the REST API on the server |
| From outside, through that firewall | ports 8080 and 5432 closed, SSH open to the named networks only |
| Proxy role | midPoint answers on 8443 with the certificate verified; the firewall lets nobody but the named caller reach the port |
| Behind an ingress | ingress-nginx 1.15 in a Kubernetes cluster elsewhere, with the certificate verified and a Google sign-in in front: the login page of midPoint loads in a browser, with its styles and scripts |
| Reboot of the server | file systems mounted, PostgreSQL and then midPoint started by themselves, midPoint up again in about a minute and a half |
| Memory on the 4 GB server | midPoint about 1.5 GB, 1.5 GB still available |
| Monitoring role, first run | node_exporter 1.13.1, midpoint-exporter 0.2.1 and Prometheus 3.17.0 as an agent installed; role and user `exporter` created in midPoint; all six collectors of the exporter read midPoint; the receiver (Prometheus behind an ingress with HTTP Basic) accepted the samples, none refused; a second run changes nothing |
| What arrives | about 150 series of midPoint and 680 of the server, under one `instance`; the three services together take about 140 MB of memory |
| Logs, first run (29 December) | Alloy 1.22.1 installed and checked against its checksum; Loki 3.7 behind an ingress with HTTP Basic took the batches, none refused; midPoint and PostgreSQL were not restarted; a second run and a dry run change nothing. Alloy 1.23.0, tried first, crashed in its journal reader on every start |
| Which logs arrive | midPoint (its 14 records of the day, each at the time written in it, with `WARN` and `INFO`), PostgreSQL (one stream per file; `INFO`, `ERROR` and `FATAL`, a `FATAL` of seven hours before at its own time), nginx access and error, the journal by unit |
| A line written on the server | a marker written with `logger` was in Loki, under the instance of the server and with its level, within 12 seconds |
| The public door | with the login only the push path answers (every other path of Loki: 404); a wrong password: 401 |
| The collector | runs as `alloy` with the one capability and nothing else; about 215 MB of memory |
| Disk alert, for real | the 3 GB file system of the midPoint home filled to 87 %: `MidpointHostDiskUsageHigh` fired after its 10 minutes and was delivered by e-mail; filled to 93 %: `MidpointHostDiskAlmostFull` fired after its 5 minutes; files removed: both resolved. midPoint stayed up, no error in its log |

Not tested there: RHEL-family 9 (the playbook has a step for it that did not run here), Java 21,
the default 2 GB heap on a larger server, a server of another provider or of your own (the
name of the empty disk differs from one to the next), a login and work in midPoint
through the ingress (only the login page was loaded that way), the monitoring role on arm64, and
its path for a midPoint whose administrator password has already been changed (it then stops and
says what to do by hand). Of the logs: a stack trace of midPoint on this server (its log had
none that day), the rotation of midPoint's log at midnight and the disk playbook emptying it
while the collector reads it, a receiver that stays away for longer than the hour, and the
history of PostgreSQL's log before the first run (part of it was refused, because two files
were then read into one stream). The image used has SELinux in
permissive mode, so neither the labelling step nor the SELinux switch for nginx has been proven
under enforcing.

</details>

<details>
<summary><b>The three disk playbooks: by hand, from Ascender, started by the alert</b></summary>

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
plan, the time-out of an approval, a login other than `root`, and approving by hand in the web
interface (a job was started there; the approvals were given through the API).

</details>

<details>
<summary><b>The backups</b></summary>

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

Not tested there: the expiry
of old backups after the retention, the limit on unsent log (`backup_archive_queue_max`), a
database of a real size (the timings above are for 164 MB), an S3 service of another provider
and host-style addressing, a share that is really mounted from elsewhere, a keystore with a
changed password, and the nightly and weekly timers firing by themselves (they were set up the
same day).

</details>

<details>
<summary><b>A restore onto a second server and an upgrade on it</b></summary>

A restore onto a second server and an upgrade on it, on 29 December 2026. The second server
(same type, another address, an inventory file of its own) was installed by
`site.yml` as a server that only reads the bucket, with the backup secrets taken from a
password manager into the environment of that one run. The first server kept running
throughout. The second one was deleted afterwards.

| What | Result |
|---|---|
| `restore.yml` on the new server | 1 minute 55 seconds for the playbook; in it the restore itself 22 seconds (164 MB of database fetched and checked in 9, open in 16) and midPoint's start about a minute. 208 objects, 2 users, the schema number of the original |
| How fresh | the newest change in the restored database was 4 minutes 31 seconds older than the start of the restore the first time, 53 seconds the second time (the log is shipped every five minutes or sooner) |
| midPoint on the result | health `UP`, task scheduler not started ("Scheduler was not started because of system configuration 'schedulerInitiallyStopped' setting"), no `ERROR` in its log |
| Can it read what it stored encrypted | the passwords of the users are stored encrypted, not hashed. A user of the original logged in over REST on the copy with its password from the original (piped from server to server, never displayed): HTTP 200; with a wrong password: 401 |
| The copy and the repository | the copy on timeline 2, `archive_mode` off, nothing archived, no timer on; `midpoint-backup` and `midpoint-restic backup` refused there |
| The original and the repository | same midPoint process as before, the repository still held timeline 1 only and no history file, the same two backups and two snapshots, no lock left; its log kept arriving during all of it |
| Restore to a moment | asked for 12:50:00: the newest change in the result was from 12:49:59, midPoint started on it. A moment before the oldest backup: refused in the plan, nothing changed |
| Guards of the restore | `--check` shows the plan and changes nothing; without `restore_onto` nothing is touched |
| A second restore over the first | the same result; the replaced database kept beside the new one, or not with `restore_keep_old=false` |
| `upgrade.yml` on the restored copy, 4.11.2 to 4.11.3 | 3 minutes 24 seconds for the playbook, midPoint down for 2 minutes 3 seconds (53 seconds of it its own start). Schema numbers 67 and 16 before and after (this release changes none), 198 initial objects compared and none changed, the node reports 4.11.3, no `ERROR`, the login above still works. A second run: "nothing to upgrade", no change |
| Checks only | `upgrade_only_check=true`: both checks passed (208 objects verified, nothing critical), the new distribution unpacked beside, midPoint not touched |
| Guards of the upgrade | refused, with nothing changed: no server named, an older release, another feature release |
| A failure half way, for real | on a fresh installation ninja stopped while replacing the files, at the directory tar had made as root: jars already replaced, midPoint stopped. With the cause fixed, a second run went on from step 3 and finished (the note that an upgrade was under way was written by hand that time: the playbook learned to write it from this very failure) |
| The way back | on that fresh installation: the 4.11.2 files copied back from the directory ninja kept, `site.yml`: midPoint answered as 4.11.2 again, its `pre-upgrade-check` passed, no `ERROR` |

Two more mistakes of the first draft were found by this rehearsal and are fixed: restic puts
back the owner of every directory on the way to what it restores, and the midPoint user had
another number on the new server, so the installation directory ended up belonging to nobody
(the home is now fetched into a directory of its own and moved into place); and the
`pre-upgrade-check` of the new release was run against the old installation, which it refuses.

Not tested there: making the restored server the owner of the backups, the refusal of
`midpoint-restore` on a server that ships its own log (the guard is in the script and in the
playbook; neither was run against such a server), the backup that
`upgrade.yml` makes on a server that owns its backups (the copy only reads them), a release that
changes the schema of the database or merges initial objects, another feature release, an
upgrade of the first server itself (it still runs 4.11.2), the way back with a restored
database, and a database of a real size.

</details>

## Licence

MIT, see [LICENSE](LICENSE).
