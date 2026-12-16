# nta.c, sip_parser.c: discard truncated UDP responses whose Content-Length exceeds the datagram

Upstream version: `freeswitch/sofia-sip` `v1.13.19` (`6dce59d35535e6dd3945c7b0f76dbf1ba884202d`)
Upstream issue: https://github.com/freeswitch/sofia-sip/issues/372

Hi,

On `freeswitch/sofia-sip` v1.13.19 (commit `6dce59d3`), two issues allow
truncated UDP SIP responses to reach client transactions instead of being
discarded per RFC 3261 Section 18.3 ("If the transport packet ends before
the end of the message body, this is considered an error. If the message is
a response, it MUST be discarded."):

**What happens**

1. In `sip_extract_body()` (`libsofia-sip-ua/sip/sip_parser.c:240`), when a
   UDP datagram ends right after the empty-line separator (`bsiz == 0`) with
   a positive `Content-Length`, `if (m) return m;` returns before checking
   `if (eos && body_len > bsiz)`. Back in `msg_extract()`
   (`libsofia-sip-ua/msg/msg_parser.c:915`), `mb_commit` is now `0`, the loop
   exits, and `if (eos && bsiz == 0) msg_mark_as_complete(msg, 0)` marks the
   message complete with neither `MSG_FLG_TRUNC` nor `MSG_FLG_ERROR`.
2. In `agent_recv_response()` (`libsofia-sip-ua/nta/nta.c:3414`), unlike
   `agent_recv_request()`, `sip->sip_flags` is not checked for
   `MSG_FLG_ERROR`, `MSG_FLG_TOOLARGE`, or `MSG_FLG_TRUNC`. A UDP response
   truncated before the empty-line separator is marked `MSG_FLG_ERROR` by
   `tport_parse()`, passes `sip_sanity_check()`, and is delivered to the
   client transaction.

**How to reproduce**

`repro/nta_truncated_response.c` sends an OPTIONS over UDP to a local sink
that replies in order with:

1. `486 Truncated Empty` declaring `Content-Length: 200` and 0 bytes of body;
2. `486 Truncated Body` declaring `Content-Length: 200` and 4 bytes of body;
3. `486 Truncated Headers` missing the final empty-line separator;
4. `200 OK` declaring `Content-Length: 2` and 2 bytes of body (`ok`).

Without the patch:

```
truncated response check: got status 486 (expected 200)
```

With the patch:

```
truncated response check: got status 200 (expected 200)
```

**The patch**

`0009-nta-discard-truncated-response.patch`:

- checks `if (eos && body_len > bsiz)` before `if (m) return m;` in
  `sip_extract_body()`, returning `m + bsiz` and setting
  `MSG_FLG_TRUNC | MSG_FLG_ERROR` when the datagram ends short of
  `Content-Length` (including 0-byte bodies);
- checks `(sip->sip_flags & (MSG_FLG_ERROR | MSG_FLG_TOOLARGE | MSG_FLG_TRUNC))`
  in `agent_recv_response()` alongside `errors` and `sip_sanity_check(sip) < 0`.

Thanks for sofia-sip!
