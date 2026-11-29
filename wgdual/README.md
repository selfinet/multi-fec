# wgdual — ECMP over two (or more) kernel WireGuard tunnels, dead tunnels dropped

Data stays in the kernel (WireGuard + FIB multipath). `wgdual` only probes each tunnel
(100 ms, SipHash-2-4 MAC) and rewrites its own routes (`proto 244`) to the alive tunnels.
Both ends run it (symmetric). Background: `test-results/2026-11-29-wg-ecmp`.

## Build
`make` → `wgdual` (static, stripped). Copy the single file to `/usr/sbin/wgdual`.

## Per host
1. Two WG interfaces (one per line), **separate keys and PSK per tunnel**, `Table = off`,
   AllowedIPs = only the real subnets (never `0.0.0.0/0`).
2. Branch side: `FwMark` per tunnel + `ip rule fwmark <m> lookup <table>` with that line's
   default route, so each tunnel's UDP leaves on its own line (`--check` verifies with `egress`).
3. `sysctl net.ipv4.fib_multipath_hash_policy=1` (flows spread by ports).
4. `useradd --system --no-create-home wgdual`; key: `wgdual --genkey > /etc/wgdual/<inst>.key`
   (same key on both ends), `chown wgdual:wgdual` for both the key and the conf, `chmod 600`.
5. `/etc/wgdual/<inst>.conf` (see `*.conf.example`), `wgdual --config … --check`,
   `systemctl enable --now wgdual@<inst>`.

## Security checklist (2026-11-29 review)
- FORWARD default DROP; allow only the needed flows. Drop LAN packets whose source is a tunnel address.
- Managed routes must not contain any WG endpoint (`--check` refuses: routing loop).
- Existing routes with another owner or via an `exclude-dev` are never touched (refuse to start unless `adopt = yes`).
- Probes: MAC over the whole packet, replies only for a sequence we sent, socket bound to the tunnel device and address,
  replies rate-limited. Flap damping: `up-ms` doubles per recent down (max ×16).
- If every tunnel looks dead the routes keep every tunnel (fail open, no self-made blackhole).
- Plain WireGuard is easy to fingerprint (DPI). Do not use where WG is blocked.
