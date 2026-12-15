/*
 * Copyright 2026 Benoit Chesneau
 * SPDX-License-Identifier: Apache-2.0
 *
 * Compatibility layer between spandsp 0.0.6 (Debian/Ubuntu/Homebrew) and
 * freeswitch/spandsp 3.x (SPANDSP_RELEASE_DATE >= 20230620).
 */

#ifndef CHAPPE_DSP_COMPAT_H
#define CHAPPE_DSP_COMPAT_H

#include <spandsp.h>
#include <spandsp/version.h>

#if defined(SPANDSP_RELEASE_DATE) && (SPANDSP_RELEASE_DATE >= 20230620)
#define CHAPPE_V18_5BIT_45 V18_MODE_WEITBRECHT_5BIT_4545
#define CHAPPE_V18_5BIT_50 V18_MODE_WEITBRECHT_5BIT_50
#define CHAPPE_V18_NEW_API 1
#else
#define CHAPPE_V18_5BIT_45 V18_MODE_5BIT_45
#define CHAPPE_V18_5BIT_50 V18_MODE_5BIT_50
#define CHAPPE_V18_NEW_API 0
#endif

static inline v18_state_t *
chappe_v18_init(int calling_party, int mode, put_msg_func_t put_msg, void *user_data)
{
#if CHAPPE_V18_NEW_API
    return v18_init(NULL, calling_party, mode, V18_AUTOMODING_GLOBAL,
                    put_msg, user_data, NULL, NULL);
#else
    return v18_init(NULL, calling_party, mode, put_msg, user_data);
#endif
}

#endif /* CHAPPE_DSP_COMPAT_H */
