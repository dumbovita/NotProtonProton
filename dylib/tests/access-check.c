#include "../hooks/hook_access.c"
#include "../util/file.c"

#include <IOKit/hid/IOHIDKeys.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

int   np_log_level = 0;
FILE *np_log_file  = NULL;

static int failures, ax_asks, post_asks;

static void check(int ok, const char *what) {
    printf("  %s  %s\n", ok ? "ok  " : "FAIL", what);
    if (!ok) failures++;
}

static int yes(void) { return 1; }
static int no(void) { return 0; }
static void count_ax(void) { ax_asks++; }
static void count_post(void) { post_asks++; }

static dispatch_semaphore_t noticed;
static atomic_int notices, notice_granted;
static void count_notice(int granted) {
    atomic_store(&notice_granted, granted);
    atomic_fetch_add(&notices, 1);
    dispatch_semaphore_signal(noticed);
}

static int wait_notice(void) {
    return dispatch_semaphore_wait(noticed, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0;
}

static void install(int (*ax)(void), int (*post)(void)) {
    g_ax.granted = ax;
    g_post.granted = post;
    atomic_store(&g_installed, 0);
    np_hooks_access_install();
}

static int hooked(int from, int to) {
    for (int h = from; h <= to; h++)
        if (!g_hooks[h].orig) return 0;
    return 1;
}

static int none_hooked(void) {
    for (int h = 0; h < H_COUNT; h++)
        if (g_hooks[h].orig) return 0;
    return 1;
}

static void nothing(void *unused) { (void)unused; }

static void flush_asks(void) {
    if (g_ask_queue) dispatch_sync_f(g_ask_queue, NULL, nothing);
}

typedef void *(*fn_create)(CFAllocatorRef, CFDictionaryRef);
typedef void *(*fn_create_opts)(CFAllocatorRef, CFDictionaryRef, IOOptionBits);

static void create_devices(void) {
    static const uint8_t desc[] = { 0x05, 0x01, 0x09, 0x05, 0xa1, 0x01, 0x05, 0x09, 0x19, 0x01,
                                    0x29, 0x08, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x08,
                                    0x81, 0x02, 0xc0 };
    CFDataRef d = CFDataCreate(NULL, desc, sizeof desc);
    const void *k[] = { CFSTR(kIOHIDReportDescriptorKey) }, *v[] = { d };
    CFDictionaryRef props = CFDictionaryCreate(NULL, k, v, 1, &kCFTypeDictionaryKeyCallBacks,
                                               &kCFTypeDictionaryValueCallBacks);
    // These return NULL without the HID entitlement.
    void *a = ((fn_create)dlsym(RTLD_DEFAULT, "IOHIDUserDeviceCreate"))(NULL, props);
    void *b = ((fn_create_opts)dlsym(RTLD_DEFAULT, "IOHIDUserDeviceCreateWithProperties"))(NULL, props, 0);
    void *c = ((fn_create_opts)dlsym(RTLD_DEFAULT, "IOHIDUserDeviceCreateWithOptions"))(NULL, props, 0);
    if (a) CFRelease(a);
    if (b) CFRelease(b);
    if (c) CFRelease(c);
    CFRelease(props);
    CFRelease(d);
}

static void post_events(void) {
    // A null event doesn't reach any other app.
    CGEventRef e = CGEventCreate(NULL);
    CGEventPostToPid(getpid(), e);
    CGEventPost(kCGSessionEventTap, e);
    CFRelease(e);
}

static void put(const char *path, const char *text) {
    FILE *f = fopen(path, "w");
    if (!f) { perror(path); exit(1); }
    fputs(text, f);
    fclose(f);
}

// The notice in the user's language, whatever Steam's own bundle offers.
static void check_translations(void) {
    char home[] = "/tmp/access-check.XXXXXX", cmd[512], path[512];
    if (!mkdtemp(home)) { perror("mkdtemp"); exit(1); }
    setenv("HOME", home, 1);
    check(!app_translations(), "English without the app");
    np_support_path(path, sizeof(path), home, "");
    snprintf(cmd, sizeof(cmd), "mkdir -p '%s' '%s/An App.app/Contents/Resources/xx.lproj' '%s/An App.app/Contents/MacOS'",
             path, home, home);
    if (system(cmd)) exit(1);
    np_support_path(path, sizeof(path), home, "app-executable");
    snprintf(cmd, sizeof(cmd), "%s/An App.app/Contents/MacOS/NotProtonApp", home);
    put(path, cmd);
    snprintf(path, sizeof(path), "%s/An App.app/Contents/Info.plist", home);
    put(path, "<plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>a.b</string>"
              "<key>CFBundleLocalizations</key><array><string>xx</string></array></dict></plist>");
    snprintf(path, sizeof(path), "%s/An App.app/Contents/Resources/xx.lproj/Localizable.strings", home);
    put(path, "\"Not Now\" = \"Later\";\n");
    CFBundleRef tr = app_translations();
    CFStringRef has = localized(tr, CFSTR("Not Now")), lacks = localized(tr, CFSTR("Open Settings"));
    check(CFEqual(has, CFSTR("Later")), "the app's translation");
    check(CFEqual(lacks, CFSTR("Open Settings")), "and English for a text it lacks");
    CFRelease(has);
    CFRelease(lacks);
    if (tr) CFRelease(tr);
    snprintf(cmd, sizeof(cmd), "rm -rf '%s'", home);
    if (system(cmd)) exit(1);
}

int main(void) {
    g_ax.ask = count_ax;
    g_post.ask = count_post;
    g_ax.notice = count_notice;
    g_notice_delay = 0;
    noticed = dispatch_semaphore_create(0);

    puts("== the notice speaks the user's language ==");
    check_translations();

    puts("== both granted: nothing is hooked ==");
    install(yes, yes);
    check(none_hooked(), "no hook goes in");

    puts("== Accessibility granted: only the event posts are hooked ==");
    install(yes, no);
    check(hooked(H_POST, H_TAP_POST), "the four event posts");
    check(!g_hooks[H_CREATE].orig && !g_hooks[H_CREATE_PROPS].orig && !g_hooks[H_CREATE_OPTS].orig,
          "not the virtual controller calls");

    puts("== nothing granted: the rest go in, none twice ==");
    void *post_orig = g_hooks[H_POST].orig;
    install(no, no);
    check(hooked(H_CREATE, H_CREATE_OPTS), "the three IOHIDUserDevice creators");
    check(g_hooks[H_POST].orig == post_orig, "CGEventPost keeps its first original");

    puts("== each permission is asked for once, by the call that needs it ==");
    flush_asks();
    check(ax_asks == 0 && post_asks == 0, "nothing is asked at start");
    create_devices();
    flush_asks();
    check(ax_asks == 1 && post_asks == 0, "a virtual controller asks for Accessibility");
    check(wait_notice() && !atomic_load(&notice_granted), "and tells the user when it is still missing");
    create_devices();
    flush_asks();
    check(ax_asks == 1, "and only the first time");
    post_events();
    post_events();
    flush_asks();
    check(post_asks == 1 && ax_asks == 1, "CGEventPost and CGEventPostToPid ask for PostEvent once");
    usleep(200000);
    check(atomic_load(&notices) == 1, "PostEvent shows no notice and Accessibility only one");

    puts("== a grant after the request says to restart Steam ==");
    g_ax.granted = yes;
    ask_now(&g_ax);
    check(wait_notice() && atomic_load(&notice_granted), "the notice knows it was granted");

    puts("== the missing-permission notice shows once, until a grant ==");
    char home[] = "/tmp/access-once.XXXXXX", support[512], cmd[600];
    if (!mkdtemp(home)) { perror("mkdtemp"); exit(1); }
    setenv("HOME", home, 1);
    np_support_path(support, sizeof(support), home, "");
    snprintf(cmd, sizeof(cmd), "mkdir -p '%s'", support);
    if (system(cmd)) exit(1);
    g_ax.granted = no;
    int seen = atomic_load(&notices);
    notice_now(&g_ax);
    check(atomic_load(&notices) == seen + 1, "the first time it shows");
    notice_now(&g_ax);
    check(atomic_load(&notices) == seen + 1, "the next Steam start it stays away");
    g_ax.granted = yes;
    notice_now(&g_ax);
    check(atomic_load(&notices) == seen + 2, "a grant still says to restart Steam");
    g_ax.granted = no;
    notice_now(&g_ax);
    check(atomic_load(&notices) == seen + 3, "and a later loss of the permission shows it again");
    while (dispatch_semaphore_wait(noticed, DISPATCH_TIME_NOW) == 0) {}
    snprintf(cmd, sizeof(cmd), "rm -rf '%s'", home);
    if (system(cmd)) exit(1);

    if (failures) return 1;
    puts("\n==> access-check: the hooks install only where needed, pass calls through and ask once");
    return 0;
}
