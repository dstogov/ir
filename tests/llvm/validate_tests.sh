#! /bin/sh

ECHO=echo
AWK=awk
LLC=llc

all=0
ok=0
fail=0

DIR="$(dirname $0)"

for t in $DIR/*.irt; do
	all=`expr $all + 1`
	$AWK 'found; /^--EXPECT--$/ {found=1}' $t > $DIR/tmp.ll

	$LLC $DIR/tmp.ll

	code=$?
	if test $code = 0; then
		ok=`expr $ok + 1`
	else
		$ECHO Failed validation $t
		fail=`expr $fail + 1`
	fi
	rm $DIR/tmp.ll
done
rm $DIR/tmp.s

$ECHO Tests $all, Success $ok, Failed $fail
