# midpoint-ansible

[midPoint](https://midpoint.evolveum.com/) on a plain Linux server: OpenTofu creates the server,
Ansible installs PostgreSQL and midPoint on it.

It is the counterpart of a [Helm chart](https://github.com/lukas-pastva/midpoint-helm) for the
many midPoints that do not run in Kubernetes. The server is laid out the way an operations
runbook expects to find one, with the things that grow (logs, database) on file systems of their
own, so that procedures such as "disk space is running out" can be rehearsed on it and later
automated against it.

> **Status:** written and checked statically (`tofu validate`, `ansible-lint`,
> `ansible-playbook --syntax-check`). It has **not yet been run against a real server**; this
> note goes away, and the *Tested* section gets filled in, when it has.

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
- **Java 21** by default (`midpoint_java_version`). midPoint 4.11 supports 21 and recommends 25.

## Not covered

TLS and a reverse proxy, backups, upgrades of midPoint or PostgreSQL (the playbook installs, it
does not migrate), more than one midPoint node, tuning of PostgreSQL.

## Tested

Not yet; see *Status* at the top.

## Licence

MIT, see [LICENSE](LICENSE).
