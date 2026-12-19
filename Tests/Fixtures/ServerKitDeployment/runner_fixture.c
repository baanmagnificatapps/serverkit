#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc != 2)
        return 64;
    if (!strcmp(argv[1], "environment")) {
        printf("environment=%s inherited=%s\n", getenv("SERVERKIT_ENV"),
               getenv("SKD_TEST_PARENT_ONLY") ?: "absent");
        return 0;
    }
    if (!strcmp(argv[1], "service-environment")) {
        printf("service_value=%s shell_text=%s\n", getenv("SERVICE_VALUE") ?: "absent",
               getenv("SHELL_TEXT") ?: "absent");
        fflush(stdout);
    }
    if (!strcmp(argv[1], "ignore-term"))
        signal(SIGTERM, SIG_IGN);
    if (!strcmp(argv[1], "noise")) {
        char buffer[8192];
        memset(buffer, 'x', sizeof(buffer));
        for (;;)
            if (write(STDOUT_FILENO, buffer, sizeof(buffer)) < 0)
                return 1;
    }
    if (!strcmp(argv[1], "fail-once")) {
        if (access(".fixture-failed-once", F_OK) != 0) {
            FILE *marker = fopen(".fixture-failed-once", "w");
            if (!marker)
                return 70;
            fclose(marker);
            sleep(1);
            return 42;
        }
        puts("fixture recovered");
        fflush(stdout);
    }
    puts("fixture ready");
    fflush(stdout);
    for (;;)
        pause();
}
