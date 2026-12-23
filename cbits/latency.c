/* What PipeWire adds after this process's output stream: the figure pw_stream_get_time_n gives the stream's
 * owner, rebuilt from outside (SDL owns ours): driver delay + the port's downstream Latency.
 * One connection per call, on the calling thread. */
#include <math.h>
#include <pipewire/impl.h>
#include <pipewire/extensions/profiler.h>
#include <spa/param/latency-utils.h>
#include <spa/param/profiler.h>
#include <spa/pod/iter.h>
#include <spa/pod/parser.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#pragma GCC diagnostic ignored "-Wunused-parameter" /* PipeWire's callback signatures */

enum { MAX = 1024 };
enum kind { CLIENT, STREAM, PORT }; /* our clients, output streams, output ports */
struct query {
    struct { uint32_t id, owner; enum kind kind; } seen[MAX];
    int n;
    uint32_t profiler_id, node;
    struct spa_latency_info latency;
    double quantum, driver_delay; /* seconds */
    int listed, have_latency, have_clock;
};

static void global(void *data, uint32_t id, uint32_t perm, const char *type, uint32_t version, const struct spa_dict *props) {
    struct query *q = data;
    const char *v, *owner = NULL;
    enum kind kind = CLIENT;
    if (!strcmp(type, PW_TYPE_INTERFACE_Profiler)) q->profiler_id = id;
    if (!props) return;
    if (!strcmp(type, PW_TYPE_INTERFACE_Client)) {
        /* SDL's and this query's: the process has several. */
        if ((v = spa_dict_lookup(props, PW_KEY_SEC_PID)) && atoi(v) == getpid()) owner = v;
    } else if (!strcmp(type, PW_TYPE_INTERFACE_Port)) {
        kind = PORT;
        if ((v = spa_dict_lookup(props, PW_KEY_PORT_DIRECTION)) && !strcmp(v, "out")) owner = spa_dict_lookup(props, PW_KEY_NODE_ID);
    } else if (!strcmp(type, PW_TYPE_INTERFACE_Node)) {
        kind = STREAM;
        if ((v = spa_dict_lookup(props, PW_KEY_MEDIA_CLASS)) && !strcmp(v, "Stream/Output/Audio")) owner = spa_dict_lookup(props, PW_KEY_CLIENT_ID);
    }
    if (owner && q->n < MAX) {
        q->seen[q->n].id = id, q->seen[q->n].owner = atoi(owner), q->seen[q->n++].kind = kind;
    }
}
static const struct pw_registry_events registry_events = {PW_VERSION_REGISTRY_EVENTS, .global = global};

static void done(void *data, uint32_t id, int seq) { ((struct query *)data)->listed = 1; }
static const struct pw_core_events core_events = {PW_VERSION_CORE_EVENTS, .done = done};

static void port_param(void *data, int seq, uint32_t id, uint32_t index, uint32_t next, const struct spa_pod *param) {
    struct query *q = data;
    struct spa_latency_info info;
    if (param && id == SPA_PARAM_Latency && spa_latency_parse(param, &info) >= 0 && info.direction == SPA_DIRECTION_INPUT)
        q->latency = info, q->have_latency = 1;
}
static const struct pw_port_events port_events = {PW_VERSION_PORT_EVENTS, .param = port_param};

/* One record per graph cycle and driver; ours is the one that lists our node. */
static void profile(void *data, const struct spa_pod *pod) {
    struct query *q = data;
    struct spa_pod *o;
    SPA_POD_STRUCT_FOREACH(pod, o) {
        struct spa_pod_prop *p;
        struct spa_fraction rate = {0, 0};
        int64_t duration = 0, delay = 0;
        int ours = 0;
        if (!spa_pod_is_object_type(o, SPA_TYPE_OBJECT_Profiler)) continue;
        SPA_POD_OBJECT_FOREACH((struct spa_pod_object *)o, p) {
            int32_t flags, id;
            const char *name;
            int64_t nsec, position;
            if (p->key == SPA_PROFILER_clock)
                spa_pod_parse_struct(&p->value, SPA_POD_Int(&flags), SPA_POD_Int(&id), SPA_POD_String(&name), SPA_POD_Long(&nsec),
                                     SPA_POD_Fraction(&rate), SPA_POD_Long(&position), SPA_POD_Long(&duration),
                                     SPA_POD_Long(&delay));
            else if ((p->key == SPA_PROFILER_followerBlock || p->key == SPA_PROFILER_driverBlock) &&
                     spa_pod_parse_struct(&p->value, SPA_POD_Int(&id)) >= 0 && (uint32_t)id == q->node)
                ours = 1;
        }
        if (ours && rate.denom) {
            q->quantum = (double)duration * rate.num / rate.denom;
            q->driver_delay = (double)delay * rate.num / rate.denom;
            q->have_clock = 1;
        }
    }
}
static const struct pw_profiler_events profiler_events = {PW_VERSION_PROFILER_EVENTS, .profile = profile};

static int our_client(const struct query *q, uint32_t client) {
    for (int i = 0; i < q->n; i++)
        if (q->seen[i].kind == CLIENT && q->seen[i].id == client) return 1;
    return 0;
}

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

/* A context never destroyed holds PipeWire's libraries and modules loaded: unloading them after every query
 * leaked about 4 KB each time. */
static void keep_loaded(void) {
    pw_init(NULL, NULL); /* counted; SDL does the same */
    struct pw_main_loop *loop = pw_main_loop_new(NULL);
    struct pw_context *context = loop ? pw_context_new(pw_main_loop_get_loop(loop), NULL, 0) : NULL;
    if (context) pw_context_load_module(context, "libpipewire-module-profiler", NULL, NULL);
}

/* Seconds, or NAN if there is no answer within 'timeout': no PipeWire, no stream of ours, or one not running. */
double lf_server_delay(double timeout) {
    struct query *q = calloc(1, sizeof *q);
    struct pw_main_loop *loop = NULL;
    struct pw_context *context = NULL;
    struct pw_core *core = NULL;
    struct pw_registry *registry = NULL;
    struct pw_proxy *port = NULL, *profiler = NULL;
    struct spa_hook core_hook, registry_hook, port_hook, profiler_hook;
    double result = NAN, end = now() + timeout;
    if (!q) return NAN;
    q->node = q->profiler_id = SPA_ID_INVALID;
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, keep_loaded);
    if (!(loop = pw_main_loop_new(NULL)) || !(context = pw_context_new(pw_main_loop_get_loop(loop), NULL, 0)) ||
        !pw_context_load_module(context, "libpipewire-module-profiler", NULL, NULL) ||
        !(core = pw_context_connect(context, NULL, 0)))
        goto out;
    pw_core_add_listener(core, &core_hook, &core_events, q);
    registry = pw_core_get_registry(core, PW_VERSION_REGISTRY, 0);
    pw_registry_add_listener(registry, &registry_hook, &registry_events, q);
    pw_core_sync(core, PW_ID_CORE, 0);
    pw_loop_enter(pw_main_loop_get_loop(loop));
    for (double left; !(q->have_latency && q->have_clock) && (left = end - now()) > 0;) {
        if (pw_loop_iterate(pw_main_loop_get_loop(loop), (int)(left * 1000) + 1) < 0) break;
        if (!q->listed || port) continue;
        for (int i = 0; i < q->n; i++)
            if (q->seen[i].kind == STREAM && our_client(q, q->seen[i].owner)) q->node = q->seen[i].id;
        uint32_t found = SPA_ID_INVALID;
        for (int i = 0; i < q->n; i++)
            if (q->seen[i].kind == PORT && q->seen[i].owner == q->node) found = q->seen[i].id;
        if (found == SPA_ID_INVALID || q->profiler_id == SPA_ID_INVALID) break;
        uint32_t ids[] = {SPA_PARAM_Latency};
        port = pw_registry_bind(registry, found, PW_TYPE_INTERFACE_Port, PW_VERSION_PORT, 0);
        profiler = pw_registry_bind(registry, q->profiler_id, PW_TYPE_INTERFACE_Profiler, PW_VERSION_PROFILER, 0);
        if (!port || !profiler) break;
        pw_port_add_listener((struct pw_port *)port, &port_hook, &port_events, q);
        pw_port_subscribe_params((struct pw_port *)port, ids, 1);
        pw_proxy_add_object_listener(profiler, &profiler_hook, &profiler_events, q);
    }
    pw_loop_leave(pw_main_loop_get_loop(loop));
    if (q->have_latency && q->have_clock)
        result = q->driver_delay + (q->latency.min_quantum + q->latency.max_quantum) / 2 * q->quantum +
                 (q->latency.min_rate + q->latency.max_rate) / 2.0 / 48000 + (q->latency.min_ns + q->latency.max_ns) / 2.0 / 1e9;
out:
    if (port) pw_proxy_destroy(port);
    if (profiler) pw_proxy_destroy(profiler);
    if (registry) pw_proxy_destroy((struct pw_proxy *)registry);
    if (core) pw_core_disconnect(core);
    if (context) pw_context_destroy(context);
    if (loop) pw_main_loop_destroy(loop);
    free(q);
    return result;
}
