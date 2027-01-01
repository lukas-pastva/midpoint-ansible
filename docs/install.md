# Installing midPoint on an empty server

Part of [midpoint-ansible](../README.md). **With a midPoint that runs already, this page is not
needed:** go to [Onboarding](../README.md#onboarding).

`site.yml` installs PostgreSQL and midPoint on a server you bring. It is how the server was built
on which the runbooks of this repository were rehearsed, and how the second server is made that
`restore.yml` restores onto. The server is laid out the way an operations runbook expects to
find one, with the things that grow (logs, database) on file systems of their own, so that
procedures such as "disk space is running out" can be rehearsed on it and later automated
against it.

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
| Optional | the onboarding in the same run: monitoring, logs and backups, where they are switched on in the inventory ([Onboarding](../README.md#onboarding)) |

```text
/dev/sda1                  /                    operating system, /opt/midpoint (the software)
/dev/mapper/vg0-midpoint   /opt/midpoint/var    midPoint home: config.xml, keystore, log/
/dev/mapper/vg0-pgsql      /var/lib/pgsql       PostgreSQL
```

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

With `monitoring_enabled` or `backup_enabled` set for the server, the same run goes on with the
onboarding: the two roles that `onboard.yml` runs. Their settings, and the secrets they take
from the environment, are under [Onboarding](../README.md#onboarding).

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

## Passwords

Nothing secret is in this repository, and the playbook keeps secrets on the server. (What the
monitoring and the backups keep is under [Passwords](../README.md#passwords) in the README.)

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

Where the playbook does something another way than one might expect, and why.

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

Creating the server and the firewall in front of it (see *The server*), a firewall on the
server itself, a certificate from a public authority and publishing midPoint to the internet
directly (the proxy role is meant for one caller that is given the certificate), telling
midPoint about `X-Forwarded-*` headers, more than one midPoint node, tuning of PostgreSQL.

## Tested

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

Not tested: RHEL-family 9 (the playbook has a step for it that did not run here), Java 21, the
default 2 GB heap on a larger server, a server of another provider or of your own (the name of
the empty disk differs from one to the next), and a login and work in midPoint through the
ingress (only the login page was loaded that way). The image used has SELinux in permissive
mode, so neither the labelling step nor the SELinux switch for nginx has been proven under
enforcing.

What was then run on this server, from the monitoring to a restore and an upgrade on a copy of
it, is under [Tested](../README.md#tested) in the README.
