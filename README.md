<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/logo.png">
    <source media="(prefers-color-scheme: light)" srcset="docs/logo-black.png">
    <img src="docs/logo.png" alt="CROW Network by C4 Raven" width="480">
  </picture>
</p>

<h3 align="center">Update your C4 Raven server in one command</h3>

<p align="center">
  <a href="https://c4raven.net"><img src="https://img.shields.io/badge/website-c4raven.net-1f2937?style=flat-square" alt="Website"></a>
  <a href="https://discord.gg/CxwzMQChP3"><img src="https://img.shields.io/badge/Discord-join%20the%20chat-5865F2?style=flat-square&logo=discord&logoColor=white" alt="Discord"></a>
  <a href="https://www.instagram.com/c4ravenofficial/"><img src="https://img.shields.io/badge/Instagram-c4ravenofficial-E4405F?style=flat-square&logo=instagram&logoColor=white" alt="Instagram"></a>
</p>

---

# C4 Raven updater

Brings an existing Raven server up to the latest
[c4raven-server](https://github.com/C4-Raven/c4raven-server) and
[c4raven-ui](https://github.com/C4-Raven/c4raven-ui), without losing your
data. Every run backs up the database, data, web UI and nginx config first,
and it is safe to run again.

> [!TIP]
> **Looking for the guides and support?** The User Guide, the Technical
> Documentation, the other supporting documents and help are all in our
> [Discord server](https://discord.gg/CxwzMQChP3).

> [!TIP]
> **Want Federation Hub** (to link this server to other TAK servers)?
> Download `takserver-fed-hub_<version>_all.deb` (Ubuntu / Debian),
> `takserver-fed-hub-<version>.noarch.rpm` (Rocky / Alma / RHEL 9), or the
> Federation Hub Docker `.zip` from your [TAK.gov](https://tak.gov) account into
> **`~/Downloads`**, then run `./install-fedhub.sh`
> ([more](#federation-hub)).

## Update

As your normal sudo-capable user (not `root`, not `raven`):

```
cd ~/c4raven-updater && git pull --ff-only && ./update.sh
```

No `~/c4raven-updater` yet? Get it first:

```
git clone https://github.com/C4-Raven/c4raven-updater.git ~/c4raven-updater
```

It works out which kind of install you have (`install.sh`, `.deb`, `.rpm`,
offline or the older single-user layout) by itself, then updates the
backend and web UI, runs the database migrations, restarts the services and
checks the server came back healthy. It never drops the database, deletes
your data or edits `config.yml`.

## Federation Hub

Put the TAK.gov download in `~/Downloads`, then:

```
cd ~/c4raven-updater && git pull --ff-only
./install-fedhub.sh            # finds the file in ~/Downloads
./install-fedhub.sh --check    # later: is it installed and connected?
```

It asks at most three questions and sets up the hub, its certificates and
Raven's connection to it. Then open Raven's **Federation Hub** page and
click **Connect a server**.
[Every question and what to answer](docs/details.md#federation-hub).

## If something is broken

| Problem | Run |
| --- | --- |
| The install stopped partway (`Unit raven.service not found`, can't log in) | `./finish-install.sh` repairs only what is missing |
| The web UI won't log in | `./diagnose-login.sh` says why, and changes nothing. No administrator left? It prints the `flask raven create-admin` command that adds one ([details](docs/details.md#login-problems)) |
| An update went wrong | Restore from the backup in `~/backups/update-<time>/` ([how](docs/details.md#rolling-back)) |

Still stuck? Ask in [Discord](https://discord.gg/CxwzMQChP3).

## More

[Updater details](docs/details.md) has everything else: each update step,
settings, Docker, the full Federation Hub guide, rolling back and the
tests.

## Community and support

- **Discord**: questions, help and release news: [discord.gg/CxwzMQChP3](https://discord.gg/CxwzMQChP3)
- **Website**: [c4raven.net](https://c4raven.net)
- **Instagram**: [@c4ravenofficial](https://www.instagram.com/c4ravenofficial/)
- **Email**: [support@c4raven.net](mailto:support@c4raven.net)
