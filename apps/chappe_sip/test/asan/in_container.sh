#!/usr/bin/env bash
# Copyright 2026 Benoit Chesneau
# SPDX-License-Identifier: Apache-2.0
#
# The container side of test/asan/run.sh: runs in /work (a copy of the
# umbrella) with MODE, SUITES, DETECT_LEAKS and FUZZ_* set, and writes its
# reports under /out. rebar3 runs at the umbrella root, the C tools in
# apps/chappe_sip.
set -euo pipefail

cd /work
app=/work/apps/chappe_sip
supp=$app/test/asan
arch=$(uname -m)

# Build both profiles with the NIF sanitized, then keep ct from relinking
# it: its hook would rebuild it without the sanitizer, and run the compiler
# under the preloaded runtime. build.sh's NIF stamp keys on ENGINE_SANITIZE,
# CC and ENGINE_EXTRA_CFLAGS, so a volume shared between modes relinks the
# NIF but keeps sofia.
build_nif() {
    export ENGINE_SANITIZE=$1
    export ENGINE_EXTRA_CFLAGS=${2:-}
    scripts/fetch_deps.sh
    rebar3 compile
    rebar3 as test compile
    export SKIP_ENGINE_BUILD=1
}

# ASan + UBSan, every UBSan check fatal at compile time
# (-fno-sanitize-recover) and at run time (halt_on_error). gcc links
# libubsan as a dependency of the NIF; libasan must come first, hence the
# preload. +Mea min turns the BEAM's own allocators off, so what the NIF
# takes with enif_alloc comes from malloc and ASan sees a use after
# enif_free or an overflow of it.
# Compile and run minimal reproductions in c_src/sofia-patches/repro/
# against a built libsofia-sip-ua.a under ASan + UBSan (+ LSan when enabled).
run_patch_repros() {
    local dist=$1 cc=$2 extra=$3
    shift 3
    local inc libs out rc=0 src name
    inc=$(ls -d "$dist"/include/sofia-sip-* | head -1)
    libs=$(PKG_CONFIG_PATH="$dist/lib/pkgconfig" \
        pkg-config --static --libs sofia-sip-ua 2>/dev/null || \
        echo "-L$dist/lib -lsofia-sip-ua -lssl -lcrypto -lpthread")
    out=$(mktemp -d)
    for src in "$@"; do
        name=$(basename "$src" .c)
        echo "==> sofia-patch repro: $name ($cc)"
        "$cc" -O1 -g -Wall -Wextra -fno-omit-frame-pointer \
            -fsanitize=address,undefined -fno-sanitize-recover=undefined \
            $extra -I"$inc" "$src" $libs -o "$out/$name" || { rc=1; continue; }
        ASAN_OPTIONS="detect_leaks=$DETECT_LEAKS:abort_on_error=1:halt_on_error=1" \
        UBSAN_OPTIONS="halt_on_error=1:print_stacktrace=1" \
        LSAN_OPTIONS="suppressions=$supp/lsan.supp" \
            "$out/$name" || rc=1
    done
    rm -rf "$out"
    return $rc
}

run_asan_suites() {
    build_nif address,undefined -fno-sanitize-recover=undefined
    run_patch_repros "$app/c_src/build/dist" gcc "" \
        "$app"/c_src/sofia-patches/repro/*.c || return 1
    export LSAN_OPTIONS=suppressions=$supp/lsan.supp
    export ASAN_OPTIONS=detect_leaks=$DETECT_LEAKS:abort_on_error=1:halt_on_error=1
    export UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1
    local start=$SECONDS rc=0
    # the suites that start peer nodes need epmd; started here, outside
    # the preload, as the BEAM would otherwise start it under libasan
    epmd -daemon
    ERL_FLAGS="+Mea min" LD_PRELOAD=$(gcc -print-file-name=libasan.so) \
        rebar3 ct --suite "$1" || rc=$?
    echo "==> asan: ct exit $rc in $((SECONDS - start)) s"
    return $rc
}

# TSan with clang: gcc 14's libtsan crashes any non-instrumented program it
# is preloaded into on arm64 (even sh), clang's runtime does not. build.sh
# compiles the shim with $CC, so CC is clang for this build only.
run_tsan_suites() {
    CC=clang-19 build_nif thread
    # ignore_noninstrumented_modules: the libc calls the BEAM makes (uname,
    # strlen on its own buffers) are not checked; its locks still order the
    # NIF's accesses. detect_deadlocks=0: the BEAM holds more than the 64
    # locks at once that the lock-order detector tracks, which aborts it
    # (CHECK failed in sanitizer_deadlock_detector.h) and hangs the VM.
    # halt_on_error stays off so one run lists every race;
    # any report still fails the run (counted below from the log).
    export TSAN_OPTIONS="suppressions=$supp/tsan.supp \
ignore_noninstrumented_modules=1 detect_deadlocks=0 history_size=4 \
log_path=/out/tsan exitcode=66"
    rm -rf /out/tsan.* /out/ct
    mkdir -p /out/ct
    # ct_run straight from erl, not rebar3: rebar3 forks git and the like at
    # startup, and the BEAM hangs in that fork under TSan
    local suites
    suites=$(printf '%s' "$1" | sed -e 's|apps/chappe_sip/test/||g')
    set +e
    LD_PRELOAD=$(clang-19 -print-file-name="libclang_rt.tsan-$arch.so") \
        setarch "$arch" -R erl -noshell -pa /work/_build/test/lib/*/ebin \
        -pa /work/_build/test/lib/chappe_sip/test -eval "
            Suites = [list_to_atom(S) || S <- string:split(\"$suites\", \",\", all)],
            R = ct:run_test([{dir, \"/work/_build/test/lib/chappe_sip/test\"},
                             {suite, Suites}, {logdir, \"/out/ct\"},
                             {auto_compile, false}]),
            io:format(\"ct: ~p~n\", [R]),
            case R of
                {_, 0, {_, 0}} -> halt(0);
                _ -> halt(1)
            end."
    rc=$?
    set -e
    reports=$(cat /out/tsan.* 2>/dev/null | grep -c '^WARNING: ThreadSanitizer' || true)
    echo "==> tsan: ct exit $rc, $reports report(s) in _build/nif-check/tsan"
    cat /out/tsan.* 2>/dev/null | head -400 || true
    [ "$rc" -eq 0 ] && [ "$reports" -eq 0 ]
}

lint_c() {
    unset ENGINE_SANITIZE
    cd "$app"
    c_src/build.sh
    local erts sofia_inc src srcs
    srcs=("$app"/c_src/nif/*.c)
    erts=$(erl -noshell -eval \
        'io:format("~ts/erts-~ts/include", [code:root_dir(), erlang:system_info(version)]), halt().')
    sofia_inc=$(ls -d "$app"/c_src/build/dist/include/sofia-sip-* | head -1)
    # the shim's own flags (build.sh), as a compilation database with one
    # entry per file
    local flags=(-std=gnu17 -O2 -fPIC -Wall -Wextra "-I$erts" "-I$sofia_inc")
    {
        local sep=''
        printf '['
        for src in "${srcs[@]}"; do
            printf '%s{"directory":"%s/c_src","file":"%s","arguments":["cc"' \
                "$sep" "$app" "$src"
            for f in "${flags[@]}" -c "$src"; do printf ',"%s"' "$f"; done
            printf ']}'
            sep=','
        done
        printf ']\n'
    } >"$app"/c_src/build/compile_commands.json
    cp "$app"/c_src/build/compile_commands.json /out/
    local rc=0
    echo "==> clang-tidy (c_src/.clang-tidy)"
    clang-tidy-19 -p "$app"/c_src/build --quiet "${srcs[@]}" \
        >/out/clang-tidy.txt 2>&1 || rc=1
    cat /out/clang-tidy.txt
    echo "==> gcc -fanalyzer"
    : >/out/fanalyzer.txt
    for src in "${srcs[@]}"; do
        gcc -fanalyzer -fdiagnostics-plain-output "${flags[@]}" -c "$src" \
            -o /dev/null >>/out/fanalyzer.txt 2>&1 || rc=1
    done
    cat /out/fanalyzer.txt
    # gcc reports analyzer findings as warnings: any one fails the job
    if grep -q '\[-Wanalyzer-' /out/fanalyzer.txt; then rc=1; fi
    # The .so exports no shim symbol but nif_init (build.sh builds the shim
    # with -fvisibility=hidden): an exported shim name could clash with
    # sofia's or another NIF's. sofia's own exports are not checked: the
    # names looked for are those the shim's objects define.
    echo "==> shim symbols the NIF exports"
    local objs shim so=$app/priv/lib/chappe_sip_engine_nif.so
    objs=$(mktemp -d)
    for src in "${srcs[@]}"; do
        gcc "${flags[@]}" -c "$src" -o "$objs/$(basename "$src" .c).o"
    done
    shim=$(nm -g --defined-only "$objs"/*.o | awk 'NF == 3 {print $3}' |
        sort -u)
    nm -D --defined-only "$so" | awk 'NF == 3 {print $3}' | sort -u |
        comm -12 - <(printf '%s\n' "$shim") | grep -vx nif_init \
        >/out/exports.txt || true
    rm -rf "$objs"
    if [ -s /out/exports.txt ]; then
        echo "error: the NIF exports shim symbols other than nif_init:"
        cat /out/exports.txt
        rc=1
    fi
    echo "==> lint-c: $(grep -c 'warning:\|error:' /out/clang-tidy.txt || true) clang-tidy," \
        "$(grep -c '\[-Wanalyzer-' /out/fanalyzer.txt || true) analyzer finding(s)," \
        "$(wc -l </out/exports.txt) exported shim symbol(s)"
    return $rc
}

fuzz() {
    local rc=0
    unset ENGINE_SANITIZE
    "$app"/c_src/fuzz/build.sh
    run_patch_repros "$app/c_src/build/fuzz/dist" clang-19 \
        "-fsanitize=fuzzer-no-link -fno-sanitize=function" \
        "$app/c_src/sofia-patches/repro/url_canonize.c" \
        "$app/c_src/sofia-patches/repro/msg_serialize.c" \
        "$app/c_src/sofia-patches/repro/url_param.c" \
        "$app/c_src/sofia-patches/repro/msg_date.c" || rc=1
    "$app"/c_src/fuzz/run.sh "$FUZZ_TIME" /out || rc=1
    if [ -n "$SUITES" ]; then
        export FUZZ=1
        run_asan_suites "$SUITES" || rc=1
    fi
    return $rc
}

case "$MODE" in
    asan) run_asan_suites "$SUITES" ;;
    tsan) run_tsan_suites "$SUITES" ;;
    lint-c) lint_c ;;
    fuzz) fuzz ;;
    *) echo "unknown mode $MODE" >&2; exit 2 ;;
esac
