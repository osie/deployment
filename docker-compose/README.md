# OSIE Docker Compose Deployment

## Quick Install (Single VM)

```bash
wget https://raw.githubusercontent.com/osie/deployment/main/docker-compose/install.sh
sudo bash install.sh
```

The installer will interactively guide you through setup. It:

1. Asks for a **public domain** (Let's Encrypt HTTPS) or **IP address** (self-signed HTTPS)
2. Validates DNS propagation for domain mode (querying authoritative nameservers)
3. Installs Docker if not present (Debian/Ubuntu, RHEL/AlmaLinux/Rocky/CentOS)
4. Clones the deployment repo, copies files to `/opt/osie`
5. Generates secrets and `.env`
6. Starts all services via `docker compose`

### CLI Options

| Option | Description |
|---|---|
| `--hostname DOMAIN` | Public hostname (skips interactive prompt, enables domain mode) |
| `--admin-hostname DOMAIN` | The admin console's own hostname, served at its root (recommended, domain mode only) |
| `--skip-dns-check` | Skip DNS verification |
| `--branch BRANCH` | Git branch to clone (default: `main`) |

### Examples

```bash
# Interactive
sudo bash install.sh

# Non-interactive with domain
sudo bash install.sh --hostname osie.example.com

# With the admin console on its own hostname
sudo bash install.sh --hostname osie.example.com --admin-hostname admin.osie.example.com

# Non-interactive, skip DNS check
sudo bash install.sh --hostname osie.example.com --skip-dns-check

# Use a specific branch
sudo bash install.sh --branch feat/my-branch
```

### Re-running

The installer is idempotent. Re-running it will:
- Pull fresh compose files and config from git
- Preserve existing secrets (passwords, encryption key)
- Pull the images and run the database upgrade (see [Upgrading](#upgrading))
- Force-recreate all containers

### File Layout (`/opt/osie`)

```
/opt/osie/
  docker-compose.yml          # Caddy + base services
  docker-compose.base.yml     # MongoDB, RabbitMQ, API, UI, Admin
  .env                        # Generated secrets and config
  caddy/Caddyfile             # Reverse proxy config
  config/application.yml      # OSIE API Spring config
```

### Useful Commands

```bash
cd /opt/osie

# Logs
docker compose logs -f

# Status
docker compose ps

# Stop
docker compose down

# Restart
docker compose up -d --force-recreate
```

### Upgrading

Each release builds the database indexes and runs the data migrations it needs in the one-shot service
`osie-api-upgrade`, before `osie-api` starts. On a large database this can take an hour or more. Run it
on its own first: you follow its progress, and the running API keeps serving until `up -d` replaces it.

```bash
cd /opt/osie
docker compose pull
docker compose run --rm osie-api-upgrade
docker compose up -d
```

- `osie-api-upgrade` exits 0 once every step is done, or non-zero naming the step that failed. `osie-api`
  does not start until it has succeeded.
- `up -d` on its own replaces the running API before it runs the upgrade: the API is down until the upgrade
  ends, and stays down if a step fails. Run the upgrade first.
- Stopping it is safe: run it again and it resumes where it stopped. `up -d` runs it again too, and finds
  nothing left to do.
- To see what an upgrade will run and how long it should take, before stopping anything:
  `docker compose run --rm osie-api-upgrade osie-api --osie.mode=upgrade --plan`.
- The installer runs these steps when you re-run it.
- The admin console's image is `ghcr.io/osie/osie-admin-ui`. Take this repository's
  `docker-compose.base.yml` before you pull (the installer does): the old file keeps pulling
  `ghcr.io/osie/osie-admin`, which is no longer published.

### The admin console on its own hostname

By default the admin console answers at `https://<PUBLIC_HOSTNAME>/osie_admin/`. The recommended setup
gives it a hostname of its own, served at the root: run the installer with `--admin-hostname`, which it
keeps on later runs. Without the installer, add to `.env`:

```bash
ADMIN_HOSTNAME=admin.osie.example.com
OSIE_ADMIN_CONTEXT_PREFIX=
```

and create `caddy/sites/admin.caddy`:

```
admin.osie.example.com {
    reverse_proxy osie-admin:80
}
```

then run `docker compose up -d` and `docker compose restart caddy`: Caddy reads the new site only when it
starts.

- Choose a hostname under the portal's domain and point its DNS name at the server. Caddy requests
  its certificate. The console calls the API on the portal's hostname, and the sign-in session holds
  only between hostnames of the same site.
- With OSIE's own sign-in, nothing else changes. With an external identity provider, register
  `https://admin.osie.example.com/` as a redirect URI and a post-logout redirect URI of the admin
  client.

## Local Development

Copy `.env.example` to `.env`, set `PUBLIC_HOSTNAME=localhost`, then:

```bash
docker compose -f docker-compose.caddy.prod.yml up -d
```

Navigate to `https://localhost` (accept the self-signed certificate warning).
