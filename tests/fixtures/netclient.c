#include <arpa/inet.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc < 3) return 2;
    int s;
    if (strchr(argv[1], ':') != NULL) {
        struct sockaddr_in6 addr;
        memset(&addr, 0, sizeof(addr));
        addr.sin6_family = AF_INET6;
        addr.sin6_port = htons((unsigned short)atoi(argv[2]));
        if (inet_pton(AF_INET6, argv[1], &addr.sin6_addr) != 1) return 3;
        s = socket(AF_INET6, SOCK_STREAM, 0);
        if (s < 0) return 4;
        if (connect(s, (struct sockaddr *)&addr, sizeof(addr)) != 0) return 5;
    } else {
        struct sockaddr_in addr;
        memset(&addr, 0, sizeof(addr));
        addr.sin_family = AF_INET;
        addr.sin_port = htons((unsigned short)atoi(argv[2]));
        if (inet_pton(AF_INET, argv[1], &addr.sin_addr) != 1) return 3;
        s = socket(AF_INET, SOCK_STREAM, 0);
        if (s < 0) return 4;
        if (connect(s, (struct sockaddr *)&addr, sizeof(addr)) != 0) return 5;
    }
    const char *req = "GET / HTTP/1.0\r\n\r\n";
    if (write(s, req, strlen(req)) < 0) return 6;
    char buf[512];
    int total = 0;
    for (;;) {
        int n = (int)read(s, buf + total, sizeof(buf) - 1 - (size_t)total);
        if (n <= 0) break;
        total += n;
        if (total >= (int)sizeof(buf) - 1) break;
    }
    buf[total] = 0;
    if (strstr(buf, "pong")) {
        printf("pong\n");
        return 0;
    }
    printf("response=%s\n", buf);
    return 1;
}
