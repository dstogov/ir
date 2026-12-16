#! /bin/sh
# Compile the --EXPECT-- sections of the C and LLVM emitter tests with clang.

CLANG=${CLANG:-clang}
cd "`dirname "$0"`/.." || exit 1

if ! command -v "$CLANG" > /dev/null; then
	echo "$CLANG not found (set CLANG to a clang binary)" >&2
	exit 1
fi

tmp=`mktemp -d` || exit 1
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT TERM

all=0
fail=0

check() {
	for t in tests/$1/*.irt; do
		all=`expr $all + 1`
		awk 'found; /^--EXPECT--$/ {found=1}' "$t" > "$tmp/test.$2"
		if ! $3 "$tmp/test.$2" > "$tmp/log" 2>&1; then
			fail=`expr $fail + 1`
			echo "FAIL $t"
			sed "s|$tmp/test.$2|$t (EXPECT)|" "$tmp/log"
		fi
	done
}

check c c "$CLANG -fsyntax-only -Werror=implicit-function-declaration -Werror=int-conversion
	-include stdint.h -include stdbool.h -include stddef.h -include stdlib.h -include stdio.h -include math.h"
check llvm ll "$CLANG -x ir -S -emit-llvm -o /dev/null"

echo "Tests $all, Success `expr $all - $fail`, Failed $fail"
test $fail = 0
