# Updater details

The [README](../README.md) has the short version. This page has everything
else: exactly what `update.sh` does and never does, every setting, the
Federation Hub installer in full, repairing a half-done install, login
problems, rolling back and the tests.

CROW is the free, open-source TAK server by C4 Raven. Commands, file names, services and
some screens still say `raven` or **Raven**: that is the same software.

## What this does

`./update.sh` brings an existing install fully up to date and is safe to
re-run (a second run changes nothing):

1. **Backs up** the database (`pg_dump`), the data directory (config,
   certificates, uploads, icons), the deployed UI and `/etc/nginx` to a
   timestamped folder under `~/backups/`. If the database dump fails,
   it stops before changing anything.
2. **Backend**: fast-forwards `c4raven-server` to `origin/main` and installs
   its Python dependencies (`poetry install` on the `raven` layout,
   `pip install -e` on the legacy one).
3. **Frontend**: fast-forwards `c4raven-ui`, and if that commit isn't the
   one already deployed, builds it (`corepack yarn install --immutable &&
   corepack yarn build`) and deploys it.
4. **Database**: stops the CROW services, runs `flask db upgrade` to the
   newest migration, then checks that the database revision equals the
   code's head.
5. **config.yml** is left alone (apart from switching Meshtastic off, step
   7). Settings added in a release
   (`RAVEN_CONNECTION_PROFILE_REQUIRE_AUTH` in 2.3.0) take the code's default
   while `config.yml` doesn't have them. Writing them in would also override
   an environment variable of the same name, which config.yml takes
   precedence over. New scheduled jobs (`expire_group_memberships`) are added
   by the server itself when it starts, and the updater checks that they're
   registered. A `mediamtx.yml` that still has the `MTX_TOKEN` placeholder
   gets the real token. The log files in `logs/` are made to belong to the
   service user, because the 2.3.0 error-log viewer reads them.
6. **nginx**: applies the current template fixes to the site files already
   on the server, in place, for the `raven_*` site names (both layouts):
   - `proxy_set_header X-Ssl-Cert "";` in every location that proxies to the
     backend in the blocks that don't verify a client certificate
     (`raven_http`, `raven_certificate_enrollment`,
     `raven_certificate_enrollment_domain`, including certbot's 443 block in
     `raven_http`). Without it a client could send its own `X-Ssl-Cert` header over
     plain HTTP and be taken for any certificate holder. This uses
     c4raven-server-setup's own `lib/nginx_clear_ssl_cert.py`, fetched from
     `SETUP_REPO_RAW`, so the installer and the updater patch the same way.
     If that file can't be fetched, the fix is skipped and the run warns.
     The same patcher applies its other fixes too, such as not logging
     `/oauth` requests.
   - the MediaMTX TLS front ends (8322 and 1936) get `proxy_bind 127.0.0.2`,
     so video pushed through them is never taken for CROW's own local
     publishers, which need no password.
   - the WHEP follow-up location matches stream paths with slashes.

   Each changed file is copied to `/etc/nginx/raven-backups/<time>/` first.
   Then `nginx -t` runs: if it passes nginx is reloaded, and if it fails
   every file is restored.
7. **Meshtastic** (removed in 2.5.29) is switched off on a server that had
   it. Each step does nothing when its item is already gone:
   - `RAVEN_ENABLE_MESHTASTIC: false` in `config.yml` (one line edited, a
     backup next to it).
   - RabbitMQ's `rabbitmq_mqtt` plugin off and the `mqtt.*` lines out of
     `rabbitmq.conf` (backup next to it), in the running broker with no
     restart. If the plugin can't be switched off, `rabbitmq.conf` is put
     back.
   - the nginx MQTTS stream on 8883 (`streams-available/rabbitmq` and its
     link, or `stream.d/rabbitmq.conf`) removed, after a copy to
     `/etc/nginx/raven-backups/<time>/`; `nginx -t`, reload, or put back if
     nginx rejects it. Only a file that proxies to `127.0.0.1:1883` is
     touched. `SKIP_NGINX=1` leaves nginx alone.
   - 8883/tcp closed in firewalld or ufw, but only if the installers' record
     of the ports CROW opened (`/var/lib/c4raven-server/firewall-opened`)
     lists it. A rule you added yourself stays, and `RAVEN_OPEN_FIREWALL=false`
     in `setup.conf` leaves the firewall alone.
8. **Restart and check**: restarts the services, waits for
   `/api/health`, reports any unit that isn't active, the database revision
   and a summary of what changed.

Every network step (git, poetry/pip, yarn, curl, apt/dnf) is retried up to
5 times with growing pauses (5s, 10s, 20s, 40s; `RETRY_ATTEMPTS` changes the
count), and a failure says what was and wasn't changed. Two runs can't
overlap (a lock file).

It works on every install type and picks the right one by itself:

| | Legacy | `raven` (install.sh / online `.deb` / `.rpm`) | Offline `.deb` / `.rpm` |
|---|---|---|---|
| Owner | your login user | the `raven` system user | the `raven` system user |
| Backend | `~/src/c4raven-server`, venv `~/.raven_venv` | `/crw/raven/c4raven-server` (Poetry venv in `.venv`) | `/opt/raven/venv` (no source checkout) |
| Data | `~/raven` | `/crw/raven/data` | `/opt/raven/data` |
| UI served from | `/var/www/html/raven` | `/var/www/html/raven` | `/var/www/html/raven` |
| Services | `raven`, `eud_handler`, `eud_handler_ssl`, `cot_parser` | `raven`, `eud_handler`, `eud_handler_ssl`, `cot_parser`, `mediamtx` (+ `federation-hub` if running) | same as `raven` |

Detection order: legacy when `~/.raven_venv` exists in the home of the
user running it, then `raven` when `$RAVEN_HOME/c4raven-server` is a git
checkout, then offline when `$RAVEN_HOME/venv` is a symlink.

`RAVEN_HOME` is found the same way by every script here: the variable if
you set it, otherwise the `raven` account's home folder, otherwise
`/crw/raven` or `/opt/raven`, whichever exists. `install.sh` puts new
installs in `/crw/raven`; servers installed before that, and every
`.deb`, `.rpm` and offline package, use `/opt/raven`. The table shows
`/crw/raven` for `install.sh` installs; read `/opt/raven` for the others. The unit
name and UI directory are the same on every layout, so they play no part
in detection. On the `raven` layout every git, Poetry,
yarn and flask step runs as the `raven` user, so file ownership stays the
way the installer left it. A packaged install that sits on a detached
commit is moved onto `main` when that loses nothing.
**Offline installs** get only the config.yml, nginx and Meshtastic fixes, because
their code is upgraded by installing a newer offline bundle.

On the `raven` layout, if the install never finished (no `raven.service`,
no secrets file, or no PostgreSQL database in `config.yml`), `update.sh`
runs `finish-install.sh` first and then carries on with the update.

### Behaviour change in 2.3.0

The connection device profile (`/Marti/api/device/profile/connection`,
`/api/connection`) now requires a verified client certificate or Basic
credentials (`RAVEN_CONNECTION_PROFILE_REQUIRE_AUTH: true`). If you have
devices that fetch it over plain HTTP without credentials (plain TCP
streaming connections), add `RAVEN_CONNECTION_PROFILE_REQUIRE_AUTH: false` to
`config.yml` and restart. The updater does not write this setting for you.

## What this never does

- Never drops, recreates, or truncates the database. The only database changes
  come from the app's own Alembic migrations.
- Never deletes anything in your data directory. Never touches `logs/` apart
  from making the log files readable by the service user.
- Never edits `config.yml`, apart from switching Meshtastic off as above
  (finish-install.sh only fills in a missing database URI), and never replaces
  an nginx site file wholesale. It only makes the targeted in-place fixes
  listed above.
- Never merges or rebases over local work in either source checkout. If either
  has commits or changes that aren't on `origin/main`, it stops and says so.

## Usage

```
git clone https://github.com/C4-Raven/c4raven-updater.git
cd c4raven-updater
./update.sh
```

Run it as your own sudo-capable user (not `raven`), or as root, e.g. inside
a container. It needs network access to GitHub and the npm/PyPI registries.

`update.sh` checks its own checkout first. When it is behind, it offers to
pull and start again (run without a terminal, it warns, and the warning is
repeated in the summary). Running an old copy means missing newer steps, such
as Federation Hub. To pull it yourself:

```
cd ~/c4raven-updater && git pull --ff-only && ./update.sh
```

### Rocky 9 downloads

The Rocky 9 downloads install the updater in `/usr/local/lib/c4raven-updater`,
which is not a git checkout, so there is nothing to `git pull`. Run it as your
normal user:

```
c4raven-update
```

With `sudo`, write the full path: `sudo /usr/local/sbin/c4raven-update`. When
GitHub has a newer updater it offers to replace itself first and keeps the old
copy as `/usr/local/lib/c4raven-updater.previous`. `RAVEN_UPDATER_SELF_UPDATE=1`
does that without asking. On an offline install, the next offline download
brings the newer updater.

### Docker

Both scripts work in a container whose PID 1 is systemd, such as
c4raven-server-setup's `tests/images` Dockerfiles run with `--privileged
--cgroupns=host --tmpfs /run --tmpfs /run/lock -v
/sys/fs/cgroup:/sys/fs/cgroup:rw`. In a container **without** systemd as
PID 1 (a plain `docker run`), they say so and keep going: every step that
doesn't need a service manager still runs (pull, dependencies, UI,
migrations, config, nginx files), service restarts are skipped, and the
summary lists what you have to restart yourself. `finish-install.sh` can't
start services there, so it only gets as far as the configuration.
`RAVEN_NO_SYSTEMD=1` forces this mode.

### Configuration

Override with environment variables. Where a default differs by layout it's
shown as legacy / `raven`:

| Variable          | Default                        | What it is                                       |
|-------------------|---------------------------------|---------------------------------------------------|
| `LAYOUT`          | `auto`                          | `legacy`, `raven` or `offline` to skip detection  |
| `RAVEN_HOME`      | the `raven` account's home (`/crw/raven` or `/opt/raven`) | Root of the `raven` layout |
| `RAVEN_USER`      | `raven`                         | Account that owns the `raven` layout               |
| `RAVEN_VENV`      | `~/.raven_venv` / `$RAVEN_HOME/c4raven-server/.venv` | Python virtualenv the backend runs from |
| `RAVEN_DATA_DIR`  | `~/raven` / `$RAVEN_HOME/data`  | Data dir (`config.yml`, certs, uploads, ...)       |
| `RAVEN_SERVICES`  | see the table above             | Space-separated systemd units to restart           |
| `SERVER_SRC_DIR`  | `~/src/c4raven-server` / `$RAVEN_HOME/c4raven-server` | Backend source checkout |
| `UI_SRC_DIR`      | `~/src/c4raven-ui` / `$RAVEN_HOME/c4raven-ui` | Where the frontend source is cloned/built |
| `UI_DEPLOY_DIR`   | `/var/www/html/raven` (all layouts) | Where the built frontend is served from |
| `SERVER_BRANCH`, `UI_BRANCH` | `main`               | Branch to fast-forward to                          |
| `BACKUP_ROOT`     | `~/backups`                     | Where timestamped backups are written              |
| `SERVER_REPO`, `UI_REPO` | the C4-Raven GitHub repos | Cloned only if the checkout doesn't exist yet      |
| `HEALTH_URL`      | `https://127.0.0.1/api/health` / `http://127.0.0.1:8081/api/health` | Polled after the restart |
| `HEALTH_TRIES`    | `60`                            | Health checks, 2 seconds apart                     |
| `RETRY_ATTEMPTS`  | `5`                             | Tries for each network operation                   |
| `SKIP_UI` / `SKIP_BACKEND` / `SKIP_NGINX` | `0`     | `1` leaves that part alone                         |
| `FORCE_UI_BUILD`  | `0`                             | `1` rebuilds the UI even if its commit is deployed |
| `SKIP_DB_BACKUP`  | `0`                             | `1` migrates without a `pg_dump` (only if you have your own backup) |
| `SETUP_REPO_RAW`  | c4raven-server-setup on GitHub, at the commit its tag for the server's release (`git describe` of the checkout) names; `master` when there is no such tag | Where the X-Ssl-Cert patcher and (for finish-install.sh) the templates come from; `file:///path` for a local checkout |

Example:

```
RAVEN_HOME=/crw/raven ./update.sh
```

## Federation Hub

TAK Federation Hub connects this CROW server to other TAK servers.
`./install-fedhub.sh` installs it and connects CROW to it. `install.sh`,
`update.sh` and `finish-install.sh` all run it for you when Federation Hub
is missing. You can also run it on its own at any time.

### 1. Download Federation Hub from TAK.gov

It is licensed, so nothing here can download it for you. Get one of these
from your TAK.gov account:

| File | Use it on |
|------|-----------|
| `takserver-fed-hub_<version>_all.deb` | Ubuntu / Debian (preferred there) |
| `takserver-fed-hub-<version>.noarch.rpm` | Rocky / Alma / RHEL 9 (preferred there) |
| the Federation Hub Docker release, a `.zip` with `fed`, `hub` and `docker` in its name | Ubuntu / Debian, or Rocky / Alma / RHEL 9 |
| `takserver-fed-hub_<version>_all.zip`, TAK.gov's zip around the package | Ubuntu / Debian: the installer takes the `.deb` out of it (a zip around the `.rpm` works the same way on Rocky) |

Copy it to the CROW server, into `~/Downloads` of the user you will run
the installer as (a subfolder is fine). It is then found without you
typing the path.

When both are there, the package for your system (the `.deb` or the `.rpm`)
is used before the Docker `.zip`. The `.deb` can't be installed on Rocky and
the `.rpm` can't be installed on Ubuntu; the installer says so and asks for
the right file.

Federation Hub **5.8 and 5.9** both work. 5.8 runs on Java 17 and 5.9 on
Java 25: the installer reads which Java the hub's jars were built for,
installs it if it is missing and makes it the default `java` (the hub's
scripts run plain `java`).

Not supported: the `.deb` on Debian 13 (it needs OpenJDK 17, which Debian
13 does not ship; use the Docker `.zip`), and Debian on ARM (MongoDB only
publishes amd64 packages for Debian).

#### The `.rpm` on Rocky / Alma / RHEL 9

It installs the same way as the `.deb`: the Java the hub needs
(`java-17-openjdk-headless` for 5.8, `java-25-openjdk-headless` for 5.9),
MongoDB 8.0 from MongoDB's own repository
(`/etc/yum.repos.d/mongodb-org-8.0.repo`, signed with MongoDB's key, which is
checked against a fixed fingerprint before it is trusted), the package through
`dnf`, then the same certificates, unit and settings as on Ubuntu. With
firewalld on, 9100-9102/tcp are opened. With SELinux enforcing, the database
folder (`/var/lib/mongodb`, where TAK's `configure.sh` moves it) gets a
permanent `mongod_var_lib_t` label; that needs `semanage`
(`policycoreutils-python-utils`), and the installer warns if it is missing.

The package writes its own `federation-hub.service` on every install and
upgrade, one that never restarts the hub. The installer replaces it each time
(the package's copy is kept as `federation-hub.service.bak-<date>`).

#### Docker or Podman

The Docker release runs on either. The installer uses the one that is
already there. If there is none it installs Podman on Rocky / Alma / RHEL 9
and Docker on Ubuntu / Debian. Nothing that is installed gets replaced.
With Podman, `fedhub-containers.service` starts the containers at boot.
`RAVEN_FEDHUB_ENGINE=podman` (or `docker`) picks one yourself for a new hub. An
existing hub always keeps the one it was installed with. Podman must be
version 4 or newer for the Docker release.

A new release only opens the existing database if it brings the same MongoDB
version. If not, the installer stops and says what to do.

The same goes for the `.deb` and `.rpm` hub. If MongoDB was removed but its database
folder (`/var/lib/mongodb`) is still there, the installer finds out which
MongoDB made it (from the folder's `diagnostic.data`, a
`.c4raven-mongodb-version` note it leaves there, or mongod's log). It then
installs that version rather than the newest, since MongoDB can't skip a
major version. If MongoDB no longer publishes that version for your system,
or nothing names the version, it stops before changing anything and says
what to do.

#### Virtual machines without AVX

Current MongoDB needs a CPU with AVX, and a VM whose processor type is not
"host" (Proxmox `kvm64` or `x86-64-v2-AES`, plain QEMU) usually has none. The
installer then runs **MongoDB 4.4** in a container instead, and says so.

- MongoDB 4.4 works with Federation Hub but no longer gets security fixes. It
  only accepts connections from this machine, with a password.
- Its data is in `/var/lib/fedhub-mongodb44`.
- If the hub already has a database from MongoDB 5 or newer (the VM used to have
  AVX), the installer stops, changes nothing and says where that database is.
  Give the VM a CPU type with AVX again. Or leave the old database where it is
  and start with an empty one: `RAVEN_FEDHUB_NEW_DATABASE=1 ./install-fedhub.sh`.
  Only the last few days of mission updates are kept in it; certificates,
  partners and policies are elsewhere. `update.sh` reports this and carries on.
- If the machine gets a CPU with AVX later, the hub keeps using MongoDB 4.4
  and its data. To change to a current MongoDB, move the folder away and run
  the installer again. The hub then uses the MongoDB 5 or newer database it had
  before, if there is one, else an empty one:

```
sudo mv /var/lib/fedhub-mongodb44 /var/lib/fedhub-mongodb44.old
./install-fedhub.sh
```

Rocky / Alma / RHEL 9 themselves need at least an `x86-64-v2` processor type;
they do not boot on `kvm64`.

### 2. Run the installer

As your normal sudo-capable user, **not** root and **not** `raven`:

```
cd ~/c4raven-updater && git pull --ff-only    # always get the current scripts first
./install-fedhub.sh                            # finds the file in ~/Downloads
./install-fedhub.sh --artifact /path/to/takserver-fed-hub_5.8-RELEASE92_all.deb   # or name it yourself
./install-fedhub.sh --artifact /path/to/takserver-fed-hub-5.8-RELEASE104.noarch.rpm   # Rocky / Alma / RHEL
```

To upgrade an installed hub, pass the newer file the same way (`--artifact`).
A newer file in `~/Downloads` is not installed on its own. An older one is
refused.

### 3. Answer its questions

At most three, and only the first time:

| Question | What to answer |
|----------|----------------|
| `Found a Federation Hub release: ... Use it? [Y/n]` | Enter, if that is the file you want. |
| `Path to the Federation Hub .deb or Docker .zip (Enter to skip, 'never' to stop asking): ` (`.rpm or Docker .zip` on Rocky / Alma / RHEL) | Shown only when no file was found. Give the full path. Enter skips Federation Hub for now. `never` stops `update.sh` and `finish-install.sh` offering it again. |
| `Host name or IP clients and Raven will use for Federation Hub [192.0.2.10]` (this server's address) | See below. |

**The host question.** The hub's server certificate is issued for exactly
one name. CROW and every partner TAK server must connect using that exact
name, or the connection fails its certificate check. It is only asked when
CROW was installed without a domain name; otherwise the domain is used.

- **Partners only on your own network, or no domain name:** press Enter to
  accept the address shown, which is this server's LAN IP. Make sure that
  IP will not change: give the server a static IP or a DHCP reservation.
- **Partners connect over the internet:** type the public DNS name that
  points at this server, e.g. `tak.example.org`. A private LAN address is
  not reachable from outside.

The answer is remembered, so later runs (and `install.sh`, `update.sh`)
keep it. To change it later, run `./install-fedhub.sh --host NEW_NAME`.
That issues a new certificate, and every server that connects has to
switch to the new name.

### 4. What it does

Every step checks first and only does what is missing:

- MongoDB (Federation Hub's database), with a password-protected user
  (MongoDB 4.4 on a CPU without AVX, see above)
- Federation Hub itself, from the `.deb` or `.rpm` (a systemd service) or the Docker
  release (two containers)
- its CA and certificates: the server certificate for your host, an admin
  certificate, and the certificate CROW connects with
- the hub's own CA added to the active federation policy (without this the
  hub refuses CROW's connection)
- firewall ports 9100-9102/tcp, if ufw or firewalld is on. Only for a new
  hub: if you close them later, later runs leave them closed and say so
  (`RAVEN_FIREWALL_REOPEN=1 ./install-fedhub.sh` opens them again). The
  ports CROW opened are listed in `/var/lib/c4raven-server/firewall-opened`.
- CROW's side: the `RAVEN_FEDHUB_*` settings in `config.yml`, a copy of
  the certificates in the data directory, and `fedhub_bridge.service`

### 5. When it finishes

It prints a summary like this:

```
  Mode:            deb (version 5.8-RELEASE92)
  Host:            <your hub host>  (the server certificate is issued for this name)
  Admin console:   https://<your hub host>:9100  (log in with the fedhub-admin.p12 client certificate)
  Admin cert:      .../fedhub-admin.p12  (copy it off securely: it holds a private key);
                   Raven's admins can also download it, with its password, from Raven
  Passwords:       .../.fedhub-cert-passwords
                   the .p12 import password is PASS in that file: sudo cat .../.fedhub-cert-passwords
  Raven:           .../config.yml (RAVEN_FEDHUB_*), certificates in .../data/fedhub,
                   fedhub_bridge.service
  Policy:          the hub's CA (C4Raven-FedHub-CA) is a CA group in the active
                   federation policy (...);
                   add partner CAs and rules in the admin console

Nothing is shared until users are routed: in Raven's web UI, open
Federation Hub > Users routing and tick the users each partner server gets.
```

- **Admin console:** import `fedhub-admin.p12` into your browser's
  certificates (its password is the `PASS=` line in the passwords file:
  `sudo cat` the path shown), then open `https://HOST:9100`. CROW admins
  can also download the `.p12` and its password from CROW's Federation
  Hub page, after a 2FA check.
- **Route users.** Since CROW 2.5.27 nothing is shared with a partner
  until you route users to it: open **Federation Hub** > **Users routing**,
  tick local users and click **Add selected** on the partner's card. The
  old `Fed group` no longer federates.
- To federate with another CROW server, or a TAK Server that runs its own TAK
  Federation Hub, open CROW's
  **Federation Hub** page and click **Connect a server**: it walks you
  through swapping certificates and sets up the hub policy for you. For a
  TAK Server, see
  [Connect CROW to a TAK Server](https://github.com/C4-Raven/c4raven-server-setup/blob/master/docs/federation-tak-server.md).

If the summary says **"Raven is NOT fully connected"**, it lists what is
wrong. Fix that, or just run `./install-fedhub.sh` again: it is safe to
re-run.

### Checking it later

```
./install-fedhub.sh --check
```

This changes nothing. Exit code 0 means installed and connected to CROW,
3 not installed, and 4 installed but CROW not connected (the output says
why). `update.sh` and `finish-install.sh` run the same check at the end:
they offer to install a missing hub when run from a terminal, and
reconnect CROW when needed. On the `legacy` layout they only report.

### If the hub stays down after a crash

Federation Hub `.deb` installs made before this installer existed (with
`federation-hub-setup`'s `04-finish-and-start.sh`) have a
`federation-hub.service` that never restarts the hub. If one of its
processes dies or is killed, the service shows `failed` and stays down until
someone starts it. `--check` then prints a note saying so. Fix it with:

```
./install-fedhub.sh --repair-unit
sudo systemctl start federation-hub    # only if it is down right now
```

The `.rpm` writes that old unit again on every upgrade; a full
`./install-fedhub.sh` run (which an upgrade is) replaces it again, and
`--repair-unit` works on `.rpm` installs too.

`--repair-unit` only rewrites that unit (the old one is kept as
`federation-hub.service.bak-<date>`), so it is safe on any layout,
including `legacy`. It does not restart a running hub; the new unit applies
from its next restart, and from then on systemd restarts the hub itself if
it dies. A full `./install-fedhub.sh` run upgrades the unit too.

### If it did not install

| What you see | Why, and what to do |
|--------------|---------------------|
| Nothing about Federation Hub at all | Your `~/c4raven-updater` is older than the Federation Hub support. Run `git pull --ff-only` in it, then `./install-fedhub.sh`. |
| `Federation Hub: skipped.` | No file was found and Enter was pressed at the path question. Put the file in `~/Downloads`, or pass `--artifact PATH`. |
| `no release found in ~/Downloads and no terminal to ask` | It ran without a terminal (e.g. `ssh host ./update.sh`). Run `./install-fedhub.sh --artifact PATH` yourself. |
| `you chose 'never' earlier` | Run `./install-fedhub.sh --artifact PATH`; that clears the answer. |
| `Run this as your own sudo-capable user` | You ran it as `raven`. Log in as your normal user. |
| An error, then exit 1 | Fix what it names and run the same command again. It picks up where it stopped. |

Unattended: `RAVEN_FEDHUB_ARTIFACT=/path/to/file` (or `--artifact`) plus
`--yes` never asks. `--host NAME` answers the host question.
`RAVEN_FEDHUB_SKIP=1` skips Federation Hub everywhere.

## Finishing a half-done install

`install.sh` stops at the first command that fails. Everything after that
point is left undone, typically leaving `Unit raven.service not found` and
a web UI nobody can log in to. `./finish-install.sh` (for the `raven`
layout) checks each piece in install order and repairs only what is
missing or broken:

| Piece | What it checks / does when missing |
|---|---|
| packages | stops and tells you to re-run `install.sh` if PostgreSQL, nginx, RabbitMQ, git... aren't installed |
| backend | clones `c4raven-server`, installs Poetry, runs `poetry install` |
| `config.yml` | `flask raven generate-config` (an existing one is never regenerated) |
| PostgreSQL | starts it; creates the `raven` role and database and grants; points `config.yml` at it; if the role exists with a different password, resets the role to the password in `config.yml` |
| schema | `flask db upgrade` to head, verified |
| CA | `flask raven create-ca` / `issue-server-certificate` if the files are missing |
| MediaMTX | binary, `mediamtx.yml`, the webhook token, `mediamtx.service` |
| nginx | the `stream {}` block, `proxy_params`, the `raven_http` / `raven_https` / `raven_certificate_enrollment` sites and the `mediamtx` stream (from c4raven-server-setup's templates), enabling them, the hardening fixes above, `nginx -t`; Meshtastic's old MQTTS stream is removed |
| web UI | builds and deploys it when `index.html` is missing (`REBUILD_UI=1` forces it) |
| RabbitMQ | the HTTP auth plugin enabled first (Meshtastic's MQTT plugin switched off), then `rabbitmq.conf`; restarted only if that changed or it's down |
| secrets file | `$RAVEN_HOME/.raven-secrets.env`, kept in step with `config.yml`'s database URI |
| services | writes `raven` / `eud_handler` / `eud_handler_ssl` / `cot_parser` units that don't exist anywhere (packaged units are left alone), enables them and starts whatever isn't running |
| admin | runs `seed_admin.py` (it only touches an account still on the default password) and tests that account's login |

It never drops the database, never regenerates an existing CA or
`config.yml`, and never replaces an existing nginx site. Templates come
from `SETUP_REPO_RAW` (default: c4raven-server-setup on GitHub, at the
commit tagged for the server's release, or `master` if that release has no
tag there; `file:///path/to/c4raven-server-setup` uses a local checkout).

On a legacy box (`~/.raven_venv` and nothing under `$RAVEN_HOME`) it
refuses to run: that layout shares `raven.service` and
`/var/www/html/raven` with this one but is updated by `update.sh`.

## Login problems

`./diagnose-login.sh` (on the `raven` layout) checks why the web UI won't
log in, without changing anything: service states, code versions, whether
the database schema is at head, the login-related settings (no secrets),
every account's active / site-access / forced-password-change / two-factor
flags, a scripted browser-style login both straight to the backend and
through nginx, the nginx sites (including whether they clear `X-Ssl-Cert`)
and certificates, and recent errors. It tests the first administrator
(`Admin`, or `administrator` on a server installed before v2.5.24) with the
default password; use `LOGIN_USER=... LOGIN_PASS=... ./diagnose-login.sh`
for another account.

### No administrator

From 2.5.25 the server makes the first administrator only on a new, empty
database. A server that already has users never gets a default
administrator back, even when nobody has the administrator role any more
(that would be an account anyone could guess the password of). When
`diagnose-login.sh` finds no administrator it prints the command that adds
one, `flask raven create-admin`, run as the `raven` user. On an
`install.sh` or online package install:

```
sudo -u raven -H bash -lc 'cd /crw/raven/c4raven-server && FLASK_APP=raven.app RAVEN_DATA_FOLDER=/crw/raven/data poetry run flask raven create-admin'
```

On an older install (or a `.deb`/`.rpm` one) use `/opt/raven` for
`/crw/raven`. On an offline package install there is no checkout; use its
venv instead:

```
sudo -u raven -H bash -lc 'cd /opt/raven/data && FLASK_APP=raven.app RAVEN_DATA_FOLDER=/opt/raven/data /opt/raven/venv/bin/flask raven create-admin'
```

It adds `Admin` (or the next free first-administrator name) with a random
password, printed once, which must be changed at the first sign-in, and
leaves every other account alone. In TAK Server mode the administrators
are TAK Server's, and the command refuses.

## Rolling back

Every `update.sh` run writes a backup directory before changing anything.
Its path is printed at the end (`~/backups/update-<time>/`), and only you
can read it, because it holds `config.yml` and the CA's private keys:

| File | What it is |
|---|---|
| `server-commit.txt`, `ui-commit.txt` | the commits that were checked out before |
| `db-revision.txt` | the database's Alembic revision before |
| `database.sql.gz` | a full `pg_dump` |
| `raven-data.tar.gz` | the data directory, minus `logs/` |
| `nginx.tar.gz` | `/etc/nginx` |
| `ui/` | the previously deployed frontend |

To roll back completely (`raven` layout, run from inside the backup
directory; replace `/crw/raven` with `/opt/raven` on an older install):

```
sudo systemctl stop raven eud_handler eud_handler_ssl cot_parser
# code
sudo -u raven -H bash -lc "cd /crw/raven/c4raven-server && git checkout $(cat server-commit.txt) && poetry install"
# database: recreate it empty, then load the dump
sudo -u postgres psql -c 'DROP DATABASE raven' -c 'CREATE DATABASE raven OWNER raven'
gunzip -c database.sql.gz | sudo -u postgres psql -d raven
# UI
sudo rsync -a --delete ui/ /var/www/html/raven/
# config / certificates, only if you need them back
sudo tar -xzf raven-data.tar.gz -C /crw/raven && sudo chown -R raven:raven /crw/raven/data
# nginx, only if you need it back
sudo tar -xzf nginx.tar.gz -C /etc && sudo nginx -t && sudo systemctl reload nginx
sudo systemctl start raven eud_handler eud_handler_ssl cot_parser
```

Restore the database **and** the code together. The old code can't run
against the migrated schema, and the new code migrates an old database
forward again as soon as it starts. Legacy layout: use
`git -C ~/src/c4raven-server checkout <commit>` with
`~/.raven_venv/bin/pip install -e ~/src/c4raven-server`, extract
`raven-data.tar.gz` into your home directory (the data directory is
`~/raven`) and chown it to your login user (the `raven` database, the UI
directory and the service names are the same as on the `raven` layout). The nginx fixes have their own per-file copies in
`/etc/nginx/raven-backups/<time>/`.

## Testing

`tests/docker-scenarios.sh /path/to/c4raven-server-setup [ubuntu-24.04|rocky-9]`
makes a real `install.sh` install in a systemd container (using the setup
repo's harness), then runs four scenarios:

- an upgrade from an older-looking install, plus a second no-op run
- repairing a half-finished install, plus a second no-op run
- an install that died before the database step
- running without systemd

CI (`.github/workflows/test.yml`) runs shellcheck on every push and runs
the scenarios on both distros for `master`.
