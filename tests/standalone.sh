#!/usr/bin/env bash
# Standalone bundling fixtures. Builds small Mach-O programs, bundles them, and
# runs the bundled copies with the originals moved away.
set -euo pipefail

appify=${1:-./zig-out/bin/appify}
case $appify in
  /*) ;;
  *) appify="$PWD/$appify" ;;
esac
[ -x "$appify" ] || { echo "no appify at $appify" >&2; exit 1; }

cc=/usr/bin/clang
work=$(mktemp -d "${TMPDIR:-/tmp}appify-standalone.XXXXXX" 2>/dev/null || mktemp -d /tmp/appify-standalone.XXXXXX)
trap 'rm -rf "$work"' EXIT
cd "$work"

pass() { echo "ok: $*"; }
fail() {
  echo "FAIL: $*" >&2
  exit 1
}

cat >answer.c <<'EOF'
int answer(void) { return 42; }
EOF

cat >main.c <<'EOF'
#include <stdio.h>
int answer(void);
int main(void) {
  printf("answer=%d\n", answer());
  return 0;
}
EOF

expect_run() {
  local binary=$1
  local expected=$2
  local out
  out=$("$binary")
  [ "$out" = "$expected" ] || fail "$binary printed '$out', wanted '$expected'"
}

# An absolute install name, the Homebrew shape.
$cc -dynamiclib -o libanswer.dylib answer.c -install_name "$work/libanswer.dylib"
$cc -o client main.c -L"$work" -lanswer
mkdir absolute
"$appify" --standalone ./client --name Absolute --output absolute >/dev/null
app=absolute/Absolute.app/Contents/Resources
otool -L "$app/bin/client" | grep -q '@loader_path/libanswer.dylib' ||
  fail "absolute install name was not rewritten"
mv libanswer.dylib libanswer.hidden
expect_run "$app/bin/client" "answer=42"
mv libanswer.hidden libanswer.dylib
pass "absolute install name"

# @rpath with a transitive dependency.
cat >dep.c <<'EOF'
int dep(void) { return 7; }
EOF
cat >answer2.c <<'EOF'
int dep(void);
int answer(void) { return dep() * 6; }
EOF
$cc -dynamiclib -o libdep.dylib dep.c -install_name @rpath/libdep.dylib
$cc -dynamiclib -o libanswer2.dylib answer2.c -L. -ldep -Wl,-rpath,@loader_path \
  -install_name @rpath/libanswer2.dylib
$cc -o client2 main.c -L. -lanswer2 -Wl,-rpath,@loader_path
mkdir rpath
"$appify" --standalone ./client2 --name Rpath --output rpath >/dev/null
app=rpath/Rpath.app/Contents/Resources
[ -f "$app/bin/libdep.dylib" ] || fail "transitive dependency was not copied"
mv libdep.dylib libdep.hidden
mv libanswer2.dylib libanswer2.hidden
expect_run "$app/bin/client2" "answer=42"
pass "@rpath and transitive dependencies"

# @rpath with a directory in the install name: the library is flattened
# beside the executable and the reference is rewritten.
mkdir -p libs/sub
$cc -dynamiclib -o libs/sub/libsub.dylib answer.c -install_name @rpath/sub/libsub.dylib
$cc -o clientsub main.c -Llibs/sub -lsub -Wl,-rpath,@loader_path/libs
mkdir sub
"$appify" --standalone ./clientsub --name Sub --output sub >/dev/null
app=sub/Sub.app/Contents/Resources
[ -f "$app/bin/sub/libsub.dylib" ] || fail "@rpath subdirectory was flattened away"
otool -L "$app/bin/clientsub" | grep -q '@rpath/sub/libsub.dylib' ||
  fail "@rpath subdirectory reference changed"
mv libs/sub/libsub.dylib libs/sub/libsub.hidden
expect_run "$app/bin/clientsub" "answer=42"
pass "@rpath subdirectory"

# A missing dependency must fail and leave no app behind.
mv libanswer.dylib libanswer.hidden
if "$appify" --standalone ./client --name Missing --output . >/dev/null 2>&1; then
  fail "a missing dependency was accepted"
fi
[ ! -e Missing.app ] || fail "a failed bundle was left behind"
mv libanswer.hidden libanswer.dylib
pass "missing dependency refused and cleaned up"

# An x86_64-only program cannot run in this arm64 app.
$cc -arch x86_64 -dynamiclib -o libx86.dylib answer.c -install_name "$work/libx86.dylib"
$cc -arch x86_64 -o client86 main.c -L"$work" -lx86
if "$appify" --standalone ./client86 --name Intel --output . >/dev/null 2>&1; then
  fail "an x86_64-only program was accepted"
fi
pass "x86_64-only program refused"

# A universal program is thinned and still runs.
$cc -arch arm64 -arch x86_64 -dynamiclib -o libfat.dylib answer.c -install_name "$work/libfat.dylib"
$cc -arch arm64 -arch x86_64 -o clientfat main.c -L"$work" -lfat
mkdir fat
"$appify" --standalone ./clientfat --name Fat --output fat >/dev/null
app=fat/Fat.app/Contents/Resources
[ "$(lipo -archs "$app/bin/clientfat")" = "arm64" ] || fail "the program was not thinned"
[ "$(lipo -archs "$app/bin/libfat.dylib")" = "arm64" ] || fail "the library was not thinned"
mv libfat.dylib libfat.hidden
expect_run "$app/bin/clientfat" "answer=42"
pass "universal binary thinned"

# A framework dependency is refused rather than half-copied.
cat >foo.c <<'EOF'
int foo(void) { return 5; }
EOF
mkdir -p Foo.framework/Versions/A
$cc -dynamiclib -o Foo.framework/Versions/A/Foo foo.c \
  -install_name @rpath/Foo.framework/Versions/A/Foo
ln -s A Foo.framework/Versions/Current
ln -s Versions/Current/Foo Foo.framework/Foo
cat >mainfw.c <<'EOF'
#include <stdio.h>
int foo(void);
int main(void) {
  printf("foo=%d\n", foo());
  return 0;
}
EOF
$cc -o clientfw mainfw.c -F. -framework Foo -Wl,-rpath,@loader_path
if "$appify" --standalone ./clientfw --name Framework --output . >/dev/null 2>&1; then
  fail "a framework dependency was accepted"
fi
pass "framework refused"

# A wrapper script is refused with a pointer at the real binary.
printf '#!/bin/sh\nexec /usr/bin/true\n' >wrapper
chmod +x wrapper
if "$appify" --standalone ./wrapper --name Wrapper --output . >/dev/null 2>&1; then
  fail "a wrapper script was accepted"
fi
pass "wrapper script refused"

echo "all standalone fixtures passed"
