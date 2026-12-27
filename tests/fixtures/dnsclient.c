#include <arpa/inet.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int skip_name(const unsigned char *buf, int len, int at) {
    int loops = 0;
    while (at < len && loops < 128) {
        loops++;
        unsigned char l = buf[at];
        if (l == 0) return at + 1;
        if ((l & 0xc0) == 0xc0) return at + 2;
        if ((l & 0xc0) != 0 || l > 63 || at + 1 + l > len) return -1;
        at += 1 + l;
    }
    return -1;
}

int main(int argc, char **argv) {
    if (argc < 3) return 2;
    const char *server = argv[1];
    const char *name = argv[2];
    int qtype = 1;
    if (argc > 3 && strcmp(argv[3], "AAAA") == 0) qtype = 28;
    else if (argc > 3 && strcmp(argv[3], "A") != 0) return 2;
    unsigned char q[512];
    memset(q, 0, sizeof(q));
    int at = 12;
    q[0] = 0x5a; q[1] = 0x5a; q[2] = 0x01; q[3] = 0x00;
    q[5] = 1;
    char tmp[256];
    snprintf(tmp, sizeof(tmp), "%s", name);
    char *labels = tmp;
    while (*labels) {
        char *dot = strchr(labels, '.');
        if (dot) *dot = 0;
        size_t n = strlen(labels);
        if (n == 0 || n > 63 || at + 1 + (int)n + 5 > (int)sizeof(q)) return 3;
        q[at++] = (unsigned char)n;
        memcpy(q + at, labels, n);
        at += (int)n;
        if (!dot) break;
        labels = dot + 1;
    }
    q[at++] = 0;
    q[at++] = (unsigned char)(qtype >> 8);
    q[at++] = (unsigned char)(qtype & 0xff);
    q[at++] = 0; q[at++] = 1;

    struct sockaddr_storage ss;
    socklen_t slen;
    int family;
    memset(&ss, 0, sizeof(ss));
    if (strchr(server, ':')) {
        family = AF_INET6;
        struct sockaddr_in6 *a = (struct sockaddr_in6 *)&ss;
        a->sin6_family = AF_INET6;
        a->sin6_port = htons(53);
        if (inet_pton(AF_INET6, server, &a->sin6_addr) != 1) return 4;
        slen = sizeof(*a);
    } else {
        family = AF_INET;
        struct sockaddr_in *a = (struct sockaddr_in *)&ss;
        a->sin_family = AF_INET;
        a->sin_port = htons(53);
        if (inet_pton(AF_INET, server, &a->sin_addr) != 1) return 4;
        slen = sizeof(*a);
    }
    int s = socket(family, SOCK_DGRAM, 0);
    if (s < 0) return 5;
    if (sendto(s, q, (size_t)at, 0, (struct sockaddr *)&ss, slen) != at) return 6;
    struct pollfd pfd = { .fd = s, .events = POLLIN };
    if (poll(&pfd, 1, 3000) <= 0) return 7;
    unsigned char r[2048];
    int n = (int)recv(s, r, sizeof(r), 0);
    close(s);
    if (n < 12 || r[0] != 0x5a || r[1] != 0x5a) return 8;
    int rcode = r[3] & 0x0f;
    if (rcode != 0) {
        printf("rcode=%d\n", rcode);
        return 9;
    }
    int qd = (r[4] << 8) | r[5];
    int an = (r[6] << 8) | r[7];
    int pos = 12;
    for (int i = 0; i < qd; i++) {
        pos = skip_name(r, n, pos);
        if (pos < 0 || pos + 4 > n) return 10;
        pos += 4;
    }
    int printed = 0;
    for (int i = 0; i < an; i++) {
        pos = skip_name(r, n, pos);
        if (pos < 0 || pos + 10 > n) return 11;
        int type = (r[pos] << 8) | r[pos + 1];
        int rdlen = (r[pos + 8] << 8) | r[pos + 9];
        pos += 10;
        if (pos + rdlen > n) return 12;
        char out[INET6_ADDRSTRLEN];
        if (type == 1 && rdlen == 4) {
            if (inet_ntop(AF_INET, r + pos, out, sizeof(out))) { printf("%s\n", out); printed++; }
        } else if (type == 28 && rdlen == 16) {
            if (inet_ntop(AF_INET6, r + pos, out, sizeof(out))) { printf("%s\n", out); printed++; }
        }
        pos += rdlen;
    }
    return printed > 0 ? 0 : 1;
}
