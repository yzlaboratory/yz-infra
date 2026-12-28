# yz-infra

Shared infrastructure for small, self-hosted SaaS products on one Hetzner VPS.

- **OpenTofu** creates the server and firewall. State lives in a versioned, locked S3 bucket; `cloud-init` injects the deploy key and runs an idempotent hardening script.
- **Tailscale-only SSH**: no public port 22 after bootstrap. The only public application ingress is TCP 80/443 through Traefik.
- **Traefik v3** is the only public-facing container. It discovers apps through Docker labels on the shared external `proxy` network.
- **Grafana Alloy** in `ops/` ships Docker logs, host/container metrics, Traefik metrics, synthetic probes, and app OTLP to the separate [yz-observability](https://github.com/yzlaboratory/yz-observability) host over Tailscale.
- **Per-app repos** own their Dockerfile, compose file, `.env.example`, and deploy caller. Production `.env` files stay on the server.

## Layout

```text
yz-infra/
├── tofu/                       OpenTofu: remote S3 state, server, firewall, cloud-init
│   ├── backend.tf
│   ├── backend.tfvars.example
│   └── ...
├── host/harden.sh              vendored from yz-host (pinned in host/harden.version)
├── host/harden.version         yz-host tag (vX.Y.Z)
├── host/infra-health.sh        server-side shared-stack health probe
├── proxy/                      Traefik + Docker socket proxy
│   ├── compose.yaml
│   ├── .env.example
│   ├── backup.sh
│   └── dynamic/middlewares.yaml
├── apps/example/               copy this into a new app repo
│   ├── compose.yaml
│   ├── .env.example
│   └── backup.sh.example
├── ops/                        one instance for the whole box
│   ├── compose.yaml            Grafana Alloy agent (logs, metrics, probes, OTLP)
│   ├── config.alloy            Alloy pipeline shipped to yz-observability
│   ├── restic/                 backup script and env example
│   └── systemd/                daily backup timer
├── scripts/bootstrap-state-bucket.sh  one-time state bucket setup
├── scripts/sync-stack.sh       copy proxy/ or ops/ to the server manually
├── scripts/aws-app-access.sh   per-app SSM IAM user and credential rotation
├── .github/workflows/deploy-infra.yml  shared proxy/ops/restic deployment
└── .github/workflows/deploy.yml  reusable app deploy workflow
```

## Architecture

```text
Internet
   │  :80 / :443
   ▼
Hetzner firewall (allows 80, 443, optional 22 from bootstrap CIDRs, UDP 41641)
   │
   ▼
Traefik (Docker, proxy network) ──labels──► app containers (no published ports)
   │
   └── Let's Encrypt HTTP-01 certificates in the proxy-letsencrypt volume

SSH: your machine ──Tailscale──► tailscale0 on the VPS ──► sshd (deploy user)
```

The Hetzner firewall is the outer boundary. UFW is defense in depth. Docker publishes ports by bypassing UFW, so the Hetzner firewall is what actually prevents an accidentally published app port from being reachable.

## Prerequisites

- [OpenTofu](https://opentofu.org/) 1.10.2 or newer (`tofu`), required for native S3 state locking. The committed lock file contains OpenTofu registry hashes; Terraform users should delete `tofu/.terraform.lock.hcl` and run `terraform init -upgrade` to regenerate it.
- AWS credentials with access to the state bucket. Use an `AWS_PROFILE` or the standard environment chain, and keep the state bucket separate from the R2 backup bucket.
- The `aws` CLI, used once by `scripts/bootstrap-state-bucket.sh`.
- A Hetzner Cloud API token with read/write access to the project.
- Tailscale installed on your workstation, a Tailscale account, and a **pre-authorized, tagged** auth key for the server. Suggested tag: `tag:server`. Use a **non-ephemeral** key: ephemeral nodes are removed after inactivity, which strands the VPS and can change its Tailscale IP after a rejoin.
- A Tailscale OAuth client (client ID and secret) tagged `tag:ci` for GitHub Actions deploys. Ephemeral keys are appropriate for these short-lived CI nodes. The ACL must allow `tag:ci` to reach `tag:server` on port 22.
- `jq` on your workstation for the Tailscale status check.
- A Cloudflare R2 bucket and an S3 API token scoped to it with Object Read & Write.
- An SSH key pair on your machine. The public key is injected at server creation.
- A domain whose DNS you control. Porkbun is used here; `auth` and SES DKIM records are managed by OpenTofu.
- Strongly recommended for the first boot: your current public IP in CIDR form, so a failed Tailscale join does not require rescue mode.

## 1. First boot

```sh
export AWS_PROFILE=default          # or the profile that can access the state bucket
export HCLOUD_TOKEN='...'
export TF_VAR_tailscale_authkey='tskey-auth-...'

cp tofu/backend.tfvars.example tofu/backend.tfvars
cp tofu/terraform.tfvars.example tofu/terraform.tfvars

# One-time: create the versioned state bucket if it does not exist yet.
# If you changed the bucket name in backend.tfvars, pass it:
#   scripts/bootstrap-state-bucket.sh <bucket> <region>
scripts/bootstrap-state-bucket.sh

# Edit tofu/terraform.tfvars. Set ssh_source_cidrs to your current IP/32 for the
# first boot. With no Tailscale key and no CIDR, the plan fails by design; if
# the join also fails, recovery requires Hetzner rescue mode.
#   ssh_source_cidrs = ["203.0.113.10/32"]

tofu -chdir=tofu init -backend-config=backend.tfvars
# If you already have a local tofu/terraform.tfstate, migrate it instead:
# tofu -chdir=tofu init -migrate-state -backend-config=backend.tfvars

tofu -chdir=tofu plan -out=tfplan
tofu -chdir=tofu apply tfplan
```

`auth` A/AAAA and SES DKIM records are managed by OpenTofu. Give cloud-init a few minutes; the hardening script waits up to 5 minutes for Tailscale, then confirm the backend is actually running before relying on it:

```sh
tailscale status --json | jq -r '.BackendState'
ssh deploy@<tailscale-ip> 'sudo cloud-init status --wait; sudo tail -n 80 /var/log/yz-infra-harden.log'
```

If the join failed **and** you set `ssh_source_cidrs`, the hardening script opens public SSH as a fallback. Use the public IP in that case:

```sh
ssh deploy@<server_ipv4> 'sudo cloud-init status --wait; sudo tail -n 80 /var/log/yz-infra-harden.log'
```

The fallback is opened only when the script cannot confirm Tailscale is `Running`. Once Tailscale is up, UFW removes the public SSH rule. If Tailscale recovers after a failed run, re-run `harden.sh` so UFW deletes the stale fallback:

```sh
ssh deploy@<tailscale-ip> 'sudo /usr/local/sbin/yz-harden.sh'
ssh deploy@<tailscale-ip> 'sudo ufw status verbose'
```

Once Tailscale works, remove the bootstrap path and apply the firewall change:

```hcl
# tofu/terraform.tfvars
ssh_source_cidrs = []
```

```sh
tofu -chdir=tofu apply
```

The Hetzner firewall no longer allows public 22. Re-running `harden.sh` is safe; cloud-init only runs it once. To apply script changes later:

```sh
scp host/harden.sh deploy@<tailscale-ip>:/tmp/yz-harden.sh
ssh deploy@<tailscale-ip> 'sudo bash /tmp/yz-harden.sh'
```

The script reads `/etc/yz-infra/bootstrap.env` and clears the Tailscale auth key after a successful join. The server uses a non-ephemeral key, so the node survives inactivity. If the node is removed from the tailnet, the cleared key cannot rejoin it; use Hetzner rescue mode to fix access, then add a new key. Adding `ssh_source_cidrs` alone only changes the Hetzner firewall; it does not bypass UFW.

### State

State is stored in the dedicated S3 bucket named in `tofu/backend.tfvars`. The bucket is versioned, has public access blocked, uses SSE-S3, and keeps noncurrent versions for 90 days. `backend.tfvars` is gitignored; `backend.tfvars.example` is committed.

`use_lockfile = true` gives native S3 locking. The lock object is `yz-infra/terraform.tfstate.tflock` and exists only during an operation. If an interrupted run leaves one behind, remove it or run:

```sh
tofu -chdir=tofu force-unlock <LOCK_ID>
```

The operator identity needs `s3:ListBucket` and `s3:GetBucketLocation` on the bucket and `s3:GetObject`, `s3:PutObject`, and `s3:DeleteObject` on `yz-infra/terraform.tfstate` and its `.tflock` object. The state contains the Tailscale auth key, so keep the bucket private and use a dedicated credential. Client-side OpenTofu state encryption is not enabled; S3 SSE-S3 plus IAM is the current boundary.

### DNS

OpenTofu manages the `auth.<dns_zone>` A/AAAA records, using the server's current IPv4/IPv6 addresses.

`dns_zone` and `app_subdomain` are variables. The existing records were imported into state, so the first plan is a no-op. SES identity, DKIM, MAIL FROM, and DMARC records belong to the app repo's own DNS root; `PORKBUN_API_KEY` and `PORKBUN_SECRET_KEY` are GitHub secrets used by plan/apply.

### Provisioning workflow

`Provision infra` runs a plan on pushes under `tofu/**` and applies only from a manual `workflow_dispatch` with `apply=true`. It uses GitHub OIDC to assume a role scoped to the state bucket; no long-lived AWS keys are stored.

Required repository variables: `AWS_ROLE_ARN`, `TF_STATE_BUCKET`, `TF_STATE_REGION`, `SSH_PUBLIC_KEY`, and `DNS_ZONE`.

Required repository secrets: `HCLOUD_TOKEN`, `TF_VAR_TAILSCALE_AUTHKEY`, `PORKBUN_API_KEY`, `PORKBUN_SECRET_KEY`.

The Tailscale key is only used when a server is created. If you rebuild the server, use a fresh non-ephemeral key.

## 2. Deploy the shared stack

The `Deploy infra stack` workflow owns the proxy, ops, and backup stack:

- joins the tailnet as `tag:ci`
- waits for cloud-init, then syncs `proxy/` and `ops/`
- writes `/srv/proxy/.env`, `/srv/ops/.env`, and `/etc/yz-infra/restic.env` (mode `0600`) from GitHub secrets/variables
- starts Traefik, the socket proxy, and Grafana Alloy
- installs `yz-backup.sh` and the systemd backup timer
- initializes restic if needed and runs a first backup
- writes `/etc/yz-infra/infra-deployed.sha`
- installs and runs `/usr/local/sbin/yz-infra-health <sha>`

The health probe is server-side and invoked over Tailscale SSH. It is intentionally not a public HTTP endpoint. It returns success only when the deployed SHA matches, Traefik/socket-proxy/Alloy are running, Traefik is healthy, and the backup timer is enabled and the backup service has run without failing. If the current revision is already marked healthy, the workflow skips the deploy steps.

Required repository variables:

- `ACME_EMAIL`
- `RESTIC_REPOSITORY` (for example `s3:https://<account>.r2.cloudflarestorage.com/<bucket>/yz-infra`)
- `OBS_HOST` — Tailscale MagicDNS name or IP of `yz-observability`
- optional: `ACME_CA_SERVER`, `TRAEFIK_LOG_LEVEL`, `RESTIC_CHECK`
- `INFRA_DEPLOY_ENABLED` — set to `true` after the first successful manual run

Required repository secrets:

- `SSH_HOST` — Tailscale IP of the server
- `SSH_USER` — `deploy`
- `SSH_PRIVATE_KEY` — contents of `~/.ssh/id_ed25519_yz_infra`
- `SSH_KNOWN_HOSTS` — pinned host key line(s), obtained once with `ssh-keyscan -H <tailscale-ip>` from a trusted network
- `TS_OAUTH_CLIENT_ID` and `TS_OAUTH_SECRET` — OAuth client tagged `tag:ci`
- `RESTIC_PASSWORD`
- `R2_ACCESS_KEY_ID` and `R2_SECRET_ACCESS_KEY`
- optional: `HEALTHCHECK_URL`

First run:

1. Set the variables and secrets.
2. Actions → **Deploy infra stack** → **Run workflow**.
3. After it succeeds, set `INFRA_DEPLOY_ENABLED=true`. Pushes touching `proxy/**` or `ops/**` then deploy automatically.

The manual Traefik/ops/restic commands below remain as a fallback.

### Where tokens live

The stack workflow uses only GitHub secrets/variables; nothing has to stay in a local `.env` on this Mac except your Tailscale login.

- **Stack deploy:** `SSH_*`, `TS_OAUTH_*`, `RESTIC_PASSWORD`, `R2_*`, `ACME_EMAIL`, `RESTIC_REPOSITORY`.
- **OpenTofu provisioning workflow:** `HCLOUD_TOKEN` and the server `TF_VAR_tailscale_authkey`. The server key is only used at first boot; CI uses the Tailscale OAuth client.
- **DNS automation:** `PORKBUN_API_KEY`, `PORKBUN_SECRET_KEY`, and `DNS_ZONE` for the Porkbun-managed `auth` A/AAAA records.
- **State access:** the OpenTofu S3 backend needs AWS credentials. Prefer a GitHub OIDC role scoped to the state bucket over long-lived AWS keys.

This setup uses repository-level secrets for a single environment. Restrict repository write access, require review for changes to `.github/workflows/`, and never expose these secrets to `pull_request` workflows.

### Manual fallback: Traefik

The auth hostname is created by OpenTofu, so it already points at the server. Additional app hostnames should be added as Porkbun records (preferably as `porkbun_dns_record` resources in `tofu/dns.tf`) before their first certificate request. Use DNS-only records for HTTP-01 issuance; only move to a proxied Cloudflare setup after deciding on the certificate strategy.

```sh
rsync -az --exclude '.env' --exclude 'acme.json' --exclude 'backups/' proxy/ deploy@<tailscale-ip>:/srv/proxy/
ssh deploy@<tailscale-ip>
cd /srv/proxy
cp .env.example .env
chmod 600 .env
# Set ACME_EMAIL. Leave ACME_CA_SERVER on production unless testing.
nano .env
docker compose up -d
docker compose ps
```

For later updates, use `scripts/sync-stack.sh <tailscale-ip> proxy`. It excludes `.env`, `acme.json`, and `backups/` so a local copy cannot overwrite server state.

Only `traefik` publishes ports. `socket-proxy` is internal. The Traefik dashboard is disabled. Check logs with:

```sh
docker compose logs -f traefik
```

If you need to test certificate issuance without burning production rate limits, set `ACME_CA_SERVER` to the staging directory in `.env`, bring Traefik up, verify, then switch back to production and recreate the certificate volume:

```sh
cd /srv/proxy
docker compose down
docker volume rm proxy-letsencrypt
docker compose up -d
```

### Manual fallback: ops stack (Alloy agent)

The `ops` stack is a single Grafana Alloy container that ships telemetry to
`yz-observability` over the tailnet. It logs every Docker container on the
host, scrapes host/cAdvisor metrics and Traefik's internal Prometheus endpoint
(`traefik:8080/metrics`), runs blackbox probes (for example
`https://auth.yzlaboratory.dev/health/ready`), and accepts OTLP from app
containers on the `proxy` network at `http://alloy:4318`.

```sh
rsync -az --exclude '.env' --exclude 'backups/' ops/ deploy@<tailscale-ip>:/srv/ops/
ssh deploy@<tailscale-ip> 'cd /srv/ops && docker compose up -d'
```

For later updates, use `scripts/sync-stack.sh <tailscale-ip> ops`. `/srv/ops/.env`
is written by the deploy workflow and must contain `OBS_LOKI_URL`,
`OBS_MIMIR_URL`, and `OBS_TEMPO_URL` pointing at the observability host.

Old Uptime Kuma monitors were UI-only and are gone. Synthetic checks now live
as blackbox probe targets in `ops/config.alloy`; Grafana alerting runs on the
observability host. Dozzle was replaced by Loki + Grafana Explore.

### Manual fallback: restic backups

The host script installs `restic`. Backups cover `/srv/apps`, `/srv/proxy`, `/srv/ops`, and `/etc/yz-infra`, except `/etc/yz-infra/restic.env` and `/etc/yz-infra/bootstrap.env` (keep the restic credentials in a password manager; the bootstrap file can contain the Tailscale key if a join failed). The example target is **Cloudflare R2** over its S3-compatible API. Swap the repository URL for B2 or SFTP if you prefer; those backends need different credentials (`B2_ACCOUNT_ID`/`B2_ACCOUNT_KEY`, or an SSH key and known_hosts).

```sh
# 1. Install the scripts and units
scp ops/restic/backup.sh ops/restic/backup-volume.sh deploy@<tailscale-ip>:/tmp/
scp ops/systemd/yz-backup.service ops/systemd/yz-backup.timer deploy@<tailscale-ip>:/tmp/
ssh deploy@<tailscale-ip> 'sudo install -m 0755 /tmp/backup.sh /usr/local/sbin/yz-backup.sh && sudo install -m 0755 /tmp/backup-volume.sh /usr/local/sbin/yz-backup-volume.sh && sudo install -m 0644 /tmp/yz-backup.service /tmp/yz-backup.timer /etc/systemd/system/'

# 2. Create the encrypted repo config. Start from the example and keep it 0600.
scp ops/restic/restic.env.example deploy@<tailscale-ip>:/tmp/restic.env
ssh deploy@<tailscale-ip> 'sudo install -d -m 0700 /etc/yz-infra && sudo install -m 0600 /tmp/restic.env /etc/yz-infra/restic.env'
ssh -t deploy@<tailscale-ip> 'sudoedit /etc/yz-infra/restic.env'

# 3. Initialize the repo once
ssh deploy@<tailscale-ip> 'sudo bash -c "set -a; . /etc/yz-infra/restic.env; set +a; restic init"'

# 4. Enable the timer
ssh deploy@<tailscale-ip> 'sudo systemctl daemon-reload && sudo systemctl enable --now yz-backup.timer && sudo systemctl start yz-backup.service'

# 5. Verify and test a restore
ssh deploy@<tailscale-ip> 'sudo bash -c "set -a; . /etc/yz-infra/restic.env; set +a; restic snapshots"'
```

The timer runs daily at 03:15 with up to 5 minutes of jitter. It calls `/srv/apps/*/backup.sh` and `/srv/proxy/backup.sh` first, then snapshots the data directories, applies the retention policy, and pings Healthchecks.io when configured. A failed run pings the `/fail` endpoint. The proxy hook stops Traefik briefly and archives its certificate volume. A failing app hook is logged and the host snapshot still runs, but the whole backup run is marked failed.

Test a restore at least once, into a temporary directory:

```sh
ssh deploy@<tailscale-ip> 'sudo bash -c "set -a; . /etc/yz-infra/restic.env; set +a; install -d -m 0700 /tmp/restore && restic restore latest --target /tmp/restore"'
```

Remove `/tmp/restore` after checking the files. For a real restore, stop the affected stacks first, restore into a staging directory, copy the app/proxy/ops files back with the correct ownership, extract `backups/acme.tar.gz` into a fresh volume, then start the stacks again. Restoring app database dumps is app-specific; follow the app's own runbook.

The repo is encrypted, but it contains `.env` files. Protect the restic password like a production secret.

## 3. Onboard an app

Each app is a separate repo. Copy `apps/example/` as a starting point.

1. **Compose contract.** The app's `compose.yaml` must:
   - set a unique top-level `name:` (usually the app name);
   - join the external `proxy` network;
   - publish no host ports;
   - set Traefik labels for its hostname;
   - define a healthcheck when the app has a health endpoint;
   - set a JSON log driver with `max-size` and `max-file`.
2. **Image contract.** The app's Docker workflow must push `sha-<7>` tags to GHCR. The deploy workflow defaults to that tag. Use immutable tags; `latest` works mechanically but is not recommended.
3. **Observability.** Apps log structured JSON to stdout (collected by Alloy). To emit traces/metrics send OTLP to `http://alloy:4318` on the `proxy` network (set `OTEL_EXPORTER_OTLP_ENDPOINT=http://alloy:4318`). Add `/health/live` and `/health/ready`; synthetic probes and alerts live in `yz-observability`.
4. **Server env.** Create `/srv/apps/<app>/.env` once on the server from the app's `.env.example`, with mode `0600`. The deploy workflow copies the compose file and an optional `backup.sh` at the repo root; secrets stay on the server.
5. **DNS.** Add an A/AAAA record for the app hostname. Prefer a `porkbun_dns_record` resource in `tofu/dns.tf`; otherwise add it manually.
6. **Deploy.** Call the reusable workflow from the app repo:

```yaml
name: Deploy

on:
  workflow_run:
    workflows: [Docker]
    types: [completed]
    branches: [main]

permissions:
  contents: read

jobs:
  deploy:
    if: github.event.workflow_run.conclusion == 'success'
    uses: yzlaboratory/yz-infra/.github/workflows/deploy.yml@main
    with:
      app_name: example
      image: ghcr.io/yzlaboratory/example
      # workflow_run runs on the default branch, so point the deploy at the
      # commit that was actually built.
      sha: ${{ github.event.workflow_run.head_sha }}
      ref: ${{ github.event.workflow_run.head_sha }}
      compose_file: compose.yaml
      # Must be public and unauthenticated; leave empty for internal-only apps.
      health_url: https://example.example.com/healthz
    secrets:
      SSH_HOST: ${{ secrets.SSH_HOST }}          # Tailscale IP of the VPS
      SSH_USER: ${{ secrets.SSH_USER }}          # deploy
      SSH_PRIVATE_KEY: ${{ secrets.SSH_PRIVATE_KEY }}
      SSH_KNOWN_HOSTS: ${{ secrets.SSH_KNOWN_HOSTS }}
      TS_OAUTH_CLIENT_ID: ${{ secrets.TS_OAUTH_CLIENT_ID }}
      TS_OAUTH_SECRET: ${{ secrets.TS_OAUTH_SECRET }}
      GHCR_TOKEN: ${{ secrets.GHCR_TOKEN }}      # read:packages PAT
      GHCR_USER: ${{ secrets.GHCR_USER }}
```

Store `SSH_HOST` as the server's Tailscale IP (for example `100.x.y.z`), not its public IP. The workflow joins the tailnet as `tag:ci`, so the Tailscale ACL must allow `tag:ci` to reach `tag:server` on port 22. Pin the `uses:` reference to a commit SHA once the workflow stabilizes.

If the app repo is in the same GitHub organization and the reusable workflow is accessible, `secrets: inherit` works too, as long as the secret names match.

### Backups for an app

If the app uses a database, add an executable `backup.sh` next to its compose file. The deploy workflow copies it when it exists at the repo root and removes the remote copy when it disappears from the repo. The host backup job runs every `/srv/apps/*/backup.sh` before snapshotting. These hooks execute as root, so app-repo write access is effectively host-root access; require branch protection and review. Named Docker volumes are not copied automatically, so the hook must dump or archive them. See `apps/example/backup.sh.example`.

### Secrets (SSM Parameter Store)

`yz-infra` owns the AWS access plane; each app owns its values under `/yz/<app>/<env>/`. Do not create IAM users, policies, or SSM parameters in app Terraform.

Provision an app credential once:

```sh
scripts/aws-app-access.sh provision yz-auth /yz/auth/prod deploy@<tailscale-ip>
```

This creates the `yz-ssm-yz-auth` IAM user, scopes it to `/yz/auth/prod/*`, and installs `/etc/yz-infra/aws/yz-auth.credentials` on the server as root-owned and readable by the `deploy` group (`0640`), so Compose can mount it. App-specific permissions can be added in `scripts/policies/<app>.json`; the script appends those statements to the SSM/KMS policy. `yz-auth` uses this for SES sending.

The app mounts that file as a Compose secret and sets:

```dotenv
AWS_REGION=eu-central-1
AWS_SHARED_CREDENTIALS_FILE=/run/secrets/aws_credentials
SSM_PREFIX=/yz/auth/prod
```

It reads parameters with `GetParametersByPath` and updates them with `PutParameter`.

Rotate:

```sh
HEALTH_URL=https://auth.yzlaboratory.dev/health/ready \
  scripts/aws-app-access.sh rotate yz-auth deploy@<tailscale-ip>
```

The script installs the new key, restarts the app, checks the health URL when set, and disables the old key. If the restart or health check fails, it re-enables the old key.

### First deploy

Create the app directory and `.env` on the server before the first workflow run:

```sh
ssh deploy@<tailscale-ip> 'mkdir -p /srv/apps/example'
scp apps/example/.env.example deploy@<tailscale-ip>:/srv/apps/example/.env.example
ssh deploy@<tailscale-ip> 'cd /srv/apps/example && cp .env.example .env && chmod 600 .env'
ssh -t deploy@<tailscale-ip> 'cd /srv/apps/example && nano .env'
```

Set `APP_DOMAIN`, `APP_PORT`, and the bootstrap values in that file before the first deploy. Apps using SSM keep only bootstrap values in `.env`; their secrets live under the app's SSM prefix. Then trigger deployment by pushing/merging to `main` so the `Docker` workflow runs, or re-run the `Docker` workflow; a `workflow_run` caller has no manual "Run workflow" button. The workflow copies the compose file and an optional `backup.sh`, logs in to GHCR if a token is provided, pulls the pinned image, and runs `docker compose up -d --remove-orphans --wait`.

## Operating notes

- **No public SSH after bootstrap.** Port 22 is reachable only over Tailscale. The Hetzner firewall also blocks 22 unless you explicitly add bootstrap CIDRs.
- **Deploys are brief restarts.** Compose replaces containers; there is no blue/green. A few seconds of downtime per deploy is expected for personal tools.
- **Shared host hardening.** `host/harden.sh` is vendored from [`yzlaboratory/yz-host`](https://github.com/yzlaboratory/yz-host) and pinned in `host/harden.version`; never edit it by hand. CI and the provision workflow run `scripts/vendor-harden.sh --check`. Update with `scripts/vendor-harden.sh --update vX.Y.Z` and commit both files. Pushes touching the hardening files run the **Harden host** workflow, which installs the vendored script and re-runs it over Tailscale SSH; it can also be run manually with `workflow_dispatch`.
- **Disk pressure.** Docker log rotation is set in `/etc/docker/daemon.json`; app compose files should set their own limits too. Watch disk and alerting in Grafana on `yz-observability`.
- **Automatic reboots.** `unattended-upgrades` reboots at 04:30 when required. Containers restart because of `restart: unless-stopped`.
- **Traefik state.** Certificates live in the `proxy-letsencrypt` volume and are included in the proxy backup hook. Repeated deletion can hit Let's Encrypt rate limits.
- **Pinned images.** The shared stack pins image digests; Dependabot opens update PRs for the proxy, ops, GitHub Actions, and OpenTofu providers.
- **Socket access.** The Docker socket proxy reduces the API surface, but anything with socket access is effectively root on the host. Keep `socket-proxy` internal and do not expose it.
- **Passwordless sudo.** The `deploy` user gets `NOPASSWD:ALL` because admin commands and the backup hooks need root without an interactive password. The deploy password is locked, so do not remove the sudoers drop-in unless you first create another password-capable admin path. Membership in the `docker` group is already root-equivalent.
- **Secrets in state.** The Tailscale auth key is in state. The S3 bucket uses SSE-S3, versioning, public-access blocks, and a dedicated IAM identity. Use a non-ephemeral server key, rotate it, and keep the state bucket credentials separate from the R2 backup credentials.
- **Cloud-init is one-shot.** `user_data` is ignored after creation, so changing `harden.sh`, the deploy key, or Tailscale settings in `terraform.tfvars` does not update an existing server. Re-run `harden.sh` over SSH, or rebuild the server deliberately.
- **Rescue mode.** If Tailscale and SSH are both unavailable, use Hetzner rescue mode: enable rescue in the console, reboot, mount the disk, chroot, add the deploy key or start `tailscaled`, then reboot. Adding `ssh_source_cidrs` alone only changes the Hetzner firewall; it does not bypass UFW.

## Out of scope / deliberately deferred

These are known gaps, not oversights:

- **State bucket and IAM bootstrap are operator-managed.** `scripts/bootstrap-state-bucket.sh` creates and configures the bucket; the least-privilege IAM identity is created separately. Client-side OpenTofu state encryption is deferred; S3 SSE-S3 plus IAM is the current boundary.
- **Additional DNS records beyond auth/SES.** `dns.tf` manages the auth hostname and SES DKIM; new product hostnames are added there or manually.
- **Central logging and metrics.** Observability lives in the separate `yz-observability` repo on its own VPS. This host only runs the Alloy agent; there is no local Dozzle/Uptime Kuma.
- **WAF/DDoS beyond provider defaults.** Hetzner and optional Cloudflare only. No CrowdSec or blocklist cron.
- **Image pruning.** No scheduled `docker image prune`; add a timer when disk usage becomes a problem.
- **Secrets management.** App secrets live in SSM Parameter Store; `.env` files keep only bootstrap values. `yz-infra` owns the IAM access plane; apps own their values.
- **High availability.** One VPS is a single point of failure by design.
- **Email.** Use SES/Resend/Postmark. Do not run a mail server here.
- **Tailscale ACL automation.** ACLs are managed in the Tailscale admin console.
- **Windows bootstrap.** This scaffold assumes a Unix-like workstation.
- **Zero-downtime deploys.** Add Kamal or a blue/green setup only if an app becomes revenue-critical.

## Cost sketch

One Hetzner `cx23` (2 vCPU, 4 GB) in `nbg1` is roughly €6–8/month depending on location and VAT. Cloudflare R2 includes 10 GB of storage for free and has no egress fees; small backups cost a few cents. The S3 state bucket holds a few KB and costs cents even with version history. Hetzner's own backup option is disabled by default (`enable_backups = false`) because restic already covers it. Prices change; check the providers.

## Review checklist

Before trusting this in production:

- [ ] `tofu -chdir=tofu init -backend-config=backend.tfvars` succeeds and `tofu plan` shows the S3 backend.
- [ ] The state bucket has versioning enabled and public access blocked.
- [ ] `tofu plan` shows only the intended server, firewall, and SSH key.
- [ ] Cloud-init finished without errors: `cloud-init status --long`.
- [ ] `tailscale status --json | jq -r .BackendState` reports `Running`.
- [ ] `ssh deploy@<tailscale-ip>` works and `sudo -n true` succeeds.
- [ ] After removing the bootstrap CIDR, `nc -vz <public-ip> 22` fails and `ufw status verbose` shows no public 22 rule.
- [ ] Traefik serves a test hostname with a valid certificate.
- [ ] `OBS_HOST` is set and the Alloy agent is running and shipping data to `yz-observability`.
- [ ] App `.env` files are mode `0600`.
- [ ] A restic backup ran and a restore was tested.
- [ ] The `Deploy infra stack` workflow succeeded and `/etc/yz-infra/infra-deployed.sha` matches the current commit.
- [ ] `ssh yz-vps 'sudo /usr/local/sbin/yz-infra-health <sha>'` returns success.
- [ ] `INFRA_DEPLOY_ENABLED=true` is set after the first successful stack deploy.
- [ ] `docker inspect <container> --format '{{json .HostConfig.LogConfig}}'` shows the log limits.
- [ ] Re-running `harden.sh` makes no unexpected changes.
