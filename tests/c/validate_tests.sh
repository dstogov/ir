#! /bin/sh

ECHO=echo
AWK=awk
CC=clang

all=0
ok=0
fail=0

DIR="$(dirname $0)"

for t in $DIR/*.irt; do
	all=`expr $all + 1`
	$AWK 'found; /^--EXPECT--$/ {found=1}' $t > $DIR/tmp.c

	$CC -fsyntax-only \
		-Werror=implicit-function-declaration \
		-Werror=int-conversion \
		-include stdint.h \
		-include stdbool.h \
		-include stddef.h \
		-include stdlib.h \
		-include stdio.h \
		-include math.h \
		$DIR/tmp.c

	code=$?
	if test $code = 0; then
		ok=`expr $ok + 1`
	else
       	$ECHO Failed validation $t
		fail=`expr $fail + 1`
	fi
	rm $DIR/tmp.c
done

$ECHO Tests $all, Success $ok, Failed $fail
