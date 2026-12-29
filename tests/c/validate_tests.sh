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
		-include _ir_c.h \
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
