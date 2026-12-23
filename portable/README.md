# Portable (no-Docker) deployment

`run.sh` runs MikroTik Manager as plain native processes: bundled PostgreSQL,
Redis and InfluxDB under `./runtime/`, Node.js backend and the built frontend
served from the same origin (no nginx needed).

## Requirements

- Linux x86_64, `bash`, `openssl`, `curl`, and **Node.js >= 20** in `PATH`.
- The data directory (`MM_DATA_DIR`, default `~/.local/share/mikrotik-manager`)
  must be on ext4/btrfs/xfs, **not exFAT/NTFS** (PostgreSQL rejects chmod-less
  filesystems).

## Usage

```bash
./run.sh start     # first run: generates secrets, init DB, starts everything
./run.sh status
./run.sh logs
./run.sh stop
```

Open <http://127.0.0.1:8787> and log in with `admin` / `admin`; a password
change is forced on first login.

## Ports (localhost only)

| Service    | Default port |
|------------|--------------|
| Web/API    | 8787         |
| PostgreSQL | 55432        |
| Redis      | 56379        |
| InfluxDB   | 18086        |
| NetFlow    | 2055 (UDP)   |

Override before first start with `MM_WEB_PORT`, `MM_PG_PORT`, `MM_REDIS_PORT`,
`MM_INFLUX_PORT`, `MM_NETFLOW_PORT`.

## Data and secrets

Everything persistent is inside `$MM_DATA_DIR`:

- `config.env` — generated secrets (mode 0600): DB/Redis passwords, Influx
  token and admin password, `JWT_SECRET`, `ENCRYPTION_KEY`.
- `pgdata/`, `redis/`, `influx/` — database files.
- `secrets/`, `backups/`, `logs/`.
- `runtime/` — copy of the bundled binaries with executable bits.

Back up `config.env` together with the data: losing `ENCRYPTION_KEY` makes
stored router credentials undecryptable. Never commit `config.env`.

## Network isolation

Dark-site defaults are seeded off: update check, device firmware update check,
firmware changelog, OUI download, ASN download, docs links, maps and the CVE
feed. InfluxDB runs with `--reporting-disabled`, and no container images or
package registries are contacted at runtime.

Outbound traffic from the backend happens only to devices you add (SSH,
RouterOS API, SNMP) and to destinations you explicitly configure (SMS/email
alerts, backup targets, HTTPS webhooks/ACME). The only remaining external
lookup is manual DNS resolution for hostnames you type in.
