/* Repro for 0006-tport-tls-san-leak.patch (freeswitch/sofia-sip v1.13.19,
 * commit 6dce59d35535e6dd3945c7b0f76dbf1ba884202d).
 *
 * Generates a self-signed certificate with subjectAltName (DNS + IP), opens a
 * TLS server and TLS client nta agent on 127.0.0.1 with outbound peer subject
 * verification, exchanges one OPTIONS/200 over TLS, and cleans up. Under
 * AddressSanitizer/LeakSanitizer without patch 0006, tls_post_connection_check()
 * leaks the decoded subjectAltName extension (X509V3_EXT_d2i / i2v).
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>

#include <sofia-sip/nta.h>
#include <sofia-sip/sip_header.h>
#include <sofia-sip/sip_status.h>
#include <sofia-sip/su_wait.h>
#include <sofia-sip/tport_tag.h>

struct ctx {
  su_root_t *root;
  int got_status;
};

static int make_cert_dir(char *dir_tpl)
{
  if (!mkdtemp(dir_tpl)) return -1;

  EVP_PKEY *pkey = EVP_RSA_gen(2048);
  X509 *cert = X509_new();
  if (!pkey || !cert) {
    EVP_PKEY_free(pkey);
    X509_free(cert);
    return -1;
  }

  X509_set_version(cert, 2);
  ASN1_INTEGER_set(X509_get_serialNumber(cert), 1);
  X509_gmtime_adj(X509_get_notBefore(cert), -60);
  X509_gmtime_adj(X509_get_notAfter(cert), 3600);
  X509_set_pubkey(cert, pkey);

  X509_NAME *name = X509_get_subject_name(cert);
  X509_NAME_add_entry_by_txt(name, "CN", MBSTRING_ASC,
                             (const unsigned char *)"127.0.0.1", -1, -1, 0);
  X509_set_issuer_name(cert, name);

  X509V3_CTX v3;
  X509V3_set_ctx_nodb(&v3);
  X509V3_set_ctx(&v3, cert, cert, NULL, NULL, 0);
  const struct {
    int nid;
    const char *val;
  } exts[] = {
      {NID_basic_constraints, "critical,CA:TRUE"},
      {NID_key_usage, "critical,digitalSignature,keyEncipherment,keyCertSign"},
      {NID_subject_alt_name, "DNS:localhost,DNS:127.0.0.1,IP:127.0.0.1"},
  };
  for (size_t i = 0; i < sizeof exts / sizeof exts[0]; i++) {
    X509_EXTENSION *ext =
        X509V3_EXT_conf_nid(NULL, &v3, exts[i].nid, exts[i].val);
    if (!ext || !X509_add_ext(cert, ext, -1)) {
      X509_EXTENSION_free(ext);
      X509_free(cert);
      EVP_PKEY_free(pkey);
      return -1;
    }
    X509_EXTENSION_free(ext);
  }

  if (!X509_sign(cert, pkey, EVP_sha256())) {
    X509_free(cert);
    EVP_PKEY_free(pkey);
    return -1;
  }

  char path[512];
  snprintf(path, sizeof path, "%s/cafile.pem", dir_tpl);
  FILE *f = fopen(path, "w");
  if (!f || !PEM_write_X509(f, cert)) {
    if (f) fclose(f);
    X509_free(cert);
    EVP_PKEY_free(pkey);
    return -1;
  }
  fclose(f);

  snprintf(path, sizeof path, "%s/agent.pem", dir_tpl);
  f = fopen(path, "w");
  if (!f || !PEM_write_X509(f, cert) ||
      !PEM_write_PrivateKey(f, pkey, NULL, NULL, 0, NULL, NULL)) {
    if (f) fclose(f);
    X509_free(cert);
    EVP_PKEY_free(pkey);
    return -1;
  }
  fclose(f);

  X509_free(cert);
  EVP_PKEY_free(pkey);
  return 0;
}

static void rm_cert_dir(const char *dir)
{
  char path[512];
  snprintf(path, sizeof path, "%s/agent.pem", dir);
  unlink(path);
  snprintf(path, sizeof path, "%s/cafile.pem", dir);
  unlink(path);
  rmdir(dir);
}

static int srv_cb(nta_agent_magic_t *magic, nta_agent_t *agent,
                  msg_t *msg, sip_t *sip)
{
  (void)magic;
  (void)agent;
  if (sip && sip->sip_request) {
    nta_incoming_t *irq = nta_incoming_create(agent, NULL, msg, sip, TAG_END());
    if (irq) {
      nta_incoming_treply(irq, SIP_200_OK, TAG_END());
      nta_incoming_destroy(irq);
    }
    return 0;
  }
  return 0;
}

static int cli_cb(nta_outgoing_magic_t *magic, nta_outgoing_t *orq,
                  sip_t const *sip)
{
  struct ctx *c = (struct ctx *)magic;
  (void)orq;
  if (sip && sip->sip_status && sip->sip_status->st_status >= 200) {
    c->got_status = sip->sip_status->st_status;
    su_root_break(c->root);
  }
  return 0;
}

static void timeout_cb(su_root_magic_t *magic, su_timer_t *t,
                       su_timer_arg_t *arg)
{
  struct ctx *c = (struct ctx *)arg;
  (void)magic;
  (void)t;
  su_root_break(c->root);
}

int main(void)
{
  char dir[] = "/tmp/sofia_san_XXXXXX";
  if (make_cert_dir(dir) < 0) {
    fprintf(stderr, "failed to generate test certificate\n");
    return 2;
  }

  su_init();
  struct ctx c = {0};
  c.root = su_root_create(&c);
  const char *ciphers = "HIGH:!aNULL:!eNULL:!EXPORT:!DES:!RC4:!MD5:!PSK";

  nta_agent_t *srv = nta_agent_create(
      c.root, URL_STRING_MAKE("sips:127.0.0.1:*;transport=tls"),
      srv_cb, (nta_agent_magic_t *)&c,
      TPTAG_CERTIFICATE(dir),
      TPTAG_TLS_VERSION(TPTLS_VERSION_TLSv1_2),
      TPTAG_TLS_CIPHERS(ciphers),
      TPTAG_TLS_VERIFY_POLICY(0),
      TAG_END());

  nta_agent_t *cli = nta_agent_create(
      c.root, URL_STRING_MAKE("sips:127.0.0.1:*;transport=tls"),
      NULL, NULL,
      TPTAG_CERTIFICATE(dir),
      TPTAG_TLS_VERSION(TPTLS_VERSION_TLSv1_2),
      TPTAG_TLS_CIPHERS(ciphers),
      TPTAG_TLS_VERIFY_POLICY(TPTLS_VERIFY_SUBJECTS_OUT),
      TAG_END());

  if (!srv || !cli) {
    fprintf(stderr, "failed to create TLS nta agents\n");
    if (cli) nta_agent_destroy(cli);
    if (srv) nta_agent_destroy(srv);
    su_root_destroy(c.root);
    su_deinit();
    rm_cert_dir(dir);
    return 2;
  }

  sip_contact_t const *sc = nta_agent_contact(srv);
  char target[128];
  snprintf(target, sizeof target, "sips:127.0.0.1:%s;transport=tls",
           sc && sc->m_url->url_port ? sc->m_url->url_port : "5061");

  su_timer_t *timer = su_timer_create(su_root_task(c.root), 5000);
  su_timer_set(timer, timeout_cb, (su_timer_arg_t *)&c);

  nta_leg_t *leg = nta_leg_tcreate(
      cli, NULL, NULL,
      SIPTAG_FROM_STR("<sips:cli@127.0.0.1>"),
      SIPTAG_TO_STR("<sips:srv@127.0.0.1>"),
      TAG_END());

  nta_outgoing_t *orq = nta_outgoing_tcreate(
      leg, cli_cb, (nta_outgoing_magic_t *)&c, NULL,
      SIP_METHOD_OPTIONS, URL_STRING_MAKE(target),
      TAG_END());

  su_root_run(c.root);

  if (orq) nta_outgoing_destroy(orq);
  if (leg) nta_leg_destroy(leg);
  su_timer_destroy(timer);
  nta_agent_destroy(cli);
  nta_agent_destroy(srv);
  su_root_destroy(c.root);
  su_deinit();
  rm_cert_dir(dir);

  printf("tls san check: got status %d (expected 200)\n", c.got_status);
  return c.got_status != 200;
}
