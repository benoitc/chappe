/*
 * Copyright 2026 Benoit Chesneau
 * SPDX-License-Identifier: Apache-2.0
 *
 * Isolated C port worker for chappe_dsp wrapping libspandsp and libtiff.
 * Communicates with Erlang over stdin/stdout using {packet, 4} big-endian
 * length-prefixed binary frames so untrusted PSTN modem/fax/TIFF processing
 * never runs inside the BEAM address space.
 */

#include <arpa/inet.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <tiffio.h>
#include <unistd.h>

#include "chappe_dsp_compat.h"

#define MAX_FRAME_LEN 65536U
#define MAX_TONES 32
#define MAX_TONE_NAME 64
#define MAX_PCM_SAMPLES 4096
#define FSK_TX_BITS_CAP 32768
#define DTMF_RX_BUF_CAP 256

/* Erlang -> C commands */
enum {
    CMD_INIT_FAX_TONE = 1,
    CMD_INIT_SUPER_TONE = 2,
    CMD_INIT_V18 = 3,
    CMD_INIT_FAX_AUDIO = 4,
    CMD_INIT_FAX_T38 = 5,
    CMD_RX_PCM = 10,
    CMD_TX_PCM = 11,
    CMD_V18_PUT = 12,
    CMD_T38_RX = 13,
    CMD_T38_TICK = 14,
    CMD_STOP = 15
};

/* C -> Erlang events */
enum {
    EVT_OK = 100,
    EVT_ERR = 101,
    EVT_TONE = 102,
    EVT_V18_TEXT = 103,
    EVT_TX_PCM = 104,
    EVT_T38_TX = 105,
    EVT_FAX_PHASE_B = 106,
    EVT_FAX_PAGE = 107,
    EVT_FAX_DONE = 108
};

enum engine_kind {
    ENGINE_NONE = 0,
    ENGINE_FAX_TONE,
    ENGINE_SUPER_TONE,
    ENGINE_V18,
    ENGINE_FAX_AUDIO,
    ENGINE_FAX_T38
};

enum v18_impl {
    V18_IMPL_NONE = 0,
    V18_IMPL_BAUDOT,
    V18_IMPL_FSK,
    V18_IMPL_DTMF,
    V18_IMPL_AUTO
};

struct dsp_ctx;

struct fsk_async_ctx {
    struct dsp_ctx *parent;
    int probe_id;
    fsk_tx_state_t *tx;
    fsk_rx_state_t *rx;
    async_rx_state_t *async_rx;
    int data_bits;
    int parity;
    int stop_bits;
    uint8_t bits[FSK_TX_BITS_CAP];
    size_t bit_head;
    size_t bit_tail;
    size_t bit_count;
};

struct dsp_ctx {
    enum engine_kind kind;
    modem_connect_tones_rx_state_t *cng_rx;
    modem_connect_tones_rx_state_t *ced_rx;
    super_tone_rx_descriptor_t *super_desc;
    super_tone_rx_state_t *super_rx;
    char tone_names[MAX_TONES][MAX_TONE_NAME];
    int num_tones;
    /* V.18 */
    enum v18_impl v18_impl;
    int v18_calling;
    int auto_locked;
    v18_state_t *v18;
    v18_state_t *v18_alt; /* 50-baud probe in auto mode */
    struct fsk_async_ctx fsk;
    struct fsk_async_ctx fsk_alt; /* V.23 probe in auto mode */
    dtmf_tx_state_t *dtmf_tx;
    dtmf_rx_state_t *dtmf_rx;
    char dtmf_rx_buf[DTMF_RX_BUF_CAP];
    size_t dtmf_rx_len;
    /* Softfax */
    fax_state_t *fax;
    t38_terminal_state_t *t38;
    t38_core_state_t *t38_core;
    uint16_t t38_tx_seq;
    int fax_done_emitted;
};

/* ---- binary framing helpers ---- */

static int
read_exact(int fd, uint8_t *buf, size_t len)
{
    size_t got = 0;
    while (got < len) {
        ssize_t n = read(fd, buf + got, len - got);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        if (n == 0) {
            return 0;
        }
        got += (size_t)n;
    }
    return 1;
}

static int
write_exact(int fd, const uint8_t *buf, size_t len)
{
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = write(fd, buf + sent, len - sent);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        sent += (size_t)n;
    }
    return 0;
}

static void
send_frame(const uint8_t *payload, size_t len)
{
    uint32_t net_len = htonl((uint32_t)len);
    uint8_t hdr[4];
    memcpy(hdr, &net_len, 4);
    if (write_exact(STDOUT_FILENO, hdr, 4) != 0) {
        return;
    }
    if (len > 0) {
        (void)write_exact(STDOUT_FILENO, payload, len);
    }
}

static void
send_ok(void)
{
    uint8_t b = EVT_OK;
    send_frame(&b, 1);
}

static void
send_err(const char *msg)
{
    size_t mlen = strlen(msg);
    if (mlen > 250) {
        mlen = 250;
    }
    uint8_t out[256];
    out[0] = EVT_ERR;
    memcpy(out + 1, msg, mlen);
    send_frame(out, 1 + mlen);
}

static void
send_v18_text(const uint8_t *msg, size_t len)
{
    if (len == 0 || msg == NULL) {
        return;
    }
    if (len > MAX_FRAME_LEN - 1) {
        len = MAX_FRAME_LEN - 1;
    }
    uint8_t *out = (uint8_t *)malloc(1 + len);
    if (out == NULL) {
        return;
    }
    out[0] = EVT_V18_TEXT;
    memcpy(out + 1, msg, len);
    send_frame(out, 1 + len);
    free(out);
}

static uint16_t
read_u16(const uint8_t *p)
{
    return (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
}

static int16_t
read_s16(const uint8_t *p)
{
    return (int16_t)read_u16(p);
}

static void
write_u16(uint8_t *p, uint16_t v)
{
    p[0] = (uint8_t)(v >> 8);
    p[1] = (uint8_t)(v & 0xFFU);
}

static void
write_u32(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)((v >> 24) & 0xFFU);
    p[1] = (uint8_t)((v >> 16) & 0xFFU);
    p[2] = (uint8_t)((v >> 8) & 0xFFU);
    p[3] = (uint8_t)(v & 0xFFU);
}

static void
le16_to_host(const uint8_t *src, int16_t *dst, size_t nsamples)
{
    for (size_t i = 0; i < nsamples; i++) {
        uint16_t lo = src[i * 2];
        uint16_t hi = src[i * 2 + 1];
        dst[i] = (int16_t)(lo | (uint16_t)(hi << 8));
    }
}

static void
host_to_le16(const int16_t *src, uint8_t *dst, size_t nsamples)
{
    for (size_t i = 0; i < nsamples; i++) {
        uint16_t v = (uint16_t)src[i];
        dst[i * 2] = (uint8_t)(v & 0xFFU);
        dst[i * 2 + 1] = (uint8_t)((v >> 8) & 0xFFU);
    }
}

/* ---- FSK async helpers for V.18 Annex C/D/E/F/G ---- */

static void
cleanup_fsk(struct fsk_async_ctx *f)
{
    if (f->tx != NULL) {
        fsk_tx_free(f->tx);
        f->tx = NULL;
    }
    if (f->rx != NULL) {
        fsk_rx_free(f->rx);
        f->rx = NULL;
    }
    if (f->async_rx != NULL) {
        async_rx_free(f->async_rx);
        f->async_rx = NULL;
    }
    f->bit_head = 0;
    f->bit_tail = 0;
    f->bit_count = 0;
}

static void
fsk_push_bit(struct fsk_async_ctx *f, uint8_t bit)
{
    if (f->bit_count >= FSK_TX_BITS_CAP) {
        return;
    }
    f->bits[f->bit_tail] = bit & 1U;
    f->bit_tail = (f->bit_tail + 1U) % FSK_TX_BITS_CAP;
    f->bit_count++;
}

static void
fsk_enqueue_bytes(struct fsk_async_ctx *f, const uint8_t *data, size_t len)
{
    if (len == 0) {
        return;
    }
    /* Lead-in mark carrier so receiver achieves carrier detect cleanly. */
    if (f->bit_count == 0) {
        for (int i = 0; i < 24; i++) {
            fsk_push_bit(f, 1);
        }
    }
    for (size_t i = 0; i < len; i++) {
        uint8_t ch = data[i];
        fsk_push_bit(f, 0); /* start bit */
        int ones = 0;
        for (int b = 0; b < f->data_bits; b++) {
            uint8_t bit = (uint8_t)((ch >> b) & 1U);
            ones += bit;
            fsk_push_bit(f, bit);
        }
        if (f->parity == ASYNC_PARITY_EVEN) {
            fsk_push_bit(f, (uint8_t)(ones & 1));
        } else if (f->parity == ASYNC_PARITY_ODD) {
            fsk_push_bit(f, (uint8_t)((ones ^ 1) & 1));
        }
        for (int s = 0; s < f->stop_bits; s++) {
            fsk_push_bit(f, 1);
        }
    }
    for (int i = 0; i < 8; i++) {
        fsk_push_bit(f, 1);
    }
}

static int
fsk_tx_get_bit_cb(void *user_data)
{
    struct fsk_async_ctx *f = (struct fsk_async_ctx *)user_data;
    if (f->bit_count == 0) {
        return 1; /* mark idle */
    }
    uint8_t bit = f->bits[f->bit_head];
    f->bit_head = (f->bit_head + 1U) % FSK_TX_BITS_CAP;
    f->bit_count--;
    return (int)bit;
}

static void
on_async_rx_byte(void *user_data, int byte)
{
    struct fsk_async_ctx *f = (struct fsk_async_ctx *)user_data;
    if (byte < 0) {
        return; /* SIG_STATUS_* event */
    }
    struct dsp_ctx *ctx = f->parent;
    if (ctx != NULL && ctx->v18_impl == V18_IMPL_AUTO) {
        if (ctx->auto_locked != 0 && ctx->auto_locked != f->probe_id) {
            return;
        }
        uint8_t c = (uint8_t)(byte & 0x7FU);
        if ((c < 0x20U || c > 0x7EU) && c != '\r' && c != '\n' && c != '\b') {
            return;
        }
        ctx->auto_locked = f->probe_id;
    }
    uint8_t ch = (uint8_t)(byte & 0x7FU);
    if (ch != 0) {
        send_v18_text(&ch, 1);
    }
}

static int
init_fsk_ctx(struct dsp_ctx *parent, int probe_id, struct fsk_async_ctx *f,
             int tx_spec, int rx_spec, int data_bits, int parity,
             int stop_bits, int frame_mode)
{
    f->parent = parent;
    f->probe_id = probe_id;
    f->data_bits = data_bits;
    f->parity = parity;
    f->stop_bits = stop_bits;
    f->bit_head = 0;
    f->bit_tail = 0;
    f->bit_count = 0;
    if (tx_spec >= 0) {
        f->tx = fsk_tx_init(NULL, &preset_fsk_specs[tx_spec],
                            fsk_tx_get_bit_cb, f);
        if (f->tx == NULL) {
            return -1;
        }
    }
    f->async_rx = async_rx_init(NULL, data_bits, parity, stop_bits, FALSE,
                                on_async_rx_byte, f);
    if (f->async_rx == NULL) {
        cleanup_fsk(f);
        return -1;
    }
    f->rx = fsk_rx_init(NULL, &preset_fsk_specs[rx_spec], frame_mode,
                        async_rx_put_bit, f->async_rx);
    if (f->rx == NULL) {
        cleanup_fsk(f);
        return -1;
    }
    return 0;
}

/* ---- cleanup ---- */

static void
cleanup_ctx(struct dsp_ctx *ctx)
{
    if (ctx->cng_rx != NULL) {
        modem_connect_tones_rx_free(ctx->cng_rx);
        ctx->cng_rx = NULL;
    }
    if (ctx->ced_rx != NULL) {
        modem_connect_tones_rx_free(ctx->ced_rx);
        ctx->ced_rx = NULL;
    }
    if (ctx->super_rx != NULL) {
        super_tone_rx_free(ctx->super_rx);
        ctx->super_rx = NULL;
    }
    if (ctx->super_desc != NULL) {
        super_tone_rx_free_descriptor(ctx->super_desc);
        ctx->super_desc = NULL;
    }
    if (ctx->v18 != NULL) {
        v18_free(ctx->v18);
        ctx->v18 = NULL;
    }
    if (ctx->v18_alt != NULL) {
        v18_free(ctx->v18_alt);
        ctx->v18_alt = NULL;
    }
    cleanup_fsk(&ctx->fsk);
    cleanup_fsk(&ctx->fsk_alt);
    if (ctx->dtmf_tx != NULL) {
        dtmf_tx_free(ctx->dtmf_tx);
        ctx->dtmf_tx = NULL;
    }
    if (ctx->dtmf_rx != NULL) {
        dtmf_rx_free(ctx->dtmf_rx);
        ctx->dtmf_rx = NULL;
    }
    ctx->dtmf_rx_len = 0;
    ctx->v18_impl = V18_IMPL_NONE;
    ctx->auto_locked = 0;
    if (ctx->fax != NULL) {
        fax_release(ctx->fax);
        fax_free(ctx->fax);
        ctx->fax = NULL;
    }
    if (ctx->t38 != NULL) {
        t38_terminal_release(ctx->t38);
        t38_terminal_free(ctx->t38);
        ctx->t38 = NULL;
        ctx->t38_core = NULL;
    }
    ctx->kind = ENGINE_NONE;
    ctx->num_tones = 0;
    ctx->t38_tx_seq = 0;
    ctx->fax_done_emitted = 0;
}

/* ---- SpanDSP callbacks ---- */

static void
emit_tone(const char *name, int level, int delay)
{
    size_t nlen = strlen(name);
    if (nlen > 250) {
        nlen = 250;
    }
    uint8_t out[260];
    out[0] = EVT_TONE;
    out[1] = (uint8_t)nlen;
    memcpy(out + 2, name, nlen);
    write_u16(out + 2 + nlen, (uint16_t)(int16_t)level);
    write_u16(out + 4 + nlen, (uint16_t)(int16_t)delay);
    send_frame(out, 6 + nlen);
}

static void
on_modem_tone(void *user_data, int tone, int level, int delay)
{
    (void)user_data;
    const char *name = NULL;
    switch (tone) {
    case MODEM_CONNECT_TONES_NONE:
        return;
    case MODEM_CONNECT_TONES_FAX_CNG:
        name = "cng";
        break;
    case MODEM_CONNECT_TONES_ANS:
    case MODEM_CONNECT_TONES_ANS_PR:
    case MODEM_CONNECT_TONES_ANSAM:
    case MODEM_CONNECT_TONES_ANSAM_PR:
        name = "ced";
        break;
    case MODEM_CONNECT_TONES_FAX_PREAMBLE:
        name = "preamble";
        break;
    case MODEM_CONNECT_TONES_BELL_ANS:
        name = "bell_ans";
        break;
    case MODEM_CONNECT_TONES_CALLING_TONE:
        name = "calling";
        break;
    default:
        name = "unknown";
        break;
    }
    emit_tone(name, level, delay);
}

static void
on_super_tone(void *user_data, int code, int level, int delay)
{
    struct dsp_ctx *ctx = (struct dsp_ctx *)user_data;
    if (code < 0 || code >= ctx->num_tones) {
        return;
    }
    emit_tone(ctx->tone_names[code], level, delay);
}

static void
on_v18_put_msg(void *user_data, const uint8_t *msg, int len)
{
    (void)user_data;
    if (len > 0 && msg != NULL) {
        send_v18_text(msg, (size_t)len);
    }
}

static void
on_v18_dtmf_rx(void *user_data, const char *digits, int len)
{
    struct dsp_ctx *ctx = (struct dsp_ctx *)user_data;
    if (digits == NULL || len <= 0 || ctx->v18 == NULL) {
        return;
    }
    for (int i = 0; i < len; i++) {
        if (ctx->dtmf_rx_len + 1 >= DTMF_RX_BUF_CAP) {
            ctx->dtmf_rx_len = 0;
        }
        ctx->dtmf_rx_buf[ctx->dtmf_rx_len++] = digits[i];
        ctx->dtmf_rx_buf[ctx->dtmf_rx_len] = '\0';
        /* V.18 Annex B sequences are 2 digits (e.g. *2, 42) or 1 digit for
         * direct digits after shift; flush whenever v18_decode_dtmf yields
         * complete characters on an even pair or # / * boundary. */
        if (ctx->dtmf_rx_len >= 2) {
            char decoded[DTMF_RX_BUF_CAP];
            int n = v18_decode_dtmf(ctx->v18, decoded, ctx->dtmf_rx_buf);
            if (n > 0) {
                send_v18_text((const uint8_t *)decoded, (size_t)n);
                ctx->dtmf_rx_len = 0;
            }
        }
    }
}

static int
on_t30_phase_b(t30_state_t *s, void *user_data, int result)
{
    (void)user_data;
    (void)result;
    const char *ident = t30_get_rx_ident(s);
    if (ident == NULL) {
        ident = "";
    }
    size_t ilen = strlen(ident);
    if (ilen > 64) {
        ilen = 64;
    }
    uint8_t out[80];
    out[0] = EVT_FAX_PHASE_B;
    out[1] = (uint8_t)ilen;
    memcpy(out + 2, ident, ilen);
    send_frame(out, 2 + ilen);
    return T30_ERR_OK;
}

static int
on_t30_phase_d(t30_state_t *s, void *user_data, int result)
{
    (void)user_data;
    (void)result;
    t30_stats_t st;
    t30_get_transfer_statistics(s, &st);
    uint8_t out[16];
    out[0] = EVT_FAX_PAGE;
    write_u16(out + 1, (uint16_t)st.pages_tx);
    write_u16(out + 3, (uint16_t)st.pages_rx);
    write_u32(out + 5, (uint32_t)st.bit_rate);
    out[9] = st.error_correcting_mode ? 1 : 0;
    write_u32(out + 10, (uint32_t)st.bad_rows);
    send_frame(out, 14);
    return T30_ERR_OK;
}

static void
on_t30_phase_e(t30_state_t *s, void *user_data, int result)
{
    struct dsp_ctx *ctx = (struct dsp_ctx *)user_data;
    if (ctx->fax_done_emitted) {
        return;
    }
    ctx->fax_done_emitted = 1;
    t30_stats_t st;
    t30_get_transfer_statistics(s, &st);
    const char *ident = t30_get_rx_ident(s);
    if (ident == NULL) {
        ident = "";
    }
    const char *msg = t30_completion_code_to_str(result);
    if (msg == NULL) {
        msg = "";
    }
    size_t ilen = strlen(ident);
    if (ilen > 64) {
        ilen = 64;
    }
    size_t mlen = strlen(msg);
    if (mlen > 160) {
        mlen = 160;
    }
    uint8_t out[260];
    size_t pos = 0;
    out[pos++] = EVT_FAX_DONE;
    write_u16(out + pos, (uint16_t)(int16_t)result);
    pos += 2;
    write_u16(out + pos, (uint16_t)st.pages_tx);
    pos += 2;
    write_u16(out + pos, (uint16_t)st.pages_rx);
    pos += 2;
    write_u32(out + pos, (uint32_t)st.bit_rate);
    pos += 4;
    out[pos++] = st.error_correcting_mode ? 1 : 0;
    out[pos++] = (uint8_t)ilen;
    memcpy(out + pos, ident, ilen);
    pos += ilen;
    out[pos++] = (uint8_t)mlen;
    memcpy(out + pos, msg, mlen);
    pos += mlen;
    send_frame(out, pos);
}

static int
on_t38_tx_packet(t38_core_state_t *s, void *user_data,
                 const uint8_t *buf, int len, int count)
{
    (void)s;
    struct dsp_ctx *ctx = (struct dsp_ctx *)user_data;
    if (len < 0 || (size_t)len > MAX_FRAME_LEN - 4) {
        return -1;
    }
    uint16_t seq = ctx->t38_tx_seq++;
    uint8_t *out = (uint8_t *)malloc(4 + (size_t)len);
    if (out == NULL) {
        return -1;
    }
    out[0] = EVT_T38_TX;
    write_u16(out + 1, seq);
    out[3] = (uint8_t)(count > 255 ? 255 : (count < 1 ? 1 : count));
    if (len > 0) {
        memcpy(out + 4, buf, (size_t)len);
    }
    send_frame(out, 4 + (size_t)len);
    free(out);
    return 0;
}

/* ---- command handlers ---- */

static void
handle_init_fax_tone(struct dsp_ctx *ctx, const uint8_t *p, size_t len)
{
    if (len < 1) {
        send_err("short_fax_tone_init");
        return;
    }
    cleanup_ctx(ctx);
    uint8_t kind = p[0];
    switch (kind) {
    case 1:
        ctx->cng_rx = modem_connect_tones_rx_init(
            NULL, MODEM_CONNECT_TONES_FAX_CNG, on_modem_tone, ctx);
        break;
    case 2:
        ctx->ced_rx = modem_connect_tones_rx_init(
            NULL, MODEM_CONNECT_TONES_FAX_CED, on_modem_tone, ctx);
        break;
    case 3:
        ctx->ced_rx = modem_connect_tones_rx_init(
            NULL, MODEM_CONNECT_TONES_FAX_CED_OR_PREAMBLE, on_modem_tone, ctx);
        break;
    case 4:
        ctx->cng_rx = modem_connect_tones_rx_init(
            NULL, MODEM_CONNECT_TONES_CALLING_TONE, on_modem_tone, ctx);
        break;
    case 5:
        ctx->cng_rx = modem_connect_tones_rx_init(
            NULL, MODEM_CONNECT_TONES_FAX_CNG, on_modem_tone, ctx);
        ctx->ced_rx = modem_connect_tones_rx_init(
            NULL, MODEM_CONNECT_TONES_FAX_CED_OR_PREAMBLE, on_modem_tone, ctx);
        break;
    default:
        send_err("bad_fax_tone_type");
        return;
    }
    if (ctx->cng_rx == NULL && ctx->ced_rx == NULL) {
        cleanup_ctx(ctx);
        send_err("modem_tone_init_failed");
        return;
    }
    ctx->kind = ENGINE_FAX_TONE;
    send_ok();
}

static void
handle_init_super_tone(struct dsp_ctx *ctx, const uint8_t *p, size_t len)
{
    if (len < 1) {
        send_err("short_super_tone_init");
        return;
    }
    uint8_t ntones = p[0];
    if (ntones == 0 || ntones > MAX_TONES) {
        send_err("bad_tone_count");
        return;
    }
    cleanup_ctx(ctx);
    ctx->super_desc = super_tone_rx_make_descriptor(NULL);
    if (ctx->super_desc == NULL) {
        send_err("super_tone_desc_failed");
        return;
    }
    size_t pos = 1;
    for (uint8_t i = 0; i < ntones; i++) {
        if (pos >= len) {
            cleanup_ctx(ctx);
            send_err("truncated_tone_spec");
            return;
        }
        uint8_t nlen = p[pos++];
        if (nlen == 0 || nlen >= MAX_TONE_NAME || pos + nlen + 1 > len) {
            cleanup_ctx(ctx);
            send_err("bad_tone_name");
            return;
        }
        int id = super_tone_rx_add_tone(ctx->super_desc);
        if (id < 0 || id >= MAX_TONES) {
            cleanup_ctx(ctx);
            send_err("add_tone_failed");
            return;
        }
        memcpy(ctx->tone_names[id], p + pos, nlen);
        ctx->tone_names[id][nlen] = '\0';
        pos += nlen;
        if (id >= ctx->num_tones) {
            ctx->num_tones = id + 1;
        }
        uint8_t nelems = p[pos++];
        if (nelems == 0 || nelems > 16 || pos + (size_t)nelems * 8 > len) {
            cleanup_ctx(ctx);
            send_err("bad_tone_elements");
            return;
        }
        for (uint8_t e = 0; e < nelems; e++) {
            int f1 = (int)read_s16(p + pos);
            int f2 = (int)read_s16(p + pos + 2);
            int min_ms = (int)read_u16(p + pos + 4);
            int max_ms = (int)read_u16(p + pos + 6);
            pos += 8;
            if (f1 < 0) {
                f1 = 0;
            }
            if (f2 < 0) {
                f2 = 0;
            }
            if (super_tone_rx_add_element(ctx->super_desc, id, f1, f2,
                                          min_ms, max_ms) < 0) {
                cleanup_ctx(ctx);
                send_err("add_element_failed");
                return;
            }
        }
    }
    ctx->super_rx = super_tone_rx_init(NULL, ctx->super_desc,
                                       on_super_tone, ctx);
    if (ctx->super_rx == NULL) {
        cleanup_ctx(ctx);
        send_err("super_tone_init_failed");
        return;
    }
    ctx->kind = ENGINE_SUPER_TONE;
    send_ok();
}

static void
handle_init_v18(struct dsp_ctx *ctx, const uint8_t *p, size_t len)
{
    if (len < 2) {
        send_err("short_v18_init");
        return;
    }
    int calling = p[0] ? TRUE : FALSE;
    uint8_t code = p[1];
    cleanup_ctx(ctx);

    switch (code) {
    case 0: /* auto: parallel RX across Baudot 45/50, V.21, V.23, DTMF */
        ctx->v18 = chappe_v18_init(calling, CHAPPE_V18_5BIT_45,
                                   on_v18_put_msg, ctx);
        ctx->v18_alt = chappe_v18_init(calling, CHAPPE_V18_5BIT_50,
                                       on_v18_put_msg, ctx);
        if (ctx->v18 == NULL || ctx->v18_alt == NULL ||
            init_fsk_ctx(ctx, 3, &ctx->fsk, calling ? FSK_V21CH1 : FSK_V21CH2,
                         calling ? FSK_V21CH2 : FSK_V21CH1,
                         8, ASYNC_PARITY_NONE, 1, FSK_FRAME_MODE_ASYNC) != 0 ||
            init_fsk_ctx(ctx, 4, &ctx->fsk_alt, -1,
                         calling ? FSK_V23CH1 : FSK_V23CH2,
                         7, ASYNC_PARITY_EVEN, 1,
                         FSK_FRAME_MODE_ASYNC) != 0) {
            cleanup_ctx(ctx);
            send_err("v18_auto_init_failed");
            return;
        }
        ctx->dtmf_rx = dtmf_rx_init(NULL, on_v18_dtmf_rx, ctx);
        ctx->v18_calling = calling;
        ctx->v18_impl = V18_IMPL_AUTO;
        break;
    case 1: /* baudot45 */
        ctx->v18 = chappe_v18_init(calling, CHAPPE_V18_5BIT_45,
                                   on_v18_put_msg, ctx);
        ctx->v18_impl = V18_IMPL_BAUDOT;
        break;
    case 2: /* baudot50 */
        ctx->v18 = chappe_v18_init(calling, CHAPPE_V18_5BIT_50,
                                   on_v18_put_msg, ctx);
        ctx->v18_impl = V18_IMPL_BAUDOT;
        break;
    case 3: /* dtmf (V.18 Annex B) */
        ctx->v18 = chappe_v18_init(calling, V18_MODE_DTMF,
                                   on_v18_put_msg, ctx);
        ctx->dtmf_tx = dtmf_tx_init(NULL);
        ctx->dtmf_rx = dtmf_rx_init(NULL, on_v18_dtmf_rx, ctx);
        if (ctx->v18 == NULL || ctx->dtmf_tx == NULL || ctx->dtmf_rx == NULL) {
            cleanup_ctx(ctx);
            send_err("v18_dtmf_init_failed");
            return;
        }
        ctx->v18_impl = V18_IMPL_DTMF;
        break;
    case 4: /* edt (V.18 Annex C: V.21 ch1 110 bps 7E2 half-duplex) */
        if (init_fsk_ctx(ctx, 0, &ctx->fsk, FSK_V21CH1_110, FSK_V21CH1_110,
                         7, ASYNC_PARITY_EVEN, 2,
                         FSK_FRAME_MODE_ASYNC) != 0) {
            cleanup_ctx(ctx);
            send_err("v18_edt_init_failed");
            return;
        }
        ctx->v18_impl = V18_IMPL_FSK;
        break;
    case 5: /* bell103 (V.18 Annex D: Bell 103 300 bps 7E1) */
        if (init_fsk_ctx(ctx, 0, &ctx->fsk,
                         calling ? FSK_BELL103CH1 : FSK_BELL103CH2,
                         calling ? FSK_BELL103CH2 : FSK_BELL103CH1,
                         7, ASYNC_PARITY_EVEN, 1,
                         FSK_FRAME_MODE_ASYNC) != 0) {
            cleanup_ctx(ctx);
            send_err("v18_bell103_init_failed");
            return;
        }
        ctx->v18_impl = V18_IMPL_FSK;
        break;
    case 6: /* v23 (V.18 Annex E: French Minitel/Videotex 75/1200 bps 7E1) */
        if (init_fsk_ctx(ctx, 0, &ctx->fsk,
                         calling ? FSK_V23CH2 : FSK_V23CH1,
                         calling ? FSK_V23CH1 : FSK_V23CH2,
                         7, ASYNC_PARITY_EVEN, 1,
                         FSK_FRAME_MODE_ASYNC) != 0) {
            cleanup_ctx(ctx);
            send_err("v18_v23_init_failed");
            return;
        }
        ctx->v18_impl = V18_IMPL_FSK;
        break;
    case 7: /* v21 (V.18 Annex F: V.21 300 bps 8N1) */
    case 8: /* v18 (V.18 Annex G: V.21 300 bps 8N1) */
        if (init_fsk_ctx(ctx, 0, &ctx->fsk,
                         calling ? FSK_V21CH1 : FSK_V21CH2,
                         calling ? FSK_V21CH2 : FSK_V21CH1,
                         8, ASYNC_PARITY_NONE, 1,
                         FSK_FRAME_MODE_ASYNC) != 0) {
            cleanup_ctx(ctx);
            send_err("v18_v21_init_failed");
            return;
        }
        ctx->v18_impl = V18_IMPL_FSK;
        break;
    default:
        send_err("bad_v18_mode");
        return;
    }

    if (ctx->v18_impl == V18_IMPL_BAUDOT && ctx->v18 == NULL) {
        cleanup_ctx(ctx);
        send_err("v18_init_failed");
        return;
    }
    ctx->kind = ENGINE_V18;
    send_ok();
}

static int
configure_t30(struct dsp_ctx *ctx, t30_state_t *t30, int calling,
              int ecm, uint16_t max_rate, const char *ident,
              const char *header, const char *path)
{
    int modems = T30_SUPPORT_V27TER;
    if (max_rate >= 7200) {
        modems |= T30_SUPPORT_V29;
    }
    if (max_rate >= 12000 || max_rate == 0) {
        modems |= T30_SUPPORT_V29 | T30_SUPPORT_V17;
    }
    t30_set_supported_modems(t30, modems);
    t30_set_supported_image_sizes(
        t30,
        T30_SUPPORT_215MM_WIDTH | T30_SUPPORT_255MM_WIDTH |
        T30_SUPPORT_303MM_WIDTH | T30_SUPPORT_UNLIMITED_LENGTH |
        T30_SUPPORT_A4_LENGTH | T30_SUPPORT_B4_LENGTH |
        T30_SUPPORT_US_LETTER_LENGTH | T30_SUPPORT_US_LEGAL_LENGTH);
    t30_set_supported_resolutions(
        t30,
        T30_SUPPORT_STANDARD_RESOLUTION | T30_SUPPORT_FINE_RESOLUTION |
        T30_SUPPORT_SUPERFINE_RESOLUTION | T30_SUPPORT_R8_RESOLUTION |
        T30_SUPPORT_R16_RESOLUTION);
    t30_set_supported_compressions(
        t30,
        T30_SUPPORT_T4_1D_COMPRESSION | T30_SUPPORT_T4_2D_COMPRESSION |
        T30_SUPPORT_T6_COMPRESSION);
    t30_set_ecm_capability(t30, ecm ? TRUE : FALSE);
    if (ident[0] != '\0') {
        t30_set_tx_ident(t30, ident);
    }
    if (header[0] != '\0') {
        t30_set_tx_page_header_info(t30, header);
    }
    t30_set_phase_b_handler(t30, on_t30_phase_b, ctx);
    t30_set_phase_d_handler(t30, on_t30_phase_d, ctx);
    t30_set_phase_e_handler(t30, on_t30_phase_e, ctx);
    if (calling) {
        t30_set_tx_file(t30, path, -1, -1);
    } else {
        t30_set_rx_file(t30, path, -1);
    }
    return 0;
}

static int
parse_fax_init(const uint8_t *p, size_t len, int *calling, int *ecm,
               uint16_t *max_rate, char *ident, char *header,
               char *path, size_t path_cap)
{
    if (len < 8) {
        return -1;
    }
    size_t pos = 0;
    *calling = p[pos++] ? TRUE : FALSE;
    *ecm = p[pos++] ? TRUE : FALSE;
    *max_rate = read_u16(p + pos);
    pos += 2;
    uint8_t ilen = p[pos++];
    if (ilen > T30_MAX_IDENT_LEN || pos + ilen + 1 > len) {
        return -1;
    }
    memcpy(ident, p + pos, ilen);
    ident[ilen] = '\0';
    pos += ilen;
    uint8_t hlen = p[pos++];
    if (hlen > T30_MAX_PAGE_HEADER_INFO || pos + hlen + 2 > len) {
        return -1;
    }
    memcpy(header, p + pos, hlen);
    header[hlen] = '\0';
    pos += hlen;
    uint16_t plen = read_u16(p + pos);
    pos += 2;
    if (plen == 0 || plen >= path_cap || pos + plen > len) {
        return -1;
    }
    memcpy(path, p + pos, plen);
    path[plen] = '\0';
    return 0;
}

static void
handle_init_fax(struct dsp_ctx *ctx, int is_t38, const uint8_t *p, size_t len)
{
    int calling = 0;
    int ecm = 1;
    uint16_t max_rate = 14400;
    char ident[T30_MAX_IDENT_LEN + 1];
    char header[T30_MAX_PAGE_HEADER_INFO + 1];
    char path[1024];

    if (parse_fax_init(p, len, &calling, &ecm, &max_rate,
                       ident, header, path, sizeof(path)) != 0) {
        send_err("bad_fax_init");
        return;
    }
    cleanup_ctx(ctx);
    if (!is_t38) {
        ctx->fax = fax_init(NULL, calling);
        if (ctx->fax == NULL) {
            send_err("fax_init_failed");
            return;
        }
        fax_set_transmit_on_idle(ctx->fax, TRUE);
        t30_state_t *t30 = fax_get_t30_state(ctx->fax);
        configure_t30(ctx, t30, calling, ecm, max_rate, ident, header, path);
        ctx->kind = ENGINE_FAX_AUDIO;
    } else {
        ctx->t38 = t38_terminal_init(NULL, calling, on_t38_tx_packet, ctx);
        if (ctx->t38 == NULL) {
            send_err("t38_init_failed");
            return;
        }
        ctx->t38_core = t38_terminal_get_t38_core_state(ctx->t38);
        t38_set_t38_version(ctx->t38_core, 0);
        t38_set_max_datagram_size(ctx->t38_core, 400);
        t38_set_data_rate_management_method(
            ctx->t38_core, T38_DATA_RATE_MANAGEMENT_TRANSFERRED_TCF);
        t38_set_data_transport_protocol(ctx->t38_core, T38_TRANSPORT_UDPTL);
        t30_state_t *t30 = t38_terminal_get_t30_state(ctx->t38);
        configure_t30(ctx, t30, calling, ecm, max_rate, ident, header, path);
        ctx->kind = ENGINE_FAX_T38;
    }
    send_ok();
}

static float
band_energy(const int16_t *buf, int n, float f1, float f2)
{
    goertzel_descriptor_t d1, d2;
    goertzel_state_t s1, s2;
    make_goertzel_descriptor(&d1, f1, n);
    make_goertzel_descriptor(&d2, f2, n);
    goertzel_init(&s1, &d1);
    goertzel_init(&s2, &d2);
    goertzel_update(&s1, buf, n);
    goertzel_update(&s2, buf, n);
    return (float)goertzel_result(&s1) + (float)goertzel_result(&s2);
}

static void
handle_v18_rx(struct dsp_ctx *ctx, const int16_t *buf, int n)
{
    switch (ctx->v18_impl) {
    case V18_IMPL_BAUDOT:
        if (ctx->v18 != NULL) {
            v18_rx(ctx->v18, buf, n);
        }
        break;
    case V18_IMPL_FSK:
        if (ctx->fsk.rx != NULL) {
            fsk_rx(ctx->fsk.rx, buf, n);
        }
        break;
    case V18_IMPL_DTMF:
        if (ctx->dtmf_rx != NULL) {
            dtmf_rx(ctx->dtmf_rx, buf, n);
        }
        break;
    case V18_IMPL_AUTO: {
        if (ctx->auto_locked == 0 && n >= 80) {
            float e_v23 = ctx->v18_calling
                              ? band_energy(buf, n, 1300.0f, 2100.0f)
                              : band_energy(buf, n, 390.0f, 450.0f);
            float e_v21 = ctx->v18_calling
                              ? band_energy(buf, n, 1650.0f, 1850.0f)
                              : band_energy(buf, n, 980.0f, 1180.0f);
            float e_bdt = band_energy(buf, n, 1400.0f, 1800.0f);
            const float thresh = 1.0e5f;
            if (e_v23 > thresh && e_v23 > 3.0f * e_v21 &&
                e_v23 > 3.0f * e_bdt) {
                if (ctx->fsk_alt.rx != NULL) {
                    fsk_rx(ctx->fsk_alt.rx, buf, n);
                }
            } else if (e_v21 > thresh && e_v21 > 3.0f * e_v23 &&
                       e_v21 > 3.0f * e_bdt) {
                if (ctx->fsk.rx != NULL) {
                    fsk_rx(ctx->fsk.rx, buf, n);
                }
            } else if (e_bdt > thresh) {
                if (ctx->v18 != NULL) {
                    v18_rx(ctx->v18, buf, n);
                }
                if (ctx->v18_alt != NULL) {
                    v18_rx(ctx->v18_alt, buf, n);
                }
            }
            if (ctx->dtmf_rx != NULL) {
                dtmf_rx(ctx->dtmf_rx, buf, n);
            }
            break;
        }
        if (ctx->auto_locked == 1 && ctx->v18 != NULL) {
            v18_rx(ctx->v18, buf, n);
        } else if (ctx->auto_locked == 2 && ctx->v18_alt != NULL) {
            v18_rx(ctx->v18_alt, buf, n);
        } else if (ctx->auto_locked == 3 && ctx->fsk.rx != NULL) {
            fsk_rx(ctx->fsk.rx, buf, n);
        } else if (ctx->auto_locked == 4 && ctx->fsk_alt.rx != NULL) {
            fsk_rx(ctx->fsk_alt.rx, buf, n);
        } else if (ctx->auto_locked == 5 && ctx->dtmf_rx != NULL) {
            dtmf_rx(ctx->dtmf_rx, buf, n);
        }
        break;
    }
    case V18_IMPL_NONE:
        break;
    }
}

static int
handle_v18_tx(struct dsp_ctx *ctx, int16_t *buf, int req)
{
    switch (ctx->v18_impl) {
    case V18_IMPL_BAUDOT:
        return ctx->v18 != NULL ? v18_tx(ctx->v18, buf, req) : 0;
    case V18_IMPL_FSK:
    case V18_IMPL_AUTO:
        if (ctx->fsk.tx != NULL && ctx->fsk.bit_count > 0) {
            return fsk_tx(ctx->fsk.tx, buf, req);
        }
        return 0;
    case V18_IMPL_DTMF:
        return ctx->dtmf_tx != NULL ? dtmf_tx(ctx->dtmf_tx, buf, req) : 0;
    case V18_IMPL_NONE:
        return 0;
    }
    return 0;
}

static void
handle_rx_pcm(struct dsp_ctx *ctx, const uint8_t *p, size_t len)
{
    if (len == 0 || (len & 1U) != 0) {
        return;
    }
    size_t nsamples = len / 2;
    if (nsamples > MAX_PCM_SAMPLES) {
        nsamples = MAX_PCM_SAMPLES;
    }
    int16_t buf[MAX_PCM_SAMPLES];
    le16_to_host(p, buf, nsamples);
    int n = (int)nsamples;

    switch (ctx->kind) {
    case ENGINE_FAX_TONE:
        if (ctx->cng_rx != NULL) {
            modem_connect_tones_rx(ctx->cng_rx, buf, n);
        }
        if (ctx->ced_rx != NULL) {
            modem_connect_tones_rx(ctx->ced_rx, buf, n);
        }
        break;
    case ENGINE_SUPER_TONE:
        if (ctx->super_rx != NULL) {
            super_tone_rx(ctx->super_rx, buf, n);
        }
        break;
    case ENGINE_V18:
        handle_v18_rx(ctx, buf, n);
        break;
    case ENGINE_FAX_AUDIO:
        if (ctx->fax != NULL) {
            fax_rx(ctx->fax, buf, n);
        }
        break;
    case ENGINE_FAX_T38:
    case ENGINE_NONE:
        break;
    }
}

static void
handle_tx_pcm(struct dsp_ctx *ctx, const uint8_t *p, size_t len)
{
    if (len < 2) {
        send_err("short_tx_pcm");
        return;
    }
    uint16_t req = read_u16(p);
    if (req == 0 || req > MAX_PCM_SAMPLES) {
        send_err("bad_tx_samples");
        return;
    }
    int16_t buf[MAX_PCM_SAMPLES];
    memset(buf, 0, (size_t)req * sizeof(int16_t));
    int got = 0;

    if (ctx->kind == ENGINE_V18) {
        got = handle_v18_tx(ctx, buf, (int)req);
    } else if (ctx->kind == ENGINE_FAX_AUDIO && ctx->fax != NULL) {
        got = fax_tx(ctx->fax, buf, (int)req);
    }
    if (got < 0) {
        got = 0;
    }
    if (got < (int)req) {
        memset(buf + got, 0, (size_t)((int)req - got) * sizeof(int16_t));
    }

    uint8_t out[1 + MAX_PCM_SAMPLES * 2];
    out[0] = EVT_TX_PCM;
    host_to_le16(buf, out + 1, req);
    send_frame(out, 1 + (size_t)req * 2);
}

static void
handle_v18_put(struct dsp_ctx *ctx, const uint8_t *p, size_t len)
{
    if (ctx->kind != ENGINE_V18) {
        send_err("not_v18");
        return;
    }
    if (len == 0) {
        send_ok();
        return;
    }
    switch (ctx->v18_impl) {
    case V18_IMPL_BAUDOT:
        if (ctx->v18 == NULL || v18_put(ctx->v18, (const char *)p, (int)len) < 0) {
            send_err("v18_put_failed");
            return;
        }
        send_ok();
        return;
    case V18_IMPL_FSK:
    case V18_IMPL_AUTO:
        fsk_enqueue_bytes(&ctx->fsk, p, len);
        send_ok();
        return;
    case V18_IMPL_DTMF: {
        char text[256];
        char digits[1024];
        size_t n = len >= sizeof(text) ? sizeof(text) - 1 : len;
        memcpy(text, p, n);
        text[n] = '\0';
        int dlen = v18_encode_dtmf(ctx->v18, digits, text);
        if (dlen < 0) {
            send_err("v18_dtmf_encode_failed");
            return;
        }
        if (dlen > 0) {
            dtmf_tx_put(ctx->dtmf_tx, digits, dlen);
        }
        send_ok();
        return;
    }
    case V18_IMPL_NONE:
        send_err("not_v18");
        return;
    }
}

static void
handle_t38_rx(struct dsp_ctx *ctx, const uint8_t *p, size_t len)
{
    if (ctx->kind != ENGINE_FAX_T38 || ctx->t38_core == NULL || len < 2) {
        return;
    }
    uint16_t seq = read_u16(p);
    (void)t38_core_rx_ifp_packet(ctx->t38_core, p + 2, (int)(len - 2), seq);
}

static void
handle_t38_tick(struct dsp_ctx *ctx, const uint8_t *p, size_t len)
{
    if (ctx->kind != ENGINE_FAX_T38 || ctx->t38 == NULL || len < 2) {
        return;
    }
    uint16_t samples = read_u16(p);
    (void)t38_terminal_send_timeout(ctx->t38, (int)samples);
}

int
main(void)
{
    TIFFSetErrorHandler(NULL);
    TIFFSetWarningHandler(NULL);

    struct dsp_ctx ctx;
    memset(&ctx, 0, sizeof(ctx));

    uint8_t *buf = (uint8_t *)malloc(MAX_FRAME_LEN);
    if (buf == NULL) {
        return 1;
    }

    for (;;) {
        uint8_t hdr[4];
        int rc = read_exact(STDIN_FILENO, hdr, 4);
        if (rc <= 0) {
            break;
        }
        uint32_t net_len = 0;
        memcpy(&net_len, hdr, 4);
        uint32_t flen = ntohl(net_len);
        if (flen == 0 || flen > MAX_FRAME_LEN) {
            send_err("bad_frame_len");
            break;
        }
        rc = read_exact(STDIN_FILENO, buf, flen);
        if (rc <= 0) {
            break;
        }
        uint8_t cmd = buf[0];
        const uint8_t *body = buf + 1;
        size_t blen = flen - 1;

        switch (cmd) {
        case CMD_INIT_FAX_TONE:
            handle_init_fax_tone(&ctx, body, blen);
            break;
        case CMD_INIT_SUPER_TONE:
            handle_init_super_tone(&ctx, body, blen);
            break;
        case CMD_INIT_V18:
            handle_init_v18(&ctx, body, blen);
            break;
        case CMD_INIT_FAX_AUDIO:
            handle_init_fax(&ctx, 0, body, blen);
            break;
        case CMD_INIT_FAX_T38:
            handle_init_fax(&ctx, 1, body, blen);
            break;
        case CMD_RX_PCM:
            handle_rx_pcm(&ctx, body, blen);
            break;
        case CMD_TX_PCM:
            handle_tx_pcm(&ctx, body, blen);
            break;
        case CMD_V18_PUT:
            handle_v18_put(&ctx, body, blen);
            break;
        case CMD_T38_RX:
            handle_t38_rx(&ctx, body, blen);
            break;
        case CMD_T38_TICK:
            handle_t38_tick(&ctx, body, blen);
            break;
        case CMD_STOP:
            cleanup_ctx(&ctx);
            send_ok();
            free(buf);
            return 0;
        default:
            send_err("unknown_cmd");
            break;
        }
    }

    cleanup_ctx(&ctx);
    free(buf);
    return 0;
}
