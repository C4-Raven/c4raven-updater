<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/logo.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/logo-black.png">
    <img src="docs/logo.png" alt="CROW Network by C4 Raven" width="480">
  </picture>
</p>

# CROW updater: update and repair your self-hosted TAK server

**CROW is the free, open-source, self-hosted TAK server by C4 Raven**, for ATAK,
iTAK, WinTAK and TAKX. This repo updates a CROW server you already have, on
Ubuntu or Rocky Linux, and repairs one that is broken. No server yet?
[Install CROW](https://github.com/C4-Raven/c4raven-server-setup#install) first
(full guide with pictures:
[How to self-host a TAK server](https://c4-raven.github.io/self-host-tak-server.html)).

The commands, file names, services and some screens still say `raven` or
**Raven**. That is the same software: CROW.

<p align="center">
  <a href="https://c4-raven.github.io"><img src="https://img.shields.io/badge/docs-c4--raven.github.io-1f2937?style=flat-square" alt="Docs"></a>
  <a href="https://discord.gg/CxwzMQChP3"><img src="https://img.shields.io/badge/Discord-join%20the%20chat-5865F2?style=flat-square&logo=discord&logoColor=white" alt="Discord"></a>
  <img src="https://img.shields.io/badge/Ubuntu-24.04%20%7C%2025.10%20%7C%2026.04-E95420?style=flat-square&logo=ubuntu&logoColor=white" alt="Ubuntu 24.04 | 25.10 | 26.04">
  <img src="https://img.shields.io/badge/Rocky%20Linux-9-10B981?style=flat-square&logo=rockylinux&logoColor=white" alt="Rocky Linux 9">
  <img src="https://img.shields.io/badge/CROW-2.5.29-0b5394?style=flat-square" alt="CROW 2.5.29">
</p>

<p align="center">
  <a href="#update"><strong>Update</strong></a> ·
  <a href="#what-an-update-does"><strong>What it does</strong></a> ·
  <a href="#federation-hub"><strong>Federation Hub</strong></a> ·
  <a href="#if-something-is-broken"><strong>Repair</strong></a> ·
  <a href="docs/details.md"><strong>Details</strong></a> ·
  <a href="https://c4-raven.github.io"><strong>Docs site</strong></a> ·
  <a href="https://discord.gg/CxwzMQChP3"><strong>Discord</strong></a>
</p>

---

The updater brings your server up to the latest
[server](https://github.com/C4-Raven/c4raven-server) and
[web console](https://github.com/C4-Raven/c4raven-ui), without losing your
data. It also holds the scripts that repair a broken install and add
Federation Hub. Every update backs up first, and every script is safe to
run again.

CROW's installer already put a copy on your server. You don't need to
install anything.

## Update

As your normal sudo user (not `root`, not `raven`):

| CROW installed with | Run |
| --- | --- |
| `install.sh` or the `.deb` (Ubuntu) | `cd ~/c4raven-updater && git pull --ff-only && ./update.sh` |
| The Rocky / RHEL 9 downloads | `c4raven-update` |
| An offline bundle | Install the newer offline bundle. Running the updater as well applies only the config, nginx and Meshtastic fixes. |

No `~/c4raven-updater` yet? Get it first:

```
git clone https://github.com/C4-Raven/c4raven-updater.git ~/c4raven-updater
```

On Rocky, running the CROW install command again also works: it installs
a newer release when there is one, and otherwise runs `c4raven-update`.
`c4raven-update` offers to update itself first when GitHub has a newer
copy.

## What an update does

It works out which kind of install you have by itself (`install.sh`,
`.deb`, `.rpm`, offline, or the older single-user layout), then:

1. **Backs up** the database, the data folder (config, certificates,
   uploads), the web UI and the nginx config to `~/backups/update-<time>/`.
   If the database backup fails, it stops before changing anything.
2. **Updates the backend and the web UI**, and rebuilds the UI only when it
   changed.
3. **Migrates the database** to the new version and checks it got there.
4. **Applies the current nginx security fixes** to your existing site
   files, tests them with `nginx -t`, and puts them back if the test fails.
5. **Switches Meshtastic off** (removed in CROW 2.5.29) on a server that
   had it: the setting, RabbitMQ's MQTT plugin, the nginx MQTTS stream and
   the 8883 firewall rule CROW opened. Each part is backed up first.
6. **Restarts the services**, waits until the server answers, and prints a
   summary of what changed.
7. **Checks Federation Hub**, offers to install it when it is missing, and
   reconnects CROW to it when needed.

It never drops the database, never deletes your data, and never merges
over local changes in the source folders. Network steps are retried, and
two runs can't overlap.
[Every step in full](docs/details.md#what-this-does).

## Federation Hub

Federation Hub links this server to other TAK servers. Download it from
your [TAK.gov](https://tak.gov) account into **`~/Downloads`**:

| TAK.gov file | Use it on |
| --- | --- |
| `takserver-fed-hub_<version>_all.deb` (or TAK.gov's `_all.zip` around it) | Ubuntu |
| `takserver-fed-hub-<version>.noarch.rpm` | Rocky / Alma / RHEL 9 |
| the Federation Hub Docker `.zip` | either (Docker or Podman) |

Then:

```
cd ~/c4raven-updater && git pull --ff-only
./install-fedhub.sh            # finds the file in ~/Downloads
./install-fedhub.sh --check    # later: is it installed and connected?
```

On the Rocky downloads, run
`bash /usr/local/lib/c4raven-updater/install-fedhub.sh`.

Federation Hub 5.8 and 5.9 both work: it installs the Java each one needs
(17 or 25), MongoDB 8 (or 4.4 on a CPU without AVX), the hub's own CA and
certificates, its service, the firewall ports and CROW's connection to it.
It asks at most three questions. Then open CROW's **Federation Hub** page,
click **Connect a server**, and route users to the partner on the
**Users routing** tab: nothing is shared until you do.

No internet? Use the
[offline Federation Hub bundle](https://github.com/C4-Raven/federation-hub-setup#install-with-no-internet).
[Every question and what to answer](docs/details.md#federation-hub).

## If something is broken

| Problem | Run |
| --- | --- |
| The install stopped partway (`Unit raven.service not found`, can't log in) | `./finish-install.sh` repairs only what is missing ([details](docs/details.md#finishing-a-half-done-install)) |
| The web UI won't log in | `./diagnose-login.sh` says why, and changes nothing. No administrator left? It prints the `flask raven create-admin` command that adds one ([details](docs/details.md#login-problems)) |
| Federation Hub is missing, or CROW isn't connected to it | `./install-fedhub.sh` (`--check` only reports) |
| Federation Hub stays down after a crash | `./install-fedhub.sh --repair-unit` ([details](docs/details.md#if-the-hub-stays-down-after-a-crash)) |
| An update went wrong | Restore from `~/backups/update-<time>/` ([how](docs/details.md#rolling-back)) |

Still stuck? Ask in [Discord](https://discord.gg/CxwzMQChP3).

## More

[Updater details](docs/details.md) has everything else: each update step,
every setting, Docker, the full Federation Hub guide, rolling back and the
tests.

- **Install CROW**: [c4raven-server-setup](https://github.com/C4-Raven/c4raven-server-setup)
- **Federation Hub offline bundles**: [federation-hub-setup](https://github.com/C4-Raven/federation-hub-setup)
- **What changed in each release**: [CHANGELOG](https://github.com/C4-Raven/c4raven-server-setup/blob/master/docs/CHANGELOG.md)

## Community and support

- **Docs and user guide**: [c4-raven.github.io](https://c4-raven.github.io)
- **Discord**: questions, help and release news: [discord.gg/CxwzMQChP3](https://discord.gg/CxwzMQChP3)
- **Website**: [c4raven.net](https://c4raven.net)
- **Instagram**: [@c4ravenofficial](https://www.instagram.com/c4ravenofficial/)
- **Email**: [support@c4raven.net](mailto:support@c4raven.net)
- **Security issues**: please email rather than posting in Discord, so a fix
  can ship before the details are public

## About CROW

CROW began as a fork of [OpenTAKServer](https://github.com/brian7704/OpenTAKServer)
and [OpenTAKServer-UI](https://github.com/brian7704/OpenTAKServer-UI)
by Brian Wallen and contributors (GPL-3.0), and we thank them for the
foundation. Since August 2026, C4 Raven has rewritten and extended almost all
of the code, and added its own Federation Hub support, security features,
onboarding and a redesigned web interface. The Federation Hub integration is
C4 Raven's own work, not part of OpenTAKServer.
