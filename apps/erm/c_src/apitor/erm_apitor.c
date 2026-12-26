/* ERM Robot J port. Wire format matches damage_apitor_protocol.
 * One process, one selected address, one independently validated plan.
 * GATT writes cannot confirm motion or that a robot actually stopped.
 * An adult must keep the physical power switch within immediate reach.
 */
#define _GNU_SOURCE
#include <gio/gio.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define BZ "org.bluez"
#define DBUS "org.freedesktop.DBus"
#define PK "org.freedesktop.PolicyKit1"
#define AUTHORITY PK ".Authority"
#define PK_PATH "/org/freedesktop/PolicyKit1/Authority"
#define RUN_ACTION "org.damagebdd.erm.apitor.run"
#define SYSTEMD "org.freedesktop.systemd1"
#define INTERACTIVE G_DBUS_CALL_FLAGS_ALLOW_INTERACTIVE_AUTHORIZATION
#define OM "org.freedesktop.DBus.ObjectManager"
#define PROPS "org.freedesktop.DBus.Properties"
#define ADAPTER BZ ".Adapter1"
#define DEVICE BZ ".Device1"
#define SERVICE BZ ".GattService1"
#define CHAR BZ ".GattCharacteristic1"
#define UUID(t) "0000" t "-0000-1000-8000-00805f9b34fb"
#define MAX_BLOCKS 16
#ifdef ERM_APITOR_TEST
/* Only built by the isolated test. Never ship a test binary. */
#define DISCOVERY_MS 300
#define ARM_MS 3000
#define CHECK_MS 3000
#define SETTLE_MS 750
#else
#define DISCOVERY_MS 5000
#define ARM_MS 15000
#define CHECK_MS 60000
#define SETTLE_MS 5000
#endif

typedef struct {
    char type;
    guint8 color, motor, direction, speed;
    int ms;
} Block;

typedef struct {
    GDBusConnection *bus;
    char *owner, *device, *adapter, *service, *tx, *rx, *name;
    const char *error, *address, *selected_name;
    gboolean connecting, stop_required, notified, go, cleaning, scan, setup;
    gint64 arm_deadline, approval_deadline, last_tick;
    char input[8];
    size_t used;
} Lab;

static volatile sig_atomic_t interrupted;
static void on_signal(int signum) { (void)signum; interrupted = 1; }

static gint64 now_ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_BOOTTIME, &t);
    return (gint64)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

static void fail(Lab *lab, const char *reason) {
    if (!lab->error) lab->error = reason;
}

static gboolean address_ok(const char *s) {
    if (!s || strlen(s) != 17) return FALSE;
    for (int i = 0; i < 17; i++)
        if (i % 3 == 2 ? s[i] != ':' : !g_ascii_isxdigit(s[i])) return FALSE;
    return TRUE;
}

static int duration(const char *s) {
    int n = 0;
    if (!*s || *s == '0') return -1;
    for (; *s; s++) {
        if (!g_ascii_isdigit(*s) || n > 200) return -1;
        n = n * 10 + *s - '0';
    }
    return n;
}

static int parse(const char *plan, Block blocks[MAX_BLOCKS]) {
    if (strlen(plan) > 200) return 0;
    g_auto(GStrv) tokens = g_strsplit(plan, ",", -1);
    int n = 0, motor_ms = 0, total = 0;
    for (; tokens[n]; n++) {
        if (n >= MAX_BLOCKS) return 0;
        const char *p = tokens[n];
        Block b = {.type = p[0]};
        if (strcmp(p, "s") == 0) {
            /* Stop is a real block and a safe end to any program. */
        } else if (*p == 'l' && strlen(p) == 2 && strchr("01346", p[1])) {
            b.color = (guint8)(p[1] - '0');
        } else if (*p == 'w') {
            b.ms = duration(p + 1);
            if (b.ms < 500 || b.ms > 2000) return 0;
        } else if (*p == 'm' && strlen(p) >= 6 && p[4] == ':' &&
                   strchr("12", p[1]) && strchr("12", p[2]) && strchr("123", p[3])) {
            b.motor = (guint8)(p[1] - '0');
            b.direction = (guint8)(p[2] - '0');
            b.speed = (guint8)(p[3] - '0');
            b.ms = duration(p + 5);
            if (b.ms != 500 && b.ms != 1000) return 0;
            motor_ms += b.ms;
        } else return 0;
        total += b.ms;
        if (motor_ms > 3000 || total > 10000) return 0;
        blocks[n] = b;
    }
    return n;
}

#ifndef ERM_APITOR_TEST
/* Hold the lock until exit, including disconnect and emergency cleanup. */
static gboolean acquire_lock(void) {
    g_autofree char *path = g_strdup_printf("/run/user/%u", (unsigned)getuid());
    int dir = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (dir < 0) return FALSE;
    struct stat st;
    int fd = -1;
    if (fstat(dir, &st) == 0 && st.st_uid == getuid() && !(st.st_mode & 0077))
        fd = openat(dir, "erm-apitor.lock", O_CREAT | O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0600);
    close(dir);
    return fd >= 0 && !fstat(fd, &st) && S_ISREG(st.st_mode) &&
           st.st_uid == getuid() && st.st_nlink == 1 && !flock(fd, LOCK_EX | LOCK_NB);
}
#endif

/* Read only complete GO/STOP lines. Early, duplicate, malformed and queued
 * commands fail closed. Losing the controlling port aborts even during a wait. */
static void control(Lab *lab, int ms) {
    for (int i = 0; i < 32 && g_main_context_iteration(NULL, FALSE); i++) {}
    if (interrupted) fail(lab, "stopped");
    if (g_dbus_connection_is_closed(lab->bus)) fail(lab, "disconnected");
    /* CLOCK_BOOTTIME includes suspend. Never resume a delayed motion plan. */
    gint64 tick = now_ms();
    if (lab->go && tick > lab->last_tick + 350) fail(lab, "expired");
    if (lab->approval_deadline && tick >= lab->approval_deadline) fail(lab, "approval_timeout");
    lab->last_tick = tick;
    if (lab->error) return;
    if (lab->arm_deadline && now_ms() >= lab->arm_deadline) {
        fail(lab, "expired");
        return;
    }
    struct pollfd p = {.fd = STDIN_FILENO, .events = POLLIN};
    int rc = poll(&p, 1, ms);
    if (rc < 0 || (rc > 0 && p.revents != POLLIN)) {
        if (!lab->scan || lab->setup || rc < 0 || interrupted) fail(lab, "stopped");
        else g_usleep((gulong)ms * 1000);
        return;
    }
    if (rc == 0) return;
    char buf[32];
    ssize_t n = read(STDIN_FILENO, buf, sizeof buf);
    if (n <= 0) {
        if (!lab->scan || lab->setup || n < 0) fail(lab, "stopped");
        else g_usleep((gulong)ms * 1000);
        return;
    }
    for (ssize_t i = 0; i < n; i++) {
        if (buf[i] == '\n') {
            if (lab->used == 4 && memcmp(lab->input, "STOP", 4) == 0) {
                fail(lab, "stopped");
                return;
            }
            if (lab->used != 2 || memcmp(lab->input, "GO", 2) ||
                !lab->arm_deadline || lab->go || now_ms() >= lab->arm_deadline) {
                fail(lab, "protocol");
                return;
            }
            lab->used = 0;
            lab->arm_deadline = 0;
            lab->go = TRUE;
        } else if (lab->used >= sizeof lab->input) {
            fail(lab, "protocol");
            return;
        } else {
            lab->input[lab->used++] = buf[i];
        }
    }
    if (lab->used && lab->input[0] == 'S') fail(lab, "stopped");
    if (lab->used && !lab->arm_deadline) fail(lab, "protocol");
}

static void delay_until(Lab *lab, gint64 deadline) {
    while (!lab->error && now_ms() < deadline) control(lab, 8);
    control(lab, 0);
    if (now_ms() > deadline + 250) fail(lab, "expired");
}

typedef struct { gboolean done; GVariant *reply; GError *error; } Call;
static void received(GObject *conn, GAsyncResult *res, gpointer data) {
    Call *call = data;
    call->reply = g_dbus_connection_call_finish(G_DBUS_CONNECTION(conn), res, &call->error);
    call->done = TRUE;
}

/* Cancel a pending request when the controller disappears. The remote end
 * may already have processed it, so cleanup still sends stop and disconnect. */
static GVariant *request_to(Lab *lab, const char *dest, const char *path, const char *iface,
                            const char *method, GVariant *args, const GVariantType *type,
                            int timeout, GDBusCallFlags flags, GError **error) {
    control(lab, 0);
    if (lab->error) {
        if (args) g_variant_unref(g_variant_ref_sink(args));
        return NULL;
    }
    Call call = {0};
    g_autoptr(GCancellable) cancel = g_cancellable_new();
    g_dbus_connection_call(lab->bus, dest, path, iface, method, args, type,
                           flags, timeout, cancel, received, &call);
    while (!call.done && !lab->error) control(lab, 6);
    if (!call.done) {
        g_cancellable_cancel(cancel);
        while (!call.done) g_main_context_iteration(NULL, TRUE);
    }
    if (call.error) g_propagate_error(error, call.error);
    return call.reply;
}

static GVariant *request(Lab *lab, const char *path, const char *iface, const char *method,
                         GVariant *args, const GVariantType *type, int timeout) {
    if (lab->cleaning)
        return g_dbus_connection_call_sync(lab->bus, lab->owner, path, iface, method,
                          args, type, G_DBUS_CALL_FLAGS_NONE, timeout, NULL, NULL);
    return request_to(lab, lab->owner, path, iface, method, args, type, timeout,
                      G_DBUS_CALL_FLAGS_NONE, NULL);
}

static gboolean invoke(Lab *lab, const char *path, const char *iface, const char *method,
                       GVariant *args, int timeout) {
    g_autoptr(GVariant) reply = request(lab, path, iface, method, args, G_VARIANT_TYPE_UNIT, timeout);
    return reply != NULL;
}

/* Pin all subsequent calls, including cancellation, to the same peer. */
static char *bus_owner(Lab *lab, const char *name) {
    g_autoptr(GVariant) reply = request_to(lab, DBUS, "/org/freedesktop/DBus", DBUS,
        "GetNameOwner", g_variant_new("(s)", name), G_VARIANT_TYPE("(s)"),
        1000, G_DBUS_CALL_FLAGS_NONE, NULL);
    const char *owner;
    if (!reply) return NULL;
    g_variant_get(reply, "(&s)", &owner);
    return g_dbus_is_unique_name(owner) ? g_strdup(owner) : NULL;
}

static gboolean same_owner(Lab *lab, const char *name, const char *expected) {
    g_autofree char *owner = bus_owner(lab, name);
    return owner && !strcmp(owner, expected);
}

static void cancel_prompt(Lab *lab, const char *authority, const char *id) {
    /* Cancelling the local GIO task alone does not withdraw a desktop prompt. */
    g_autoptr(GVariant) reply = g_dbus_connection_call_sync(lab->bus, authority, PK_PATH,
        AUTHORITY, "CancelCheckAuthorization", g_variant_new("(s)", id), G_VARIANT_TYPE_UNIT,
        G_DBUS_CALL_FLAGS_NONE, 750, NULL, NULL);
    (void)reply;
}

static void check_admin(Lab *lab, const char *authority, gboolean prompt) {
    GVariantBuilder subject, details;
    g_variant_builder_init(&subject, G_VARIANT_TYPE_VARDICT);
    g_variant_builder_add(&subject, "{sv}", "name",
                          g_variant_new_string(g_dbus_connection_get_unique_name(lab->bus)));
    g_variant_builder_init(&details, G_VARIANT_TYPE("a{ss}"));
    g_autofree char *id = prompt ? g_uuid_string_random() : g_strdup("");
    GVariant *args = g_variant_new("((sa{sv})sa{ss}us)", "system-bus-name", &subject,
                                   RUN_ACTION, &details, prompt ? 1u : 0u, id);
    if (prompt) lab->approval_deadline = now_ms() + CHECK_MS;
    g_autoptr(GError) error = NULL;
    g_autoptr(GVariant) reply = request_to(lab, authority, PK_PATH, AUTHORITY,
        "CheckAuthorization", args, G_VARIANT_TYPE("((bba{ss}))"),
        prompt ? CHECK_MS : 3000, prompt ? INTERACTIVE : G_DBUS_CALL_FLAGS_NONE, &error);
    control(lab, 0);
    lab->approval_deadline = 0;
    if (lab->error || !reply) {
        g_autofree char *remote = error ? g_dbus_error_get_remote_error(error) : NULL;
        if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_TIMED_OUT) ||
            g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_NO_REPLY))
            fail(lab, "approval_timeout");
        else if (!g_strcmp0(remote, PK ".Error.Cancelled"))
            fail(lab, "approval_denied");
        else fail(lab, "approval_unavailable");
        if (prompt) cancel_prompt(lab, authority, id);
        return;
    }
    gboolean authorized, challenge;
    g_autoptr(GVariant) result = NULL;
    g_variant_get(reply, "((bb@a{ss}))", &authorized, &challenge, &result);
    /* Only a challenge followed by a one-time approval qualifies. Reject
     * implicit grants, temporary grants and auth_admin_keep overrides. */
    const char *value;
    if (g_variant_lookup(result, "polkit.retains_authorization_after_challenge", "&s", &value) ||
        g_variant_lookup(result, "polkit.temporary_authorization_id", "&s", &value) ||
        g_variant_lookup(result, "polkit.dismissed", "&s", &value))
        fail(lab, "approval_denied");
    else if (prompt && !authorized && challenge)
        fail(lab, "approval_unavailable"); /* No suitable authentication agent. */
    else if (authorized != prompt || challenge == prompt)
        fail(lab, "approval_denied");
}

static void authorize(Lab *lab) {
    g_autofree char *authority = bus_owner(lab, PK);
    if (!authority && !lab->error) {
        /* Some desktops activate polkit on demand. Resolve and pin the
         * resulting unique owner before either authorization request. */
        g_autoptr(GVariant) started = request_to(lab, DBUS, "/org/freedesktop/DBus", DBUS,
            "StartServiceByName", g_variant_new("(su)", PK, 0u), G_VARIANT_TYPE("(u)"),
            3000, G_DBUS_CALL_FLAGS_NONE, NULL);
        if (started) authority = bus_owner(lab, PK);
    }
    if (!authority) { fail(lab, "approval_unavailable"); return; }
    check_admin(lab, authority, FALSE);
    if (!lab->error && !same_owner(lab, PK, authority)) fail(lab, "approval_unavailable");
    if (!lab->error) check_admin(lab, authority, TRUE);
    if (!lab->error && !same_owner(lab, PK, authority)) fail(lab, "approval_unavailable");
    if (!lab->error && !same_owner(lab, BZ, lab->owner)) fail(lab, "disconnected");
    if (!lab->error && puts("APPROVED") < 0) fail(lab, "stopped");
}

/* Only explicit setup can start Bluetooth or change an adapter setting.
 * The system's own policies govern these calls. */
static void start_bluez(Lab *lab) {
    g_autofree char *manager = bus_owner(lab, SYSTEMD);
    if (!manager) { fail(lab, "service_setup"); return; }
    if (puts("SETTING service") < 0) { fail(lab, "stopped"); return; }
    g_autoptr(GVariant) job = request_to(lab, manager, "/org/freedesktop/systemd1",
        SYSTEMD ".Manager", "StartUnit", g_variant_new("(ss)", "bluetooth.service", "replace"),
        G_VARIANT_TYPE("(o)"), CHECK_MS, INTERACTIVE, NULL);
    if (!job) { fail(lab, "service_setup"); return; }
    gint64 until = now_ms() + SETTLE_MS;
    do {
        lab->owner = bus_owner(lab, BZ);
        if (lab->owner || lab->error) return;
        delay_until(lab, now_ms() + 100);
    } while (!lab->error && now_ms() < until);
    fail(lab, "service_setup");
}

static GVariant *objects(Lab *lab) {
    g_autoptr(GVariant) reply = request(lab, "/", OM, "GetManagedObjects", NULL,
                                       G_VARIANT_TYPE("(a{oa{sa{sv}}})"), 1500);
    if (!reply) {
        fail(lab, "no_bluez");
        return NULL;
    }
    return g_variant_get_child_value(reply, 0);
}

static gboolean child_of(const char *path, const char *parent) {
    return g_str_has_prefix(path, parent) && path[strlen(parent)] == '/';
}

static gboolean powered(GVariant *all, const char *adapter) {
    g_autoptr(GVariant) node = g_variant_lookup_value(all, adapter, NULL);
    if (!node) return FALSE;
    g_autoptr(GVariant) props = g_variant_lookup_value(node, ADAPTER, NULL);
    gboolean on;
    return props && g_variant_lookup(props, "Powered", "b", &on) && on;
}

static const char *device_address(GVariant *props, const char *path, const char *adapter) {
    const char *addr, *parent;
    if (!props || !child_of(path, adapter) ||
        !g_variant_lookup(props, "Adapter", "&o", &parent) || strcmp(parent, adapter) ||
        !g_variant_lookup(props, "Address", "&s", &addr) || !address_ok(addr))
        return NULL;
    return addr;
}

/* Device names are untrusted radio data. Keep the port line one bounded
 * ASCII token. Retain the exact BlueZ Name separately once connected. */
static char *device_label(GVariant *props) {
    char *s = NULL;
    if (!g_variant_lookup(props, "Name", "s", &s)) return g_strdup("Unnamed");
    g_strstrip(s);
    if (!*s) { g_free(s); return g_strdup("Unnamed"); }
    for (int i = 0; s[i]; i++) {
        if (i == 32) { s[i] = 0; break; }
        if (!g_ascii_isalnum(s[i]) && !strchr("._-", s[i])) s[i] = '_';
    }
    return s;
}

static gboolean advertises_service(GVariant *props) {
    g_autoptr(GVariant) uuids = g_variant_lookup_value(props, "UUIDs", G_VARIANT_TYPE("as"));
    if (!uuids) return FALSE;
    GVariantIter it;
    const char *uuid;
    g_variant_iter_init(&it, uuids);
    while (g_variant_iter_next(&it, "&s", &uuid))
        if (!g_ascii_strcasecmp(uuid, UUID("f0ff"))) return TRUE;
    return FALSE;
}

/* Prefer a powered controller even if another one appears first. */
static char *adapter_for(GVariant *all, gboolean wanted_power) {
    GVariantIter it;
    const char *path;
    GVariant *node;
    g_variant_iter_init(&it, all);
    while (g_variant_iter_next(&it, "{&o@a{sa{sv}}}", &path, &node)) {
        g_autoptr(GVariant) props = g_variant_lookup_value(node, ADAPTER, NULL);
        g_variant_unref(node);
        gboolean on;
        if (props && g_str_has_prefix(path, "/org/bluez/hci") &&
            g_variant_lookup(props, "Powered", "b", &on) && on == wanted_power)
            return g_strdup(path);
    }
    return NULL;
}

static void prepare_adapter(Lab *lab) {
    gint64 until = now_ms() + SETTLE_MS;
    do {
        g_autoptr(GVariant) all = objects(lab);
        if (!all || lab->error) return;
        lab->adapter = adapter_for(all, TRUE);
        if (lab->adapter) return;
        if (!lab->setup) break;
        lab->adapter = adapter_for(all, FALSE);
        if (lab->adapter) break;
        delay_until(lab, now_ms() + 100);
    } while (!lab->error && now_ms() < until);
    if (!lab->adapter) { fail(lab, "no_adapter"); return; }
    if (puts("SETTING power") < 0) { fail(lab, "stopped"); return; }
    g_autoptr(GVariant) reply = request_to(lab, lab->owner, lab->adapter, PROPS, "Set",
        g_variant_new("(ssv)", ADAPTER, "Powered", g_variant_new_boolean(TRUE)),
        G_VARIANT_TYPE_UNIT, 20000, INTERACTIVE, NULL);
    if (!reply) { fail(lab, "power_setup"); return; }
    until = now_ms() + SETTLE_MS;
    do {
        g_autoptr(GVariant) all = objects(lab);
        if (!all || lab->error) return;
        if (powered(all, lab->adapter)) return;
        delay_until(lab, now_ms() + 100);
    } while (!lab->error && now_ms() < until);
    fail(lab, "power_setup");
}

static void scan(Lab *lab) {
    prepare_adapter(lab);
    if (lab->error) return;
    if (lab->setup && puts("SETTING scan") < 0) { fail(lab, "stopped"); return; }
    GVariantBuilder filter;
    g_variant_builder_init(&filter, G_VARIANT_TYPE_VARDICT);
    g_variant_builder_add(&filter, "{sv}", "Transport", g_variant_new_string("le"));
    if (!invoke(lab, lab->adapter, ADAPTER, "SetDiscoveryFilter", g_variant_new("(a{sv})", &filter), 1500) ||
        !invoke(lab, lab->adapter, ADAPTER, "StartDiscovery", NULL, 2000)) {
        fail(lab, "discovery");
        return;
    }
    delay_until(lab, now_ms() + DISCOVERY_MS);
    g_autoptr(GVariant) after = objects(lab);
    lab->cleaning = TRUE;
    if (!invoke(lab, lab->adapter, ADAPTER, "StopDiscovery", NULL, 1000)) fail(lab, "discovery");
    if (lab->error) return;
    g_autoptr(GHashTable) seen = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, NULL);
    GVariantIter it;
    const char *path;
    GVariant *node;
    g_variant_iter_init(&it, after);
    while (g_variant_iter_next(&it, "{&o@a{sa{sv}}}", &path, &node)) {
        g_autoptr(GVariant) props = g_variant_lookup_value(node, DEVICE, NULL);
        g_variant_unref(node);
        const char *addr = device_address(props, path, lab->adapter);
        if (!addr) continue;
        /* Ignore stale known devices without a discovery signal. */
        gint16 rssi;
        if (!g_variant_lookup(props, "RSSI", "n", &rssi)) continue;
        g_autofree char *label = device_label(props);
        if (g_ascii_strncasecmp(label, "Apitor", 6) && !advertises_service(props)) continue;
        g_autofree char *id = g_ascii_strup(addr, -1);
        if (g_hash_table_add(seen, g_strdup(id))) printf("DEVICE %s %s\n", id, label);
    }
}

static void select_device(Lab *lab, GVariant *all, const char *wanted) {
    GVariantIter it;
    gboolean matched = FALSE;
    const char *path;
    GVariant *node;
    g_variant_iter_init(&it, all);
    while (g_variant_iter_next(&it, "{&o@a{sa{sv}}}", &path, &node)) {
        g_autoptr(GVariant) props = g_variant_lookup_value(node, DEVICE, NULL);
        g_variant_unref(node);
        const char *adapter;
        if (!props || !g_variant_lookup(props, "Adapter", "&o", &adapter) ||
            !g_str_has_prefix(adapter, "/org/bluez/hci") || !powered(all, adapter)) continue;
        const char *addr = device_address(props, path, adapter);
        if (!addr || g_ascii_strcasecmp(addr, wanted)) continue;
        if (matched) { fail(lab, "ambiguous"); return; }
        matched = TRUE;
        /* Discovery may show other models. Only the exact selected Robot J
         * label and address are eligible for a connection and GATT checks. */
        g_autofree char *label = device_label(props);
        if (g_ascii_strncasecmp(label, "ApitorTJ", 8) || strcmp(label, lab->selected_name)) continue;
        gboolean connected;
        if (!g_variant_lookup(props, "Connected", "b", &connected) || connected) {
            fail(lab, "busy"); return;
        }
        lab->device = g_strdup(path);
        lab->adapter = g_strdup(adapter);
        lab->address = wanted;
        g_variant_lookup(props, "Name", "s", &lab->name);
    }
    if (!lab->device) fail(lab, "not_found");
}

static gboolean has_flag(GVariant *props, const char *flag) {
    g_autoptr(GVariant) flags = g_variant_lookup_value(props, "Flags", G_VARIANT_TYPE("as"));
    if (!flags) return FALSE;
    GVariantIter it;
    const char *value;
    g_variant_iter_init(&it, flags);
    while (g_variant_iter_next(&it, "&s", &value)) if (!strcmp(value, flag)) return TRUE;
    return FALSE;
}

/* Require the owning service/device property and the path hierarchy. Reject
 * duplicate matches rather than resolving an ambiguous write endpoint. */
static char *endpoint(GVariant *all, const char *parent, const char *uuid, const char *flag) {
    GVariantIter it;
    const char *path;
    GVariant *node;
    char *found = NULL;
    g_variant_iter_init(&it, all);
    while (g_variant_iter_next(&it, "{&o@a{sa{sv}}}", &path, &node)) {
        g_autoptr(GVariant) props = g_variant_lookup_value(node, flag ? CHAR : SERVICE, NULL);
        g_variant_unref(node);
        const char *owner, *value;
        if (!props || !child_of(path, parent) ||
            !g_variant_lookup(props, flag ? "Service" : "Device", "&o", &owner) || strcmp(owner, parent) ||
            !g_variant_lookup(props, "UUID", "&s", &value) || g_ascii_strcasecmp(value, uuid))
            continue;
        if (found || (flag && !has_flag(props, flag))) { g_free(found); return NULL; }
        found = g_strdup(path);
    }
    return found;
}

static void signal_event(GDBusConnection *bus, const char *sender, const char *path,
                         const char *iface, const char *member, GVariant *args, gpointer user) {
    (void)bus; (void)sender; (void)iface;
    Lab *lab = user;
    if (lab->cleaning || !lab->device) return;
    if (!strcmp(member, "NameOwnerChanged")) {
        fail(lab, "disconnected");
        return;
    }
    if (!strcmp(member, "InterfacesRemoved")) {
        const char *gone;
        g_variant_get_child(args, 0, "&o", &gone);
        if (!g_strcmp0(gone, lab->device) || !g_strcmp0(gone, lab->adapter) ||
            !g_strcmp0(gone, lab->tx) || !g_strcmp0(gone, lab->rx) ||
            !g_strcmp0(gone, lab->service))
            fail(lab, "disconnected");
        return;
    }
    const char *kind;
    g_variant_get_child(args, 0, "&s", &kind);
    g_autoptr(GVariant) changed = g_variant_get_child_value(args, 1);
    g_autoptr(GVariant) lost = g_variant_get_child_value(args, 2);
    GVariantIter it;
    const char *key;
    g_variant_iter_init(&it, lost);
    while (g_variant_iter_next(&it, "&s", &key)) {
        if ((!strcmp(path, lab->device) && (!strcmp(key, "Connected") ||
            !strcmp(key, "ServicesResolved") || !strcmp(key, "Adapter") ||
            !strcmp(key, "Name") || !strcmp(key, "Address"))) ||
            (!g_strcmp0(path, lab->rx) && !strcmp(key, "Notifying")))
            fail(lab, "disconnected");
    }
    gboolean on;
    if (!strcmp(path, lab->device) && !strcmp(kind, DEVICE)) {
        const char *value;
        if ((g_variant_lookup(changed, "Connected", "b", &on) && !on) ||
            (g_variant_lookup(changed, "Name", "&s", &value) && strcmp(value, lab->name)) ||
            (g_variant_lookup(changed, "Address", "&s", &value) && g_ascii_strcasecmp(value, lab->address)) ||
            (g_variant_lookup(changed, "Adapter", "&o", &value) && strcmp(value, lab->adapter)) ||
            (lab->service && g_variant_lookup(changed, "ServicesResolved", "b", &on) && !on))
            fail(lab, "disconnected");
    } else if (!strcmp(path, lab->adapter) && !strcmp(kind, ADAPTER)) {
        if (g_variant_lookup(changed, "Powered", "b", &on) && !on) fail(lab, "disconnected");
    } else if (!g_strcmp0(path, lab->rx) && !strcmp(kind, CHAR)) {
        if (g_variant_lookup(changed, "Notifying", "b", &on) && !on) fail(lab, "disconnected");
        g_autoptr(GVariant) data = g_variant_lookup_value(changed, "Value", G_VARIANT_TYPE_BYTESTRING);
        if (data) {
            gsize size;
            const guint8 *b = g_variant_get_fixed_array(data, &size, 1);
            if (size >= 8 && !memcmp(b, "\x55\xaa\x05\x80", 4) && b[7] == 2)
                fail(lab, "low_power");
        }
    }
}

static void resolve(Lab *lab, const char *wanted) {
    gint64 deadline = now_ms() + 5000;
    do {
        g_autoptr(GVariant) all = objects(lab);
        if (!all) return;
        g_autoptr(GVariant) node = g_variant_lookup_value(all, lab->device, NULL);
        g_autoptr(GVariant) props = node ? g_variant_lookup_value(node, DEVICE, NULL) : NULL;
        const char *addr = device_address(props, lab->device, lab->adapter);
        gboolean connected, resolved;
        const char *name;
        if (!addr || g_ascii_strcasecmp(addr, wanted) || !powered(all, lab->adapter) ||
            !g_variant_lookup(props, "Name", "&s", &name) || strcmp(name, lab->name) ||
            !g_variant_lookup(props, "Connected", "b", &connected) || !connected) {
            fail(lab, "disconnected"); return;
        }
        if (g_variant_lookup(props, "ServicesResolved", "b", &resolved) && resolved) {
            if (lab->service) {
                /* Re-read after the adult prompt. Never redirect GO to a new endpoint. */
                g_autofree char *service = endpoint(all, lab->device, UUID("f0ff"), NULL);
                g_autofree char *tx = endpoint(all, lab->service, UUID("f001"), "write-without-response");
                g_autofree char *rx = endpoint(all, lab->service, UUID("f002"), "notify");
                if (g_strcmp0(service, lab->service) || g_strcmp0(tx, lab->tx) ||
                    g_strcmp0(rx, lab->rx)) fail(lab, "service");
                return;
            }
            lab->service = endpoint(all, lab->device, UUID("f0ff"), NULL);
            if (lab->service) {
                lab->tx = endpoint(all, lab->service, UUID("f001"), "write-without-response");
                lab->rx = endpoint(all, lab->service, UUID("f002"), "notify");
            }
            if (!lab->tx || !lab->rx) fail(lab, "service");
            return;
        }
        if (lab->service) { fail(lab, "disconnected"); return; }
        delay_until(lab, now_ms() + 80);
    } while (!lab->error && now_ms() < deadline);
    fail(lab, "service");
}

static gboolean write_frame(Lab *lab, const guint8 *bytes, gsize len) {
    GVariantBuilder opts;
    g_variant_builder_init(&opts, G_VARIANT_TYPE_VARDICT);
    g_variant_builder_add(&opts, "{sv}", "type", g_variant_new_string("command"));
    GVariant *data = g_variant_new_fixed_array(G_VARIANT_TYPE_BYTE, bytes, len, 1);
    return invoke(lab, lab->tx, CHAR, "WriteValue", g_variant_new("(@aya{sv})", data, &opts), 250);
}

static void stop_motors(Lab *lab) {
    const guint8 stop[] = {0x55,0xaa,3,0x10,0,0};
    /* Never cancel a STOP because the controller closed or another STOP arrived. */
    gboolean previous = lab->cleaning;
    lab->cleaning = TRUE;
    if (!write_frame(lab, stop, sizeof stop)) lab->error = "stop_failed";
    lab->cleaning = previous;
}

static void play(Lab *lab, const Block *blocks, int count) {
    for (int i = 0; i < count; i++) {
        control(lab, 0);
        if (lab->error) return;
        const Block *b = blocks + i;
        if (printf("STEP %d\n", i + 1) < 0) { fail(lab, "stopped"); return; }
        if (b->type == 'm') {
            const guint8 pulse[] = {0x55,0xaa,3,5+b->motor,b->direction,b->speed};
            /* Start the pulse deadline before the request, not after its reply. */
            gint64 end = now_ms() + b->ms;
            if (!write_frame(lab, pulse, sizeof pulse)) fail(lab, "write");
            delay_until(lab, end);
            stop_motors(lab);
        } else if (b->type == 'w') {
            delay_until(lab, now_ms() + b->ms);
        } else if (b->type == 'l') {
            const guint8 led[] = {0x55,0xaa,4,4,b->color,0,0};
            if (!write_frame(lab, led, sizeof led)) fail(lab, "write");
            delay_until(lab, now_ms() + 60);
        } else stop_motors(lab);
        if (!lab->error && i + 1 < count && (b->type == 'm' || b->type == 's'))
            delay_until(lab, now_ms() + 100);
    }
}

static void run(Lab *lab, const char *wanted, const Block *blocks, int count) {
    g_dbus_connection_signal_subscribe(lab->bus, "org.freedesktop.DBus",
        "org.freedesktop.DBus", "NameOwnerChanged", "/org/freedesktop/DBus",
        BZ, G_DBUS_SIGNAL_FLAGS_NONE, signal_event, lab, NULL);
    g_dbus_connection_signal_subscribe(lab->bus, lab->owner, PROPS, "PropertiesChanged",
                         NULL, NULL, G_DBUS_SIGNAL_FLAGS_NONE, signal_event, lab, NULL);
    g_dbus_connection_signal_subscribe(lab->bus, lab->owner, OM, "InterfacesRemoved",
                         NULL, NULL, G_DBUS_SIGNAL_FLAGS_NONE, signal_event, lab, NULL);
    lab->connecting = TRUE;
    if (!invoke(lab, lab->device, DEVICE, "Connect", NULL, 7500)) {
        fail(lab, "connect"); return;
    }
    resolve(lab, wanted);
    if (lab->error) return;
    if (!invoke(lab, lab->rx, CHAR, "StartNotify", NULL, 1500)) {
        fail(lab, "notify"); return;
    }
    lab->notified = TRUE;
    const guint8 auth[] = {0x55,0xaa,0x11,0x20,'C','n','5','A','t','g','Z','L','J','v','q','r','8','c','D','z'};
    lab->stop_required = TRUE;
    if (!write_frame(lab, auth, sizeof auth)) { fail(lab, "auth"); return; }
    delay_until(lab, now_ms() + 500);
    if (lab->error) return;
    stop_motors(lab);
    delay_until(lab, now_ms() + 500);
    if (lab->error) return;
    if (puts("READY") < 0) { fail(lab, "stopped"); return; }
    lab->arm_deadline = now_ms() + ARM_MS;
    while (!lab->go && !lab->error) control(lab, 8);
    if (!lab->error) resolve(lab, wanted);
    if (!lab->error) play(lab, blocks, count);
}

static void cleanup(Lab *lab) {
    lab->cleaning = TRUE;
    if (lab->stop_required) {
        stop_motors(lab);
        /* Allow the final command to leave the controller before disconnect. */
        g_usleep(100000);
    }
    if (lab->notified) (void)invoke(lab, lab->rx, CHAR, "StopNotify", NULL, 500);
    if (lab->connecting && !invoke(lab, lab->device, DEVICE, "Disconnect", NULL, 1200))
        fail(lab, "disconnect_failed");
    g_clear_object(&lab->bus);
    g_free(lab->owner); g_free(lab->device); g_free(lab->adapter);
    g_free(lab->service); g_free(lab->tx); g_free(lab->rx); g_free(lab->name);
}

static void session(Lab *lab, const char *addr, const Block *blocks, int count) {
#ifdef ERM_APITOR_TEST
    const char *socket = g_getenv("DBUS_SESSION_BUS_ADDRESS");
    if (!socket || !*socket) { fail(lab, "no_bus"); return; }
#else
    if (!getuid() || getuid() != geteuid() || getgid() != getegid()) {
        fail(lab, "denied"); return;
    }
    if (!acquire_lock()) { fail(lab, "busy"); return; }
    const char *socket = "unix:path=/run/dbus/system_bus_socket";
#endif
    lab->bus = g_dbus_connection_new_for_address_sync(socket,
        G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT | G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION,
        NULL, NULL, NULL);
    if (!lab->bus) { fail(lab, "no_bus"); return; }
    g_dbus_connection_set_exit_on_close(lab->bus, FALSE);
    /* Pin every request and signal to this owner, including emergency STOP.
     * A BlueZ restart must never redirect a pending motion command. */
    lab->owner = bus_owner(lab, BZ);
    if (!lab->owner && lab->setup && !lab->error) start_bluez(lab);
    if (!lab->owner || lab->error) { fail(lab, "no_bluez"); return; }
    if (lab->scan) { scan(lab); return; }

    /* Read-only preflight avoids prompting for an ineligible device. Do not
     * connect until a fresh approval and a second identity check agree. */
    g_autoptr(GVariant) before = objects(lab);
    if (!before || lab->error) return;
    select_device(lab, before, addr);
    if (lab->error) return;
    authorize(lab);
    if (lab->error) return;
    g_autoptr(GVariant) current = objects(lab);
    if (!current || lab->error) return;
    g_autofree char *path = g_steal_pointer(&lab->device);
    g_autofree char *adapter = g_steal_pointer(&lab->adapter);
    g_autofree char *name = g_steal_pointer(&lab->name);
    select_device(lab, current, addr);
    if (lab->error) return;
    if (strcmp(path, lab->device) || strcmp(adapter, lab->adapter) || strcmp(name, lab->name)) {
        fail(lab, "disconnected"); return;
    }
    run(lab, addr, blocks, count);
}

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IONBF, 0);
    struct sigaction sa = {.sa_handler = on_signal};
    sigemptyset(&sa.sa_mask);
    sigaction(SIGINT, &sa, NULL); sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGHUP, &sa, NULL); sigaction(SIGPIPE, &sa, NULL);
    Lab lab = {0};
    Block blocks[MAX_BLOCKS];
    if (argc == 2 && (!strcmp(argv[1], "scan") || !strcmp(argv[1], "setup"))) {
        lab.scan = TRUE;
        lab.setup = !strcmp(argv[1], "setup");
        session(&lab, NULL, NULL, 0);
    } else if (argc == 5 && !strcmp(argv[1], "supervised")) {
        lab.selected_name = argv[3];
        int count = parse(argv[4], blocks);
        if (!address_ok(argv[2])) fail(&lab, "bad_address");
        else if (!count) fail(&lab, "bad_plan");
        else session(&lab, argv[2], blocks, count);
    } else fail(&lab, "protocol");
    cleanup(&lab);
    if (interrupted) fail(&lab, "stopped");
    if (lab.error) { printf("ERROR %s\n", lab.error); return 1; }
    puts("DONE");
    return 0;
}
