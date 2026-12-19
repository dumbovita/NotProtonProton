// The loader thread must not patch an image whose dlopen is still running.
#include "../core/macho.c"

#include <pthread.h>
#include <stdio.h>

static atomic_int done;

static void *wait_for_load(void *unused) {
    (void)unused;
    int rc = np_await_load(5000);
    atomic_store(&done, rc == 0 ? 1 : 2);
    return NULL;
}

static int failures;
static void check(int ok, const char *what) {
    printf("  %s %s\n", ok ? "ok  " : "FAIL", what);
    failures += !ok;
}

int main(void) {
    check(np_await_load(0) == 0, "no load running returns at once");

    np_load_begin();
    np_load_begin();
    check(np_await_load(20) == -1, "a load that does not finish times out");

    pthread_t waiter;
    if (pthread_create(&waiter, NULL, wait_for_load, NULL) != 0) return 1;
    np_load_end();
    usleep(50000);
    check(atomic_load(&done) == 0, "one of two loads finishing is not enough");
    np_load_end();
    pthread_join(waiter, NULL);
    check(atomic_load(&done) == 1, "the last load finishing releases the waiter");

    np_load_begin();
    np_await_stop();
    check(np_await_load(5000) == -1, "unloading stops the wait");
    printf("loadwaitcheck: %d failures\n", failures);
    return failures != 0;
}
