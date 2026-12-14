# Immich ML health check → Uptime Kuma (Push)

The ML server's `/ping` stays healthy even when every `/predict` fails (e.g. the GPU
device `/dev/kfd` is no longer accessible after a host reboot). This check runs a real
inference request and reports the result to an Uptime Kuma **Push** monitor.

What it checks (as user `immich`, every 2 h, first run 10 min after boot):
1. `/dev/kfd` can be opened (ROCm only; remove that block for CPU/CUDA installs)
2. `POST /predict` with a CLIP text request returns a 768-dim embedding

Install (as root, inside the LXC):

```bash
install -m 755 immich-ml-check.sh /usr/local/bin/immich-ml-check
install -m 644 immich-ml-check.service immich-ml-check.timer /etc/systemd/system/
printf 'KUMA_PUSH_URL=http://<kuma-host>:3001/api/push/<token>\n' > /etc/immich-ml-check.env
chmod 600 /etc/immich-ml-check.env
systemctl daemon-reload && systemctl enable --now immich-ml-check.timer
systemctl start immich-ml-check && journalctl -u immich-ml-check -n 5 -o cat
```

Uptime Kuma: monitor type **Push**, heartbeat interval longer than the timer (e.g. 3 h),
so a missing push (LXC or timer dead) also alerts. Failures push `status=down` with the
reason right away. Optional env overrides: `ML_URL` (default `http://localhost:3003`),
`CLIP_MODEL` (default `ViT-B-16-SigLIP-384__webli`).
