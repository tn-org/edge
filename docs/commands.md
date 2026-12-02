# make command reference

There is a single Makefile at the repo root. This repo owns the host layer only (Traefik,
CrowdSec, systemd, log rotation, OS auto-updates). The ops console belongs to the
application repo (`/app/<slug>/console` on the server) and documents its own commands.

**There are no domain or certificate commands.** Applications declare how they are exposed
through their Traefik labels, and Traefik's ACME resolver obtains the certificates.

Where a command may run is decided by `APP_ENV` in the root `.env` (`local` = workstation,
anything else = server). Running a server-only command locally fails immediately and
prints the correct one-line procedure. When a required argument is missing, the command
asks interactively if a tty is attached, and otherwise prints usage and exits 1 so that a
timer-driven run never hangs.

## Command table

### Stack

| Command        | Purpose                             | Arguments                                           | Runs on | Called by          |
| -------------- | ----------------------------------- | --------------------------------------------------- | ------- | ------------------ |
| `make up`      | Start Traefik and CrowdSec          | —                                                   | both    | manual, setup.sh   |
| `make down`    | Stop Traefik and CrowdSec           | —                                                   | both    | manual             |
| `make restart` | Restart Traefik and CrowdSec        | —                                                   | both    | manual             |
| `make ps`      | Show status                         | —                                                   | both    | manual, setup.sh   |
| `make logs`    | View logs                           | `TARGET=access\|container` `[DOMAIN=]` `[SERVICE=]` | both    | manual             |
| `make render`  | Apply `.env` values to config files | —                                                   | both    | up, deploy-host.sh |

- `logs TARGET=access` tails the single Traefik JSON access log. `DOMAIN=` narrows it to
  one destination; there are no per-domain log files.
- `render` writes `traefik/generated/` (static config, LAPI key) and
  `crowdsec/generated/` (allowlist). None of it is tracked by git.
- `render` also applies the host modes: with `EDGE_TLS_MODE=origin-ca` it lists the
  certificates in `certs/` in `traefik/dynamic/generated-tls.yml` and leaves ACME out of
  the static config, and with `origin-ca` or `EDGE_CROWDSEC=off` it drops the bouncer
  from the default middlewares (`up` then starts without the CrowdSec container). Both
  default to the previous behaviour; see "Hosts behind the Cloudflare proxy" in
  `README.md`.
- No reload command is needed to apply config. Routing follows docker events and
  `traefik/dynamic/` is watched for file changes.

### Shared database (optional)

| Command          | Purpose                                      | Arguments                       | Runs on | Called by                 |
| ---------------- | -------------------------------------------- | ------------------------------- | ------- | ------------------------- |
| `make db-up`     | Start the shared PostgreSQL instance only    | —                               | both    | manual                    |
| `make db-down`   | Stop it (data stays in the `pgdata` volume)  | —                               | both    | manual                    |
| `make db-create` | Create a database and its owner (idempotent) | `NAME=` `[ROLE=]` `[PASSWORD=]` | both    | manual, application setup |
| `make db-update` | Pull the newer image and recreate it         | —                               | both    | manual                    |

- The instance is one per host; applications share it and differ only by database and
  role (see "Shared database" in the README).
- On a server, set `COMPOSE_PROFILES=db` in `.env` so the regular `make up` / `make update`
  path also carries the database. `db-up` exists for the workstation case, where the
  proxy stack never runs.
- `db-create` needs `PASSWORD=` only the first time, while the role does not exist yet.
- `db-update` is the only way the database image moves; `make update` leaves it alone. It
  restarts PostgreSQL under every application on the host for a few seconds, and the tag
  stays on one major version, so the data in the volume is used as it is.

### Updates

| Command       | Purpose                                                | Arguments          | Runs on | Called by                            |
| ------------- | ------------------------------------------------------ | ------------------ | ------- | ------------------------------------ |
| `make update` | Follow origin and apply the host layer (git + compose) | `[DEPLOY_BRANCH=]` | server  | manual, edge-update.timer (optional) |
| `make verify` | Check every Traefik-labelled hostname answers TLS      | —                  | server  | manual, deploy-host.sh               |

This repo has no mechanism to push itself onto a host. Updates happen on the host with
`make update` (`git fetch --all --prune`, `git reset --hard origin/$DEPLOY_BRANCH`, then
`scripts/deploy-host.sh`). `DEPLOY_BRANCH` defaults to `main`. `deploy-host.sh` renders
the config and runs `compose up -d --remove-orphans`, which recreates a service whose
definition changed (a new pinned Traefik version, for example). It restarts the containers
when the static config (`traefik/traefik.yml`, `crowdsec/`) changed, except one it has
just recreated. Changes under `/etc` and to systemd units are not included; run
`make host-apply` by hand for those.

After applying, `deploy-host.sh` runs `scripts/verify-routes.sh`: a real TLS handshake
against 127.0.0.1:443 for every `Host(...)` found in the Traefik labels of running
containers (plus `DASHBOARD_HOST`). If any hostname stays unanswered, the update is a
failure: `make update` resets back to the commit it started from and re-applies once,
the unit exits non-zero, and `OnFailure=` raises an error notice through the file
channel (mailed by the ops console). A failure that survives the rollback is host
state (`.env`, `certs/`), not the commit.

A new Traefik version is a commit like any other, because the version is pinned in
`docker-compose.yml`, so the same rollback covers it: the previous commit names the
previous version ("Image versions" in `README.md`).

Automatic following is `edge-update.timer` (daily at 05:00 Asia/Tokyo). The unit is only
installed by `make host-apply`; enable it once per host with
`sudo systemctl enable --now edge-update.timer`.

### Monitoring and maintenance

| Command             | Purpose                                                 | Arguments                                                  | Runs on | Called by                           |
| ------------------- | ------------------------------------------------------- | ---------------------------------------------------------- | ------- | ----------------------------------- |
| `make host-apply`   | Apply host config (swap, log rotation, timers)          | —                                                          | server  | manual, setup.sh                    |
| `make ban`          | Block and allowlist operations (interactive by default) | `[CMD=list\|ban\|unban\|allow\|disallow\|allowed]` `[IP=]` | server  | manual, requests from the console   |
| `make bans`         | Show blocking status (display only, no notification)    | —                                                          | server  | manual                              |
| `make docker-prune` | Remove unused docker images                             | —                                                          | server  | manual (weekly: docker-prune.timer) |

- `host-apply` runs the `scripts/setup-*.sh` steps in turn: first the swapfile with its
  boot unit and its swappiness (`setup-swap.sh`, at `EDGE_SWAP_FILE` when it is set),
  then docker's data location when `EDGE_DOCKER_DATA_ROOT` is set (`setup-docker-data.sh`,
  which never restarts docker; "Hosts with a second disk for `/app`" in `README.md`),
  then log rotation, the host name and login prompt ("Login prompt" in `README.md`), OS
  auto-updates, the pending reboot check,
  the blocking report, the image cleanup, the disk usage record, the
  access log count, the certificate report, host
  sync and the auto-follow unit, and it ends with one host sync run. The whole run is
  safe to repeat, and only one runs at a time: a second `host-apply` waits up to 10
  minutes for the first, then fails without changing anything. A running host picks up a
  new step with `make update` followed by one `make host-apply`.
- Two failures do not fail `host-apply`. A failure of the swap step goes to the ops
  console as a warning and the other steps run as usual; "Swap" in `README.md` gives the
  reasons, and also says when to run the `host-apply` that creates the swapfile, which
  keeps the disk busy. A failure of the closing host sync run prints a warning: on a new
  host CrowdSec's LAPI may not answer yet, `host-sync.timer` runs the sync again about 5
  minutes later, and `host-sync.service` reports its own failure to the ops console
  through `notify-failure@`.
- `ban CMD=ban` blocks for 24 hours by default. Override with
  `BAN_DURATION=72h make ban CMD=ban IP=…`.
- `allow` and `disallow` rewrite the allowlist (`crowdsec/generated/allowlist.tsv`) and
  restart CrowdSec, which takes a few seconds. An allowlisted IP is never considered for
  blocking in the first place.
- The operation names come from the fail2ban era and are kept, because the `action` field
  of the requests queued by the console uses them.

### Environment and first run

| Command      | Purpose                                                 | Arguments                                          | Runs on | Called by                                    |
| ------------ | ------------------------------------------------------- | -------------------------------------------------- | ------- | -------------------------------------------- |
| `make env`   | Configure `.env` (interactive, or set one key directly) | `[KEY= VALUE=]` `[CMD=check]` (check is read-only) | both    | manual                                       |
| `make setup` | Full first-run wizard (repeatable, idempotent)          | —                                                  | both    | manual (on a server it initialises the host) |

Three keys need a value on a fresh host: `APP_ENV`, `ACME_EMAIL` and
`CROWDSEC_BOUNCER_KEY`. `EDGE_NETWORK`, `EDGE_TLS_MODE` and `EDGE_CROWDSEC` can stay at
their defaults (the full key list is in `README.md`). `EDGE_SWAP_FILE` and
`EDGE_DOCKER_DATA_ROOT` stay empty on a host with one disk; on a host with a second disk
for `/app` they go into `.env` before `bootstrap-host.sh` runs ("Hosts with a second disk
for `/app`" in `README.md`).

- `CROWDSEC_BOUNCER_KEY` is the shared secret between the Traefik bouncer and CrowdSec.
  Generate it with `openssl rand -hex 32` and put it in `.env`; compose then registers it
  with CrowdSec as a bouncer named `traefik` at startup, so `cscli bouncers add` is never
  needed by hand. If a different key is already registered, run
  `cscli bouncers delete traefik` and start again.
- The ops console needs no key here. The host writes into `sync/` and the console reads
  that directory (see "Talking to the ops console" in `README.md`).
- If you change `EDGE_NETWORK`, change it in every application's `.env` on that host too.
  It is the real network name, so changing one side breaks connectivity.

## Scheduled jobs (times are Asia/Tokyo)

Everything on the host that runs without a human. Jobs run by the scheduler inside the ops
console container are listed by the console repo instead, and the combined live list is
visible in the console under scheduled tasks. Names do not spell out "daily" or "weekly",
since the interval column already says so.

| Time         | Name                                                                                          | Runner  | Configured by                                     | Result                    |
| ------------ | --------------------------------------------------------------------------------------------- | ------- | ------------------------------------------------- | ------------------------- |
| Daily 04:05  | OS auto-update (all updates of the newest release, no reboot)                                 | systemd | dnf-automatic.timer (setup-auto-patch.sh)         | Mail on failure / applied |
| Daily 05:00  | edge update (git follow, compose apply; disabled by default)                                  | systemd | edge-update.timer (setup-update.sh)               | Mail on failure           |
| Daily 08:00  | Abuse blocking record                                                                         | systemd | report-bans.timer (setup-bans.sh)                 | Mail on failure           |
| Daily 08:15  | Certificate expiry report (warns under 14 days left)                                          | systemd | report-certs.timer (setup-certs.sh)               | Mail on failure / warning |
| Daily 08:20  | Pending reboot check (a warning once due 3 days with no reboot scheduled)                     | systemd | report-reboot-check.timer (setup-reboot-check.sh) | Mail on failure / warning |
| Daily 08:30  | Disk usage per directory + routine "Host daily report" (the host's heartbeat for the console) | systemd | report-disk-usage.timer (setup-disk-usage.sh)     | Mail on failure           |
| Hourly :07   | Access log counted per hostname and day (the console's user analytics)                        | systemd | report-traffic.timer (setup-traffic.sh)           | Mail on failure           |
| Every 5 min  | Host state snapshots and operation execution                                                  | systemd | host-sync.timer (setup-host-sync.sh)              | Mail on failure           |
| Sunday 06:00 | Remove unused docker images                                                                   | systemd | docker-prune.timer (setup-docker-prune.sh)        | Mail on failure           |

`host-sync` runs `scripts/report.sh host-sync`: it rewrites the snapshots under
`sync/state/` (blocking state, timers, pending reboot, host facts, and the memory, swap,
load and CPU readings of the host and of each container in `metrics.json`) and runs the
operations the console has queued. The readings are one second of CPU sampling, one
`docker stats --no-stream`, which is cut off after 30 seconds when docker does not answer,
and one `docker ps` for the containers' compose labels, cut off after 10 seconds, so they
stay well inside the unit's 180-second limit. When `docker stats` cannot be used (it fails
or is cut off, or a hand-run's user is not in the docker group), `metrics.json` is still
written with the host's figures and a null container list, and the run still succeeds.
See "Talking to the ops console" in `README.md`.

`report-traffic` runs `scripts/report.sh traffic`: it counts the Traefik access log per
hostname and Japanese day into `sync/state/traffic/<host>.json`. A day that is over is
counted once and kept in `.state/traffic/`; on a host's first runs the earlier days are
filled in from the rotated logs, at most 7 a run, so a run then takes longer than the
hourly one that only counts today and yesterday. The unit runs at a low CPU and disk
priority, with 300 MB of memory, no swap and 30 minutes at most. The visitors it tells
apart (100,000 entries per hostname and day, 800,000 per run) and the paths it keeps for
the lists of pages (5000 per hostname and day, 60,000 per run) are capped well under that
memory. A day that reaches a visitor cap is written with `visitorsCapped`, a path first
seen after a path cap is counted in `pagesOther`, and the run still succeeds, so the
memory limit is only the last guard.
The rules for each figure are under "Contract with the ops console" in
`docs/architecture.md`.

`edge-update` is the only one disabled by default. It runs only on hosts where somebody
ran `sudo systemctl enable --now edge-update.timer`. There is no mechanism that deploys to
this host from the outside, and this repo contains no CI workflows.

On a host without CrowdSec (origin-ca behind Cloudflare, or `EDGE_CROWDSEC=off`) the
blocking record is not in the list at all: `make host-apply` does not install
`report-bans.timer` and removes it if a previous mode left one behind. `host.json` records
that (`abuseBlocking.runs` is false), so the console does not wait for the blocking report.

Certificate renewal and persisting the block list are not on the list because they no
longer need a timer: Traefik's ACME resolver renews certificates before they expire, and
blocks live in the CrowdSec database on a named volume. The renewal itself is silent,
which is why `report-certs.timer` watches the outcome: it reads the ACME store daily and
warns when any certificate has under 14 days left (renewal starts at 30 days, so under 14
means it has been failing for over two weeks).

The pending reboot check records a notice every morning while a reboot is due. For the
first three days the notice is information only: it is in the console's system log, and no
mail is sent for it. Once the reboot has been due three days with none scheduled, the
notice becomes a warning and turns into mail. A scheduled reboot keeps it at information.

Three ways a result reaches you:

- **Mail every time**: only the daily system report (sent by the ops console). A day
  without it means the delivery path or the scheduler is broken.
- **Mail on failure**: errors and warnings turn into mail as soon as they reach the system
  log. Silence means everything is fine.
- **Console only**: it just stays in the console's system log.

Assumptions about systemd:

- Everything runs on the host with `Persistent=true` and a `RandomizedDelaySec`, so runs
  missed while the machine was off are caught up at the next boot. Failures are picked up
  by `notify-failure@`, which records them in journald and in `sync/state/events/`, where
  the ops console reads them.
- Installation is a one-time manual step (`scripts/setup-*.sh`, or all at once through
  `make setup` / `make host-apply`).

Timers that ship with the OS (man page indexing, locate database updates and the like) are
not listed. The host side (`emit_unit` in `report.sh`) filters the list down to the units
this repo operates. `logrotate` is included even though the unit belongs to the OS,
because the configuration comes from here.
