#!/usr/bin/env bash

# Check that preview APIs are locked for a stable project, warned-about for
# LIBDRAGON_PREVIEW=1, and fully unlocked for LIBDRAGON_PREVIEW=2.
#
# This is what makes the single-branch model safe to rely on: a stable project
# must keep building even though the headers it includes also declare preview
# APIs, and it must not be able to reach those APIs by accident.

set -uo pipefail

: "${N64_CC:?}"
: "${N64_CFLAGS:?}"
: "${N64_CXX:?}"
: "${N64_CXXFLAGS:?}"
: "${N64_INCLUDEDIR:?}"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

checks=0
failures=0

# build <stable|preview|warning> <source> [extra flags...]
# Compiles a snippet, leaving the diagnostics in $output and the compiler exit
# code in $status. This has to be a real compilation rather than -fsyntax-only,
# as the error attribute is only reported once the compiler knows that the call
# survived optimization.
build() {
    local preview=""
    case "$1" in
    warning) preview=-DLIBDRAGON_PREVIEW=1 ;;
    preview) preview=-DLIBDRAGON_PREVIEW=2 ;;
    esac
    printf '%s\n' "$2" > "$tmp/snippet.$extension"
    # Treat the SDK headers as system headers even with a separately staged SDK.
    # Otherwise tests could miss a suppressed preview diagnostic.
    output=$($compiler $flags $preview -fdiagnostics-color=never \
        -isystem "$N64_INCLUDEDIR" "${@:3}" \
        -c -o "$tmp/snippet.o" "$tmp/snippet.$extension" 2>&1)
    status=$?
    checks=$((checks + 1))
}

fail() {
    echo "FAIL [$language]: $*"
    failures=$((failures + 1))
}

# expect <stable|preview|warning> <compiles|rejected> <description> <source> [extra flags...]
expect() {
    build "$1" "$4" "${@:5}"
    case "$2" in
    compiles)
        if [ $status -ne 0 ]; then
            fail "[$1] $3: expected to compile"
            echo "$output"
        fi
        ;;
    rejected)
        if [ $status -eq 0 ]; then
            fail "[$1] $3: expected to be rejected, but it compiled"
        fi
        ;;
    esac
}

# expect_diagnostic <stable|preview|warning> <description> <source> [extra flags...]
# Like expect, but only requires the preview message to be reported, without
# caring whether it was reported as an error or as a warning.
expect_diagnostic() {
    build "$1" "$3" "${@:4}"
    if ! grep -q 'libdragon preview API' <<< "$output"; then
        fail "[$1] $2: expected a preview diagnostic"
        echo "$output"
    fi
}

# expect_notice_count <stable|preview|warning> <count> <description> <source> [extra flags...]
# Require successful compilation and the requested number of preview notices.
expect_notice_count() {
    build "$1" "$4" "${@:5}"
    local notice_count
    notice_count=$(grep -Ec '(warning:|note:).*libdragon preview API' <<< "$output")

    if [ $status -ne 0 ]; then
        fail "[$1] $3: expected to compile"
        echo "$output"
    elif [ "$notice_count" -ne "$2" ]; then
        fail "[$1] $3: expected $2 preview notice(s), got $notice_count"
        echo "$output"
    fi
}

# expect_header_notice <description> <source> [extra flags...]
expect_header_notice() {
    expect_notice_count warning 1 "$@"
}

headers='
#include <GL/gl.h>
#include <GL/glu.h>
#include <GL/gl_integration.h>
#include <GL/gl.h>
#include <GL/glu.h>
#include <GL/gl_integration.h>
'

cat > "$tmp/shadow.h" <<'EOF'
static inline int shadow_example(void)
{
    int value = 1;
    int result;

    {
        int value = 2;
        result = value;
    }

    return value + result;
}
EOF

for language in c c++; do
    if [ "$language" = c ]; then
        compiler="$N64_CC"
        flags="$N64_CFLAGS"
        extension=c
    else
        compiler="$N64_CXX"
        flags="$N64_CXXFLAGS"
        extension=cpp
    fi

    echo "    [CHECK] preview ($language)"

    # A stable project must keep building even though rdk.h also declares
    # preview APIs.
    expect stable compiles "including rdk.h" '
    #include <rdk.h>
    '
    expect preview compiles "including rdk.h" '
    #include <rdk.h>
    '
    expect warning compiles "including rdk.h" '
    #include <rdk.h>
    '

    # Headers that the user includes explicitly are locked as a whole.
    for header in GL/gl.h GL/glu.h GL/gl_integration.h; do
        expect stable rejected "including $header" "
        #include <$header>
        "
        expect preview compiles "including $header" "
        #include <$header>
        "
        expect_header_notice "including $header" "
        #include <$header>
        "
    done

    # Single entry points reached through rdk.h are locked one at a time.
    expect stable rejected "calling a preview function" '
    #include <rdk.h>
    float f(void) { return model64_anim_get_length(0, "anim"); }
    '
    expect preview compiles "using a preview API" '
    #include <rdk.h>
    float f(void) { model64_t *m = model64_load("x"); return model64_anim_get_length(m, "anim"); }
    '

    # Warning mode: the call must succeed, but still emit a preview diagnostic.
    expect warning compiles "calling a preview function" '
    #include <rdk.h>
    float f(void) { return model64_anim_get_length(0, "anim"); }
    '
    expect_diagnostic warning "calling a preview function warns" '
    #include <rdk.h>
    float f(void) { return model64_anim_get_length(0, "anim"); }
    '

    # Taking the address of a preview function sidesteps the error attribute, so
    # only the deprecated backstop reports it.
    expect_diagnostic stable "taking the address of a preview function" '
    #include <rdk.h>
    void *p = (void*)model64_free;
    '

    # LIBDRAGON_PREVIEW_SYM uses unavailable on fields: layout stays visible for
    # ABI reasons, but reading the field is an error without preview.
    expect stable rejected "accessing a preview struct field" '
    #include <preview.h>
    typedef struct {
        int a;
        LIBDRAGON_PREVIEW_SYM int b;
    } probe_t;
    int f(probe_t *p) { return p->b; }
    '
    expect preview compiles "accessing a preview struct field" '
    #include <preview.h>
    typedef struct {
        int a;
        LIBDRAGON_PREVIEW_SYM int b;
    } probe_t;
    int f(probe_t *p) { return p->b; }
    '
    expect warning compiles "accessing a preview struct field" '
    #include <preview.h>
    typedef struct {
        int a;
        LIBDRAGON_PREVIEW_SYM int b;
    } probe_t;
    int f(probe_t *p) { return p->b; }
    '
    expect_diagnostic warning "accessing a preview struct field warns" '
    #include <preview.h>
    typedef struct {
        int a;
        LIBDRAGON_PREVIEW_SYM int b;
    } probe_t;
    int f(probe_t *p) { return p->b; }
    '

    expect_notice_count preview 0 "preview headers with LIBDRAGON_PREVIEW=2" "$headers"
    expect_notice_count warning 0 "preview headers during an internal build" "$headers" \
        -D__LIBDRAGON_INTERNAL_BUILD
    expect_notice_count warning 3 "including three preview headers twice" "$headers"

    # The old guard leaked -Wsystem-headers past diagnostic pop. This fixture
    # makes that regression independent of the installed standard library.
    expect warning compiles "including a system header after a preview header" '
    #include <GL/gl.h>
    #include <shadow.h>
    ' -Werror=shadow -isystem "$tmp"
done

if [ $failures -ne 0 ]; then
    echo "$failures preview check(s) failed"
    exit 1
fi

echo "$checks preview checks passed (C and C++)"
