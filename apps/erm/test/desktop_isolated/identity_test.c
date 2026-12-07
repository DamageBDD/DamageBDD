#include "gtknode4_identity.h"

#include <assert.h>
#include <stdio.h>

/* Validate the libei identity used in the actual distribution handshake.
 * No connection, listener, EPMD process or network socket is needed. */
int main(void) {
    const char *node = "erm_greeter_ui_123@127.0.0.1";
    const char *alive = "erm_greeter_ui_123";
    const char *cookie = "isolated-test-cookie";
    ei_cnode managed;
    ei_cnode legacy;
    ei_cnode direct;

    assert(ei_init() == 0);
    assert(gn4_connect_identity(&managed, node, alive, cookie, 17) == 0);
    assert(strcmp(ei_thisnodename(&managed), node) == 0);
    assert(strcmp(ei_thishostname(&managed), "127.0.0.1") == 0);
    assert(strcmp(ei_thisalivename(&managed), alive) == 0);
    assert(strcmp(ei_self(&managed)->node, node) == 0);
    assert(strcmp(managed.ei_connect_cookie, cookie) == 0);
    assert(managed.creation == 17);

    /* A normal desktop C-node must retain libei's existing host selection. */
    assert(gn4_connect_identity(&legacy, "gtknode4@desktop.example", "gtknode4",
                                cookie, 23) == 0);
    assert(ei_connect_init(&direct, "gtknode4", cookie, 23) == 0);
    assert(strcmp(ei_thisnodename(&legacy), ei_thisnodename(&direct)) == 0);
    assert(strcmp(ei_thishostname(&legacy), ei_thishostname(&direct)) == 0);
    assert(strcmp(ei_thisalivename(&legacy), ei_thisalivename(&direct)) == 0);
    assert(strcmp(ei_self(&legacy)->node, ei_self(&direct)->node) == 0);
    assert(legacy.creation == direct.creation);

    puts("GTK C-node identity: loopback isolation and legacy behavior passed");
    return 0;
}
