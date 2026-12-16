# nta.c: check top Via sent-by and reject multi-Via UAC responses

Upstream version: `freeswitch/sofia-sip` `v1.13.19` (`6dce59d35535e6dd3945c7b0f76dbf1ba884202d`)
Upstream issue: https://github.com/freeswitch/sofia-sip/issues/371

Hi,

In `libsofia-sip-ua/nta/nta.c` (checked on `freeswitch/sofia-sip` v1.13.19,
commit `6dce59d3`), `agent_recv_response()` leaves a `XXX` comment at line
3456 instead of validating the top `Via` header field, and `outgoing_find()`
matches responses on `v->v_branch` without verifying `sent-by` or checking
whether a UAC response carries extra `Via` values.

**What happens**

1. RFC 3261 Section 18.1.2 requires the client transport to silently discard
   any response whose top `Via` `sent-by` does not correspond to a value the
   client transport is configured to insert into requests. Currently `nta`
   accepts a response with a matching branch even when `sent-by` names a
   different host or port.
2. RFC 3261 Section 8.1.3.3 states that if more than one `Via` header field
   value is present in a response, the UAC SHOULD discard the message.
   Currently `nta` delivers a response carrying multiple `Via` headers even
   when the outgoing transaction originated with a single `Via`.

**How to reproduce**

`repro/nta_response_via.c` starts an agent on `127.0.0.1`, sends an OPTIONS
over UDP to a local socket, and has the sink reply in order with:

1. `486 Wrong Sent-By` carrying the matching branch but `sent-by`
   `198.51.100.1:5060`;
2. `486 Two Vias` carrying the matching top `Via` plus a second `Via`;
3. `200 OK` carrying the matching single `Via`.

Without the patch:

```
response via check: got status 486 (expected 200)
```

With the patch:

```
response via check: got status 200 (expected 200)
```

**The patch**

`0008-nta-response-via-match.patch`:

- normalizes default ports (`5060` for UDP/TCP, `5061` for TLS) in
  `via_sent_by_match()` and uses it in `agent_has_via()` and
  `outgoing_find()`;
- discards responses in `agent_recv_response()` when `!agent->sa_user_via`
  and the top `Via` does not match `agent_has_via()`;
- discards responses to single-`Via` (UAC) outgoing requests when the
  response carries `sip->sip_via->v_next != NULL`, while keeping multi-`Via`
  responses working for proxied requests (`osip->sip_via->v_next != NULL`).

Thanks for sofia-sip!
