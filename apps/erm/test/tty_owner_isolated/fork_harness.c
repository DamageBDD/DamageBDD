/* Exercise the actual Xorg fork path even where AF_UNIX is unavailable. */
#define main erm_tty_owner_main
#include "../../c_src/erm_tty_owner.c"
#undef main

int main(int argc, char **argv) {
    unsigned vt;
    int output = -1, status;
    struct request r = {.magic = MAGIC, .display = 42};
    if (argc != 3 || !tty_number(&vt) || strlen(argv[2]) >= sizeof(r.authority)) return 91;
    r.vt = vt;
    strcpy(r.authority, argv[2]);
    pid_t child = start_xorg(argv[1], &r, &output);
    if (child < 0) return 92;
    long long deadline = now_ms() + 5000;
    for (;;) {
        struct pollfd p = {output, POLLIN, 0};
        char buf[4096];
        if (poll(&p, 1, 100) > 0) {
            ssize_t n = read(output, buf, sizeof(buf));
            if (n == 0) break;
            if (n > 0 && !io_all(STDOUT_FILENO, buf, (size_t)n, 1, 1000)) return 93;
        }
        if (now_ms() >= deadline) { (void)kill(child, SIGKILL); return 94; }
    }
    close(output);
    if (waitpid(child, &status, 0) != child || status_code(status) != 7) return 95;
    puts("tty-owner fork passed");
    return 37;
}
