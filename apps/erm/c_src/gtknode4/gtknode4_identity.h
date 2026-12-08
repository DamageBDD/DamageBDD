#ifndef GTKNODE4_IDENTITY_H
#define GTKNODE4_IDENTITY_H

#include <ei.h>
#include <netinet/in.h>
#include <string.h>

/* ei_connect_init derives its host from gethostname(), ignoring --name's
 * explicit loopback host. Honour the isolated desktop/greeter identity in the actual
 * distribution handshake, not only in the hello message. Other modes retain
 * their existing identity behaviour. */
static inline int gn4_connect_identity(ei_cnode *ec, const char *node_name,
                                      const char *alive_name, const char *cookie,
                                      unsigned int creation) {
    const char *at = strrchr(node_name, '@');
    if (at && strcmp(at + 1, "127.0.0.1") == 0) {
        struct in_addr loopback;
        loopback.s_addr = htonl(INADDR_LOOPBACK);
        return ei_connect_xinit(ec, "127.0.0.1", alive_name, node_name,
                                &loopback, cookie, creation);
    }
    return ei_connect_init(ec, alive_name, cookie, creation);
}

#endif
