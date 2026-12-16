# tport_tls.c: subjectAltName decoded on every TLS handshake and never freed

Upstream version: `freeswitch/sofia-sip` `v1.13.19` (`6dce59d35535e6dd3945c7b0f76dbf1ba884202d`)
Upstream issue: https://github.com/freeswitch/sofia-sip/issues/369

Hi,

Running our SIP-over-TLS tests under LeakSanitizer, every outbound TLS
connection to a peer whose certificate has a subjectAltName leaks the
decoded extension.

**What happens**

`tls_post_connection_check()` (`libsofia-sip-ua/tport/tport_tls.c`) walks
the certificate's extensions and, for subjectAltName, does:

```c
d2i = X509V3_EXT_d2i(ext);
values = vp->i2v(vp, d2i, NULL);
```

then copies each DNS, IP and URI name into `tls->subjects`. Neither `d2i`
(the `GENERAL_NAMES`) nor `values` (the `STACK_OF(CONF_VALUE)`) is freed,
so each handshake loses a few hundred bytes per name in the certificate.
A server that opens TLS connections all day grows without bound.

LeakSanitizer reports it at the `X509V3_EXT_d2i` and `i2v` lines, under
`tls_connect`:

```
Direct leak of ... byte(s) in ... object(s) allocated from:
    #0 malloc
    #1 CRYPTO_malloc
    ...
    #5 i2v_GENERAL_NAMES
    #6 tls_post_connection_check tport/tport_tls.c:711
    #7 tls_connect tport/tport_tls.c:1078
```

**How to reproduce**

`repro/tport_tls_san_leak.c` generates a self-signed certificate with a
subjectAltName, starts a server and client `nta` TLS agent on 127.0.0.1
with outbound peer subject verification (`TPTLS_VERIFY_SUBJECTS_OUT`),
exchanges one OPTIONS/200 over TLS, and cleans up. Linked with
`-fsanitize=address`, LeakSanitizer reports the stack above without patch
0006 and exits cleanly with it. In chappe,
`make asan SUITES=apps/chappe_sip/test/chappe_sip_tls_SUITE` also runs it.

**The fix**

Free both once the names are copied, as OpenSSL's own `X509V3_EXT_print`
does: `sk_CONF_VALUE_pop_free(values, X509V3_conf_free)`, then
`ASN1_item_free(d2i, ASN1_ITEM_ptr(vp->it))`, or `vp->ext_free(d2i)` for a
method without an item. The patch is `0006-tport-tls-san-leak.patch`.
