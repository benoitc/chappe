/* Repro for 0007-tport-reload-tls-without-nth.patch (freeswitch/sofia-sip
 * v1.13.19, commit 6dce59d35535e6dd3945c7b0f76dbf1ba884202d).
 *
 * Links tport_reload_tls() against a libsofia-sip-ua built with --disable-nth.
 * Without patch 0007, linking fails with an undefined reference to
 * tport_wss_create_ssl_ctx.
 */
#include <stdint.h>
#include <stdio.h>
#include <sofia-sip/tport.h>

int main(void)
{
  int (*fn)(tport_t *, char const *) = tport_reload_tls;
  printf("tport_reload_tls: %s\n", fn ? "linked" : "missing");
  return fn == NULL;
}
