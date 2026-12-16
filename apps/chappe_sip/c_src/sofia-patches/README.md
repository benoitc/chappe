# sofia-sip patches

`c_src/sofia-sip` is the vendored `freeswitch/sofia-sip` tree at tag
`v1.13.19` (commit `6dce59d35535e6dd3945c7b0f76dbf1ba884202d`), kept
exactly as upstream ships it. The few fixes we need before upstream takes
them live here as patches, applied to a copy of the tree at build time.
You need this page when a sanitizer or a fuzzer finds a bug inside sofia,
or when you update the vendored version.

## How it works

`../prepare_sofia.sh DEST` copies the vendored tree to `DEST`, applies every
`*.patch` in this folder in name order (`patch -p1 --forward --batch`; a
hunk that does not apply fails the build) and pins the autotools mtimes of
the copy. `build.sh` calls it with `c_src/build/sofia-src` and builds sofia
from that copy; the fuzz build calls it with its own directory.
`prepare_sofia.sh --key` prints the vendored tree's hash and the patches'
checksum, which is part of sofia's build stamp, so adding or changing a
patch rebuilds sofia and relinks the NIF. The vendored tree in git never
changes. After building sofia, `build.sh` builds and runs upstream's
`torture_sres_domain` (the DNS compression loop of CVE-2026-116792); a
failure fails the build, and the log is `build/sofia-check.log`. The test
runs on the build machine, so it is skipped when configure's host differs
from its build system (a cross build), and when you set
`SOFIA_SKIP_CHECK=1`; the build says which.

## The patches

All patches target `freeswitch/sofia-sip` `v1.13.19`
(`6dce59d35535e6dd3945c7b0f76dbf1ba884202d`).

| Patch | What it fixes | Minimal repro | Upstream ticket |
|---|---|---|---|
| `0001-url-shifts.patch` | undefined shifts in `url.c` (`IS_SYN33`, `IS_EXCLUDED`); a high byte could skip the URL exclusion check | [`repro/url_canonize.c`](repro/url_canonize.c) | [freeswitch/sofia-sip#364](https://github.com/freeswitch/sofia-sip/issues/364) ([notes](tickets/0001-url-shifts.md)) |
| `0002-msg-serialize-null-separator.patch` | member access through a NULL separator in `msg_serialize()` | [`repro/msg_serialize.c`](repro/msg_serialize.c) | [freeswitch/sofia-sip#365](https://github.com/freeswitch/sofia-sip/issues/365) ([notes](tickets/0002-msg-serialize-null-separator.md)) |
| `0003-url-param-past-end.patch` | `url_param()` read past the end of the parameter string when the last parameter starts with the name looked up but has no `=` | [`repro/url_param.c`](repro/url_param.c) | [freeswitch/sofia-sip#366](https://github.com/freeswitch/sofia-sip/issues/366) ([notes](tickets/0003-url-param-past-end.md)) |
| `0004-msg-date-signed-shift.patch` | undefined shift of a signed `char` in `msg_date.c` when a month name has a high byte | [`repro/msg_date.c`](repro/msg_date.c) | [freeswitch/sofia-sip#367](https://github.com/freeswitch/sofia-sip/issues/367) ([notes](tickets/0004-msg-date-signed-shift.md)) |
| `0005-nta-timer-a-at-t1.patch` | Timer A/E of a UDP client transaction started at no less than 1 s whatever T1, against RFC 3261 17.1.1.2 and 17.1.2.2 | [`repro/nta_timer_a.c`](repro/nta_timer_a.c) | [freeswitch/sofia-sip#368](https://github.com/freeswitch/sofia-sip/issues/368) ([notes](tickets/0005-nta-timer-a-at-t1.md)) |
| `0006-tport-tls-san-leak.patch` | `tls_post_connection_check()` leaked the decoded subjectAltName of the peer's certificate on every outbound TLS connection | [`repro/tport_tls_san_leak.c`](repro/tport_tls_san_leak.c) | [freeswitch/sofia-sip#369](https://github.com/freeswitch/sofia-sip/issues/369) ([notes](tickets/0006-tport-tls-san-leak.md)) |
| `0007-tport-reload-tls-without-nth.patch` | `tport_reload_tls()` called the WSS code even when nth (and so ws) is not built, so `--disable-nth` did not link | [`repro/tport_reload_tls.c`](repro/tport_reload_tls.c) | [freeswitch/sofia-sip#370](https://github.com/freeswitch/sofia-sip/issues/370) ([notes](tickets/0007-tport-reload-tls-without-nth.md)) |
| `0008-nta-response-via-match.patch` | `agent_recv_response()` and `outgoing_find()` matched responses on branch alone without checking Via `sent-by` (RFC 3261 18.1.2) or discarding multi-Via responses to UAC requests (RFC 3261 8.1.3.3) | [`repro/nta_response_via.c`](repro/nta_response_via.c) | [freeswitch/sofia-sip#371](https://github.com/freeswitch/sofia-sip/issues/371) ([notes](tickets/0008-nta-response-via-match.md)) |
| `0009-nta-discard-truncated-response.patch` | `sip_extract_body()` and `agent_recv_response()` delivered UDP responses whose `Content-Length` exceeded the datagram instead of discarding them (RFC 3261 18.3) | [`repro/nta_truncated_response.c`](repro/nta_truncated_response.c) | [freeswitch/sofia-sip#372](https://github.com/freeswitch/sofia-sip/issues/372) ([notes](tickets/0009-nta-discard-truncated-response.md)) |

0001 and 0002 were found by the libFuzzer targets in `../fuzz` under
UBSan, 0003 by the NIF fuzz suite (`chappe_sip_nif_fuzz_SUITE`) under ASan,
0005 by `chappe_sip_engine_opts_SUITE`, 0006 by `chappe_sip_tls_SUITE` under
LeakSanitizer, 0007 by building with `--disable-nth`, and 0008 and 0009 by
RFC 3261 response compliance review. Every `repro/*.c` program is compiled
and run automatically by `make asan` and `make fuzz`
(`apps/chappe_sip/test/asan/in_container.sh`).

## sofia's WebSocket transport

chappe serves WebSocket in Erlang (`src/ws/`), never through sofia's
`tport_type_ws.c` and `ws.c`. chappe_sip refuses a native contact naming
`ws`, `wss` or `*` (`{error, badarg}` at start) and gives a contact with no
transport `udp,tcp` (`tls` for a sips: one), so sofia never opens that
transport.

The code is not compiled either. sofia's configure has no switch for ws
alone: `tport/Makefile.am` builds `ws.c` and `tport_type_ws.c` under
`HAVE_NTH`, and `tport.c` registers the ws vtables under
`HAVE_SOFIA_NTH`. So `build.sh` and the fuzz build configure sofia with
`--disable-nth`, which also drops the http and nth modules and the HTTP
CONNECT transport. chappe links none of them: the NIF uses nta, tport,
sip, msg, url, su and sresolv only. Patch 0007 makes that build link.

## Reproduce a bug

`repro/` holds a tiny program per patch. Build sofia with UBSan, then, from
`apps/chappe_sip/c_src` after a build (`build/dist` holds sofia's headers
and static library):

```sh
clang -g -fsanitize=undefined -Ibuild/dist/include/sofia-sip-1.13 \
  sofia-patches/repro/url_canonize.c \
  build/dist/lib/libsofia-sip-ua.a -lssl -lcrypto -o repro_url
./repro_url
```

Without the patch UBSan reports the line named in the ticket; with it the
program prints its result and exits cleanly.

## Add a patch

1. Fix the bug in a copy of the vendored tree and make the patch from the
   sofia-sip root: `diff -u` with `a/` and `b/` paths.
2. Name it `NNNN-short-name.patch` and add a ticket in `tickets/` written
   for upstream: what happens, how to reproduce, what the patch changes.
3. Add a repro program in `repro/` and a row in the table above.
4. Remove the matching suppression from `../fuzz/ubsan.supp`, if there is
   one, and run `make fuzz`.

## Re-vendor sofia-sip

You need this when upstream ships a release, above all a security one. The
vendored tree is the upstream tag as `git archive` gives it, without its
`.gitignore`, plus the autoreconf output (`configure`, `aclocal.m4`,
`config.h.in`, every `Makefile.in`, the libtool and automake helpers), so a
clean clone builds without autotools.

1. Take the tag's tree and list the files the current vendoring adds to the
   tag it came from (the generated set):

   ```sh
   git clone --filter=blob:none https://github.com/freeswitch/sofia-sip.git up
   git -C up archive vX.Y.Z | (mkdir new && tar -x -C new)
   git -C up ls-tree -r --name-only OLD_SHA | sort > old.txt
   git ls-files apps/chappe_sip/c_src/sofia-sip \
     | sed 's#^apps/chappe_sip/c_src/sofia-sip/##' | sort > vend.txt
   # autoreconf -i leaves backups (config.guess~): never vendor them
   comm -13 old.txt vend.txt | grep -v '~$' > generated.txt
   ```

2. Regenerate that set on a copy of the new tree:

   ```sh
   cp -R new gen
   (cd gen && LIBTOOLIZE=glibtoolize autoreconf -fiv)   # libtoolize on Linux
   ```

3. Replace the vendored tree with `new/`, drop `.gitignore`, and copy every
   file of `generated.txt` from `gen/`. `git status` must show upstream's
   changes and the regenerated files only, with no `*~` backup among them
   (`git ls-files apps/chappe_sip/c_src/sofia-sip | grep '~$'` prints
   nothing).
4. Check that every patch still applies:
   `sh ../prepare_sofia.sh /tmp/sofia-check`. A patch upstream has merged is
   dropped (see below); one that no longer applies is redone on the new
   tree.
5. Update the pin (tag and commit) in `AGENTS.md`,
   `docs/history/plan.md` and `../../THIRD_PARTY_LICENSES.md`, then build
   on a fresh NIF volume and run `make check`, `make asan`, `make fuzz` and
   the conformance lab.

## Drop a patch

When upstream merges the fix and we update the vendored tree, delete the
patch, its ticket and its repro, and its row here.
