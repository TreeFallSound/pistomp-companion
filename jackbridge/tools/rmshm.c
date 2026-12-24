#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

/* Only the driver creates the region, and only when it loads. If it is loaded
   now, an unlink leaves the daemon with nothing to attach to. --force is for
   callers that restart the driver next. */
int
main(int argc, char** argv) {
    int force = argc > 1 && strcmp(argv[1], "--force") == 0;
    /* [J]: do not match the shell that runs pgrep */
    if (!force && system("/usr/bin/pgrep -qf '[J]ackBridgePlugIn.driver'") == 0) {
        fprintf(stderr, "jb-rmshm: the driver is loaded. Run: jackbridge-ctl repair\n");
        return 1;
    }
    shm_unlink("/JackBridge");
    shm_unlink("/jackrouter");
    shm_unlink("/jackrouter2");
    return 0;
}
