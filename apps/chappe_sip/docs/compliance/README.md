# Compliance catalogue

`requirements.tsv` lists every normative statement of the RFCs chappe_sip
implements, one row each, and `make compliance` joins it with the tests that
claim each row into [compliance.md](../compliance.md). How rows, tiers,
`%% req:` claims and gates work is shared by every app and described in
[contributing: compliance](https://github.com/benoitc/chappe/blob/main/docs/contributing/compliance.md).

## Notes for chappe_sip

- The proxy rules of RFC 3261 16 are `platform` rows:
  `chappe_sip:proxy_request/3` plays that role. So are the registrar rows
  (RFC 3261 10.3, RFC 3327, RFC 5626 6): `chappe_sip:registrar/1`.
- sofia-sip is vendored, patched at build time from `c_src/sofia-patches`
  only for crashes and undefined behaviour, so where nta deviates the row is a
  `deviation` with the reason: nta adds `received` only when the source
  address differs from the Via host (RFC 3581 4 asks for it always).
- A promise of the B2BUA that no RFC states has a `B2B-<n>` row, with
  `chappe_sip` as its source and `-` as its line: a moved call keeps its
  codec (B2B-01), a re-INVITE toward a converted leg keeps it too (B2B-02),
  music on hold plays to the held party (B2B-03), an inactive hold reaches
  it as sendonly (B2B-04), `music/3` plays on demand (B2B-05), and
  `prefer_wideband` answers a PCMU-first party in wideband (B2B-06).
- A promise of SIPREC in HD that no RFC states has a `SIPREC-<n>` row the
  same way: the client offers L16 for a wideband party (SIPREC-01), the
  server takes it (SIPREC-02), a 16 kHz room is recorded (SIPREC-03).
- The generator is `scripts/compliance/chappe_sip_compliance.erl`, and it
  serves every app.
- The mixer has its own catalogue in `apps/chappe_mix/docs/compliance/`.
