#!/usr/bin/env bash
# Builds every test/native/*_test.c together with src/*.c and runs it, once
# plain and once with AddressSanitizer and UndefinedBehaviorSanitizer. Fails
# when a test fails to build or returns non-zero.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cc="${CC:-clang}"

shopt -s nullglob
tests=("$root"/test/native/*_test.c)
sources=("$root"/src/*.c)
if [ ${#tests[@]} -eq 0 ]; then
  echo "No native tests yet (test/native/*_test.c): nothing to run."
  exit 0
fi

out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT

# The handler under test installs its own SIGSEGV, SIGBUS, SIGABRT, SIGILL
# and SIGFPE handlers: ASan must leave those signals to it. A test can still
# set its own options with __asan_default_options.
export ASAN_OPTIONS="${ASAN_OPTIONS:-allow_user_segv_handler=1:handle_segv=0:handle_sigbus=0:handle_abort=0:handle_sigill=0:handle_sigfpe=0:detect_leaks=1}"
export UBSAN_OPTIONS="${UBSAN_OPTIONS:-print_stacktrace=1:halt_on_error=1}"

common=(-std=gnu11 -D_GNU_SOURCE -g -O1 -Wall -Wextra -Werror -pthread -I"$root/src")
sanitize=(-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer)

failed=0
for test in "${tests[@]}"; do
  name="$(basename "$test" .c)"
  for mode in plain sanitized; do
    flags=("${common[@]}")
    [ "$mode" = sanitized ] && flags+=("${sanitize[@]}")
    binary="$out/$name-$mode"
    if ! "$cc" "${flags[@]}" "${sources[@]}" "$test" -o "$binary" -ldl; then
      echo "FAIL $name ($mode): does not build"
      failed=1
      continue
    fi
    # Run from a scratch directory, so reports a test writes stay out of
    # the checkout.
    if (cd "$out" && "$binary"); then
      echo "ok   $name ($mode)"
    else
      echo "FAIL $name ($mode): exit $?"
      failed=1
    fi
  done
done
exit "$failed"
