# Homelab v2.4.5

v2.4.5 is a stabilization release built after comparing the v2.4.x archives and the v2.4.4 support bundle.

## Fresh install

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/bacproxmox/homelabv2.4.5/main/bootstrap.sh)
```

## Main fixes

- VM106/VM107 no longer depend on the old `nvme-media` storage name.
- The installer now prepares `nvme-vm-two` from the dedicated MLD M500 NVMe.
- VM106 `docker-media` gets 512G on `nvme-vm-two`.
- VM107 `chia-farmer` gets the remaining safe capacity on `nvme-vm-two`.
- `run_required` now returns the real failing exit code, so the guided pipeline actually stops on critical failures.
- Uptime Kuma disables optional VM106/VM107 monitors when the backing VM is absent, instead of creating misleading red monitors.
- Cloudflared final setup skips DNS route recreation when early Proxmox credentials already created routes.
- PBS setup is more idempotent for existing `.chunks` datastore paths and disables PBS enterprise repos more aggressively.

## Why v2.4.4 showed five dead services

The five dead services were all on `192.168.50.106`:

- Jellyfin
- Immich
- Lidarr
- Ollama API
- Open WebUI

They were not independently broken. VM106 was never created because v2.4.4 expected `nvme-media`, and that storage was not created. The old `run_required` helper then reported the failure as code `0`, so the guided pipeline continued and attempted to configure services on a non-existent VM.

v2.4.5 fixes both the storage naming/design issue and the pipeline stop bug.
