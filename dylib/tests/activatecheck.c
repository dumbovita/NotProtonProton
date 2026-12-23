#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>
#include <objc/runtime.h>
#include <objc/message.h>

int   np_log_level = -1;
FILE *np_log_file  = NULL;

int np_hooks_env_lists_label(const char *var, const char *label) {
    (void)var; (void)label;
    return 0;
}

#include "../hooks/hook_activate.c"
#include "../util/proctree.h"

static int failures;
static int handoffs;
static id fake_owner;
static int fake_pid;

static void check(int ok, const char *what) {
    if (!ok) {
        printf("FAIL %s\n", what);
        failures++;
    }
}

static void fake_did_become_active(id self, SEL cmd, id note) {
    handoffs++;
}

static id fake_menu_bar_owner(id self, SEL cmd) { return fake_owner; }
static int fake_process_identifier(id self, SEL cmd) { return fake_pid; }

static id msg(id obj, const char *sel) {
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel_registerName(sel));
}

static Class make_class(const char *name, const char *sel, IMP imp, const char *types) {
    Class cls = objc_allocateClassPair(objc_getClass("NSObject"), name, 0);
    class_addMethod(cls, sel_registerName(sel), imp, types);
    objc_registerClassPair(cls);
    return cls;
}

static void become_active(id delegate) {
    ((void (*)(id, SEL, id))objc_msgSend)(delegate, sel_registerName("applicationDidBecomeActive:"), nil);
}

static void menu_bar_owner(id workspace, id owner, int pid) {
    fake_owner = owner;
    fake_pid = pid;
    ((void (*)(id, SEL, id, id, id, void *))objc_msgSend)(
        (id)np_watcher, sel_registerName("observeValueForKeyPath:ofObject:change:context:"),
        (id)CFSTR("menuBarOwningApplication"), workspace, nil, NULL);
}

static int pointer_calls, pointer_off;
static void fake_find_cursor(int game) { pointer_calls++; pointer_off = game; }

static id fake_launcher;
static void *(*saved_get_class)(const char *);

static id mock_apps_for_bundle(id self, SEL cmd, id bid) {
    const char *b = ((const char *(*)(id, SEL))objc_msgSend)(bid, sel_registerName("UTF8String"));
    id objs[1] = { fake_launcher };
    int hit = strcmp(b, "com.notproton.launcher.4242") == 0;
    return ((id (*)(id, SEL, const id *, unsigned long))objc_msgSend)(
        (id)objc_getClass("NSArray"), sel_registerName("arrayWithObjects:count:"), objs, hit ? 1 : 0);
}

static Class mock_running_app_cls;

static char g_tmp[] = "/tmp/np-activate-XXXXXX";
static pid_t runner_pids[2];
static long runner_policies[2];

static id mock_running_apps(id self, SEL cmd) {
    (void)self; (void)cmd;
    id objs[2];
    for (int i = 0; i < 2; i++) {
        objs[i] = msg(msg((id)objc_getClass("MockRunnerApp"), "alloc"), "init");
        object_setIvar(objs[i], class_getInstanceVariable(object_getClass(objs[i]), "i"), (id)(intptr_t)i);
    }
    return ((id (*)(id, SEL, const id *, unsigned long))objc_msgSend)(
        (id)objc_getClass("NSArray"), sel_registerName("arrayWithObjects:count:"), objs, 2);
}

static int runner_index(id app) {
    return (int)(intptr_t)object_getIvar(app, class_getInstanceVariable(object_getClass(app), "i"));
}

static int mock_app_pid(id self, SEL cmd) { (void)cmd; return runner_pids[runner_index(self)]; }
static long mock_app_policy(id self, SEL cmd) { (void)cmd; return runner_policies[runner_index(self)]; }
static id mock_shared_workspace(id self, SEL cmd) { (void)cmd; return self; }

// This test under another path, standing in for a game's own wine.
static pid_t spawn_runner(const char *self_path, const char *app_id) {
    char bin[512], cmd[2048];
    snprintf(bin, sizeof(bin), "%s/notproton/launchers/%s/runner/wine", g_tmp, app_id);
    // Removed first: macOS kills a program that was written over one that already ran.
    snprintf(cmd, sizeof(cmd), "mkdir -p '%s/notproton/launchers/%s/runner' && rm -f '%s' && cp '%s' '%s'",
             g_tmp, app_id, bin, self_path, bin);
    if (system(cmd) != 0) return -1;
    pid_t pid;
    char *argv[] = { bin, "wait", NULL };
    return posix_spawn(&pid, bin, NULL, NULL, argv, NULL) == 0 ? pid : -1;
}

static void *test_get_class(const char *name) {
    if (strcmp(name, "NSWorkspace") == 0)
        return (void *)objc_getClass("MockWorkspace");
    if (strcmp(name, "NSRunningApplication") == 0)
        return (void *)mock_running_app_cls;
    return saved_get_class(name);
}


// A stand-in for the run script's `open -n -W -a <app>`, as a child of this process.
static pid_t spawn_open(const char *bundle_id) {
    char app[256], cmd[512];
    snprintf(app, sizeof(app), "%s/%s.app", g_tmp, bundle_id);
    snprintf(cmd, sizeof(cmd), "mkdir -p '%s/Contents' && /usr/libexec/PlistBuddy -c "
             "'Add :CFBundleIdentifier string %s' '%s/Contents/Info.plist' >/dev/null",
             app, bundle_id, app);
    if (system(cmd) != 0) return -1;
    pid_t pid;
    char *argv[] = { "/bin/sh", "-c", "sleep 5", "open", "-n", "-W", "-a", app, NULL };
    return posix_spawn(&pid, argv[0], NULL, NULL, argv, NULL) == 0 ? pid : -1;
}

static void reap(pid_t pid) {
    if (pid > 0) { kill(pid, SIGKILL); waitpid(pid, NULL, 0); }
}

static id resolve(pid_t pid) {
    return ((id (*)(id, SEL, pid_t))objc_msgSend)((id)objc_getClass("NSRunningApplication"),
        sel_registerName("runningApplicationWithProcessIdentifier:"), pid);
}

// Steam's Stop falls back to SIGTERM, which must not reach a program that only reused the pid.
static void check_started_here(void) {
    int out[2];
    pid_t kid, grandkid = 0;
    char *argv[] = { "/bin/sh", "-c", "sleep 5 & echo $!; wait", NULL };
    posix_spawn_file_actions_t actions;
    if (pipe(out) != 0) { check(0, "a pipe for the child"); return; }
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions, out[1], STDOUT_FILENO);
    int rc = posix_spawn(&kid, argv[0], &actions, NULL, argv, NULL);
    posix_spawn_file_actions_destroy(&actions);
    check(rc == 0, "a child starts");
    if (rc != 0) return;
    char line[32] = "";
    if (read(out[0], line, sizeof(line) - 1) > 0) grandkid = atoi(line);
    check(np_started_here(kid), "a child may be stopped");
    check(grandkid > 0 && np_started_here(grandkid), "so may a child's child");
    check(!np_started_here(getpid()), "but never this process");
    check(!np_started_here(getppid()), "or one it didn't start");
    check(!np_started_here(1) && !np_started_here(0) && !np_started_here(-1), "or launchd or a group");
    if (grandkid > 0) kill(grandkid, SIGKILL);
    reap(kid);
    close(out[0]);
    close(out[1]);
}

int main(int argc, char **argv) {
    if (argc > 1) return (int)sleep(20);
    check_started_here();

    Class delegate_cls = make_class("VGUIApplicationDelegate", "applicationDidBecomeActive:",
                                    (IMP)fake_did_become_active, "v@:@");
    Class app_cls = make_class("FakeRunningApplication", "processIdentifier",
                               (IMP)fake_process_identifier, "i@:");
    Class ws_cls = make_class("FakeWorkspace", "menuBarOwningApplication",
                              (IMP)fake_menu_bar_owner, "@@:");

    id delegate = msg(msg((id)delegate_cls, "alloc"), "init");
    id app = msg(msg((id)app_cls, "alloc"), "init");
    id workspace = msg(msg((id)ws_cls, "alloc"), "init");

    np_find_cursor = fake_find_cursor;
    np_hooks_activate_install();
    np_activate_install_main(NULL);
    check(orig_did_become_active != NULL && np_watcher != NULL,
          "the hook installs on VGUIApplicationDelegate");

    fake_owner = app;
    fake_pid = getpid();
    np_menu_bar_sync(workspace);
    become_active(delegate);
    check(handoffs == 0, "a menu bar click is skipped when Steam already owned the menu bar at install");

    fake_pid = getpid() + 1;
    np_menu_bar_sync(workspace);
    become_active(delegate);
    check(handoffs == 1, "the first activation hands off when another app owned the menu bar at install");

    become_active(delegate);
    check(handoffs == 1, "an activation while Steam kept the menu bar is skipped");

    menu_bar_owner(workspace, app, getpid());
    become_active(delegate);
    check(handoffs == 1, "Steam owning the menu bar again does not count");

    menu_bar_owner(workspace, app, getpid() + 1);
    become_active(delegate);
    check(handoffs == 2, "an activation after another app took the menu bar hands off");

    become_active(delegate);
    check(handoffs == 2, "the next menu bar click is skipped again");

    menu_bar_owner(workspace, nil, 0);
    become_active(delegate);
    check(handoffs == 3, "an activation after nobody owned the menu bar hands off");

    check(mkdtemp(g_tmp) != NULL, "a scratch folder for the stand-in apps");
    check(pointer_calls > 0, "the shaken pointer is set once at install");
    // The real workspace was read there, and a game may be in front on this Mac.
    np_game_in_front = -1;
    pointer_calls = 0;
    menu_bar_owner(workspace, app, getpid());
    menu_bar_owner(workspace, nil, 0);
    check(pointer_calls == 1 && !pointer_off, "without a game it's the user's setting, sent once");
    pid_t front = spawn_runner(argv[0], "10");
    menu_bar_owner(workspace, app, front);
    menu_bar_owner(workspace, app, front);
    check(pointer_calls == 2 && pointer_off, "it's turned off once when a game takes the menu bar");
    menu_bar_owner(workspace, app, getpid());
    check(pointer_calls == 3 && !pointer_off, "and restored when the game loses it");
    menu_bar_owner(workspace, app, front);
    reap(front);
    menu_bar_owner(workspace, nil, 0);
    check(pointer_calls == 5 && !pointer_off, "also when the game is killed");
    np_activate_restore();
    check(pointer_calls == 5, "Steam quitting without a game in front changes nothing");
    front = spawn_runner(argv[0], "10");
    menu_bar_owner(workspace, app, front);
    np_activate_restore();
    check(pointer_calls == 7 && !pointer_off, "and Steam quitting behind a game restores it");
    reap(front);

    // --- NSRunningApplication Big Picture resume tests ---
    check(orig_running_app != NULL, "runningApplicationWithProcessIdentifier: is hooked");

    check(resolve(0) == nil, "pid 0 resolves to nothing");
    check(resolve(-1) == nil, "a negative pid resolves to nothing");

    mock_running_app_cls = objc_allocateClassPair(objc_getClass("NSObject"), "MockRunningApp", 0);
    class_addMethod(object_getClass((id)mock_running_app_cls),
                    sel_registerName("runningApplicationsWithBundleIdentifier:"),
                    (IMP)mock_apps_for_bundle, "@@:@");
    objc_registerClassPair(mock_running_app_cls);
    fake_launcher = msg(msg((id)objc_getClass("NSObject"), "alloc"), "init");
    saved_get_class = np_get_class;
    np_get_class = test_get_class;

    check(resolve(getpid()) == nil, "a process with no children resolves to nothing");
    pid_t kid = spawn_open("com.notproton.launcher.4242");
    check(resolve(getpid()) == fake_launcher, "a run script resolves to the launcher it opened");
    np_running_app_plain = 1;
    check(resolve(getpid()) == nil, "but not while Steam stops the game");
    np_running_app_plain = 0;
    reap(kid);
    kid = spawn_open("com.notproton.launcher.999");
    check(resolve(getpid()) == nil, "a launcher that isn't running resolves to nothing");
    reap(kid);
    kid = spawn_open("com.example.game");
    check(resolve(getpid()) == nil, "an app that isn't a NotProton launcher is not taken");
    reap(kid);

    Class ws_mock = objc_allocateClassPair(objc_getClass("NSObject"), "MockWorkspace", 0);
    class_addMethod(object_getClass((id)ws_mock), sel_registerName("sharedWorkspace"), (IMP)mock_shared_workspace, "@@:");
    class_addMethod(object_getClass((id)ws_mock), sel_registerName("runningApplications"), (IMP)mock_running_apps, "@@:");
    objc_registerClassPair(ws_mock);
    Class app_mock = objc_allocateClassPair(objc_getClass("NSObject"), "MockRunnerApp", 0);
    class_addIvar(app_mock, "i", sizeof(id), 3, "^v");
    class_addMethod(app_mock, sel_registerName("processIdentifier"), (IMP)mock_app_pid, "i@:");
    class_addMethod(app_mock, sel_registerName("activationPolicy"), (IMP)mock_app_policy, "q@:");
    objc_registerClassPair(app_mock);
    kid = spawn_runner(argv[0], "7");
    runner_pids[0] = kid; runner_policies[0] = 1;
    runner_pids[1] = kid; runner_policies[1] = 0;
    id game = resolve(getpid());
    check(game && runner_index(game) == 1, "the game's regular app is taken, not the hidden steam.exe");
    game = np_game_app(NULL, time(NULL) - 10);
    check(game && runner_index(game) == 1, "a game that just started is found to bring forward");
    check(np_game_app(NULL, time(NULL) + 10) == NULL, "a game from before this launch is not");
    runner_policies[1] = 1;
    check(resolve(getpid()) == nil, "a game without a window yet resolves to nothing");
    runner_policies[1] = 0;
    runner_pids[1] = getpid();
    check(resolve(getpid()) == nil, "a regular app that runs from elsewhere is not taken");
    reap(kid);
    np_get_class = saved_get_class;

    if (failures) {
        printf("==> activatecheck: %d check(s) failed\n", failures);
        return 1;
    }
    printf("==> activatecheck: Steam hands off after losing the menu bar, skips menu bar clicks, and resolves running applications for Big Picture resume\n");
    return 0;
}
