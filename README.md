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

```text
/dev/sda1                  /                    operating system, /opt/midpoint (the software)
/dev/mapper/vg0-midpoint   /opt/midpoint/var    midPoint home: config.xml, keystore, log/
/dev/mapper/vg0-pgsql      /var/lib/pgsql       PostgreSQL
```

## Layout of the repository

```text
infra/      OpenTofu for Hetzner Cloud: server, data volume, firewall; writes ansible/inventory.yml
ansible/    site.yml and three roles
  roles/storage       volume group, logical volumes, XFS, mounts
  roles/postgresql    PostgreSQL server
  roles/midpoint      Java, the distribution, database and schema, config.xml, systemd unit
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

TLS and a reverse proxy, backups, upgrades of midPoint or PostgreSQL (the playbook installs, it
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
| Reboot of the server | file systems mounted, PostgreSQL and then midPoint started by themselves, midPoint up again in about a minute and a half |
| Memory on the 4 GB server | midPoint about 1.5 GB, 1.5 GB still available |

Not tested: RHEL-family 9 (the playbook has a step for it that did not run here), Java 21,
the default 2 GB heap on a larger server, other clouds. The image used has SELinux in
permissive mode, so the labelling step has not been proven under enforcing.

## Licence

MIT, see [LICENSE](LICENSE).
