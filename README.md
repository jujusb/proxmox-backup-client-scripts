# Proxmox Backup Client (Docker)

Containerised [Proxmox Backup Client](https://pbs.proxmox.com/docs/backup-client.html)
for hosts where the client cannot be installed natively.

The Proxmox project only ships `proxmox-backup-client` as an **amd64** static
binary. On **aarch64/arm64** hosts it is executed through the kernel's
`qemu-x86_64` binfmt emulation, which `run.sh` registers automatically.

## Requirements

- Docker with the Compose v2 plugin (`docker compose`)
- Ability to run `--privileged` once to register binfmt (or install
  `qemu-user-static` + `binfmt-support` on Debian/Ubuntu)
- Network access to the Proxmox Backup Server

## Files

| File | Purpose |
| --- | --- |
| `Dockerfile` | Fetch stage extracts the static client; amd64 runtime image |
| `docker-compose.yml` | Service, mounts and volumes |
| `compose.env` | Variables used by Compose only (not the backup job) |
| `.env` | Connection settings + `BACKUPS_*` entries (secrets, do not commit) |
| `env.example` | Template for `.env` |
| `proxmox-backup-client.sh` | Backup logic (parses `.env`) |
| `backup-job.sh` | Job runner: `run`, `status`, `logs`, `list` |
| `run.sh` | Docker wrapper: build, run, status, logs |

`.env` is deliberately **not** auto-loaded by Compose because keys such as
`BACKUPS_STACKS_DATA_*` contain `*`, which Compose rejects. `run.sh` passes
`compose.env` explicitly instead and the container reads `.env` itself.

## Configuration

Copy the template and fill it in:

```bash
cp env.example .env
$EDITOR .env
```

Connection settings:

| Variable | Description |
| --- | --- |
| `PBS_HOST` | PBS hostname or IP (optionally `host:port`) |
| `PBS_DATASTORE` | Target datastore name |
| `PBS_USER` | PBS user, e.g. `user@pbs` |
| `PBS_API_KEY` | API token ID → becomes `user@pbs!<id>@host:datastore` |
| `PBS_PASSWORD` | API token secret |
| `PBS_FINGERPRINT` | PBS TLS certificate fingerprint (self-signed setup) |
| `NAMESPACE` | Base namespace for the backups |
| `BACKUP_MAX_AGE_HOURS` | Treat a backup as missing when its newest snapshot is older than this many hours (`0` = only require a snapshot to exist) |

The API token needs these privileges on the target datastore:

| Privilege | Needed for |
| --- | --- |
| `Datastore.Backup` | Uploading backups |
| `Datastore.Modify` | Creating sub-datasets/namespaces automatically |
| `Datastore.Read` | Checking which backups already exist |
| `Datastore.Audit` | Listing datastore and namespace contents |

Grant them on `/datastore/<PBS_DATASTORE>` (or the narrowest namespace that
contains the backup targets).

Backup entries (all paths must live under the mounted backup root):

| Pattern | Effect |
| --- | --- |
| `BACKUPS_<NAME>=<path>` | One backup-id `<name>` in the base namespace (directories or files) |
| `BACKUPS_<NAME>_*=<path>` | One backup per immediate subfolder or file |
| `BACKUPS_<NAME>_*_*=<path>` | One backup per sub-subfolder or file |

Regular files matched by a wildcard pattern, or given as a plain path, are
backed up individually. Because `proxmox-backup-client` stores `.pxar` archives
from directories, each file is first staged in a temporary directory: a hardlink
is used when possible, with a full copy as fallback. Set `TMPDIR` to choose where
staging happens. The temporary directory is removed after the backup, including
when the backup fails. File entries follow the same id/namespace scheme as
folders (for example, `library/cover.jpg` with `BACKUPS_IMMICH_*` becomes
`immich-cover.jpg` in namespace `<NAMESPACE>/immich`). Names must still be valid
PBS IDs (letters, digits, `.`, `_`, `-`).

## Usage

```bash
./run.sh                        # build (if needed) and run all backups in the foreground
./run.sh run-missing            # build (if needed) and back up only missing/stale entries
./run.sh run --dry-run          # list what would run without uploading anything
./run.sh run-missing --dry-run  # list only missing/stale backups without uploading
./run.sh status                 # running state + result of the last run
./run.sh logs                   # last lines of the latest log
./run.sh logs -f                # follow the latest log
./run.sh build                  # build/rebuild the image only
```

Logs are written to `./logs` on the host (kept inside the container as `/logs`).

### Running directly (without Docker)

If `proxmox-backup-client` is installed natively on the host, `backup-job.sh`
can be used on its own without building or running the container:

```bash
./backup-job.sh run                  # run all backups in the background, then follow the log
./backup-job.sh run --foreground     # run all backups attached to the terminal
./backup-job.sh run-missing          # back up only missing/stale entries
./backup-job.sh run --dry-run        # list what would run without uploading anything
./backup-job.sh status               # running state + result of the last run
./backup-job.sh logs                 # last lines of the latest log
./backup-job.sh logs -f              # follow the latest log
./backup-job.sh list                 # list all log files
```

It reads the same `.env` via `proxmox-backup-client.sh` and writes to `./logs`.
Useful overrides: `JOB_SCRIPT` (default `./proxmox-backup-client.sh`),
`LOG_DIR` (default `./logs`) and `KEEP_LOGS` (default `30`).

## Tests

The test suite is dependency-free and uses a mock PBS client:

```bash
./tests/run-tests.sh
```

To use Compose directly, always pass the compose env file:

```bash
docker compose --env-file compose.env run --rm backup
```

## Scheduling

`run.sh` is a one-shot job; schedule it with cron or a systemd timer, e.g.:

```cron
# /etc/cron.d/proxmox-backup-client
30 3 * * * root cd /home/ubuntu/docker/proxmox-backup-client && ./run.sh >> logs/cron.log 2>&1
```

Make sure the binfmt handler is present at boot (the `run.sh` call re-registers
it if needed). To make it persistent yourself:

```bash
sudo apt-get install -y qemu-user-static binfmt-support
```

## Volumes

| Host | Container | Mode | Purpose |
| --- | --- | --- | --- |
| `./` | `/config` | ro | Provides `.env` |
| `${BACKUP_ROOT:-/home/ubuntu/docker}` | same path | ro | Backup sources from `.env` |
| `./logs` | `/logs` | rw | Job logs |
| `pbs-cache` (named volume) | `/root/.cache` | rw | Client cache/index |

The source root is mounted at the **same absolute path** it has on the host, so
the `BACKUPS_*` paths in `.env` work unchanged. Set `BACKUP_ROOT` if your data
lives elsewhere; keep the in-container paths matching `.env`.

## Troubleshooting

- **`exec format error`** — the amd64 binfmt handler is missing. Run
  `./run.sh` (it registers it) or install `qemu-user-static binfmt-support`.
- **`unexpected character "*" in variable name`** — Compose tried to read
  `.env`; use `./run.sh` or pass `--env-file compose.env`.
- **`PBS_HOST` / TLS errors** — check `PBS_FINGERPRINT` and that the container
  can reach the PBS on the network.
- **Source skipped** — the path is not under `BACKUP_ROOT` or does not exist on
  the host.
