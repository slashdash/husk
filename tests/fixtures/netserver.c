#include <arpa/inet.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc < 2) return 2;
    int ipv6 = 0;
    int arg = 1;
    if (argc > 2 && strcmp(argv[1], "-6") == 0) { ipv6 = 1; arg = 2; }
    int port = atoi(argv[arg]);
    int s;
    if (ipv6) {
        s = socket(AF_INET6, SOCK_STREAM, 0);
        if (s < 0) return 1;
        int yes = 1;
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
        struct sockaddr_in6 addr;
        memset(&addr, 0, sizeof(addr));
        addr.sin6_family = AF_INET6;
        addr.sin6_addr = in6addr_any;
        addr.sin6_port = htons((unsigned short)port);
        if (bind(s, (struct sockaddr *)&addr, sizeof(addr)) != 0) return 1;
    } else {
        s = socket(AF_INET, SOCK_STREAM, 0);
        if (s < 0) return 1;
        int yes = 1;
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
        struct sockaddr_in addr;
        memset(&addr, 0, sizeof(addr));
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_ANY);
        addr.sin_port = htons((unsigned short)port);
        if (bind(s, (struct sockaddr *)&addr, sizeof(addr)) != 0) return 1;
    }
    if (listen(s, 8) != 0) return 1;
    printf("listening %d\n", port);
    fflush(stdout);
    for (;;) {
        int c = accept(s, NULL, NULL);
        if (c < 0) continue;
        if (argc > arg + 1 && strcmp(argv[arg + 1], "--http") == 0) {
            char request[4096];
            ssize_t got = read(c, request, sizeof(request));
            if (got >= 11 && memcmp(request, "GET /large ", 11) == 0) {
                const char *head = "HTTP/1.1 200 OK\r\nContent-Length: 262144\r\nConnection: close\r\n\r\n";
                (void)write(c, head, strlen(head));
                char block[4096];
                memset(block, 'a', sizeof(block));
                for (int i = 0; i < 64; i++) {
                    if (write(c, block, sizeof(block)) != sizeof(block)) break;
                }
                close(c);
                continue;
            }
        }
        const char *msg = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\npong\n";
        (void)write(c, msg, strlen(msg));
        close(c);
    }
}
