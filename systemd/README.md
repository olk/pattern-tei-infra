# systemd integration

This directory ships the files that run the shared TEI pair as a systemd-managed
Docker Compose stack that starts on boot.

| File | Purpose |
|---|---|
| `pattern-tei-infra.service` | systemd unit template (installed to `/etc/systemd/system/`; `User=graemer` is replaced with the installing user) |
| `docker-compose.yml` | **Production / systemd**: both sidecars, GPU lane by default (installed to `/etc/pattern-tei-infra/`) |
| `docker-compose.cpu.yml` | CPU lane overlay, selected by `COMPOSE_FILE` in the installed `.env` |

`docker/` holds the same two compose files for running from a checkout. Unlike the dev and
systemd stacks of the MCP servers, they describe **one and the same stack**: the servers
expect exactly one `pattern-tei-embed` and one `pattern-tei-rerank` on the network
`pattern-tei-shared`. That has two consequences:

- Run one or the other. On a host with the systemd stack, `make docker-up-*` and
  `make docker-down` act on its containers and don't see `/etc/pattern-tei-infra/.env`.
- Change both copies together. Only their header comments differ;
  [README.md — Verification](../README.md#verification) has a command that compares them.

## Install

Run this from the repo root, as a user in the `docker` group. The unit runs as that user.

```bash
sudo install -d /etc/pattern-tei-infra
sudo install -m 644 systemd/docker-compose.yml systemd/docker-compose.cpu.yml /etc/pattern-tei-infra/
# Published images. Without this file, the stack expects local builds (`make docker-build-tei`).
printf 'TEI_IMAGE=olkowa/pattern-tei-embed-gpu:latest\nTEI_RERANK_IMAGE=olkowa/pattern-tei-rerank-gpu:latest\n' \
  | sudo tee /etc/pattern-tei-infra/.env > /dev/null
# The unit template carries the author's user name; put yours in.
sed "s/^User=graemer$/User=${USER}/" systemd/pattern-tei-infra.service \
  | sudo tee /etc/systemd/system/pattern-tei-infra.service > /dev/null
sudo systemctl daemon-reload
sudo systemctl enable --now pattern-tei-infra.service
```

No GPU? Add the lines from [CPU lane](#cpu-lane) to the `.env` before the last command.

## How the unit works

- `Type=oneshot` + `RemainAfterExit=yes`: `ExecStart=docker compose up -d` returns once the
  containers exist; `systemctl status` then shows `active (exited)` for as long as the stack
  is meant to run. The unit does **not** wait for healthchecks.
- `ExecStartPre=docker compose config --quiet` fails the start loudly when the compose files
  or `.env` are broken.
- `EnvironmentFile=-/etc/pattern-tei-infra/.env` is optional (that's the `-`). Without the
  file, the stack runs the GPU lane with locally built images. Compose also reads the file
  itself, because it lies in `WorkingDirectory`. Keep comments on lines of their own: systemd
  makes a comment after a value part of the value.
- `ExecReload=docker compose up -d --remove-orphans` recreates the containers whose image,
  compose file or `.env` changed. The shared network stays up.
- `ExecStop=docker compose down` removes the containers and the shared network.
- The units of the MCP servers carry `Wants=` and `After=pattern-tei-infra.service`, so at
  boot they start once this stack's `compose up` returned.

## File layout on the host

| Path | Content |
|---|---|
| `/etc/pattern-tei-infra/docker-compose.yml` | copy of `systemd/docker-compose.yml` |
| `/etc/pattern-tei-infra/docker-compose.cpu.yml` | CPU overlay (inert unless `.env` selects it) |
| `/etc/pattern-tei-infra/.env` | image names, lane and [tunables](../README.md#configuration) |
| `/etc/systemd/system/pattern-tei-infra.service` | the unit |

## Verify

```bash
systemctl status pattern-tei-infra --no-pager                  # active (exited) once the unit ran
docker ps --filter name=pattern-tei-                           # both containers: STATUS ... (healthy)
(cd /etc/pattern-tei-infra && docker compose config --images)  # the images the unit runs
journalctl -u pattern-tei-infra -n 50 --no-pager               # unit + compose output
docker logs --tail 50 pattern-tei-embed                        # or pattern-tei-rerank
```

## Day-to-day commands

```bash
sudo systemctl start pattern-tei-infra      # compose up -d
sudo systemctl stop pattern-tei-infra       # compose down
sudo systemctl restart pattern-tei-infra    # stop + start
sudo systemctl reload pattern-tei-infra     # recreate containers to pick up
                                            # image / compose / .env changes
```

`stop` and `restart` take the shared network down, so stop the MCP stacks first
([Teardown rule](../README.md#teardown-rule)). `reload` leaves the network alone and is the
right tool after a new image or a compose / `.env` edit.

## CPU lane

Add these lines to `/etc/pattern-tei-infra/.env`:

```ini
COMPOSE_FILE=docker-compose.yml:docker-compose.cpu.yml
TEI_IMAGE_CPU=olkowa/pattern-tei-embed-cpu:latest
TEI_RERANK_IMAGE_CPU=olkowa/pattern-tei-rerank-cpu:latest
```

If the stack is already installed, apply them with `sudo systemctl reload pattern-tei-infra`.
Delete the `COMPOSE_FILE` line to switch back. What the overlay changes, and the client batch
the MCP servers need: [README.md — CPU lane](../README.md#cpu-lane).

## Updating the stack

```bash
# Newer images under the names in .env:
(cd /etc/pattern-tei-infra && docker compose pull)
# Changed compose files:
sudo install -m 644 systemd/docker-compose.yml systemd/docker-compose.cpu.yml /etc/pattern-tei-infra/
# After either one:
sudo systemctl reload pattern-tei-infra
```

If the unit file changed, repeat its `sed` step from [Install](#install), then run
`sudo systemctl daemon-reload`.

## Restart policy

Containers restart themselves (`restart: unless-stopped` in `docker-compose.yml`). The unit
deliberately does **not** set `Restart=`, so we don't double-manage the stack: it only manages
the stack's presence at boot.

## Uninstall

The MCP servers need this stack, so stop or remove them first.

```bash
sudo systemctl disable --now pattern-tei-infra.service
sudo rm /etc/systemd/system/pattern-tei-infra.service
sudo rm -r /etc/pattern-tei-infra
sudo systemctl daemon-reload
```

## Troubleshooting

- **`pull access denied for pattern-tei-embed-gpu`** (or `-cpu`) → Compose is looking for a
  local build: `/etc/pattern-tei-infra/.env` is missing or lacks the image lines of the
  active lane.
- **The start fails with a GPU or CDI device error** → `nvidia-ctk cdi list` must show
  `nvidia.com/gpu=all` ([Prerequisites](../README.md#prerequisites)). Without a GPU, use the
  [CPU lane](#cpu-lane).
- **`active (exited)`, but `docker ps` shows `Restarting`** → a container is crash-looping:
  `docker logs --tail 50 pattern-tei-embed` (or `pattern-tei-rerank`).
- **An MCP stack can't find the network `pattern-tei-shared`** → this stack isn't running:
  `sudo systemctl start pattern-tei-infra`.
