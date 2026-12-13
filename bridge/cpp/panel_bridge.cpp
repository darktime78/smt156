// panel_bridge.cpp v3.7 — native (C++17) version of panel_bridge.py for the ELC SMT156 (rk3566_t).
// Same settings files, MQTT topics and Home Assistant entities as the Python bridge, so either can replace
// the other. No libraries beyond libc: its own small MQTT 3.1.1 client (QoS 0) and JSON reader.
//
// Build in Termux on the panel:   pkg install clang && clang++ -O2 -std=c++17 -o panel_bridge panel_bridge.cpp
// Settings: panel_bridge.json (or $PANEL_BRIDGE_CONFIG) and panel_bridge.link.json next to the binary.
//
// Hardware (vendor documentation "android13 Smart Home Interface Call", checked on the panel):
//   /dev/gpio_control: GPIO0 = IO-1, GPIO1 = IO-2, GPIO2 = relay 2 (IN2), GPIO3 = relay 1 (IN1)
//   ioctl: write 0x40000000|value, read 0x80000000 (the return value is the state); argument — pointer to int
//   IR receiver: input «fdd70030.pwm» (EV_KEY); climate: «sun-ths» (ABS_THROTTLE), «sun-hum» (axis 0x1d)
//   Light sensor: «lightsensor-level», ABS_MISC = level 0..7 -> lux as Android's driver (LIGHT_LUX)
//   The RGB light (/dev/ledjni) is left to Panel Assistant.
#include <arpa/inet.h>
#include <fcntl.h>
#include <linux/input.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <dirent.h>
#include <fstream>
#include <functional>
#include <map>
#include <mutex>
#include <set>
#include <sstream>
#include <stdexcept>
#include <string>
#include <thread>
#include <utility>
#include <vector>

static const char *VERSION = "3.7";

// ------------------------------------------------------------------------------------------------ logging
static std::mutex log_mutex;
static void logf(const char *fmt, ...) {
    std::lock_guard<std::mutex> g(log_mutex);
    va_list ap;
    va_start(ap, fmt);
    vfprintf(stdout, fmt, ap);
    va_end(ap);
    fputc('\n', stdout);
    fflush(stdout);
}

// ------------------------------------------------------------------------------------------------ JSON
// Enough JSON for the settings files: objects, arrays, strings (with \u escapes), numbers, true/false/null.
struct JVal {
    enum Type { NUL, BOOL, NUM, STR, ARR, OBJ } t = NUL;
    bool b = false;
    double n = 0;
    std::string s;
    std::vector<JVal> a;
    std::vector<std::pair<std::string, JVal>> o;
};

class JParser {
  public:
    explicit JParser(const std::string &text) : p(text.c_str()), end(text.c_str() + text.size()) {}
    bool parse(JVal &out) {
        if (!value(out)) return false;
        ws();
        return p == end;
    }

  private:
    const char *p, *end;
    void ws() { while (p < end && (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r')) ++p; }
    bool lit(const char *w) {
        size_t n = strlen(w);
        if ((size_t)(end - p) < n || strncmp(p, w, n) != 0) return false;
        p += n;
        return true;
    }
    static void utf8(std::string &s, unsigned cp) {
        if (cp < 0x80) s += (char)cp;
        else if (cp < 0x800) { s += (char)(0xC0 | (cp >> 6)); s += (char)(0x80 | (cp & 0x3F)); }
        else if (cp < 0x10000) { s += (char)(0xE0 | (cp >> 12)); s += (char)(0x80 | ((cp >> 6) & 0x3F)); s += (char)(0x80 | (cp & 0x3F)); }
        else { s += (char)(0xF0 | (cp >> 18)); s += (char)(0x80 | ((cp >> 12) & 0x3F)); s += (char)(0x80 | ((cp >> 6) & 0x3F)); s += (char)(0x80 | (cp & 0x3F)); }
    }
    bool hex4(unsigned &v) {
        if (end - p < 4) return false;
        v = 0;
        for (int i = 0; i < 4; ++i) {
            char c = *p++;
            v <<= 4;
            if (c >= '0' && c <= '9') v |= c - '0';
            else if (c >= 'a' && c <= 'f') v |= c - 'a' + 10;
            else if (c >= 'A' && c <= 'F') v |= c - 'A' + 10;
            else return false;
        }
        return true;
    }
    bool str(std::string &s) {
        if (p >= end || *p != '"') return false;
        ++p;
        while (p < end && *p != '"') {
            char c = *p++;
            if (c != '\\') { s += c; continue; }
            if (p >= end) return false;
            char e = *p++;
            switch (e) {
                case '"': s += '"'; break;
                case '\\': s += '\\'; break;
                case '/': s += '/'; break;
                case 'b': s += '\b'; break;
                case 'f': s += '\f'; break;
                case 'n': s += '\n'; break;
                case 'r': s += '\r'; break;
                case 't': s += '\t'; break;
                case 'u': {
                    unsigned cp;
                    if (!hex4(cp)) return false;
                    if (cp >= 0xD800 && cp < 0xDC00 && end - p >= 6 && p[0] == '\\' && p[1] == 'u') {
                        unsigned lo;
                        p += 2;
                        if (!hex4(lo) || lo < 0xDC00 || lo > 0xDFFF) return false;
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                    }
                    utf8(s, cp);
                    break;
                }
                default: return false;
            }
        }
        if (p >= end) return false;
        ++p;
        return true;
    }
    bool value(JVal &v) {
        ws();
        if (p >= end) return false;
        if (*p == '{') {
            ++p;
            v.t = JVal::OBJ;
            ws();
            if (p < end && *p == '}') { ++p; return true; }
            for (;;) {
                ws();
                std::string k;
                if (!str(k)) return false;
                ws();
                if (p >= end || *p != ':') return false;
                ++p;
                JVal x;
                if (!value(x)) return false;
                v.o.emplace_back(std::move(k), std::move(x));
                ws();
                if (p < end && *p == ',') { ++p; continue; }
                if (p < end && *p == '}') { ++p; return true; }
                return false;
            }
        }
        if (*p == '[') {
            ++p;
            v.t = JVal::ARR;
            ws();
            if (p < end && *p == ']') { ++p; return true; }
            for (;;) {
                JVal x;
                if (!value(x)) return false;
                v.a.push_back(std::move(x));
                ws();
                if (p < end && *p == ',') { ++p; continue; }
                if (p < end && *p == ']') { ++p; return true; }
                return false;
            }
        }
        if (*p == '"') { v.t = JVal::STR; return str(v.s); }
        if (lit("true")) { v.t = JVal::BOOL; v.b = true; return true; }
        if (lit("false")) { v.t = JVal::BOOL; v.b = false; return true; }
        if (lit("null")) { v.t = JVal::NUL; return true; }
        char *q = nullptr;
        v.n = strtod(p, &q);
        if (q == p) return false;
        p = q;
        v.t = JVal::NUM;
        return true;
    }
};

static std::string jesc(const std::string &s) {
    std::string r = "\"";
    for (unsigned char c : s) {
        switch (c) {
            case '"': r += "\\\""; break;
            case '\\': r += "\\\\"; break;
            case '\n': r += "\\n"; break;
            case '\r': r += "\\r"; break;
            case '\t': r += "\\t"; break;
            default:
                if (c < 0x20) { char b[8]; snprintf(b, sizeof b, "\\u%04x", c); r += b; }
                else r += (char)c;
        }
    }
    return r + "\"";
}

// ------------------------------------------------------------------------------------------------ settings
struct Settings {
    std::string broker = "192.168.1.10";
    int port = 1883;
    std::string user = "panel", password = "change-me";
    std::string node = "smt156_gostinaya", name = "SMT156 Gostinaya";
    std::vector<std::pair<std::string, int>> relays = {{"1", 3}, {"2", 2}};   // relay -> GPIO
    std::vector<std::pair<std::string, int>> io_lines = {{"1", 0}, {"2", 1}}; // IO line -> GPIO
    std::string io_mode = "input";
    bool enable_ir = true, enable_climate = false, enable_light = false;
    double temp_offset = 0.0, poll = 1.0;
    bool link_to_panel = false;
    std::vector<std::string> macs;
};
static Settings S;

static std::vector<std::pair<std::string, int>> gpio_map(const JVal &v) {
    std::vector<std::pair<std::string, int>> r;
    for (auto &kv : v.o)
        if (kv.second.t == JVal::NUM) r.emplace_back(kv.first, (int)kv.second.n);
    std::sort(r.begin(), r.end(), [](auto &a, auto &b) { return a.first < b.first; });
    return r;
}

static bool load_settings(const std::string &path) {
    std::ifstream f(path);
    if (!f) return false;
    std::stringstream ss;
    ss << f.rdbuf();
    JVal root;
    if (!JParser(ss.str()).parse(root) || root.t != JVal::OBJ) {
        logf("config: %s is not valid JSON — ignored", path.c_str());
        return false;
    }
    for (auto &kv : root.o) {
        const std::string &k = kv.first;
        const JVal &v = kv.second;
        auto s = [&](std::string &dst) { if (v.t == JVal::STR) dst = v.s; };
        auto b = [&](bool &dst) { if (v.t == JVal::BOOL) dst = v.b; };
        auto d = [&](double &dst) { if (v.t == JVal::NUM) dst = v.n; };
        if (k == "BROKER") s(S.broker);
        else if (k == "PORT" && v.t == JVal::NUM) S.port = (int)v.n;
        else if (k == "USER") s(S.user);
        else if (k == "PASSWORD") s(S.password);
        else if (k == "NODE") s(S.node);
        else if (k == "NAME") s(S.name);
        else if (k == "RELAYS" && v.t == JVal::OBJ) S.relays = gpio_map(v);
        else if (k == "IO_LINES" && v.t == JVal::OBJ) S.io_lines = gpio_map(v);
        else if (k == "IO_MODE") s(S.io_mode);
        else if (k == "ENABLE_IR") b(S.enable_ir);
        else if (k == "ENABLE_CLIMATE") b(S.enable_climate);
        else if (k == "ENABLE_LIGHT") b(S.enable_light);
        else if (k == "TEMP_OFFSET") d(S.temp_offset);
        else if (k == "POLL") d(S.poll);
        else if (k == "LINK_TO_PANEL") b(S.link_to_panel);
        else if (k == "MACS" && v.t == JVal::ARR) {
            S.macs.clear();
            for (auto &m : v.a) if (m.t == JVal::STR) S.macs.push_back(m.s);
        }
    }
    logf("config: %s", path.c_str());
    return true;
}

static std::string exe_dir() {
    char buf[4096];
    ssize_t n = readlink("/proc/self/exe", buf, sizeof buf - 1);
    if (n <= 0) return ".";
    buf[n] = 0;
    std::string p(buf);
    size_t i = p.rfind('/');
    return i == std::string::npos ? "." : p.substr(0, i);
}

// ------------------------------------------------------------------------------------------------ GPIO
static const char *GPIO_DEV = "/dev/gpio_control";
static const unsigned long CMD_WRITE = 0x40000000UL, CMD_READ = 0x80000000UL;
static int gpio_fd = -1;
static std::mutex gpio_mutex;

static bool gpio_set(int gpio, bool on) {
    std::lock_guard<std::mutex> g(gpio_mutex);
    int arg = gpio;
    return ioctl(gpio_fd, CMD_WRITE | (on ? 1UL : 0UL), &arg) >= 0;
}

static int gpio_get(int gpio) {   // 1, 0, or -1 when unreadable
    std::lock_guard<std::mutex> g(gpio_mutex);
    int arg = gpio;
    int r = ioctl(gpio_fd, CMD_READ, &arg);
    return r < 0 ? -1 : (r == 1 ? 1 : 0);
}

// ------------------------------------------------------------------------------------------------ MQTT
class Mqtt {
  public:
    std::function<void()> on_connect;
    std::function<void(const std::string &, const std::string &)> on_message;
    std::string host, user, password, client_id, will_topic, will_payload;
    int port = 1883, keepalive = 30;

    bool connected() const { return fd_ >= 0 && up_.load(); }

    bool publish(const std::string &topic, const std::string &payload, bool retain) {
        std::string body;
        put_str(body, topic);
        body += payload;
        return send_packet((char)(0x30 | (retain ? 1 : 0)), body);
    }

    bool subscribe(const std::string &topic) {
        std::string body;
        uint16_t id = next_id_++;
        if (!next_id_) next_id_ = 1;
        body += (char)(id >> 8);
        body += (char)(id & 0xFF);
        put_str(body, topic);
        body += (char)0;   // QoS 0
        return send_packet((char)0x82, body);
    }

    // Runs forever: connect, read, keep alive, reconnect with a growing delay (2 → 60 s).
    void loop_forever() {
        int delay = 2;
        for (;;) {
            if (!connect_once()) {
                std::this_thread::sleep_for(std::chrono::seconds(delay));
                delay = std::min(delay * 2, 60);
                continue;
            }
            delay = 2;
            if (on_connect) on_connect();
            read_until_closed();
            close_socket();
            logf("mqtt: disconnected, reconnecting");
            std::this_thread::sleep_for(std::chrono::seconds(2));
        }
    }

  private:
    std::atomic<int> fd_{-1};
    std::atomic<bool> up_{false};
    std::mutex send_mutex_;
    uint16_t next_id_ = 1;
    std::string rbuf_;
    std::atomic<long long> last_out_ns_{0};   // written by any publishing thread
    std::chrono::steady_clock::time_point last_in_;

    static long long now_ns() {
        return std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now().time_since_epoch()).count();
    }

    static void put_str(std::string &b, const std::string &s) {
        b += (char)(s.size() >> 8);
        b += (char)(s.size() & 0xFF);
        b += s;
    }

    bool send_all(const std::string &data) {
        size_t off = 0;
        while (off < data.size()) {
            ssize_t n = ::send(fd_, data.data() + off, data.size() - off, MSG_NOSIGNAL);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) return false;
            off += (size_t)n;
        }
        return true;
    }

    bool send_packet(char header, const std::string &body) {
        std::lock_guard<std::mutex> g(send_mutex_);
        if (fd_ < 0) return false;
        std::string pkt(1, header);
        size_t len = body.size();
        do {
            unsigned char byte = len % 128;
            len /= 128;
            if (len) byte |= 0x80;
            pkt += (char)byte;
        } while (len);
        pkt += body;
        bool ok = send_all(pkt);
        if (ok) last_out_ns_ = now_ns();
        else up_ = false;
        return ok;
    }

    void close_socket() {
        std::lock_guard<std::mutex> g(send_mutex_);
        up_ = false;
        if (fd_ >= 0) ::close(fd_);
        fd_ = -1;
        rbuf_.clear();
    }

    bool tcp_connect() {
        struct addrinfo hints {}, *res = nullptr;
        hints.ai_family = AF_UNSPEC;
        hints.ai_socktype = SOCK_STREAM;
        std::string sport = std::to_string(port);
        int rc = getaddrinfo(host.c_str(), sport.c_str(), &hints, &res);
        if (rc != 0) { logf("mqtt: cannot resolve %s: %s", host.c_str(), gai_strerror(rc)); return false; }
        int fd = -1;
        for (auto *ai = res; ai; ai = ai->ai_next) {
            fd = socket(ai->ai_family, ai->ai_socktype | SOCK_CLOEXEC, ai->ai_protocol);
            if (fd < 0) continue;
            int fl = fcntl(fd, F_GETFL, 0);
            fcntl(fd, F_SETFL, fl | O_NONBLOCK);
            int r = ::connect(fd, ai->ai_addr, ai->ai_addrlen);
            if (r < 0 && errno == EINPROGRESS) {
                struct pollfd pf {fd, POLLOUT, 0};
                int err = 0;
                socklen_t el = sizeof err;
                if (poll(&pf, 1, 10000) == 1 && getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &el) == 0 && err == 0) r = 0;
            }
            if (r == 0) {
                fcntl(fd, F_SETFL, fl);
                int one = 1;
                setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
                break;
            }
            ::close(fd);
            fd = -1;
        }
        freeaddrinfo(res);
        if (fd < 0) { logf("mqtt: cannot connect to %s:%d", host.c_str(), port); return false; }
        std::lock_guard<std::mutex> g(send_mutex_);
        fd_ = fd;
        return true;
    }

    bool read_exact(std::string &out, size_t n, int timeout_ms) {
        while (rbuf_.size() < n) {
            struct pollfd pf {fd_, POLLIN, 0};
            int r = poll(&pf, 1, timeout_ms);
            if (r <= 0) return false;
            char buf[4096];
            ssize_t got = ::recv(fd_, buf, sizeof buf, 0);
            if (got <= 0) return false;
            rbuf_.append(buf, (size_t)got);
        }
        out = rbuf_.substr(0, n);
        rbuf_.erase(0, n);
        return true;
    }

    bool connect_once() {
        if (!tcp_connect()) return false;
        std::string body;
        put_str(body, "MQTT");
        body += (char)4;   // protocol level 3.1.1
        unsigned char flags = 0x02 /*clean*/ | 0x04 /*will*/ | 0x20 /*will retain*/;
        if (!user.empty()) flags |= 0x80;
        if (!password.empty()) flags |= 0x40;
        body += (char)flags;
        body += (char)(keepalive >> 8);
        body += (char)(keepalive & 0xFF);
        put_str(body, client_id);
        put_str(body, will_topic);
        put_str(body, will_payload);
        if (!user.empty()) put_str(body, user);
        if (!password.empty()) put_str(body, password);
        if (!send_packet((char)0x10, body)) { close_socket(); return false; }
        std::string ack;
        if (!read_exact(ack, 4, 10000) || (unsigned char)ack[0] != 0x20) {
            logf("mqtt: no CONNACK from %s:%d", host.c_str(), port);
            close_socket();
            return false;
        }
        int rc = (unsigned char)ack[3];
        if (rc != 0) {
            static const char *why[] = {"", "protocol", "client id", "server unavailable", "bad user name or password", "not authorized"};
            logf("mqtt: refused (%d: %s)", rc, rc < 6 ? why[rc] : "?");
            close_socket();
            return false;
        }
        last_in_ = std::chrono::steady_clock::now();
        last_out_ns_ = now_ns();
        up_ = true;
        logf("mqtt: connected (Success)");
        return true;
    }

    void read_until_closed() {
        using clk = std::chrono::steady_clock;
        for (;;) {
            if (!up_) return;
            auto now = clk::now();
            if (now_ns() - last_out_ns_.load() >= (long long)keepalive / 2 * 1000000000LL) {
                std::string none;
                if (!send_packet((char)0xC0, none)) return;
            }
            if (now - last_in_ > std::chrono::seconds(keepalive * 3 / 2)) { logf("mqtt: no answer from the broker"); return; }
            struct pollfd pf {fd_, POLLIN, 0};
            int r = poll(&pf, 1, 1000);
            if (r < 0 && errno == EINTR) continue;
            if (r < 0) return;
            if (r == 0) continue;
            char buf[4096];
            ssize_t got = ::recv(fd_, buf, sizeof buf, 0);
            if (got <= 0) return;
            rbuf_.append(buf, (size_t)got);
            last_in_ = clk::now();
            if (!drain()) return;
        }
    }

    // Parse whole packets out of rbuf_. False on a malformed stream.
    bool drain() {
        for (;;) {
            if (rbuf_.size() < 2) return true;
            size_t len = 0, mul = 1, i = 1;
            for (;; ++i) {
                if (i >= rbuf_.size()) return true;   // length not complete yet
                if (i > 4) return false;
                unsigned char c = (unsigned char)rbuf_[i];
                len += (c & 0x7F) * mul;
                mul *= 128;
                if (!(c & 0x80)) break;
            }
            size_t total = i + 1 + len;
            if (rbuf_.size() < total) return true;
            unsigned char header = (unsigned char)rbuf_[0];
            std::string body = rbuf_.substr(i + 1, len);
            rbuf_.erase(0, total);
            if ((header >> 4) == 3 && body.size() >= 2) {   // PUBLISH
                size_t tl = ((unsigned char)body[0] << 8) | (unsigned char)body[1];
                size_t off = 2 + tl;
                int qos = (header >> 1) & 3;
                if (qos) off += 2;   // packet id (we subscribe with QoS 0, so the broker should not send one)
                if (off > body.size()) return false;
                if (on_message) on_message(body.substr(2, tl), body.substr(off));
            }
            // CONNACK, SUBACK, PINGRESP and others need no action
        }
    }
};

static Mqtt mqtt;
static std::string BASE, AVAIL;

// ------------------------------------------------------------------------------------------------ Home Assistant
static std::string device_json;
static std::vector<std::pair<std::string, int>> outputs;   // key (relay1 / io1) -> GPIO

static std::string out_key(const std::string &n, bool relay) { return relay ? "relay" + n : "io" + n; }

static std::vector<std::string> panel_macs() {
    std::vector<std::string> found = S.macs;
    if (found.empty()) {
        DIR *d = opendir("/sys/class/net");
        if (d) {
            std::vector<std::string> ifaces;
            while (auto *e = readdir(d)) {
                std::string n = e->d_name;
                if (n.rfind("eth", 0) == 0 || n.rfind("wlan", 0) == 0) ifaces.push_back(n);
            }
            closedir(d);
            std::sort(ifaces.begin(), ifaces.end());
            for (auto &i : ifaces) {
                std::ifstream f("/sys/class/net/" + i + "/address");
                std::string m;
                if (f >> m) found.push_back(m);
            }
        }
    }
    std::set<std::string> uniq;
    for (auto m : found) {
        std::transform(m.begin(), m.end(), m.begin(), ::tolower);
        if (m.find_first_not_of("0:") != std::string::npos) uniq.insert(m);
    }
    return {uniq.begin(), uniq.end()};
}

static void build_device() {
    auto macs = S.link_to_panel ? panel_macs() : std::vector<std::string>{};
    if (!macs.empty()) {
        // HA joins devices that share a connection; no name/model so the Panel Assistant device keeps its own.
        std::string c, list;
        for (auto &m : macs) {
            c += (c.empty() ? "" : ",") + std::string("[\"mac\",") + jesc(m) + "]";
            list += (list.empty() ? "" : ", ") + m;
        }
        device_json = "{\"identifiers\":[" + jesc(S.node + "_panel") + "],\"connections\":[" + c + "]}";
        logf("device: linked to the Panel Assistant device by MAC %s", list.c_str());
    } else {
        device_json = "{\"identifiers\":[" + jesc(S.node) + "],\"name\":" + jesc(S.name) +
                      ",\"manufacturer\":\"ELC\",\"model\":\"SMT156\"}";
        if (S.link_to_panel) logf("device: LINK_TO_PANEL is on, but no MAC address was found — separate device");
    }
}

static void pub_discovery(const std::string &kind, const std::string &obj, const std::string &fields) {
    std::string cfg = "{" + fields + ",\"availability_topic\":" + jesc(AVAIL) + ",\"device\":" + device_json +
                      ",\"unique_id\":" + jesc(S.node + "_" + obj) + "}";
    mqtt.publish("homeassistant/" + kind + "/" + S.node + "_" + obj + "/config", cfg, true);
}

static void discovery() {
    for (auto &o : outputs) {
        bool relay = o.first.rfind("relay", 0) == 0;
        std::string label = relay ? "Rele " + o.first.substr(5) : "IO-" + o.first.substr(2);
        pub_discovery("switch", o.first, "\"name\":" + jesc(label) + ",\"command_topic\":" + jesc(BASE + "/" + o.first + "/set") +
                                             ",\"state_topic\":" + jesc(BASE + "/" + o.first));
    }
    if (S.io_mode == "input")
        for (auto &l : S.io_lines)
            pub_discovery("binary_sensor", "io" + l.first, "\"name\":" + jesc("IO-" + l.first) + ",\"state_topic\":" + jesc(BASE + "/io" + l.first));
    if (S.enable_ir)
        pub_discovery("sensor", "ir", "\"name\":\"IR kod\",\"state_topic\":" + jesc(BASE + "/ir") +
                                          ",\"value_template\":\"{{ value_json.code }}\",\"icon\":\"mdi:remote\"");
    if (S.enable_light)
        pub_discovery("sensor", "illuminance", "\"name\":\"Osveshchennost\",\"state_topic\":" + jesc(BASE + "/illuminance") +
                                                   ",\"unit_of_measurement\":\"lx\",\"device_class\":\"illuminance\",\"state_class\":\"measurement\""
                                                   ",\"json_attributes_topic\":" + jesc(BASE + "/illuminance/attr"));
    if (S.enable_climate) {
        pub_discovery("sensor", "temperature", "\"name\":\"Temperature\",\"state_topic\":" + jesc(BASE + "/temperature") +
                                                   ",\"unit_of_measurement\":\"°C\",\"device_class\":\"temperature\",\"state_class\":\"measurement\"");
        pub_discovery("sensor", "humidity", "\"name\":\"Humidity\",\"state_topic\":" + jesc(BASE + "/humidity") +
                                                ",\"unit_of_measurement\":\"%\",\"device_class\":\"humidity\",\"state_class\":\"measurement\"");
    }
}

static void publish_outputs() {
    for (auto &o : outputs) {
        int v = gpio_get(o.second);
        if (v >= 0) mqtt.publish(BASE + "/" + o.first, v ? "ON" : "OFF", true);
    }
}

// IO inputs: last published state per line; cleared on (re)connect so the states are republished.
static std::mutex io_mutex;
static std::map<std::string, int> io_last;

// Light: last level (0..7) from the kernel, -1 until read.
static std::atomic<int> light_level{-1};
static const int LIGHT_LUX[] = {10, 160, 225, 320, 640, 1280, 2600, 10240};

static void publish_light() {
    int lvl = light_level.load();
    if (!S.enable_light || lvl < 0 || !mqtt.connected()) return;
    int i = std::max(0, std::min(lvl, 7));
    mqtt.publish(BASE + "/illuminance", std::to_string(LIGHT_LUX[i]), true);
    mqtt.publish(BASE + "/illuminance/attr", "{\"level\": " + std::to_string(lvl) + "}", true);
}

static void handle_connect() {
    {
        std::lock_guard<std::mutex> g(io_mutex);
        io_last.clear();
    }
    mqtt.publish(AVAIL, "online", true);
    discovery();
    for (auto &o : outputs) mqtt.subscribe(BASE + "/" + o.first + "/set");
    publish_outputs();
    publish_light();
    mqtt.publish("homeassistant/light/" + S.node + "_led/config", "", true);   // remove the RGB entity of bridge 3.4/3.5
}

static void handle_message(const std::string &topic, const std::string &payload) {
    for (auto &o : outputs) {
        if (topic == BASE + "/" + o.first + "/set") {
            std::string up = payload;
            std::transform(up.begin(), up.end(), up.begin(), ::toupper);
            gpio_set(o.second, up == "ON");
            std::this_thread::sleep_for(std::chrono::milliseconds(50));
            publish_outputs();
        }
    }
}

static void io_loop() {
    for (;;) {
        for (auto &l : S.io_lines) {
            int v = gpio_get(l.second);
            if (v < 0) continue;
            std::lock_guard<std::mutex> g(io_mutex);
            auto it = io_last.find(l.first);
            if ((it == io_last.end() || it->second != v) && mqtt.connected()) {   // a publish while offline is lost
                if (mqtt.publish(BASE + "/io" + l.first, v ? "ON" : "OFF", true)) io_last[l.first] = v;
            }
        }
        std::this_thread::sleep_for(std::chrono::milliseconds((int)(S.poll * 1000)));
    }
}

// ------------------------------------------------------------------------------------------------ input devices
static std::map<std::string, std::string> find_input(const std::vector<std::string> &keywords) {
    std::map<std::string, std::string> found;
    const char *path = getenv("PANEL_BRIDGE_INPUT_DEVICES");   // tests only
    std::ifstream f(path ? path : "/proc/bus/input/devices", std::ios::binary);   // names may hold non-UTF-8 bytes
    std::string line, name;
    while (std::getline(f, line)) {
        if (line.rfind("N: Name=", 0) == 0) {
            name = line.substr(8);
            name.erase(std::remove(name.begin(), name.end(), '"'), name.end());
            std::transform(name.begin(), name.end(), name.begin(), ::tolower);
        } else if (line.rfind("H: Handlers=", 0) == 0) {
            std::istringstream hs(line.substr(12));
            std::string h;
            while (hs >> h)
                if (h.rfind("event", 0) == 0)
                    for (auto &k : keywords)
                        if (name.find(k) != std::string::npos && !found.count(k)) found[k] = "/dev/input/" + h;
        }
    }
    return found;
}

static double climate_value(int raw) {   // whole units; some firmware builds report hundredths
    return raw > 200 ? std::round(raw / 10.0) / 10.0 : (double)raw;
}

static std::string fmt1(double v) {
    char b[32];
    snprintf(b, sizeof b, "%.1f", std::round(v * 10) / 10);
    return b;
}

static const int ABS_HUM_CODE = 0x1D;

static void input_loop_once() {
    std::vector<std::string> wanted;
    if (S.enable_ir) wanted.push_back("pwm");
    if (S.enable_climate) { wanted.push_back("sun-ths"); wanted.push_back("sun-hum"); }
    if (S.enable_light) wanted.push_back("lightsensor");
    std::vector<struct pollfd> pfs;
    std::vector<std::string> kinds;
    for (auto &kv : find_input(wanted)) {
        int fd = ::open(kv.second.c_str(), O_RDONLY | O_CLOEXEC);
        if (fd < 0) {
            logf("no access to %s (%s)", kv.second.c_str(), kv.first.c_str());
            continue;
        }
        pfs.push_back({fd, POLLIN, 0});
        kinds.push_back(kv.first);
        logf("reading %s: %s", kv.first.c_str(), kv.second.c_str());
        if (kv.first == "lightsensor") {
            struct input_absinfo ai {};
            if (ioctl(fd, EVIOCGABS(ABS_MISC), &ai) == 0) {
                light_level = ai.value;
                logf("light: level %d", ai.value);
                publish_light();
            } else {
                logf("light: current level not readable (%s), waiting for a change", strerror(errno));
            }
        }
    }
    if (pfs.empty()) return;
    struct Closer {   // close the devices when an error ends this round
        std::vector<struct pollfd> &v;
        ~Closer() { for (auto &p : v) ::close(p.fd); }
    } closer{pfs};
    std::vector<char> buf(sizeof(struct input_event) * 16);
    for (;;) {
        int r = poll(pfs.data(), pfs.size(), -1);
        if (r < 0 && errno == EINTR) continue;
        if (r < 0) throw std::runtime_error(strerror(errno));
        for (size_t i = 0; i < pfs.size(); ++i) {
            if (!(pfs[i].revents & (POLLIN | POLLERR | POLLHUP))) continue;
            ssize_t n = ::read(pfs[i].fd, buf.data(), buf.size());
            if (n <= 0) throw std::runtime_error(std::string("read ") + kinds[i] + ": " + (n < 0 ? strerror(errno) : "closed"));
            for (ssize_t off = 0; off + (ssize_t)sizeof(struct input_event) <= n; off += sizeof(struct input_event)) {
                struct input_event ev;
                memcpy(&ev, buf.data() + off, sizeof ev);
                const std::string &kind = kinds[i];
                if (kind == "pwm" && ev.type == EV_KEY && ev.value == 1) {
                    char js[96];
                    snprintf(js, sizeof js, "{\"code\": %d, \"ts\": %.3f}", ev.code, (double)time(nullptr));
                    mqtt.publish(BASE + "/ir", js, false);
                } else if (kind == "sun-ths" && ev.type == EV_ABS && ev.code == ABS_THROTTLE) {
                    mqtt.publish(BASE + "/temperature", fmt1(climate_value(ev.value) + S.temp_offset), true);
                } else if (kind == "sun-hum" && ev.type == EV_ABS && ev.code == ABS_HUM_CODE) {
                    mqtt.publish(BASE + "/humidity", fmt1(climate_value(ev.value)), true);
                } else if (kind == "lightsensor" && ev.type == EV_ABS && ev.code == ABS_MISC) {
                    light_level = ev.value;
                    publish_light();
                }
            }
        }
    }
}

static void input_loop() {
    for (;;) {   // never let one error stop IR/climate/light for good
        try {
            input_loop_once();
            return;   // nothing to read (no devices or no access)
        } catch (const std::exception &e) {
            logf("input_loop error: %s, retry in 30 s", e.what());
            std::this_thread::sleep_for(std::chrono::seconds(30));
        }
    }
}

// ------------------------------------------------------------------------------------------------ main
int main(int argc, char **argv) {
    setvbuf(stdout, nullptr, _IOLBF, 0);
    signal(SIGPIPE, SIG_IGN);
    if (argc > 1 && (!strcmp(argv[1], "--version") || !strcmp(argv[1], "-V"))) {
        printf("panel_bridge %s (C++)\n", VERSION);
        return 0;
    }
    std::string here = exe_dir();
    const char *env = getenv("PANEL_BRIDGE_CONFIG");
    load_settings(env && *env ? env : here + "/panel_bridge.json");
    load_settings(here + "/panel_bridge.link.json");
    BASE = "panel/" + S.node;
    AVAIL = BASE + "/status";
    build_device();

    if (!S.relays.empty() || !S.io_lines.empty()) {
        const char *dev = getenv("PANEL_BRIDGE_GPIO_DEV");   // tests only
        gpio_fd = ::open(dev ? dev : GPIO_DEV, O_RDWR | O_CLOEXEC);
        if (gpio_fd < 0) {
            logf("cannot open %s: %s", dev ? dev : GPIO_DEV, strerror(errno));
            return 1;
        }
    }
    for (auto &r : S.relays) outputs.emplace_back(out_key(r.first, true), r.second);
    if (S.io_mode == "output")
        for (auto &l : S.io_lines) outputs.emplace_back(out_key(l.first, false), l.second);

    logf("panel_bridge %s (C++) start, broker %s:%d, node %s", VERSION, S.broker.c_str(), S.port, S.node.c_str());
    mqtt.host = S.broker;
    mqtt.port = S.port;
    mqtt.user = S.user;
    mqtt.password = S.password;
    mqtt.client_id = S.node;
    mqtt.will_topic = AVAIL;
    mqtt.will_payload = "offline";
    mqtt.on_connect = handle_connect;
    mqtt.on_message = handle_message;

    std::thread(input_loop).detach();
    if (S.io_mode == "input" && !S.io_lines.empty()) std::thread(io_loop).detach();
    std::thread([] {   // every 30 s re-sync outputs (switching from other apps)
        for (;;) {
            std::this_thread::sleep_for(std::chrono::seconds(30));
            if (mqtt.connected() && !outputs.empty()) publish_outputs();
        }
    }).detach();
    mqtt.loop_forever();
}
