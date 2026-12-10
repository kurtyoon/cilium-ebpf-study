#!/usr/bin/env bash
# Check the macOS toolchain chapter 02 builds with: Go at GO_VERSION and Homebrew clang at CLANG_MAJOR with the bpf
# target. Installs nothing; prints what to install when a check fails.
set -euo pipefail
# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

# brew install llvm@N puts clang under opt/llvm@N; the unversioned llvm formula is used when it is that major.
if [ -z "${CLANG:-}" ]; then
  CLANG="/opt/homebrew/opt/llvm@$CLANG_MAJOR/bin/clang"
  [ -x "$CLANG" ] || CLANG=/opt/homebrew/opt/llvm/bin/clang
fi
bad=0

go_have=$(go version 2>/dev/null | awk '{print $3}' || true)
case "$go_have" in
  "go$GO_VERSION" | "go$GO_VERSION".*) echo "go: $go_have" ;;
  *) echo "go: want $GO_VERSION.x, have '${go_have:-none}'" >&2; bad=1 ;;
esac

clang_have=$("$CLANG" --version 2>/dev/null | sed -nE '1s/.*clang version ([0-9]+)\..*/\1/p' || true)
if [ "$clang_have" != "$CLANG_MAJOR" ]; then
  echo "clang: want $CLANG_MAJOR at $CLANG (brew install llvm@$CLANG_MAJOR), have '${clang_have:-none}'" >&2
  bad=1
elif ! "$CLANG" -print-targets 2>/dev/null | grep -E '^[[:space:]]+bpf[[:space:]]' >/dev/null; then
  echo "clang: $CLANG has no bpf target" >&2
  bad=1
else
  echo "clang: $clang_have with bpf target ($CLANG)"
fi

exit "$bad"
