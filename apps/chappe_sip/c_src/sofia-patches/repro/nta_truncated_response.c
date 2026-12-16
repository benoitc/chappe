/* RFC 3261 18.3: discard a UDP response whose Content-Length exceeds the
 * datagram body. The sink replies to OPTIONS with:
 *   1. 486 carrying Content-Length: 200 and only 4 bytes of body (truncated)
 *   2. 200 carrying Content-Length: 2 and 2 bytes of body ("ok")
 * Without patch 0009, nta delivers the truncated 486; with patch 0009,
 * the truncated 486 is discarded and the client receives 200. */
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>

#include <sofia-sip/su.h>
#include <sofia-sip/su_wait.h>
#include <sofia-sip/nta.h>
#include <sofia-sip/sip_tag.h>

static int sink;
static int got_status = 0;
static int answered = 0;

static void copy_header(const char *msg, const char *name, char *out, size_t cap)
{
  const char *p = strstr(msg, name);
  const char *eol;
  size_t len;
  out[0] = '\0';
  if (!p)
    return;
  p += strlen(name);
  while (*p == ' ' || *p == '\t')
    p++;
  eol = strstr(p, "\r\n");
  len = eol ? (size_t)(eol - p) : strlen(p);
  if (len >= cap)
    len = cap - 1;
  memcpy(out, p, len);
  out[len] = '\0';
}

static int on_datagram(su_root_magic_t *m, su_wait_t *w, su_wakeup_arg_t *a)
{
  char buf[4096], via[512], from[256], to[256], cid[256], cseq[128];
  char resp[2048];
  struct sockaddr_in peer;
  socklen_t plen = sizeof peer;
  ssize_t n;

  (void)m; (void)w; (void)a;
  n = recvfrom(sink, buf, sizeof buf - 1, 0, (struct sockaddr *)&peer, &plen);
  if (n <= 0 || answered)
    return 0;
  buf[n] = '\0';
  answered = 1;

  copy_header(buf, "\r\nVia:", via, sizeof via);
  copy_header(buf, "\r\nFrom:", from, sizeof from);
  copy_header(buf, "\r\nTo:", to, sizeof to);
  copy_header(buf, "\r\nCall-ID:", cid, sizeof cid);
  copy_header(buf, "\r\nCSeq:", cseq, sizeof cseq);

  /* 1. Truncated response: Content-Length 200, 0 bytes of body */
  snprintf(resp, sizeof resp,
           "SIP/2.0 486 Truncated Empty\r\n"
           "Via: %s\r\nFrom: %s\r\nTo: %s;tag=trunc0\r\n"
           "Call-ID: %s\r\nCSeq: %s\r\n"
           "Content-Type: text/plain\r\nContent-Length: 200\r\n\r\n",
           via, from, to, cid, cseq);
  sendto(sink, resp, strlen(resp), 0, (struct sockaddr *)&peer, plen);

  /* 2. Truncated response: Content-Length 200, body only 4 bytes */
  snprintf(resp, sizeof resp,
           "SIP/2.0 486 Truncated Body\r\n"
           "Via: %s\r\nFrom: %s\r\nTo: %s;tag=trunc4\r\n"
           "Call-ID: %s\r\nCSeq: %s\r\n"
           "Content-Type: text/plain\r\nContent-Length: 200\r\n\r\nbody",
           via, from, to, cid, cseq);
  sendto(sink, resp, strlen(resp), 0, (struct sockaddr *)&peer, plen);

  /* 3. Truncated headers (no empty-line separator, Content-Length > 0) */
  snprintf(resp, sizeof resp,
           "SIP/2.0 486 Truncated Headers\r\n"
           "Via: %s\r\nFrom: %s\r\nTo: %s;tag=trunch\r\n"
           "Call-ID: %s\r\nCSeq: %s\r\n"
           "Content-Length: 200\r\n",
           via, from, to, cid, cseq);
  sendto(sink, resp, strlen(resp), 0, (struct sockaddr *)&peer, plen);

  /* 4. Complete response: Content-Length 2, body "ok" */
  snprintf(resp, sizeof resp,
           "SIP/2.0 200 OK\r\n"
           "Via: %s\r\nFrom: %s\r\nTo: %s;tag=good\r\n"
           "Call-ID: %s\r\nCSeq: %s\r\n"
           "Content-Type: text/plain\r\nContent-Length: 2\r\n\r\nok",
           via, from, to, cid, cseq);
  sendto(sink, resp, strlen(resp), 0, (struct sockaddr *)&peer, plen);
  return 0;
}

static int on_response(nta_outgoing_magic_t *m, nta_outgoing_t *o,
                       sip_t const *sip)
{
  (void)m; (void)o;
  if (sip && sip->sip_status && got_status == 0)
    got_status = sip->sip_status->st_status;
  return 0;
}

int main(void)
{
  su_root_t *root;
  nta_agent_t *agent;
  nta_leg_t *leg;
  struct sockaddr_in sa;
  socklen_t len = sizeof sa;
  su_wait_t wait[1];
  char target[64];

  su_init();
  root = su_root_create(NULL);

  sink = socket(AF_INET, SOCK_DGRAM, 0);
  memset(&sa, 0, sizeof sa);
  sa.sin_family = AF_INET;
  sa.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  bind(sink, (struct sockaddr *)&sa, sizeof sa);
  getsockname(sink, (struct sockaddr *)&sa, &len);
  snprintf(target, sizeof target, "sip:sink@127.0.0.1:%u;transport=udp",
           ntohs(sa.sin_port));
  su_wait_create(wait, sink, SU_WAIT_IN);
  su_root_register(root, wait, on_datagram, NULL, 0);

  agent = nta_agent_create(root, URL_STRING_MAKE("sip:127.0.0.1:*;transport=udp"),
                           NULL, NULL, TAG_END());
  if (!agent) {
    fprintf(stderr, "nta_agent_create failed\n");
    return 2;
  }
  leg = nta_leg_tcreate(agent, NULL, NULL, NTATAG_NO_DIALOG(1), TAG_END());
  if (!nta_outgoing_tcreate(leg, on_response, NULL, NULL,
                            SIP_METHOD_OPTIONS, URL_STRING_MAKE(target),
                            SIPTAG_TO_STR(target),
                            SIPTAG_FROM_STR("<sip:repro@127.0.0.1>;tag=r1"),
                            TAG_END())) {
    fprintf(stderr, "nta_outgoing_tcreate failed\n");
    return 2;
  }

  for (int i = 0; i < 40 && got_status == 0; i++)
    su_root_step(root, 50);

  printf("truncated response check: got status %d (expected 200)\n", got_status);

  nta_leg_destroy(leg);
  nta_agent_destroy(agent);
  su_root_destroy(root);
  close(sink);
  su_deinit();
  return got_status == 200 ? 0 : 1;
}
