/*
 * IR - Lightweight JIT Compilation Framework
 * (CALL/TAILCALL target must be range-checked)
 * This file is part of the IR Project distributed under the MIT-style LICENSE.
 * Authors: Dmitry Stogov <dmitry@php.net>
 */

#include "ir.h"
#include "ir_builder.h"

#include <stdio.h>

static int check_target(int replace, ir_ref target)
{
	ir_ctx ctx_storage;
	ir_ctx *ctx = &ctx_storage;
	ir_ref addr, call;
	int ok;

	ir_init(ctx, IR_FUNCTION | IR_NO_OPT, 256, 1024);
	ctx->ret_type = IR_I32;
	ir_START();
	addr = ir_CONST_ADDR((uintptr_t)0x1000);
	call = ir_CALL(IR_I32, addr);
	ir_RETURN(call);
	if (replace) {
		ir_set_op2(ctx, call, target);
	}
	ir_truncate(ctx);
	ok = ir_check(ctx);
	ir_free(ctx);
	return ok;
}

int main(void)
{
	ir_consistency_check();

	if (!check_target(0, 0)) {
		fprintf(stderr, "valid address constant was rejected\n");
		return 1;
	}
	if (check_target(1, 100000)) {
		fprintf(stderr, "insn ref past the end was accepted\n");
		return 1;
	}
	if (check_target(1, -100)) {
		fprintf(stderr, "const ref past the end was accepted\n");
		return 1;
	}
	printf("ok\n");
	return 0;
}
