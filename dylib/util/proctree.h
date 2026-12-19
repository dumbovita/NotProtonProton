#pragma once
#include <libproc.h>
#include <stdbool.h>
#include <string.h>
#include <unistd.h>

// A pid Steam remembers may belong to an unrelated program by now. True for anything this process
// started, and for a game's wine, which detaches from the run script.
static inline bool np_started_here(pid_t pid) {
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (pid <= 1 || pid == getpid()) return false;
    if (proc_pidpath(pid, path, sizeof(path)) > 0 &&
        (strstr(path, "/notproton/launchers/") || strstr(path, "/notproton/runners/")))
        return true;
    for (int hops = 0; pid > 1 && hops < 32; hops++) {
        struct proc_bsdinfo info;
        if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != (int)sizeof(info)) return false;
        pid = (pid_t)info.pbi_ppid;
        if (pid == getpid()) return true;
    }
    return false;
}
