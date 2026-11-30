# Two-node verification: NFS + shared PostgreSQL

Verifies that two revad nodes share the localfs store through one PostgreSQL
database and one NFS tree: metadata written on A is visible on B, shares work
across nodes, and concurrent writes do not lose entries.

Written against `revad-armv7-5947bf47`; adjust the tag if a newer release is
used.

## Topology

```
node1: revad + PostgreSQL + NFS server
  /srv/reva            personal root
  /srv/reva-projects   project root
        |  NFS 2049            |  PostgreSQL 5432
        v                      v
node2: revad only (same config, same ports)
```

Both nodes run the same `revad.toml` except for three values:

1. `[shared] db_host` -> node1
2. `[http] address` -> `0.0.0.0:38001` (so node1 can reach it)
3. LDAP host, if it points at `127.0.0.1`

Ports can stay identical: they are different machines.

## 1. Preflight on node1

```bash
id revad
grep -nE '^\s*(root|db_host|db_name|db_username|db_engine)\s*=' /etc/revad/revad.toml
grep -nE 'ldap://|ldaps://|share_folder' /etc/revad/revad.toml
systemctl cat revad | sed -n '1,40p'
```

Record the revad UID/GID, the two storage roots and `share_folder`. The live
check below assumes `share_folder = "MyShares"`.

## 2. PostgreSQL on node1

Set `listen_addresses = 'localhost,<NODE1_IP>'` in `postgresql.conf`, then:

```bash
echo 'host reva reva <NODE2_IP>/32 scram-sha-256' >> /etc/postgresql/*/main/pg_hba.conf
systemctl restart postgresql
```

From node2:

```bash
DBPW=$(awk '/^\[shared\]/{f=1;next} /^\[/{f=0} f && /db_password/{sub(/^[^=]*=[ ]*/,""); gsub(/"/,""); print; exit}' /etc/revad/revad.toml)
PGPASSWORD="$DBPW" psql -h <NODE1_IP> -U reva -d reva -c 'select 1;'
```

Restrict 5432 to node2 at the firewall.

## 3. NFS export on node1

```bash
apt-get install -y nfs-kernel-server
cat >> /etc/exports <<'EOF'
/srv/reva           <NODE2_IP>(rw,sync,no_subtree_check)
/srv/reva-projects  <NODE2_IP>(rw,sync,no_subtree_check)
EOF
exportfs -ra
systemctl enable --now nfs-server
exportfs -v
```

revad runs as `revad`, so `no_root_squash` is not needed; matching UIDs are.

## 4. node2 OS

```bash
apt-get install -y nfs-common chrony
systemctl enable --now chrony
groupadd -g <GID> revad
useradd -u <UID> -g <GID> -M -s /usr/sbin/nologin revad
```

## 5. Mount on node2

`/etc/fstab`:

```
<NODE1_IP>:/srv/reva          /srv/reva          nfs4 rw,hard,intr,vers=4.2,actimeo=1,_netdev 0 0
<NODE1_IP>:/srv/reva-projects /srv/reva-projects nfs4 rw,hard,intr,vers=4.2,actimeo=1,_netdev 0 0
```

```bash
mkdir -p /srv/reva /srv/reva-projects
mount -a
sudo -u revad touch /srv/reva-projects/.nfs-test && sudo -u revad rm /srv/reva-projects/.nfs-test
```

`actimeo=1` shortens the attribute cache; use `noac` for a strict run.

## 6. revad on node2

ARM:

```bash
curl -fsSL -o /tmp/revad-armv7 \
  https://github.com/Eiji-Kondo/reva/releases/download/revad-armv7-5947bf47/revad-armv7
sha256sum /tmp/revad-armv7   # a2d1ad65...539bf
install -m 0755 /tmp/revad-armv7 /usr/local/bin/revad
```

x86_64:

```bash
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -buildvcs=false \
  -ldflags "-s -w" -o /tmp/revad-amd64 ./cmd/revad/main
install -m 0755 /tmp/revad-amd64 /usr/local/bin/revad
```

Config and unit:

```bash
scp root@<NODE1_IP>:/etc/revad/revad.toml /etc/revad/revad.toml
sed -i 's/^\(\s*db_host\s*=\s*\)"127\.0\.0\.1"/\1"<NODE1_IP>"/' /etc/revad/revad.toml
sed -i '/^\[http\]$/,/^\[/ s/^\(\s*address\s*=\s*\)"127\.0\.0\.1:38001"/\1"0.0.0.0:38001"/' /etc/revad/revad.toml
/usr/local/bin/revad -t -c /etc/revad/revad.toml
scp root@<NODE1_IP>:/etc/systemd/system/revad.service /etc/systemd/system/revad.service
systemctl daemon-reload
systemctl enable --now revad
```

## 7. Smoke test

```bash
curl -s -u einstein:admin -X PROPFIND -H 'Depth: 0' \
  http://<NODE2_IP>:38001/remote.php/dav/files/einstein/ -o /dev/null -w '%{http_code}\n'   # 207
curl -s -u einstein:admin http://<NODE2_IP>:38001/graph/v1beta1/me/drives | python3 -m json.tool | head -30
```

A 401 means LDAP is unreachable; a 500 means the database connection failed.

## 8. Live check

```bash
curl -fsSL -o /tmp/verify-postgres-store.sh \
  https://raw.githubusercontent.com/Eiji-Kondo/reva/test/purego-postgres/tests/revad/verify-postgres-store.sh

STAGE=live \
A_URL=http://127.0.0.1:38001 B_URL=http://<NODE2_IP>:38001 \
USER_A=einstein PASS_A=admin USER_B=marie PASS_B='<marie-pw>' \
bash /tmp/verify-postgres-store.sh
```

Checks: a favorite written on A is read on B, a share created on A is accepted
and read through B, and the run cleans up after itself.

## 9. Concurrent writes and cache visibility

```bash
A=http://127.0.0.1:38001
B=http://<NODE2_IP>:38001
DIR="/remote.php/dav/files/einstein/conc2-$(date +%s)"

curl -s -u einstein:admin -X MKCOL "$A$DIR" -o /dev/null -w 'MKCOL %{http_code}\n'

: > /tmp/c1; : > /tmp/c2
for i in $(seq 1 20); do
  curl -s -u einstein:admin -X PUT -d "a$i" "$A$DIR/a$i.txt" -o /dev/null -w "%{http_code}\n" >> /tmp/c1 &
done
for i in $(seq 1 20); do
  curl -s -u einstein:admin -X PUT -d "b$i" "$B$DIR/b$i.txt" -o /dev/null -w "%{http_code}\n" >> /tmp/c2 &
done
wait
sort /tmp/c1 | uniq -c
sort /tmp/c2 | uniq -c
sleep 2
echo "A: $(curl -s -u einstein:admin -X PROPFIND -H 'Depth: 1' "$A$DIR" | grep -o '<d:response>' | wc -l) (expect 41)"
echo "B: $(curl -s -u einstein:admin -X PROPFIND -H 'Depth: 1' "$B$DIR" | grep -o '<d:response>' | wc -l) (expect 41)"
```

Visibility from the other node:

```bash
f="$DIR/cache.txt"
echo v1 | curl -s -u einstein:admin -X PUT --data-binary @- "$A$f" -o /dev/null -w 'PUT %{http_code}\n'
for i in $(seq 1 30); do
  code=$(curl -s -o /dev/null -w '%{http_code}' -u einstein:admin "$B$f")
  [ "$code" = 200 ] && { echo "visible on B after ${i}s"; break; }
  sleep 1
done
```

With `actimeo=1`, one or two seconds is expected.

Cleanup:

```bash
curl -s -u einstein:admin -X DELETE -H 'Depth: infinity' "$A$DIR" -o /dev/null -w 'DELETE %{http_code}\n'
```

## 10. Troubleshooting

| Symptom | Likely cause | Check |
|---|---|---|
| 401 on node2 | LDAP unreachable | `nc -vz <NODE1_IP> 389`, `grep ldap` |
| 500 on node2 | database connection | `journalctl -u revad`, `psql -h <NODE1_IP>` |
| permission denied on write | UID mismatch or export options | `ls -ln /srv/reva`, `id revad` on both |
| stale content on B | NFS attribute cache | remount with `actimeo=1` or `noac` |
| config error | TOML mismatch | `revad -t -c /etc/revad/revad.toml` |
| project drive missing | no row in `projects` | `select * from projects;` (see `seed-project.sql`) |

## 11. Security

- Keep PostgreSQL and NFS on the LAN; do not expose them to the internet.
- Limit `pg_hba.conf` and `/etc/exports` to node2's address.
- After the test, stop node2 and remove its lines from `pg_hba.conf` and
  `/etc/exports`.
- Do not put the database password on the command line; use an environment
  variable or `~/.pgpass`.

## Checklist

- [ ] node1: `listen_addresses` / `pg_hba.conf`, `select 1` from node2
- [ ] node1: NFS export, `exportfs -v` shows node2 only
- [ ] node2: matching UID/GID, chrony running
- [ ] node2: NFS mounted, writable as `revad`
- [ ] node2: three config changes, `revad -t` passes, service active
- [ ] node2: PROPFIND 207, two drives
- [ ] `STAGE=metadata` then `STAGE=live` pass
- [ ] 40 concurrent files, both nodes report 41 entries
- [ ] cache visibility measured (1-2s with `actimeo=1`)
- [ ] cleanup: test directory and share removed, node2 stopped, export/firewall reverted
