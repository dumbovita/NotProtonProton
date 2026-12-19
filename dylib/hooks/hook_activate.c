// Stops Steam from rudely stealing focus
#include "hooks.h"
#include "../util/log.h"

#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <libproc.h>
#include <mach-o/dyld.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

typedef void (*fn_did_become_active)(void *self, void *cmd, void *note);
typedef void *(*fn_running_app)(void *self, void *cmd, pid_t pid);

static void *(*np_get_class)(const char *);
static void *(*np_sel)(const char *);
static void *np_msg_send;
static fn_did_become_active orig_did_become_active;
static fn_running_app orig_running_app;
static void *np_watcher;
static int np_menu_bar_lost;
static int np_vgui_seen;
static int np_running_app_hooked;

static void *np_msg(void *obj, const char *sel) {
    return ((void *(*)(void *, void *))np_msg_send)(obj, np_sel(sel));
}

static int np_owns_menu_bar(void *workspace) {
    void *owner = np_msg(workspace, "menuBarOwningApplication");
    return owner && ((int (*)(void *, void *))np_msg_send)(owner, np_sel("processIdentifier")) == getpid();
}

static void np_menu_bar_sync(void *workspace) {
    __atomic_store_n(&np_menu_bar_lost, !np_owns_menu_bar(workspace), __ATOMIC_RELEASE);
}

static void np_menu_bar_owner_changed(void *self, void *cmd, void *path, void *workspace,
                                      void *change, void *context) {
    (void)self; (void)cmd; (void)path; (void)change; (void)context;
    if (!np_owns_menu_bar(workspace))
        __atomic_store_n(&np_menu_bar_lost, 1, __ATOMIC_RELEASE);
}

static void np_hook_did_become_active(void *self, void *cmd, void *note) {
    if (!__atomic_exchange_n(&np_menu_bar_lost, 0, __ATOMIC_ACQ_REL)) {
        NP_LOG("[activate] skipped, Steam kept the menu bar so this was a menu bar click");
        return;
    }
    orig_did_become_active(self, cmd, note);
}

// The app after -a on a process's command line.
static int np_open_app_path(pid_t pid, char *out, size_t cap) {
    int mib[3] = { CTL_KERN, KERN_PROCARGS2, pid };
    size_t size = 0;
    if (sysctl(mib, 3, NULL, &size, NULL, 0) != 0 || size <= sizeof(int))
        return 0;
    char *args = malloc(size);
    if (!args || sysctl(mib, 3, args, &size, NULL, 0) != 0 || size <= sizeof(int)) {
        free(args);
        return 0;
    }

    // argc, the executable path, padding, then argv
    int argc, found = 0;
    memcpy(&argc, args, sizeof(argc));
    char *p = args + sizeof(int), *end = args + size;
    p += strnlen(p, (size_t)(end - p));
    while (p < end && !*p) p++;
    const char *prev = "";
    for (int i = 0; i < argc && p < end && !found; i++) {
        size_t len = strnlen(p, (size_t)(end - p));
        if (strcmp(prev, "-a") == 0 && len < cap && p + len < end) {
            memcpy(out, p, len + 1);
            found = 1;
        }
        prev = p;
        p += len + 1;
    }
    free(args);
    return found;
}

// The script's child is a hidden steam.exe. The game detaches from it and has no bundle id, but
// both run the wine in the game's own runner folder, where only the game is a regular app.
static void *np_runner_app(pid_t kid) {
    char want[PROC_PIDPATHINFO_MAXSIZE], path[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(kid, want, sizeof(want)) <= 0)
        return NULL;
    const char *dir = strstr(want, "/launchers/");
    if (!dir || !strstr(dir, "/runner/"))
        return NULL;
    void *ws_cls = np_get_class("NSWorkspace");
    void *workspace = ws_cls ? np_msg(ws_cls, "sharedWorkspace") : NULL;
    void *apps = workspace ? np_msg(workspace, "runningApplications") : NULL;
    unsigned long n = apps ? ((unsigned long (*)(void *, void *))np_msg_send)(apps, np_sel("count")) : 0;
    for (unsigned long i = 0; i < n; i++) {
        void *app = ((void *(*)(void *, void *, unsigned long))np_msg_send)(apps, np_sel("objectAtIndex:"), i);
        // 0 is NSApplicationActivationPolicyRegular
        if (((long (*)(void *, void *))np_msg_send)(app, np_sel("activationPolicy")) != 0)
            continue;
        pid_t pid = ((int (*)(void *, void *))np_msg_send)(app, np_sel("processIdentifier"));
        if (pid > 0 && proc_pidpath(pid, path, sizeof(path)) > 0 && strcmp(path, want) == 0)
            return app;
    }
    NP_LOG("[activate] the game under %s has no window yet", dir);
    return NULL;
}

// Steam tracks the run script. It runs the game's wine itself, or starts it with
// open -n -W -a <launcher>.
static void *np_launcher_app(pid_t pid) {
    pid_t kids[16];
    int n = proc_listchildpids(pid, kids, (int)sizeof(kids));
    for (int k = 0; k < n && k < 16; k++) {
        void *game = np_runner_app(kids[k]);
        if (game)
            return game;
        char path[1024];
        if (!np_open_app_path(kids[k], path, sizeof(path)))
            continue;
        void *str = ((void *(*)(void *, void *, const char *))np_msg_send)(
            np_get_class("NSString"), np_sel("stringWithUTF8String:"), path);
        void *bundle = str ? ((void *(*)(void *, void *, void *))np_msg_send)(
            np_get_class("NSBundle"), np_sel("bundleWithPath:"), str) : NULL;
        void *bid = bundle ? np_msg(bundle, "bundleIdentifier") : NULL;
        const char *b = bid ? ((const char *(*)(void *, void *))np_msg_send)(bid, np_sel("UTF8String")) : NULL;
        if (!b || strncmp(b, "com.notproton.launcher.", 23) != 0)
            continue;
        void *apps = ((void *(*)(void *, void *, void *))np_msg_send)(
            np_get_class("NSRunningApplication"), np_sel("runningApplicationsWithBundleIdentifier:"), bid);
        void *app = apps ? np_msg(apps, "firstObject") : NULL;
        if (app)
            return app;
    }
    return NULL;
}

_Thread_local int np_running_app_plain;

static void *np_hook_running_app(void *self, void *cmd, pid_t pid) {
    void *app = orig_running_app ? orig_running_app(self, cmd, pid) : NULL;
    if (app || pid <= 1 || np_running_app_plain)
        return app;
    app = np_launcher_app(pid);
    if (app)
        NP_LOG("[activate] pid %d is a run script, resolved to its game", pid);
    return app;
}

static void np_activate_hook_running_app(void) {
    if (__atomic_exchange_n(&np_running_app_hooked, 1, __ATOMIC_ACQ_REL))
        return;

    void *(*get_class_method)(void *, void *) = dlsym(RTLD_DEFAULT, "class_getClassMethod");
    void *(*set_imp)(void *, void *)          = dlsym(RTLD_DEFAULT, "method_setImplementation");
    if (!get_class_method || !set_imp) {
        NP_WARN("[activate] class_getClassMethod or method_setImplementation unavailable");
        return;
    }

    void *app_cls = np_get_class("NSRunningApplication");
    if (!app_cls) {
        NP_WARN("[activate] NSRunningApplication not found");
        return;
    }

    void *method = get_class_method(app_cls, np_sel("runningApplicationWithProcessIdentifier:"));
    if (!method) {
        NP_WARN("[activate] runningApplicationWithProcessIdentifier: not found");
        return;
    }

    orig_running_app = (fn_running_app)set_imp(method, (void *)np_hook_running_app);
    NP_LOG("[activate] NSRunningApplication runningApplicationWithProcessIdentifier: hooked");
}

static void np_activate_install_main(void *unused) {
    (void)unused;
    np_activate_hook_running_app();
    void *(*alloc_pair)(void *, const char *, size_t) = dlsym(RTLD_DEFAULT, "objc_allocateClassPair");
    void (*register_pair)(void *) = dlsym(RTLD_DEFAULT, "objc_registerClassPair");
    int (*add_method)(void *, void *, void *, const char *) = dlsym(RTLD_DEFAULT, "class_addMethod");
    void *(*get_method)(void *, void *) = dlsym(RTLD_DEFAULT, "class_getInstanceMethod");
    void *(*set_imp)(void *, void *) = dlsym(RTLD_DEFAULT, "method_setImplementation");
    if (!alloc_pair || !register_pair || !add_method || !get_method || !set_imp) {
        NP_WARN("[activate] objc class functions unavailable, not hooked");
        return;
    }

    void *delegate = np_get_class("VGUIApplicationDelegate");
    void *method = delegate ? get_method(delegate, np_sel("applicationDidBecomeActive:")) : NULL;
    void *ws_cls = np_get_class("NSWorkspace");
    void *workspace = ws_cls ? np_msg(ws_cls, "sharedWorkspace") : NULL;
    if (!method || !workspace) {
        NP_WARN("[activate] VGUIApplicationDelegate or NSWorkspace not found, not hooked");
        return;
    }

    void *watcher_cls = alloc_pair(np_get_class("NSObject"), "NPActivateWatcher", 0);
    if (!watcher_cls) {
        NP_WARN("[activate] cannot create the menu bar watcher, not hooked");
        return;
    }
    add_method(watcher_cls, np_sel("observeValueForKeyPath:ofObject:change:context:"),
               (void *)np_menu_bar_owner_changed, "v@:@@@^v");
    register_pair(watcher_cls);
    np_watcher = np_msg(np_msg(watcher_cls, "alloc"), "init");
    ((void (*)(void *, void *, void *, CFStringRef, unsigned long, void *))np_msg_send)(
        workspace, np_sel("addObserver:forKeyPath:options:context:"), np_watcher,
        CFSTR("menuBarOwningApplication"), 0, NULL);
    np_menu_bar_sync(workspace);

    orig_did_become_active = (fn_did_become_active)set_imp(method, (void *)np_hook_did_become_active);
    NP_LOG("[activate] hooked");
}

static void np_activate_image_added(const struct mach_header *mh, intptr_t slide) {
    (void)slide;
    Dl_info di;
    if (!dladdr(mh, &di) || !di.dli_fname)
        return;
    const char *base = strrchr(di.dli_fname, '/');
    if (strcmp(base ? base + 1 : di.dli_fname, "vgui2_s.dylib") != 0)
        return;
    if (__atomic_exchange_n(&np_vgui_seen, 1, __ATOMIC_ACQ_REL))
        return;
    dispatch_async_f(dispatch_get_main_queue(), NULL, np_activate_install_main);
}

void np_hooks_activate_install(void) {
    if (np_hooks_env_lists_label("NOTPROTON_DISABLE", "activate")) {
        NP_WARN("[activate] DISABLED via NOTPROTON_DISABLE");
        return;
    }

    np_get_class = (void *(*)(const char *))dlsym(RTLD_DEFAULT, "objc_getClass");
    np_sel       = (void *(*)(const char *))dlsym(RTLD_DEFAULT, "sel_registerName");
    np_msg_send  = dlsym(RTLD_DEFAULT, "objc_msgSend");
    if (!np_get_class || !np_sel || !np_msg_send) {
        NP_WARN("[activate] objc runtime unavailable, not hooked");
        return;
    }
    np_activate_hook_running_app();
    _dyld_register_func_for_add_image(np_activate_image_added);
}
