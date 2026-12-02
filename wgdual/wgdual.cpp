/*
 * wgdual — keep a set of IPv4 routes spread (ECMP) over two or more kernel
 *          WireGuard tunnels, and drop a tunnel from the routes while it is dead.
 *
 * The data path stays in the kernel (WireGuard + FIB multipath). wgdual only
 *   1. sends a small authenticated UDP probe through each tunnel every interval
 *      and answers the peer's probes (both ends run wgdual — symmetric),
 *   2. decides per tunnel alive/dead with hysteresis, and (0.3.1) takes a tunnel
 *      whose probe loss stays high out of the routes while another one is clean,
 *   3. rewrites its own multipath routes (rtnetlink) to the alive tunnels.
 *
 * Measured reason for this design (2026-11-29, J1900 testbed, -P30):
 *   multi-fec mt.2 + WG ~270-300 Mbps, plain WG one line 425-762, two plain WG
 *   in ECMP 1160-1170 Mbps; cutting one line and removing it from the route
 *   kept all 30 TCP flows alive (test-results/2026-11-29-wg-ecmp).
 *
 * Security notes (see wgdual/README.md):
 *   - probes carry SipHash-2-4 MAC over the whole packet with a 128-bit key file;
 *     replies are accepted only for a sequence we actually sent (no replay);
 *   - probe sockets are bound to the tunnel device (SO_BINDTODEVICE) and to the
 *     tunnel address, so a LAN host spoofing the tunnel address is not enough;
 *   - wgdual only rewrites routes it owns (rtm_protocol RTPROT_WGDUAL); a managed
 *     prefix that already exists with another owner, or that uses an excluded
 *     device, makes it refuse to start;
 *   - --check (and startup) verifies each tunnel's endpoint leaves on the
 *     intended underlay interface (with the tunnel's fwmark) and is not inside a
 *     managed prefix (routing loop).
 *
 * Reuses: siphash.h from multi-fec, the rtnetlink request style of mf_netcfg.cpp.
 */
#include "../siphash.h"

#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <linux/fib_rules.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#include <net/if.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#include <algorithm>
#include <string>
#include <vector>

#define WGDUAL_VERSION "0.3.2"
#define RTPROT_WGDUAL  244          /* our routes; `ip route show proto 244` */
#define PROBE_MAGIC    0x57474431u  /* "WGD1" */
#define PROBE_LEN      40
#define SEQ_RING       1024   /* >= (loss-window + loss grace) / interval */
#define MAX_PATHS      16
#ifndef NETLINK_GET_STRICT_CHK
#define NETLINK_GET_STRICT_CHK 12
#endif

/* ── logging ────────────────────────────────────────────────────── */

static void wlog(const char *lvl, const char *fmt, ...)
{
    struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts);
    struct tm tm; localtime_r(&ts.tv_sec, &tm);
    char t[32]; strftime(t, sizeof t, "%Y-%m-%d %H:%M:%S", &tm);
    fprintf(stderr, "[%s.%03ld][%s] ", t, ts.tv_nsec / 1000000, lvl);
    va_list ap; va_start(ap, fmt); vfprintf(stderr, fmt, ap); va_end(ap);
    fputc('\n', stderr); fflush(stderr);
}
#define LOGI(...) wlog("INFO", __VA_ARGS__)
#define LOGW(...) wlog("WARN", __VA_ARGS__)
#define LOGE(...) wlog("ERROR", __VA_ARGS__)

static uint64_t now_ms()
{
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static std::string ip4s(struct in_addr a) { char b[INET_ADDRSTRLEN]; inet_ntop(AF_INET, &a, b, sizeof b); return b; }

/* ── configuration ──────────────────────────────────────────────── */

/* An underlay line (internet connection). wgdual owns its routing table: a default route out of the
 * line (gateway/source auto, PPPoE = no gateway) plus a last-resort blackhole, and `ip rule fwmark M
 * lookup T`. Tunnels using the line carry the same WG FwMark, so their UDP can only leave on it. */
struct Line {
    std::string    name, dev, kind = "auto";          /* kind: auto | ether | ppp */
    unsigned       table = 0, pref = 0;
    uint32_t       fwmark = 0;
    struct in_addr gw{}, src{};
    bool           has_gw = false, has_src = false;
    /* runtime */
    std::string    state;                             /* last reported state, to log changes only */
};

struct Path {
    std::string    name, dev, egress, line;
    int            line_idx = -1;
    unsigned       ifindex = 0, egress_ifindex = 0;
    struct in_addr local{}, peer{}, endpoint{};
    bool           has_endpoint = false;
    uint32_t       fwmark = 0;
    unsigned       weight = 1;                        /* ECMP nexthop weight 1..256 */
    /* runtime */
    int            fd = -1;
    bool           alive = true;
    uint64_t       last_ok = 0, streak_start = 0, last_resp = 0, last_down = 0;
    unsigned       recent_downs = 0, downs = 0, ups = 0;
    uint64_t       seq_sent = 0, seq_acked = 0;
    uint64_t       sent_at[SEQ_RING]{};
    uint64_t       tx = 0, rx = 0, bad = 0, rtt_us = 0;
    uint64_t       reply_window = 0; unsigned replies_in_window = 0;
    /* probe loss (0.3.1): acked[] per sent seq, judged once a probe is older than the grace */
    uint8_t        acked[SEQ_RING]{};
    uint64_t       loss_floor_seq = 0;                /* ignore seqs <= this (sent while down / before UP) */
    int            loss_permille = -1;                /* last window, -1 = not enough samples */
    bool           lossy = false;                     /* alive but kept out of the routes for loss */
    uint64_t       clean_since = 0, last_demote = 0;
    unsigned       demotes = 0, recent_demotes = 0;
    bool           loss_queued_logged = false;
    uint64_t       rtt_min_cur = 0, rtt_min_prev = 0, rtt_epoch = 0;   /* base RTT: min over the last 5-10 min */
};

struct Prefix { struct in_addr net; int len; };
struct Config;
static unsigned loss_grace_ms(const Config &c);

struct Config {
    std::string              file, name, key_file, status_dir;   /* status_dir default: $RUNTIME_DIRECTORY or /run/wgdual/<name> */
    uint8_t                  key[16]{};
    std::vector<Line>        lines;
    std::vector<Path>        paths;
    std::vector<Prefix>      routes;
    std::vector<std::string> exclude_dev;
    unsigned                 table = RT_TABLE_MAIN;
    unsigned                 port = 51999, interval_ms = 100, down_ms = 600, up_ms = 3000;
    unsigned                 loss_down_pct = 10, loss_up_pct = 1, loss_window_ms = 10000, loss_hold_ms = 10000, loss_queue_ms = 20;   /* 0.3.1, loss-down-pct 0 = off */
    bool                     adopt = false;
};

static std::string trim(const std::string &s)
{
    size_t a = s.find_first_not_of(" \t\r\n"), b = s.find_last_not_of(" \t\r\n");
    return a == std::string::npos ? "" : s.substr(a, b - a + 1);
}
static std::vector<std::string> words(const std::string &s)
{
    std::vector<std::string> w; size_t i = 0;
    while (i < s.size()) {
        while (i < s.size() && (s[i] == ' ' || s[i] == '\t')) i++;
        size_t j = i; while (j < s.size() && s[j] != ' ' && s[j] != '\t') j++;
        if (j > i) w.push_back(s.substr(i, j - i));
        i = j;
    }
    return w;
}
static bool parse_u(const std::string &v, unsigned lo, unsigned hi, unsigned &out, int base = 10)
{
    if (v.empty() || v[0] == '-' || v[0] == '+' || isspace((unsigned char)v[0])) return false;
    char *e; errno = 0; unsigned long x = strtoul(v.c_str(), &e, base);
    if (errno || *e || v.empty() || x < lo || x > hi) return false;
    out = (unsigned)x; return true;
}
static bool parse_ip(const std::string &v, struct in_addr &a) { return inet_pton(AF_INET, v.c_str(), &a) == 1; }
/* names go into file paths and JSON: letters, digits, '.', '_', '-' only, not starting with '.' */
static bool safe_name(const std::string &v)
{
    if (v.empty() || v.size() > 64 || v[0] == '.') return false;
    for (char ch : v) if (!isalnum((unsigned char)ch) && ch != '.' && ch != '_' && ch != '-') return false;
    return true;
}

static bool parse_path(const std::string &v, Path &p, std::string &err)
{
    std::vector<std::string> w = words(v);
    if (w.empty()) { err = "path: empty"; return false; }
    p.name = w[0];
    for (size_t i = 1; i < w.size(); i += 2) {
        if (i + 1 >= w.size()) { err = "path " + p.name + ": '" + w[i] + "' needs a value"; return false; }
        const std::string &k = w[i], &x = w[i + 1];
        if (k == "dev") p.dev = x;
        else if (k == "local") { if (!parse_ip(x, p.local)) { err = "path " + p.name + ": bad local " + x; return false; } }
        else if (k == "peer")  { if (!parse_ip(x, p.peer))  { err = "path " + p.name + ": bad peer " + x;  return false; } }
        else if (k == "endpoint") { if (!parse_ip(x, p.endpoint)) { err = "path " + p.name + ": bad endpoint " + x; return false; } p.has_endpoint = true; }
        else if (k == "egress") p.egress = x;
        else if (k == "fwmark") { unsigned m; if (!parse_u(x, 0, 0xffffffffu, m, 0)) { err = "path " + p.name + ": bad fwmark " + x; return false; } p.fwmark = m; }
        else if (k == "line") p.line = x;
        else if (k == "weight") { unsigned wv; if (!parse_u(x, 1, 256, wv, 10)) { err = "path " + p.name + ": weight must be 1..256"; return false; } p.weight = wv; }
        else { err = "path " + p.name + ": unknown word '" + k + "'"; return false; }
    }
    if (!safe_name(p.name)) { err = "path name must be letters, digits, . _ -"; return false; }
    if (p.dev.empty() || !p.local.s_addr || !p.peer.s_addr) { err = "path " + p.name + ": needs dev, local and peer"; return false; }
    if (!safe_name(p.dev)) { err = "path " + p.name + ": bad dev name"; return false; }
    if (p.dev.size() >= IFNAMSIZ) { err = "path " + p.name + ": dev name too long"; return false; }
    if (!p.egress.empty() && !p.has_endpoint) { err = "path " + p.name + ": egress needs endpoint"; return false; }
    if (!p.line.empty() && (!p.egress.empty() || p.fwmark)) { err = "path " + p.name + ": give either line or egress/fwmark, not both"; return false; }
    return true;
}

static bool parse_line(const std::string &v, Line &l, std::string &err)
{
    std::vector<std::string> w = words(v);
    if (w.empty()) { err = "line: empty"; return false; }
    l.name = w[0];
    for (size_t i = 1; i < w.size(); i += 2) {
        if (i + 1 >= w.size()) { err = "line " + l.name + ": '" + w[i] + "' needs a value"; return false; }
        const std::string &k = w[i], &x = w[i + 1];
        if (k == "dev") l.dev = x;
        else if (k == "table") { if (!parse_u(x, 1, 0xfffffffeu, l.table)) { err = "line " + l.name + ": bad table " + x; return false; } }
        else if (k == "pref")  { if (!parse_u(x, 1, 32765, l.pref)) { err = "line " + l.name + ": pref must be 1..32765 (before main)"; return false; } }
        else if (k == "fwmark") { unsigned m; if (!parse_u(x, 1, 0xffffffffu, m, 0)) { err = "line " + l.name + ": bad fwmark " + x; return false; } l.fwmark = m; }
        else if (k == "kind") { if (x != "auto" && x != "ether" && x != "ppp") { err = "line " + l.name + ": kind = auto|ether|ppp"; return false; } l.kind = x; }
        else if (k == "gw")  { if (!parse_ip(x, l.gw))  { err = "line " + l.name + ": bad gw " + x;  return false; } l.has_gw = true; }
        else if (k == "src") { if (!parse_ip(x, l.src)) { err = "line " + l.name + ": bad src " + x; return false; } l.has_src = true; }
        else { err = "line " + l.name + ": unknown word '" + k + "'"; return false; }
    }
    if (!safe_name(l.name) || !safe_name(l.dev) || l.dev.size() >= IFNAMSIZ) { err = "line " + l.name + ": needs a valid name and dev"; return false; }
    if (!l.table || !l.fwmark) { err = "line " + l.name + ": needs table and fwmark"; return false; }
    if (l.table == RT_TABLE_MAIN || l.table == RT_TABLE_DEFAULT || l.table == RT_TABLE_LOCAL) { err = "line " + l.name + ": table must not be main/default/local (253-255)"; return false; }
    if (l.kind == "ppp" && l.has_gw) { err = "line " + l.name + ": PPP lines take no gw"; return false; }
    return true;
}

static bool load_key(Config &c, std::string &err)
{
    struct stat st;
    if (stat(c.key_file.c_str(), &st) != 0) { err = "key-file " + c.key_file + ": " + strerror(errno); return false; }
    if (st.st_mode & 077) LOGW("key-file %s is readable by group/other — chmod 600", c.key_file.c_str());
    FILE *f = fopen(c.key_file.c_str(), "r");
    if (!f) { err = "key-file " + c.key_file + ": " + strerror(errno); return false; }
    char line[256] = {0}; if (!fgets(line, sizeof line, f)) line[0] = 0; fclose(f);
    std::string h = trim(line);
    if (h.size() != 32) { err = "key-file must hold 32 hex characters (wgdual --genkey)"; return false; }
    for (char ch : h) if (!isxdigit((unsigned char)ch)) { err = "key-file: not hex"; return false; }
    for (int i = 0; i < 16; i++) c.key[i] = (uint8_t)strtoul(h.substr(2 * i, 2).c_str(), NULL, 16);
    memset(line, 0, sizeof line);
    return true;
}

static bool load_config(Config &c, std::string &err)
{
    FILE *f = fopen(c.file.c_str(), "r");
    if (!f) { err = c.file + ": " + strerror(errno); return false; }
    char buf[1024]; int ln = 0; bool ok = true; std::vector<std::string> seen;
    while (ok && fgets(buf, sizeof buf, f)) {
        ln++;
        std::string s = buf;
        if (s.size() == sizeof buf - 1 && s.back() != '\n' && !feof(f)) { err = "line " + std::to_string(ln) + ": longer than 1022 bytes"; ok = false; break; } size_t h = s.find('#'); if (h != std::string::npos) s = s.substr(0, h);
        s = trim(s); if (s.empty()) continue;
        size_t eq = s.find('=');
        if (eq == std::string::npos) { err = "line " + std::to_string(ln) + ": expected name = value"; ok = false; break; }
        std::string k = trim(s.substr(0, eq)), v = trim(s.substr(eq + 1));
        std::string where = "line " + std::to_string(ln) + ": ";
        if (k != "path" && k != "route" && k != "exclude-dev" && k != "line") {               /* scalars: once only */
            for (const std::string &x : seen) if (x == k) { err = where + "'" + k + "' given twice"; ok = false; }
            if (!ok) break;
            seen.push_back(k);
        }
        if (k == "name") { if (!safe_name(v)) { err = where + "name must be letters, digits, . _ -"; ok = false; } else c.name = v; }
        else if (k == "key-file") c.key_file = v;
        else if (k == "status-dir") c.status_dir = v;
        else if (k == "path") { Path p; std::string e; if (!parse_path(v, p, e)) { err = where + e; ok = false; } else c.paths.push_back(p); }
        else if (k == "line") { Line l; std::string e; if (!parse_line(v, l, e)) { err = where + e; ok = false; } else c.lines.push_back(l); }
        else if (k == "route") {
            Prefix p; size_t sl = v.find('/');
            unsigned len;
            if (sl == std::string::npos || !parse_ip(v.substr(0, sl), p.net) || !parse_u(v.substr(sl + 1), 0, 32, len)) { err = where + "bad route " + v; ok = false; }
            else if (len < 8) { err = where + "route " + v + " is too wide (/0../7 refused — would capture tunnel endpoints)"; ok = false; }
            else {
                p.len = (int)len;
                uint32_t mask = len ? htonl(0xffffffffu << (32 - len)) : 0;
                if (p.net.s_addr & ~mask) { err = where + "route " + v + " has host bits set"; ok = false; }
                else c.routes.push_back(p);
            }
        }
        else if (k == "exclude-dev") c.exclude_dev.push_back(v);
        else if (k == "table") { if (v == "main") c.table = RT_TABLE_MAIN; else if (!parse_u(v, 1, 0xfffffffeu, c.table) || c.table == RT_TABLE_DEFAULT || c.table == RT_TABLE_LOCAL) { err = where + "bad table (253 default and 255 local are refused)"; ok = false; } }
        else if (k == "port")        { if (!parse_u(v, 1, 65535, c.port))        { err = where + "bad port";        ok = false; } }
        else if (k == "interval-ms") { if (!parse_u(v, 20, 10000, c.interval_ms)) { err = where + "bad interval-ms"; ok = false; } }
        else if (k == "down-ms")     { if (!parse_u(v, 60, 60000, c.down_ms))    { err = where + "bad down-ms";     ok = false; } }
        else if (k == "up-ms")       { if (!parse_u(v, 0, 600000, c.up_ms))      { err = where + "bad up-ms";       ok = false; } }
        else if (k == "loss-down-pct")  { if (!parse_u(v, 0, 100, c.loss_down_pct))       { err = where + "bad loss-down-pct (0..100, 0 = off)"; ok = false; } }
        else if (k == "loss-up-pct")    { if (!parse_u(v, 0, 99, c.loss_up_pct))          { err = where + "bad loss-up-pct";    ok = false; } }
        else if (k == "loss-window-ms") { if (!parse_u(v, 1000, 60000, c.loss_window_ms)) { err = where + "bad loss-window-ms (1000..60000)"; ok = false; } }
        else if (k == "loss-queue-ms")  { if (!parse_u(v, 0, 10000, c.loss_queue_ms))     { err = where + "bad loss-queue-ms";  ok = false; } }
        else if (k == "loss-hold-ms")   { if (!parse_u(v, 0, 600000, c.loss_hold_ms))     { err = where + "bad loss-hold-ms";   ok = false; } }
        else if (k == "adopt") { if (v == "yes") c.adopt = true; else if (v == "no") c.adopt = false; else { err = where + "adopt = yes|no"; ok = false; } }
        else { err = where + "unknown name '" + k + "'"; ok = false; }
    }
    fclose(f);
    if (!ok) return false;
    if (c.name.empty()) { std::string b = c.file; size_t s = b.rfind('/'); if (s != std::string::npos) b = b.substr(s + 1); size_t d = b.rfind('.'); if (d != std::string::npos) b = b.substr(0, d); c.name = b; }
    if (!safe_name(c.name)) { err = "instance name '" + c.name + "' must be letters, digits, . _ -"; return false; }
    if (c.status_dir.empty()) { const char *rd = getenv("RUNTIME_DIRECTORY"); c.status_dir = rd && *rd ? rd : "/run/wgdual/" + c.name; }
    if (c.paths.size() < 2) { err = "need at least two path lines"; return false; }
    if (c.paths.size() > MAX_PATHS) { err = "at most " + std::to_string(MAX_PATHS) + " paths"; return false; }
    if (c.routes.empty()) { err = "need at least one route line"; return false; }
    if (c.key_file.empty()) { err = "key-file is required"; return false; }
    if (c.down_ms < 3 * c.interval_ms) { err = "down-ms must be at least 3 x interval-ms"; return false; }
    if (c.loss_down_pct) {
        if (c.loss_up_pct >= c.loss_down_pct) { err = "loss-up-pct must be below loss-down-pct"; return false; }
        if (c.loss_window_ms < 10 * c.interval_ms) { err = "loss-window-ms must be at least 10 x interval-ms"; return false; }
        if ((c.loss_window_ms + loss_grace_ms(c)) / c.interval_ms + 2 >= SEQ_RING) { err = "loss-window-ms too long for this interval-ms"; return false; }
    }
    for (size_t i = 0; i < c.paths.size(); i++)
        for (size_t j = i + 1; j < c.paths.size(); j++)
            if (c.paths[i].dev == c.paths[j].dev || c.paths[i].name == c.paths[j].name) { err = "paths must use distinct names and devices"; return false; }
    for (size_t i = 0; i < c.lines.size(); i++) {
        Line &l = c.lines[i];
        if (!l.pref) l.pref = 1000 + 10 * (unsigned)i;
        if (l.table == c.table) { err = "line " + l.name + ": table equals the managed-route table"; return false; }
        for (size_t j = i + 1; j < c.lines.size(); j++) {
            const Line &m = c.lines[j];
            if (l.name == m.name || l.dev == m.dev || l.table == m.table || l.fwmark == m.fwmark || (m.pref && l.pref == m.pref))
                { err = "lines " + l.name + " and " + m.name + " share a name, dev, table, fwmark or pref"; return false; }
        }
    }
    for (Path &p : c.paths) {
        if (p.line.empty()) continue;
        for (size_t i = 0; i < c.lines.size(); i++) if (c.lines[i].name == p.line) p.line_idx = (int)i;
        if (p.line_idx < 0) { err = "path " + p.name + ": no line named " + p.line; return false; }
        for (const Path &q : c.paths) if (&q != &p && q.line == p.line) { err = "paths " + p.name + " and " + q.name + " use the same line"; return false; }
        p.egress = c.lines[p.line_idx].dev; p.fwmark = c.lines[p.line_idx].fwmark;
    }
    return load_key(c, err);
}

/* ── interfaces ─────────────────────────────────────────────────── */

static bool dev_is_wireguard(const std::string &dev)
{
    std::string p = "/sys/class/net/" + dev + "/uevent";
    FILE *f = fopen(p.c_str(), "r"); if (!f) return false;
    char l[256]; bool wg = false;
    while (fgets(l, sizeof l, f)) if (!strncmp(l, "DEVTYPE=wireguard", 17)) wg = true;
    fclose(f); return wg;
}
static bool dev_has_ip(const std::string &dev, struct in_addr a)
{
    struct ifaddrs *ifa, *i; bool found = false;
    if (getifaddrs(&ifa) != 0) return false;
    for (i = ifa; i; i = i->ifa_next)
        if (i->ifa_addr && i->ifa_addr->sa_family == AF_INET && dev == i->ifa_name &&
            ((struct sockaddr_in *)i->ifa_addr)->sin_addr.s_addr == a.s_addr) found = true;
    freeifaddrs(ifa); return found;
}
static bool in_prefix(struct in_addr a, const Prefix &p)
{
    uint32_t mask = p.len ? htonl(0xffffffffu << (32 - p.len)) : 0;
    return (a.s_addr & mask) == p.net.s_addr;
}

/* ── rtnetlink ──────────────────────────────────────────────────── */

struct NlReq { struct nlmsghdr nh; struct rtmsg rt; char buf[1024]; };

static void nl_add(struct nlmsghdr *n, int type, const void *data, int len)
{
    struct rtattr *a = (struct rtattr *)((char *)n + NLMSG_ALIGN(n->nlmsg_len));
    a->rta_type = type; a->rta_len = RTA_LENGTH(len);
    if (len) memcpy(RTA_DATA(a), data, len);
    n->nlmsg_len = NLMSG_ALIGN(n->nlmsg_len) + RTA_ALIGN(a->rta_len);
}
static int nl_open()
{
    int fd = socket(AF_NETLINK, SOCK_RAW | SOCK_CLOEXEC, NETLINK_ROUTE);
    if (fd < 0) return -1;
    struct sockaddr_nl sa{}; sa.nl_family = AF_NETLINK;
    if (bind(fd, (struct sockaddr *)&sa, sizeof sa) != 0) { close(fd); return -1; }
    struct timeval tv{2, 0}; setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    return fd;
}

/* `ip route get <dst> mark <mark>` → output interface index (0 = none). */
static unsigned route_get_oif(struct in_addr dst, uint32_t mark)
{
    int fd = nl_open(); if (fd < 0) return 0;
    NlReq r; memset(&r, 0, sizeof r);
    r.nh.nlmsg_len = NLMSG_LENGTH(sizeof(struct rtmsg)); r.nh.nlmsg_type = RTM_GETROUTE; r.nh.nlmsg_flags = NLM_F_REQUEST;
    r.rt.rtm_family = AF_INET; r.rt.rtm_dst_len = 32;
    nl_add(&r.nh, RTA_DST, &dst, 4);
    if (mark) nl_add(&r.nh, RTA_MARK, &mark, 4);
    uint8_t udp = IPPROTO_UDP; nl_add(&r.nh, RTA_IP_PROTO, &udp, 1);   /* match ip rules keyed on ipproto */
    unsigned oif = 0;
    if (send(fd, &r, r.nh.nlmsg_len, 0) >= 0) {
        char buf[8192]; int n = recv(fd, buf, sizeof buf, 0);
        struct nlmsghdr *h = (struct nlmsghdr *)buf;
        if (n > 0 && NLMSG_OK(h, (unsigned)n) && h->nlmsg_type == RTM_NEWROUTE) {
            struct rtmsg *rt = (struct rtmsg *)NLMSG_DATA(h);
            int len = RTM_PAYLOAD(h);
            for (struct rtattr *a = RTM_RTA(rt); RTA_OK(a, len); a = RTA_NEXT(a, len))
                if (a->rta_type == RTA_OIF) oif = *(unsigned *)RTA_DATA(a);
        }
    }
    close(fd); return oif;
}

/* status: 1 found, 0 absent, -1 lookup failed (never treat a failure as "absent"). */
struct ExistingRoute { int status = -1; bool foreign = false; unsigned proto = 0; std::vector<unsigned> oifs, wts; /* wts: ECMP weight per oif */ };

/* Every route for exactly <prefix> in <table>, any type (blackhole/unreachable count too). */
static ExistingRoute route_exact(const Prefix &p, unsigned table)
{
    ExistingRoute er;
    int fd = nl_open(); if (fd < 0) return er;
    int one = 1; setsockopt(fd, SOL_NETLINK, NETLINK_GET_STRICT_CHK, &one, sizeof one);  /* kernel-side table filter when supported */
    NlReq r; memset(&r, 0, sizeof r);
    r.nh.nlmsg_len = NLMSG_LENGTH(sizeof(struct rtmsg)); r.nh.nlmsg_type = RTM_GETROUTE;
    r.nh.nlmsg_flags = NLM_F_REQUEST | NLM_F_DUMP; r.rt.rtm_family = AF_INET;
    r.rt.rtm_table = table < 256 ? table : RT_TABLE_UNSPEC;
    nl_add(&r.nh, RTA_TABLE, &table, 4);
    if (send(fd, &r, r.nh.nlmsg_len, 0) < 0) { close(fd); return er; }
    std::vector<char> buf(65536); bool done = false, failed = false, found = false;
    while (!done && !failed) {
        int n = recv(fd, buf.data(), buf.size(), 0);
        if (n <= 0) { failed = true; break; }                    /* timeout / error before DONE */
        for (struct nlmsghdr *h = (struct nlmsghdr *)buf.data(); NLMSG_OK(h, (unsigned)n); h = NLMSG_NEXT(h, n)) {
            if (h->nlmsg_flags & NLM_F_DUMP_INTR) { failed = true; break; }
            if (h->nlmsg_type == NLMSG_DONE) { done = true; break; }
            if (h->nlmsg_type == NLMSG_ERROR) {
                if (((struct nlmsgerr *)NLMSG_DATA(h))->error) failed = true; else done = true;
                break;
            }
            if (h->nlmsg_type != RTM_NEWROUTE) continue;
            struct rtmsg *rt = (struct rtmsg *)NLMSG_DATA(h);
            if (rt->rtm_family != AF_INET || rt->rtm_dst_len != p.len) continue;
            unsigned tbl = rt->rtm_table; struct in_addr dst{}; std::vector<unsigned> oifs, wts;
            int len = RTM_PAYLOAD(h);
            for (struct rtattr *a = RTM_RTA(rt); RTA_OK(a, len); a = RTA_NEXT(a, len)) {
                if (a->rta_type == RTA_TABLE && RTA_PAYLOAD(a) >= 4) tbl = *(unsigned *)RTA_DATA(a);
                else if (a->rta_type == RTA_DST && RTA_PAYLOAD(a) >= 4) memcpy(&dst, RTA_DATA(a), 4);
                else if (a->rta_type == RTA_OIF && RTA_PAYLOAD(a) >= 4) { oifs.push_back(*(unsigned *)RTA_DATA(a)); wts.push_back(1); }
                else if (a->rta_type == RTA_MULTIPATH) {
                    struct rtnexthop *nh = (struct rtnexthop *)RTA_DATA(a); int rem = RTA_PAYLOAD(a);
                    while (rem >= (int)sizeof(*nh) && nh->rtnh_len >= sizeof(*nh) && (int)nh->rtnh_len <= rem) {
                        oifs.push_back(nh->rtnh_ifindex); wts.push_back(nh->rtnh_hops + 1u); rem -= RTNH_ALIGN(nh->rtnh_len); nh = RTNH_NEXT(nh);
                    }
                }
            }
            if (tbl != table || dst.s_addr != p.net.s_addr) continue;
            found = true;                                         /* several routes may share the prefix: merge */
            if (rt->rtm_protocol != RTPROT_WGDUAL || rt->rtm_type != RTN_UNICAST) { er.foreign = true; er.proto = rt->rtm_protocol; }
            else if (!er.foreign) er.proto = RTPROT_WGDUAL;
            er.oifs.insert(er.oifs.end(), oifs.begin(), oifs.end()); er.wts.insert(er.wts.end(), wts.begin(), wts.end());
        }
    }
    close(fd);
    er.status = failed ? -1 : found ? 1 : 0;
    return er;
}

static bool uses_excluded(const ExistingRoute &er, const Config &c)
{
    for (unsigned oif : er.oifs) {
        char nm[IFNAMSIZ] = ""; if (!if_indextoname(oif, nm)) continue;
        for (const std::string &x : c.exclude_dev) if (x == nm) return true;
    }
    return false;
}

/* Replace <prefix> in <table> with device nexthops (ECMP when >1). 0 = ok. */
static int route_replace(const Prefix &p, unsigned table, const std::vector<unsigned> &oifs, const std::vector<unsigned> &wts)
{
    int fd = nl_open(); if (fd < 0) return -1;
    struct { struct nlmsghdr nh; struct rtmsg rt; char buf[2048]; } r;
    memset(&r, 0, sizeof r);
    r.nh.nlmsg_len = NLMSG_LENGTH(sizeof(struct rtmsg)); r.nh.nlmsg_type = RTM_NEWROUTE;
    r.nh.nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK | NLM_F_CREATE | NLM_F_REPLACE;
    r.rt.rtm_family = AF_INET; r.rt.rtm_dst_len = p.len; r.rt.rtm_protocol = RTPROT_WGDUAL;
    r.rt.rtm_scope = RT_SCOPE_LINK; r.rt.rtm_type = RTN_UNICAST;
    r.rt.rtm_table = table < 256 ? table : RT_TABLE_UNSPEC;
    nl_add(&r.nh, RTA_DST, &p.net, 4);
    nl_add(&r.nh, RTA_TABLE, &table, 4);
    if (oifs.size() == 1) nl_add(&r.nh, RTA_OIF, &oifs[0], 4);
    else {
        char mp[512]; int off = 0;
        for (size_t i = 0; i < oifs.size(); i++) {
            struct rtnexthop *nh = (struct rtnexthop *)(mp + off);
            memset(nh, 0, sizeof *nh); nh->rtnh_len = sizeof *nh; nh->rtnh_ifindex = (int)oifs[i];
            nh->rtnh_hops = (unsigned char)((i < wts.size() && wts[i] >= 1 ? wts[i] : 1) - 1);   /* kernel weight = hops + 1 */
            off += RTNH_ALIGN(sizeof *nh);
        }
        nl_add(&r.nh, RTA_MULTIPATH, mp, off);
    }
    int rc = -1;
    if (send(fd, &r, r.nh.nlmsg_len, 0) >= 0) {
        char buf[4096]; int n = recv(fd, buf, sizeof buf, 0);
        struct nlmsghdr *h = (struct nlmsghdr *)buf;
        if (n > 0 && NLMSG_OK(h, (unsigned)n) && h->nlmsg_type == NLMSG_ERROR) {
            int e = ((struct nlmsgerr *)NLMSG_DATA(h))->error;
            if (e == 0) rc = 0; else errno = -e;
        }
    }
    close(fd); return rc;
}

/* ── line tables and rules ─────────────────────────────────────── */

struct TblRoute { unsigned type = 0, proto = 0, oif = 0, metric = 0; struct in_addr gw{}, src{}; bool has_gw = false; };

static void parse_route_attrs(struct nlmsghdr *h, unsigned &tbl, TblRoute &t, struct in_addr &dst)
{
    struct rtmsg *rt = (struct rtmsg *)NLMSG_DATA(h);
    tbl = rt->rtm_table; t.type = rt->rtm_type; t.proto = rt->rtm_protocol;
    int len = RTM_PAYLOAD(h);
    for (struct rtattr *a = RTM_RTA(rt); RTA_OK(a, len); a = RTA_NEXT(a, len)) {
        if (RTA_PAYLOAD(a) < 4) continue;
        if (a->rta_type == RTA_TABLE) tbl = *(unsigned *)RTA_DATA(a);
        else if (a->rta_type == RTA_DST) memcpy(&dst, RTA_DATA(a), 4);
        else if (a->rta_type == RTA_OIF) t.oif = *(unsigned *)RTA_DATA(a);
        else if (a->rta_type == RTA_GATEWAY) { memcpy(&t.gw, RTA_DATA(a), 4); t.has_gw = true; }
        else if (a->rta_type == RTA_PREFSRC) memcpy(&t.src, RTA_DATA(a), 4);
        else if (a->rta_type == RTA_PRIORITY) t.metric = *(unsigned *)RTA_DATA(a);
    }
}

/* Default routes (0.0.0.0/0) of one table. status -1 = lookup failed. */
static int table_defaults(unsigned table, std::vector<TblRoute> &out)
{
    out.clear();
    int fd = nl_open(); if (fd < 0) return -1;
    int one = 1; setsockopt(fd, SOL_NETLINK, NETLINK_GET_STRICT_CHK, &one, sizeof one);
    NlReq r; memset(&r, 0, sizeof r);
    r.nh.nlmsg_len = NLMSG_LENGTH(sizeof(struct rtmsg)); r.nh.nlmsg_type = RTM_GETROUTE;
    r.nh.nlmsg_flags = NLM_F_REQUEST | NLM_F_DUMP; r.rt.rtm_family = AF_INET;
    r.rt.rtm_table = table < 256 ? table : RT_TABLE_UNSPEC;
    nl_add(&r.nh, RTA_TABLE, &table, 4);
    if (send(fd, &r, r.nh.nlmsg_len, 0) < 0) { close(fd); return -1; }
    std::vector<char> buf(65536); bool done = false, failed = false;
    while (!done && !failed) {
        int n = recv(fd, buf.data(), buf.size(), 0);
        if (n <= 0) { failed = true; break; }
        for (struct nlmsghdr *h = (struct nlmsghdr *)buf.data(); NLMSG_OK(h, (unsigned)n); h = NLMSG_NEXT(h, n)) {
            if (h->nlmsg_flags & NLM_F_DUMP_INTR) { failed = true; break; }
            if (h->nlmsg_type == NLMSG_DONE) { done = true; break; }
            if (h->nlmsg_type == NLMSG_ERROR) { if (((struct nlmsgerr *)NLMSG_DATA(h))->error) failed = true; else done = true; break; }
            if (h->nlmsg_type != RTM_NEWROUTE) continue;
            struct rtmsg *rt = (struct rtmsg *)NLMSG_DATA(h);
            if (rt->rtm_family != AF_INET || rt->rtm_dst_len != 0) continue;
            unsigned tbl; TblRoute t; struct in_addr d{}; parse_route_attrs(h, tbl, t, d);
            if (tbl == table) out.push_back(t);
        }
    }
    close(fd); return failed ? -1 : 0;
}

/* Lowest-metric default gateway out of oif in the main table (the line's own DHCP/static route). */
static bool main_default_gw(unsigned oif, struct in_addr &gw)
{
    std::vector<TblRoute> v; if (table_defaults(RT_TABLE_MAIN, v) < 0) return false;
    bool found = false; unsigned best = 0;
    for (const TblRoute &t : v)
        if (t.type == RTN_UNICAST && t.oif == oif && t.has_gw && (!found || t.metric < best)) { gw = t.gw; best = t.metric; found = true; }
    return found;
}

static bool dev_first_ip(const std::string &dev, struct in_addr &a)
{
    struct ifaddrs *ifa, *i; bool found = false;
    if (getifaddrs(&ifa) != 0) return false;
    for (i = ifa; i && !found; i = i->ifa_next)
        if (i->ifa_addr && i->ifa_addr->sa_family == AF_INET && dev == i->ifa_name) { a = ((struct sockaddr_in *)i->ifa_addr)->sin_addr; found = true; }
    freeifaddrs(ifa); return found;
}

/* administratively up and carrier present (a down/unplugged line is not usable even if the device exists) */
static bool dev_is_up(const std::string &dev)
{
    unsigned flags = 0; int carrier = 0;
    FILE *f = fopen(("/sys/class/net/" + dev + "/flags").c_str(), "r");
    if (f) { if (fscanf(f, "%x", &flags) != 1) flags = 0; fclose(f); }
    f = fopen(("/sys/class/net/" + dev + "/carrier").c_str(), "r");
    if (f) { if (fscanf(f, "%d", &carrier) != 1) carrier = 0; fclose(f); }
    return (flags & IFF_UP) && carrier == 1;
}

/* ppp when configured, or the device's ARP type is PPP (512), or (absent and) named ppp*. */
static bool line_is_ppp(const Line &l)
{
    if (l.kind != "auto") return l.kind == "ppp";
    std::string p = "/sys/class/net/" + l.dev + "/type";
    FILE *f = fopen(p.c_str(), "r");
    if (f) { int t = 0; if (fscanf(f, "%d", &t) != 1) t = 0; fclose(f); return t == 512; }
    return l.dev.compare(0, 3, "ppp") == 0;
}

/* Add or replace (or delete) one default route in a line table. */
static int line_route(bool del, unsigned table, unsigned type, unsigned metric, unsigned oif, const struct in_addr *gw, const struct in_addr *src)
{
    int fd = nl_open(); if (fd < 0) return -1;
    NlReq r; memset(&r, 0, sizeof r);
    r.nh.nlmsg_len = NLMSG_LENGTH(sizeof(struct rtmsg)); r.nh.nlmsg_type = del ? RTM_DELROUTE : RTM_NEWROUTE;
    r.nh.nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK | (del ? 0 : NLM_F_CREATE | NLM_F_REPLACE);
    r.rt.rtm_family = AF_INET; r.rt.rtm_dst_len = 0; r.rt.rtm_protocol = RTPROT_WGDUAL; r.rt.rtm_type = type;
    r.rt.rtm_scope = type == RTN_UNICAST && !gw ? RT_SCOPE_LINK : RT_SCOPE_UNIVERSE;
    r.rt.rtm_table = table < 256 ? table : RT_TABLE_UNSPEC;
    nl_add(&r.nh, RTA_TABLE, &table, 4);
    nl_add(&r.nh, RTA_PRIORITY, &metric, 4);
    if (oif) nl_add(&r.nh, RTA_OIF, &oif, 4);
    if (gw)  nl_add(&r.nh, RTA_GATEWAY, gw, 4);
    if (src) nl_add(&r.nh, RTA_PREFSRC, src, 4);
    int rc = -1;
    if (send(fd, &r, r.nh.nlmsg_len, 0) >= 0) {
        char buf[4096]; int n = recv(fd, buf, sizeof buf, 0);
        struct nlmsghdr *h = (struct nlmsghdr *)buf;
        if (n > 0 && NLMSG_OK(h, (unsigned)n) && h->nlmsg_type == NLMSG_ERROR) { int e = ((struct nlmsgerr *)NLMSG_DATA(h))->error; if (!e) rc = 0; else errno = -e; }
    }
    close(fd); return rc;
}

struct RuleInfo { unsigned pref = 0, table = 0, proto = 0; uint32_t fwmark = 0, mask = 0; bool has_mark = false; unsigned action = 0; };

static int rule_list(std::vector<RuleInfo> &out)
{
    out.clear();
    int fd = nl_open(); if (fd < 0) return -1;
    struct { struct nlmsghdr nh; struct fib_rule_hdr fr; } r; memset(&r, 0, sizeof r);
    r.nh.nlmsg_len = NLMSG_LENGTH(sizeof(struct fib_rule_hdr)); r.nh.nlmsg_type = RTM_GETRULE;
    r.nh.nlmsg_flags = NLM_F_REQUEST | NLM_F_DUMP; r.fr.family = AF_INET;
    if (send(fd, &r, r.nh.nlmsg_len, 0) < 0) { close(fd); return -1; }
    std::vector<char> buf(65536); bool done = false, failed = false;
    while (!done && !failed) {
        int n = recv(fd, buf.data(), buf.size(), 0);
        if (n <= 0) { failed = true; break; }
        for (struct nlmsghdr *h = (struct nlmsghdr *)buf.data(); NLMSG_OK(h, (unsigned)n); h = NLMSG_NEXT(h, n)) {
            if (h->nlmsg_flags & NLM_F_DUMP_INTR) { failed = true; break; }
            if (h->nlmsg_type == NLMSG_DONE) { done = true; break; }
            if (h->nlmsg_type == NLMSG_ERROR) { if (((struct nlmsgerr *)NLMSG_DATA(h))->error) failed = true; else done = true; break; }
            if (h->nlmsg_type != RTM_NEWRULE) continue;
            struct fib_rule_hdr *fr = (struct fib_rule_hdr *)NLMSG_DATA(h);
            RuleInfo ri; ri.table = fr->table; ri.action = fr->action;
            int len = h->nlmsg_len - NLMSG_LENGTH(sizeof(*fr));
            for (struct rtattr *a = (struct rtattr *)((char *)fr + NLMSG_ALIGN(sizeof(*fr))); RTA_OK(a, len); a = RTA_NEXT(a, len)) {
                if (a->rta_type == FRA_PRIORITY && RTA_PAYLOAD(a) >= 4) ri.pref = *(unsigned *)RTA_DATA(a);
                else if (a->rta_type == FRA_TABLE && RTA_PAYLOAD(a) >= 4) ri.table = *(unsigned *)RTA_DATA(a);
                else if (a->rta_type == FRA_FWMARK && RTA_PAYLOAD(a) >= 4) { ri.fwmark = *(uint32_t *)RTA_DATA(a); ri.has_mark = true; }
                else if (a->rta_type == FRA_FWMASK && RTA_PAYLOAD(a) >= 4) ri.mask = *(uint32_t *)RTA_DATA(a);
                else if (a->rta_type == FRA_PROTOCOL && RTA_PAYLOAD(a) >= 1) ri.proto = *(uint8_t *)RTA_DATA(a);
            }
            out.push_back(ri);
        }
    }
    close(fd); return failed ? -1 : 0;
}

static int rule_add(const Line &l)
{
    int fd = nl_open(); if (fd < 0) return -1;
    struct { struct nlmsghdr nh; struct fib_rule_hdr fr; char buf[256]; } r; memset(&r, 0, sizeof r);
    r.nh.nlmsg_len = NLMSG_LENGTH(sizeof(struct fib_rule_hdr)); r.nh.nlmsg_type = RTM_NEWRULE;
    r.nh.nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK | NLM_F_CREATE | NLM_F_EXCL;
    r.fr.family = AF_INET; r.fr.action = FR_ACT_TO_TBL; r.fr.table = l.table < 256 ? l.table : RT_TABLE_UNSPEC;
    uint32_t mask = 0xffffffffu; uint8_t proto = RTPROT_WGDUAL;
    nl_add(&r.nh, FRA_PRIORITY, &l.pref, 4);
    nl_add(&r.nh, FRA_FWMARK, &l.fwmark, 4);
    nl_add(&r.nh, FRA_FWMASK, &mask, 4);
    nl_add(&r.nh, FRA_TABLE, &l.table, 4);
    nl_add(&r.nh, FRA_PROTOCOL, &proto, 1);
    int rc = -1;
    if (send(fd, &r, r.nh.nlmsg_len, 0) >= 0) {
        char buf[4096]; int n = recv(fd, buf, sizeof buf, 0);
        struct nlmsghdr *h = (struct nlmsghdr *)buf;
        if (n > 0 && NLMSG_OK(h, (unsigned)n) && h->nlmsg_type == NLMSG_ERROR) { int e = ((struct nlmsgerr *)NLMSG_DATA(h))->error; if (!e) rc = 0; else errno = -e; }
    }
    close(fd); return rc;
}

#define LINE_METRIC_UP    100u
#define LINE_METRIC_HOLE  4294967295u

/* Inspect (and unless check_only, fix) one line's rule and table.
 * Returns 0 ok, 1 line down (no usable default; blackhole holds), -1 conflict/error (left alone). */
static int reconcile_line(Line &l, bool check_only, bool dry, std::string &msg)
{
    msg.clear();
    std::vector<RuleInfo> rules;
    if (rule_list(rules) < 0) { msg = "rule lookup failed"; return -1; }
    bool have_rule = false;
    for (const RuleInfo &ri : rules) {
        if (ri.has_mark && ri.fwmark == l.fwmark && ri.mask == 0xffffffffu && ri.table == l.table && ri.action == FR_ACT_TO_TBL) { have_rule = true; continue; }
        if (ri.has_mark && ri.fwmark == l.fwmark) { msg = "another rule already matches fwmark " + std::to_string(l.fwmark) + " (pref " + std::to_string(ri.pref) + ", table " + std::to_string(ri.table) + ")"; return -1; }
        if (ri.pref == l.pref) { msg = "rule priority " + std::to_string(l.pref) + " is already used by another rule — set pref"; return -1; }
    }
    std::vector<TblRoute> tr;
    if (table_defaults(l.table, tr) < 0) { msg = "table lookup failed"; return -1; }
    bool have_hole = false; const TblRoute *up = NULL;
    for (const TblRoute &t : tr) {
        if (t.proto != RTPROT_WGDUAL) { msg = "table " + std::to_string(l.table) + " already has a default route that is not wgdual's (proto " + std::to_string(t.proto) + ")"; return -1; }
        if (t.type == RTN_BLACKHOLE && t.metric == LINE_METRIC_HOLE) have_hole = true;
        else if (t.type == RTN_UNICAST && t.metric == LINE_METRIC_UP) up = &t;
    }
    /* what the line should look like now */
    bool ppp = line_is_ppp(l);
    unsigned oif = if_nametoindex(l.dev.c_str());
    struct in_addr gw{}, src{}; bool has_gw = false, has_src = false, usable = false;
    bool link_up = oif && dev_is_up(l.dev);
    if (link_up) {
        has_src = l.has_src ? (src = l.src, true) : dev_first_ip(l.dev, src);
        if (ppp) usable = has_src;                                   /* PPP: up once it has an address */
        else { has_gw = l.has_gw ? (gw = l.gw, true) : main_default_gw(oif, gw); usable = has_gw && has_src; }
    }
    bool want_up = usable;
    bool up_ok = up && want_up && up->oif == oif && up->has_gw == has_gw && (!has_gw || up->gw.s_addr == gw.s_addr) && up->src.s_addr == src.s_addr;
    std::string desc = l.dev + (ppp ? " (ppp)" : "") + (has_gw ? " via " + ip4s(gw) : "") + (has_src ? " src " + ip4s(src) : "");
    if (check_only || dry) {
        msg = std::string(have_rule ? "rule present" : "rule will be added") + ", " + (have_hole ? "blackhole present" : "blackhole will be added") + ", " +
              (want_up ? (up_ok ? "default " + desc + " present" : "default will be set to " + desc)
                       : (!oif ? l.dev + " is absent (line down) — tunnel starts dead" : !link_up ? l.dev + " is down / no carrier — tunnel starts dead"
                          : ppp ? l.dev + " has no address yet" : "no gateway known for " + l.dev + " — add gw or a default route"));
        return want_up ? 0 : 1;
    }
    std::vector<std::string> did;
    if (!have_rule) { if (rule_add(l) != 0) { msg = std::string("rule add failed: ") + strerror(errno); return -1; } did.push_back("rule fwmark " + std::to_string(l.fwmark) + " -> table " + std::to_string(l.table)); }
    if (!have_hole) { if (line_route(false, l.table, RTN_BLACKHOLE, LINE_METRIC_HOLE, 0, NULL, NULL) != 0) { msg = std::string("blackhole failed: ") + strerror(errno); return -1; } did.push_back("blackhole"); }
    if (want_up && !up_ok) {
        if (line_route(false, l.table, RTN_UNICAST, LINE_METRIC_UP, oif, has_gw ? &gw : NULL, has_src ? &src : NULL) != 0) { msg = std::string("default route failed: ") + strerror(errno); return -1; }
        did.push_back("default " + desc);
    } else if (!want_up && up) {
        line_route(true, l.table, RTN_UNICAST, LINE_METRIC_UP, 0, NULL, NULL);
        did.push_back("default removed (line down)");
    }
    for (size_t i = 0; i < did.size(); i++) msg += (i ? ", " : "") + did[i];
    return want_up ? 0 : 1;
}

/* Does WireGuard device <dev> carry fwmark <m>? (`wg show <dev> fwmark`; "off" = 0). -1 = unknown. */
static long wg_fwmark(const std::string &dev)
{
    std::string cmd = "wg show '" + dev + "' fwmark 2>/dev/null";
    FILE *pp = popen(cmd.c_str(), "r"); if (!pp) return -1;
    char l[64] = ""; long v = -1;
    if (fgets(l, sizeof l, pp)) { std::string t = trim(l); v = t == "off" ? 0 : strtol(t.c_str(), NULL, 0); }
    pclose(pp); return v;
}

/* ── probes ─────────────────────────────────────────────────────── */
/* [0]magic u32 [4]type u8 (1 req, 2 resp) [5]path idx u8 [6]rsv u16 [8]seq u64 [16]t_send u64
 * [24]sender id u64 [32]mac u64 = siphash24(key, bytes 0..31). Big-endian ints. */

static uint64_t g_sender_id;

static void put64(uint8_t *p, uint64_t v) { for (int i = 7; i >= 0; i--) { p[i] = (uint8_t)v; v >>= 8; } }
static uint64_t get64(const uint8_t *p) { uint64_t v = 0; for (int i = 0; i < 8; i++) v = (v << 8) | p[i]; return v; }

static void build_probe(const Config &c, uint8_t *b, uint8_t type, uint8_t idx, uint64_t seq, uint64_t t, uint64_t sid)
{
    memset(b, 0, PROBE_LEN);
    uint32_t m = htonl(PROBE_MAGIC); memcpy(b, &m, 4);
    b[4] = type; b[5] = idx;
    put64(b + 8, seq); put64(b + 16, t); put64(b + 24, sid);
    put64(b + 32, siphash24(b, 32, c.key));
}
static bool check_probe(const Config &c, const uint8_t *b, int n)
{
    if (n != PROBE_LEN) return false;
    uint32_t m; memcpy(&m, b, 4); if (ntohl(m) != PROBE_MAGIC) return false;
    uint64_t want = siphash24(b, 32, c.key), got = get64(b + 32);
    return (want ^ got) == 0;
}

static int open_probe_socket(const Config &c, const Path &p, bool dry, std::string &err)
{
    int fd = socket(AF_INET, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) { err = strerror(errno); return -1; }
    if (setsockopt(fd, SOL_SOCKET, SO_BINDTODEVICE, p.dev.c_str(), p.dev.size()) != 0) {
        if (!dry) { err = std::string("SO_BINDTODEVICE ") + p.dev + ": " + strerror(errno); close(fd); return -1; }
        LOGW("path %s: SO_BINDTODEVICE %s failed (%s) — dry-run continues without it", p.name.c_str(), p.dev.c_str(), strerror(errno));
    }
    struct sockaddr_in sa{}; sa.sin_family = AF_INET; sa.sin_addr = p.local; sa.sin_port = htons(c.port);
    if (bind(fd, (struct sockaddr *)&sa, sizeof sa) != 0) {
        err = "bind " + ip4s(p.local) + ":" + std::to_string(c.port) + ": " + strerror(errno); close(fd); return -1;
    }
    return fd;
}

/* ── checks shared by --check and startup ───────────────────────── */

static int run_checks(Config &c, bool verbose)
{
    int errs = 0, warns = 0;
    auto ok   = [&](const std::string &m) { if (verbose) printf("  [OK]   %s\n", m.c_str()); };
    auto warn = [&](const std::string &m) { warns++; if (verbose) printf("  [WARN] %s\n", m.c_str()); else LOGW("%s", m.c_str()); };
    auto bad  = [&](const std::string &m) { errs++;  if (verbose) printf("  [ERR]  %s\n", m.c_str()); else LOGE("%s", m.c_str()); };

    std::vector<bool> line_ready(c.lines.size(), false);   /* our rule already in place → egress can be verified now */
    for (size_t i = 0; i < c.lines.size(); i++) {
        Line &l = c.lines[i]; std::string m;
        int rc = reconcile_line(l, true, false, m);
        std::string head = "line " + l.name + " (" + l.dev + ", table " + std::to_string(l.table) + ", fwmark " + std::to_string(l.fwmark) + ", pref " + std::to_string(l.pref) + "): ";
        if (rc < 0) bad(head + m); else if (rc > 0) warn(head + m); else ok(head + m);
        line_ready[i] = rc >= 0 && m.compare(0, 12, "rule present") == 0;
    }

    for (Path &p : c.paths) {
        p.ifindex = if_nametoindex(p.dev.c_str());
        if (!p.ifindex) { bad("path " + p.name + ": no interface " + p.dev); continue; }
        if (!dev_is_wireguard(p.dev)) bad("path " + p.name + ": " + p.dev + " is not a WireGuard interface");
        else ok("path " + p.name + ": " + p.dev + " is WireGuard");
        if (!dev_has_ip(p.dev, p.local)) bad("path " + p.name + ": " + ip4s(p.local) + " is not on " + p.dev);
        if (p.fwmark) {                                   /* the tunnel's own UDP must carry the line's mark */
            long m = wg_fwmark(p.dev);
            if (m < 0) warn("path " + p.name + ": cannot read the fwmark of " + p.dev + " (wg show) — make sure FwMark = " + std::to_string(p.fwmark));
            else if ((uint32_t)m != p.fwmark) bad("path " + p.name + ": " + p.dev + " has fwmark " + std::to_string(m) + ", needs " + std::to_string(p.fwmark) + " (WG FwMark) — its UDP would not use its line");
            else ok("path " + p.name + ": " + p.dev + " fwmark " + std::to_string(p.fwmark));
        }
        for (const std::string &x : c.exclude_dev)
            if (x == p.dev) bad("path " + p.name + ": " + p.dev + " is in exclude-dev");
        for (const Prefix &r : c.routes) if (in_prefix(p.peer, r))
            warn("path " + p.name + ": probe peer " + ip4s(p.peer) + " is inside a managed route — keep a more specific route to it on " + p.dev);
        if (p.has_endpoint) {
            for (const Prefix &r : c.routes) if (in_prefix(p.endpoint, r))
                bad("path " + p.name + ": endpoint " + ip4s(p.endpoint) + " is inside managed route " + ip4s(r.net) + "/" + std::to_string(r.len) + " — routing loop");
            unsigned oif = route_get_oif(p.endpoint, p.fwmark);
            char nm[IFNAMSIZ] = "?"; if (oif) if_indextoname(oif, nm);
            for (const Path &q : c.paths) if (oif && oif == if_nametoindex(q.dev.c_str()))
                bad("path " + p.name + ": endpoint " + ip4s(p.endpoint) + " routes into tunnel " + q.dev + " — routing loop");
            bool via_line = p.line_idx >= 0;
            if (via_line && !line_ready[p.line_idx]) {
                p.egress_ifindex = if_nametoindex(p.egress.c_str());
                ok("path " + p.name + ": egress " + p.egress + " is checked after wgdual installs line " + p.line + "'s rule");
            } else if (!p.egress.empty()) {
                p.egress_ifindex = if_nametoindex(p.egress.c_str());
                if (!p.egress_ifindex && via_line) warn("path " + p.name + ": line " + p.line + " (" + p.egress + ") is down — cannot verify egress now");
                else if (!p.egress_ifindex) bad("path " + p.name + ": no egress interface " + p.egress);
                else if (oif != p.egress_ifindex)
                    bad("path " + p.name + ": endpoint " + ip4s(p.endpoint) + (p.fwmark ? " with fwmark " + std::to_string(p.fwmark) : "") +
                        " leaves via " + nm + ", not " + p.egress + " — both tunnels may share one line (no redundancy)");
                else ok("path " + p.name + ": endpoint " + ip4s(p.endpoint) + " leaves via " + p.egress);
            }
        } else {
            /* no endpoint in config (typical on the HQ side, peers roam): ask WireGuard for the live peer endpoints */
            std::string cmd = "wg show '" + p.dev + "' endpoints 2>/dev/null";
            FILE *pp = popen(cmd.c_str(), "r"); int seen = 0;
            if (pp) {
                char l[512];
                while (fgets(l, sizeof l, pp)) {
                    std::vector<std::string> w = words(trim(l)); if (w.size() < 2) continue;
                    std::string ep = w[1]; size_t colon = ep.rfind(':'); if (colon != std::string::npos) ep = ep.substr(0, colon);
                    struct in_addr a; if (!parse_ip(ep, a)) continue; seen++;
                    for (const Prefix &r : c.routes) if (in_prefix(a, r))
                        bad("path " + p.name + ": live peer endpoint " + ep + " is inside managed route " + ip4s(r.net) + "/" + std::to_string(r.len) + " — routing loop");
                    unsigned oif = route_get_oif(a, 0);
                    for (const Path &q : c.paths) if (oif && oif == if_nametoindex(q.dev.c_str()))
                        bad("path " + p.name + ": live peer endpoint " + ep + " routes into tunnel " + q.dev + " — routing loop");
                }
                pclose(pp);
            }
            if (seen) ok("path " + p.name + ": " + std::to_string(seen) + " live peer endpoint(s) checked for loops");
            else warn("path " + p.name + ": no endpoint configured and none readable from `wg show` — loop check skipped");
        }
    }
    for (size_t i = 0; i < c.paths.size(); i++)
        for (size_t j = i + 1; j < c.paths.size(); j++)
            if (c.paths[i].egress_ifindex && c.paths[i].egress_ifindex == c.paths[j].egress_ifindex)
                bad("paths " + c.paths[i].name + " and " + c.paths[j].name + " use the same egress " + c.paths[i].egress);

    for (const Prefix &r : c.routes) {
        std::string rs = ip4s(r.net) + "/" + std::to_string(r.len);
        ExistingRoute er = route_exact(r, c.table);
        if (er.status < 0) bad("route " + rs + ": route lookup failed — cannot tell who owns it");
        else if (uses_excluded(er, c)) bad("route " + rs + " currently uses an excluded device — refusing to touch it");
        else if (er.status == 0) ok("route " + rs + " absent — wgdual will create it");
        else if (!er.foreign) ok("route " + rs + " already owned by wgdual");
        else if (c.adopt) warn("route " + rs + " exists (proto " + std::to_string(er.proto) + ") — adopt = yes, wgdual will replace it");
        else bad("route " + rs + " exists and is not wgdual's (proto " + std::to_string(er.proto) + ") — set adopt = yes to take it over");
    }
    if (verbose) printf("\nresult: %d error(s), %d warning(s)\n", errs, warns);
    return errs;
}

/* ── runtime ────────────────────────────────────────────────────── */

/* A probe counts as lost only when its reply has not come back this long after sending:
   under load replies arrive late (testbed: up to ~760 ms), they are not lost. */
static unsigned loss_grace_ms(const Config &c) { return std::max(1000u, std::max(c.down_ms, 3 * c.interval_ms)); }

static volatile sig_atomic_t g_stop = 0;
static void on_sig(int) { g_stop = 1; }

static std::vector<unsigned> g_applied;   /* nexthop set the kernel holds for every route, after a fully successful apply */
static bool g_pending = true;             /* an apply is owed (transition, failure, foreign change) */

/* Returns true when every managed route ended up as wanted (or was already). */
static bool apply_routes(Config &c, bool dry)
{
    std::vector<unsigned> want, wantw; std::string names;
    auto nm = [](const Path &p) { return p.weight > 1 ? p.name + "*" + std::to_string(p.weight) : p.name; };
    for (const Path &p : c.paths) if (p.alive && !p.lossy && p.ifindex) { want.push_back(p.ifindex); wantw.push_back(p.weight); names += (names.empty() ? "" : ",") + nm(p); }
    if (want.empty()) {               /* every alive path lossy: loss demotion must never leave fewer paths than liveness would */
        for (const Path &p : c.paths) if (p.alive && p.ifindex) { want.push_back(p.ifindex); wantw.push_back(p.weight); names += (names.empty() ? "" : ",") + nm(p); }
        if (!want.empty()) LOGW("every alive path is lossy — keeping them all");
    }
    if (want.empty()) {               /* fail open: never blackhole on our own judgement */
        for (const Path &p : c.paths) if (p.ifindex) { want.push_back(p.ifindex); wantw.push_back(p.weight); names += (names.empty() ? "" : ",") + nm(p); }
        if (want.empty()) { LOGE("no tunnel interface exists — leaving routes alone"); return false; }
        LOGW("all paths look dead — keeping every existing tunnel in the routes");
    }
    /* compare (oif, weight) pairs; a single nexthop has no weight */
    auto pairs = [](const std::vector<unsigned> &o, const std::vector<unsigned> &w) {
        std::vector<std::pair<unsigned, unsigned>> v;
        for (size_t i = 0; i < o.size(); i++) v.push_back({o[i], o.size() == 1 ? 1u : (i < w.size() ? w[i] : 1u)});
        std::sort(v.begin(), v.end()); return v; };
    auto w2 = pairs(want, wantw);
    bool all_ok = true;
    for (const Prefix &r : c.routes) {
        std::string rs = ip4s(r.net) + "/" + std::to_string(r.len);
        ExistingRoute er = route_exact(r, c.table);
        if (er.status < 0) { LOGE("route %s: lookup failed — not touching it this round", rs.c_str()); all_ok = false; continue; }
        if (er.status == 1 && uses_excluded(er, c)) { LOGE("route %s now uses an excluded device — not touching it", rs.c_str()); all_ok = false; continue; }
        if (er.status == 1 && er.foreign && !c.adopt) { LOGE("route %s belongs to someone else (proto %u) — not touching it", rs.c_str(), er.proto); all_ok = false; continue; }
        auto have = pairs(er.oifs, er.wts);
        if (er.status == 1 && !er.foreign && have == w2) continue;              /* already exactly ours: silent */
        if (dry) { LOGI("[dry-run] route %s -> %s", rs.c_str(), names.c_str()); continue; }
        if (route_replace(r, c.table, want, wantw) != 0) { LOGE("route %s -> %s failed: %s (retrying)", rs.c_str(), names.c_str(), strerror(errno)); all_ok = false; }
        else LOGI("route %s -> %s%s", rs.c_str(), names.c_str(), want == g_applied ? " (re-asserted: kernel route had changed)" : "");
    }
    if (all_ok) g_applied = want;
    return all_ok;
}

/* Interface gone or recreated (wg-quick down/up): new ifindex, reopen the probe socket, path counts as down until replies return. */
static bool refresh_ifindex(Config &c, Path &p, bool dry, uint64_t now)
{
    unsigned idx = if_nametoindex(p.dev.c_str());
    if (idx == p.ifindex && (p.fd >= 0 || !idx)) return false;
    if (idx != p.ifindex) LOGW("path %s: %s ifindex %u -> %u%s", p.name.c_str(), p.dev.c_str(), p.ifindex, idx, idx ? "" : " (interface gone)");
    if (p.fd >= 0) { close(p.fd); p.fd = -1; }
    p.ifindex = idx;
    if (idx) { std::string e; p.fd = open_probe_socket(c, p, dry, e); if (p.fd < 0) LOGE("path %s: %s (retrying)", p.name.c_str(), e.c_str()); }
    if (p.alive) { p.alive = false; p.downs++; p.recent_downs++; p.last_down = now; LOGW("path %s (%s) DOWN — interface changed", p.name.c_str(), p.dev.c_str()); }
    p.last_resp = 0; p.streak_start = 0;
    return true;
}

/* rtnetlink route events: a delete of a managed prefix, or someone else writing it, makes us re-check at once.
   Address events too (0.3.2): a PPPoE line gets its address after the link event and pppd may add no default
   route, so without them a reconnected line waited for the 30 s re-check. */
static int open_route_monitor()
{
    int fd = socket(AF_NETLINK, SOCK_RAW | SOCK_NONBLOCK | SOCK_CLOEXEC, NETLINK_ROUTE);
    if (fd < 0) return -1;
    struct sockaddr_nl sa{}; sa.nl_family = AF_NETLINK; sa.nl_groups = RTMGRP_IPV4_ROUTE | RTMGRP_LINK | RTMGRP_IPV4_IFADDR;
    if (bind(fd, (struct sockaddr *)&sa, sizeof sa) != 0) { close(fd); return -1; }
    return fd;
}
static void drain_route_monitor(const Config &c, int fd)
{
    std::vector<char> buf(65536);
    for (;;) {
        int n = recv(fd, buf.data(), buf.size(), 0);
        if (n < 0) { if (errno == ENOBUFS) g_pending = true; break; }   /* overflow: we may have missed something */
        for (struct nlmsghdr *h = (struct nlmsghdr *)buf.data(); NLMSG_OK(h, (unsigned)n); h = NLMSG_NEXT(h, n)) {
            if (h->nlmsg_type == RTM_NEWLINK || h->nlmsg_type == RTM_DELLINK) { g_pending = true; continue; }
            if (h->nlmsg_type == RTM_NEWADDR || h->nlmsg_type == RTM_DELADDR) { g_pending = true; continue; }
            if (h->nlmsg_type != RTM_NEWROUTE && h->nlmsg_type != RTM_DELROUTE) continue;
            struct rtmsg *rt = (struct rtmsg *)NLMSG_DATA(h);
            if (rt->rtm_family != AF_INET) continue;
            if (h->nlmsg_type == RTM_NEWROUTE && rt->rtm_protocol == RTPROT_WGDUAL) continue;   /* our own write */
            struct in_addr dst{}; int len = RTM_PAYLOAD(h);
            for (struct rtattr *a = RTM_RTA(rt); RTA_OK(a, len); a = RTA_NEXT(a, len))
                if (a->rta_type == RTA_DST && RTA_PAYLOAD(a) >= 4) memcpy(&dst, RTA_DATA(a), 4);
            for (const Prefix &r : c.routes) if (rt->rtm_dst_len == r.len && dst.s_addr == r.net.s_addr) g_pending = true;
            if (rt->rtm_dst_len == 0) g_pending = true;              /* a default route changed: line tables may need it */
        }
    }
}

static void write_status(const Config &c, uint64_t now)
{
    std::string fn = c.status_dir + "/" + c.name + ".status", tmp = fn + ".tmp";
    FILE *f = fopen(tmp.c_str(), "w"); if (!f) return;
    fprintf(f, "{\"name\":\"%s\",\"version\":\"%s\",\"paths\":[", c.name.c_str(), WGDUAL_VERSION);
    for (size_t i = 0; i < c.paths.size(); i++) {
        const Path &p = c.paths[i];
        fprintf(f, "%s{\"name\":\"%s\",\"dev\":\"%s\",\"alive\":%s,\"rtt_ms\":%.1f,\"last_ok_ms_ago\":%llu,\"tx\":%llu,\"rx\":%llu,\"bad\":%llu,\"downs\":%u,\"ups\":%u,\"loss_pct\":%s,\"lossy\":%s,\"demotes\":%u}",
                i ? "," : "", p.name.c_str(), p.dev.c_str(), p.alive ? "true" : "false", p.rtt_us / 1000.0,
                (unsigned long long)(p.last_ok && now > p.last_ok ? now - p.last_ok : 0), (unsigned long long)p.tx, (unsigned long long)p.rx,
                (unsigned long long)p.bad, p.downs, p.ups,
                p.loss_permille < 0 ? "null" : (std::to_string(p.loss_permille / 10) + "." + std::to_string(p.loss_permille % 10)).c_str(),
                p.lossy ? "true" : "false", p.demotes);
    }
    fprintf(f, "]}\n"); fclose(f); rename(tmp.c_str(), fn.c_str());
}

static void handle_rx(Config &c, Path &p, uint8_t idx, uint64_t now)
{
    for (int k = 0; k < 64; k++) {
        uint8_t b[PROBE_LEN + 8]; struct sockaddr_in from{}; socklen_t fl = sizeof from;
        int n = recvfrom(p.fd, b, sizeof b, 0, (struct sockaddr *)&from, &fl);
        if (n < 0) break;
        if (!check_probe(c, b, n) || from.sin_addr.s_addr != p.peer.s_addr) { p.bad++; continue; }
        uint8_t type = b[4]; uint64_t seq = get64(b + 8), t = get64(b + 16), sid = get64(b + 24);
        if (type == 1) {                                     /* peer's request: answer, rate-limited */
            if (now - p.reply_window >= 1000) { p.reply_window = now; p.replies_in_window = 0; }
            if (++p.replies_in_window > 4 * (1000 / c.interval_ms) + 10) continue;
            uint8_t r[PROBE_LEN]; build_probe(c, r, 2, b[5], seq, t, sid);
            sendto(p.fd, r, PROBE_LEN, 0, (struct sockaddr *)&from, sizeof from);
        } else if (type == 2) {                              /* reply to our request */
            if (sid != g_sender_id || b[5] != idx) { p.bad++; continue; }
            if (!seq || seq > p.seq_sent || p.seq_sent - seq >= SEQ_RING) { p.bad++; continue; }
            if (p.sent_at[seq % SEQ_RING] != t || p.acked[seq % SEQ_RING]) { p.bad++; continue; }   /* each seq answers once */
            p.acked[seq % SEQ_RING] = 1; p.rx++;
            if (seq <= p.seq_acked) continue;                /* late (reordered) reply: counts for loss only */
            p.seq_acked = seq;
            uint64_t rtt = (now - t) * 1000; p.rtt_us = p.rtt_us ? (p.rtt_us * 7 + rtt) / 8 : rtt;
            if (now - p.rtt_epoch >= 300000) { p.rtt_min_prev = p.rtt_min_cur; p.rtt_min_cur = 0; p.rtt_epoch = now; }
            if (!p.rtt_min_cur || rtt < p.rtt_min_cur) p.rtt_min_cur = rtt;
            if (!p.last_resp || now - p.last_resp > 3 * c.interval_ms) p.streak_start = now;
            p.last_resp = now; p.last_ok = now;
        } else p.bad++;
    }
}

/* Keep every line's rule/table right; log only changes. Returns false if something is owed again. */
static bool reconcile_lines(Config &c, bool dry)
{
    bool ok = true;
    for (Line &l : c.lines) {
        std::string m; int rc = reconcile_line(l, false, dry, m);
        std::string st = (rc < 0 ? "error: " : rc > 0 ? "down: " : "up: ") + m;
        if (rc < 0) ok = false;
        bool changed_something = rc >= 0 && !m.empty();
        if (st != l.state || (changed_something && !dry)) {
            if (rc < 0) LOGE("line %s (%s): %s", l.name.c_str(), l.dev.c_str(), m.c_str());
            else if (rc > 0) { if (!m.empty() || l.state.compare(0, 5, "down:") != 0) LOGW("line %s (%s) down%s%s", l.name.c_str(), l.dev.c_str(), m.empty() ? "" : ": ", m.c_str()); }
            else { if (!m.empty() || l.state.compare(0, 3, "up:") != 0) LOGI("line %s (%s) up%s%s", l.name.c_str(), l.dev.c_str(), m.empty() ? "" : ": ", m.c_str()); }
            l.state = st;
        }
    }
    /* now that rules exist, check each tunnel really leaves on its line */
    for (Path &p : c.paths) {
        if (p.line_idx < 0 || !p.has_endpoint) continue;
        unsigned want = if_nametoindex(p.egress.c_str()); if (!want) continue;
        unsigned oif = route_get_oif(p.endpoint, p.fwmark);
        if (oif && oif != want) { char nm[IFNAMSIZ] = "?"; if_indextoname(oif, nm);
            LOGE("path %s: endpoint %s with fwmark %u leaves via %s, not %s — check FwMark / rules", p.name.c_str(), ip4s(p.endpoint).c_str(), p.fwmark, nm, p.egress.c_str()); }
    }
    return ok;
}

/* Probe loss per path over loss-window-ms, judged on probes older than the grace.
   Demote (keep out of the routes) an alive path at >= loss-down-pct while another alive, non-lossy path
   is below half of that; restore after <= loss-up-pct for loss-hold-ms (doubling per recent demote, max x16).
   Returns true when a path changed state. */
static bool update_loss(Config &c, uint64_t now)
{
    uint64_t grace = (loss_grace_ms(c) + c.interval_ms - 1) / c.interval_ms, W = c.loss_window_ms / c.interval_ms;
    for (Path &p : c.paths) {
        p.loss_permille = -1;
        if (!p.alive || p.seq_sent <= grace) continue;
        uint64_t hi = p.seq_sent - grace, lo = hi >= W ? hi - W + 1 : 1;
        if (lo <= p.loss_floor_seq) lo = p.loss_floor_seq + 1;
        if (hi < lo || hi - lo + 1 < W / 2) continue;      /* not enough samples yet */
        unsigned n = 0, lost = 0;
        for (uint64_t s = lo; s <= hi; s++) { n++; if (!p.acked[s % SEQ_RING]) lost++; }
        p.loss_permille = (int)(1000ull * lost / n);
        if (p.loss_permille < (int)c.loss_down_pct * 10) p.loss_queued_logged = false;
    }
    bool changed = false;
    for (Path &p : c.paths) {
        if (p.recent_demotes && now - p.last_demote > 300000) p.recent_demotes = 0;
        if (!p.alive) { p.clean_since = 0; continue; }   /* liveness rules while down; a lossy path stays lossy across DOWN/UP */
        if (p.loss_permille < 0) continue;
        if (!p.lossy) {
            if (p.loss_permille < (int)c.loss_down_pct * 10) continue;
            /* queueing: probes lost while the tunnel's RTT is well above its base are congestion drops of our own
               traffic, not a bad line — demoting would push the load onto the other path (testbed run wl, 11-30) */
            uint64_t base = p.rtt_min_prev && p.rtt_min_prev < p.rtt_min_cur ? p.rtt_min_prev : p.rtt_min_cur;
            if (base && p.rtt_us > base * 3 / 2 + (uint64_t)c.loss_queue_ms * 1000) {
                if (!p.loss_queued_logged) { LOGI("path %s (%s) %.1f %% probe loss with rtt %.1f ms over base %.1f ms — queueing, not demoted",
                    p.name.c_str(), p.dev.c_str(), p.loss_permille / 10.0, p.rtt_us / 1000.0, base / 1000.0); p.loss_queued_logged = true; }
                continue;
            }
            const Path *best = nullptr;
            for (const Path &q : c.paths)
                if (&q != &p && q.alive && !q.lossy && q.loss_permille >= 0 && q.loss_permille * 2 < (int)c.loss_down_pct * 10 &&
                    (!best || q.loss_permille < best->loss_permille)) best = &q;
            if (!best) continue;                           /* no clearly better path: leave it in */
            p.lossy = true; p.clean_since = 0; p.demotes++; p.recent_demotes++; p.last_demote = now; changed = true;
            LOGW("path %s (%s) LOSSY — %.1f %% probe loss over %.1f s, rtt %.1f ms (path %s %.1f %%) — out of the routes",
                 p.name.c_str(), p.dev.c_str(), p.loss_permille / 10.0, c.loss_window_ms / 1000.0, p.rtt_us / 1000.0, best->name.c_str(), best->loss_permille / 10.0);
        } else if (p.loss_permille <= (int)c.loss_up_pct * 10) {
            if (!p.clean_since) p.clean_since = now;
            uint64_t need = (uint64_t)c.loss_hold_ms << (p.recent_demotes > 4 ? 4 : p.recent_demotes ? p.recent_demotes - 1 : 0);
            if (now - p.clean_since >= need) {
                p.lossy = false; p.clean_since = 0; changed = true;
                LOGI("path %s (%s) loss cleared — %.1f %% for %llu ms — back in the routes", p.name.c_str(), p.dev.c_str(),
                     p.loss_permille / 10.0, (unsigned long long)need);
            }
        } else p.clean_since = 0;
    }
    return changed;
}

static int run(Config &c, bool dry)
{
    if (run_checks(c, false) > 0) { LOGE("startup checks failed — run --check for details"); return 2; }
    { for (size_t i = 1; i <= c.status_dir.size(); i++) if (i == c.status_dir.size() || c.status_dir[i] == '/') mkdir(c.status_dir.substr(0, i).c_str(), 0755); }
    uint8_t rnd[8]; int rf = open("/dev/urandom", O_RDONLY); if (rf < 0 || read(rf, rnd, 8) != 8) { LOGE("urandom"); return 1; } close(rf);
    g_sender_id = get64(rnd);
    for (Path &p : c.paths) {
        std::string e; p.fd = open_probe_socket(c, p, dry, e);
        if (p.fd < 0) { LOGE("path %s: %s", p.name.c_str(), e.c_str()); return 1; }
    }
    int mon = open_route_monitor();
    if (mon < 0) LOGW("route monitor unavailable (%s) — relying on the 30 s re-check", strerror(errno));
    signal(SIGTERM, on_sig); signal(SIGINT, on_sig); signal(SIGPIPE, SIG_IGN);
    LOGI("wgdual %s %s: %zu paths, %zu routes, table %u, interval %u ms, down %u ms, up %u ms, loss %s, status %s%s",
         WGDUAL_VERSION, c.name.c_str(), c.paths.size(), c.routes.size(), c.table, c.interval_ms, c.down_ms, c.up_ms,
         c.loss_down_pct ? (std::to_string(c.loss_down_pct) + "/" + std::to_string(c.loss_up_pct) + " % over " + std::to_string(c.loss_window_ms) + " ms, hold " + std::to_string(c.loss_hold_ms) + " ms").c_str() : "off",
         c.status_dir.c_str(), dry ? " (dry-run)" : "");

    uint64_t start = now_ms();
    bool lines_ok = reconcile_lines(c, dry);
    for (Path &p : c.paths) {
        /* 0.3.2: a tunnel whose line is down starts dead (it cannot carry anything; it used to sit in the
           routes for down-ms + 2 s). Everything else starts in, with a 2 s grace. */
        if (p.line_idx >= 0 && c.lines[p.line_idx].state.compare(0, 5, "down:") == 0) {
            p.alive = false;
            LOGW("path %s (%s) starts DOWN — line %s is down", p.name.c_str(), p.dev.c_str(), p.line.c_str());
        } else { p.alive = true; p.last_ok = start + 2000; }
    }
    g_pending = !apply_routes(c, dry) || !lines_ok;

    uint64_t next_tick = start, next_status = start, next_recheck = start + 30000, next_retry = start;
    std::vector<struct pollfd> pfd(c.paths.size() + 1);
    while (!g_stop) {
        uint64_t now = now_ms();
        int wait = next_tick > now ? (int)(next_tick - now) : 0;
        for (size_t i = 0; i < c.paths.size(); i++) { pfd[i].fd = c.paths[i].fd; pfd[i].events = POLLIN; pfd[i].revents = 0; }
        pfd[c.paths.size()].fd = mon; pfd[c.paths.size()].events = POLLIN; pfd[c.paths.size()].revents = 0;   /* fd -1 is ignored by poll */
        int pr = poll(pfd.data(), pfd.size(), wait);
        now = now_ms();
        if (pr > 0) {
            for (size_t i = 0; i < c.paths.size(); i++) if (pfd[i].revents & POLLIN) handle_rx(c, c.paths[i], (uint8_t)i, now);
            if (pfd[c.paths.size()].revents & POLLIN) drain_route_monitor(c, mon);
        }
        if (now < next_tick) continue;
        next_tick += c.interval_ms; if (next_tick < now) next_tick = now + c.interval_ms;

        bool changed = false;
        for (size_t i = 0; i < c.paths.size(); i++) {
            Path &p = c.paths[i];
            if (refresh_ifindex(c, p, dry, now)) changed = true;
            if (p.fd >= 0) {
                uint64_t seq = ++p.seq_sent; p.sent_at[seq % SEQ_RING] = now; p.acked[seq % SEQ_RING] = 0;
                uint8_t b[PROBE_LEN]; build_probe(c, b, 1, (uint8_t)i, seq, now, g_sender_id);
                struct sockaddr_in to{}; to.sin_family = AF_INET; to.sin_addr = p.peer; to.sin_port = htons(c.port);
                if (sendto(p.fd, b, PROBE_LEN, 0, (struct sockaddr *)&to, sizeof to) == PROBE_LEN) p.tx++;
            }
            if (p.recent_downs && now - p.last_down > 60000) p.recent_downs = 0;
            if (p.alive && now > p.last_ok && now - p.last_ok > c.down_ms) {
                p.alive = false; p.downs++; p.recent_downs++; p.last_down = now; changed = true;
                LOGW("path %s (%s) DOWN — no reply for %llu ms", p.name.c_str(), p.dev.c_str(), (unsigned long long)(now - p.last_ok));
            } else if (!p.alive && p.ifindex && p.last_resp && now - p.last_resp <= 3 * c.interval_ms) {
                uint64_t need = (uint64_t)c.up_ms << (p.recent_downs > 4 ? 4 : p.recent_downs ? p.recent_downs - 1 : 0);
                if (now - p.streak_start >= need) {
                    p.alive = true; p.ups++; changed = true;
                    p.clean_since = 0;                            /* judge loss afresh, only on probes of the reply streak */
                    uint64_t sk = (now - p.streak_start) / c.interval_ms; p.loss_floor_seq = p.seq_sent > sk ? p.seq_sent - sk : 0;
                    LOGI("path %s (%s) UP — replies for %llu ms, rtt %.1f ms%s", p.name.c_str(), p.dev.c_str(), (unsigned long long)(now - p.streak_start), p.rtt_us / 1000.0,
                         p.lossy ? " (still lossy: stays out until the loss clears)" : "");
                }
            }
        }
        if (c.loss_down_pct && update_loss(c, now)) changed = true;
        if (now >= next_recheck) { g_pending = true; next_recheck = now + 30000; }
        if (g_pending && (changed || now >= next_retry)) { bool lo = reconcile_lines(c, dry); g_pending = !apply_routes(c, dry) || !lo; next_retry = now + 1000; }
        else if (changed) g_pending = !apply_routes(c, dry);
        if (now >= next_status) { write_status(c, now); next_status = now + 1000; }
    }
    LOGI("stopping — routes left as they are (%zu tunnel(s))", g_applied.size());
    for (Path &p : c.paths) if (p.fd >= 0) close(p.fd);
    if (mon >= 0) close(mon);
    return 0;
}

/* ── main ───────────────────────────────────────────────────────── */

static void usage()
{
    printf("wgdual %s — ECMP routes over several WireGuard tunnels, dead tunnels dropped\n\n"
           "  wgdual --config FILE            run\n"
           "  wgdual --config FILE --check    verify config, interfaces, underlay egress, route ownership\n"
           "  wgdual --config FILE --dry-run  probe and decide, but do not change routes\n"
           "  wgdual --genkey                 print a new probe key (32 hex chars) for key-file\n"
           "  wgdual --version\n", WGDUAL_VERSION);
}

int main(int argc, char **argv)
{
    Config c; bool check = false, dry = false;
    for (int i = 1; i < argc; i++) {
        std::string a = argv[i];
        if (a == "--config" && i + 1 < argc) c.file = argv[++i];
        else if (a == "--check") check = true;
        else if (a == "--dry-run") dry = true;
        else if (a == "--version") { printf("wgdual %s\n", WGDUAL_VERSION); return 0; }
        else if (a == "--genkey") {
            uint8_t k[16]; int fd = open("/dev/urandom", O_RDONLY);
            if (fd < 0 || read(fd, k, 16) != 16) { fprintf(stderr, "urandom failed\n"); return 1; }
            close(fd); for (int j = 0; j < 16; j++) printf("%02x", k[j]); printf("\n"); return 0;
        }
        else { usage(); return a == "-h" || a == "--help" ? 0 : 2; }
    }
    if (c.file.empty()) { usage(); return 2; }
    std::string err;
    if (!load_config(c, err)) { fprintf(stderr, "wgdual: %s: %s\n", c.file.c_str(), err.c_str()); return 2; }
    if (check) {
        printf("wgdual %s --check %s (instance %s)\n  table %u · port %u · interval %u ms · down %u ms · up %u ms · adopt %s\n  loss demotion %s\n\nchecks:\n",
               WGDUAL_VERSION, c.file.c_str(), c.name.c_str(), c.table, c.port, c.interval_ms, c.down_ms, c.up_ms, c.adopt ? "yes" : "no",
               c.loss_down_pct ? ("at " + std::to_string(c.loss_down_pct) + " %, back at " + std::to_string(c.loss_up_pct) + " % · window " + std::to_string(c.loss_window_ms) +
                                  " ms · hold " + std::to_string(c.loss_hold_ms) + " ms · queue " + std::to_string(c.loss_queue_ms) + " ms · grace " + std::to_string(loss_grace_ms(c)) + " ms").c_str() : "off");
        return run_checks(c, true) ? 1 : 0;
    }
    return run(c, dry);
}
