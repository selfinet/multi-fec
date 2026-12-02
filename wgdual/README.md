# wgdual — ECMP over two (or more) kernel WireGuard tunnels, dead tunnels dropped

Data stays in the kernel (WireGuard + FIB multipath). `wgdual` only probes each tunnel
(100 ms, SipHash-2-4 MAC) and rewrites its own routes (`proto 244`) to the alive tunnels.
Both ends run it (symmetric). Background: `test-results/2026-11-29-wg-ecmp`.

## Build
`make` → `wgdual` (static, stripped). Copy the single file to `/usr/sbin/wgdual`.

## Per host
1. Two WG interfaces (one per line), **separate keys and PSK per tunnel**, `Table = off`,
   AllowedIPs = only the real subnets (never `0.0.0.0/0`).
2. Branch side: one `line =` per internet line and `FwMark = <line fwmark>` in each tunnel's WG config.
   wgdual then keeps, per line, `ip rule fwmark <m> lookup <table>` and in that table a default route out
   of the line (Ethernet: gateway from the main table; PPPoE: none) plus a `blackhole default` at the
   lowest priority — when the line is down (e.g. PPPoE reconnecting, `ppp0` gone) the tunnel's UDP is
   dropped instead of leaking onto the other line, the probes fail and the tunnel leaves the ECMP set.
   After a PPPoE reconnect the default route is put back automatically (link/route events). Rules and
   routes carry protocol 244; a foreign rule on the same fwmark/pref or a foreign route in the table stops it.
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
- 0.3.2: a tunnel whose line is down at startup starts dead (was in the routes for down-ms + 2 s); IPv4 address
  events trigger the line re-check at once (a PPPoE line that got its address after the link event waited up to 30 s).
- Loss demotion (0.3.1): an alive tunnel whose probe loss over `loss-window-ms` (10000) reaches `loss-down-pct` (10) is
  taken out of the routes while another alive tunnel is below half of that; it comes back after `loss-hold-ms` (10000,
  doubling per recent demotion, max ×16) at or below `loss-up-pct` (1). A probe is lost only when its reply has not come
  back after max(1 s, down-ms) — late replies under load do not count. Not demoted while its RTT is above
  1.5 × base + `loss-queue-ms` (20; base = lowest RTT of the last 5-10 min): that loss is queueing of our own traffic. Never fewer paths than liveness alone would keep
  (every alive path lossy → all of them stay). `loss-down-pct = 0` turns it off. Each end decides on its own.
- PPPoE: keep the tunnel MTU at or below 1420 - 8 (1300 is used); `PersistentKeepalive = 25` on the branch side so a
  new PPPoE address is learned by the HQ peer at once (wgdual probes every interval do the same while it runs).
- Plain WireGuard is easy to fingerprint (DPI). Do not use where WG is blocked.
