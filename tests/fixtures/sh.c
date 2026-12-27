/* Minimal `/bin/sh -c CMD` shim for scratch healthcheck tests. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc < 3 || strcmp(argv[1], "-c") != 0) return 127;
    char *cmd = strdup(argv[2]);
    if (!cmd) return 127;
    char *args[128];
    int n = 0;
    char *save = NULL;
    for (char *tok = strtok_r(cmd, " \t", &save); tok && n < 126; tok = strtok_r(NULL, " \t", &save)) {
        args[n++] = tok;
    }
    args[n] = NULL;
    if (n == 0) return 0;
    execvp(args[0], args);
    perror(args[0]);
    return 127;
}
