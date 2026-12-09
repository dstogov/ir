/*
 * IR - Lightweight JIT Compilation Framework
 * (BCE - Guard, bounds and type check elimination)
 * This file is part of the IR Project distributed under the MIT-style LICENSE.
 */

#include "ir.h"
#include "ir_private.h"

#include <string.h>

#define IR_BCE_MAX_DEPTH 6
#define IR_BCE_MAX_STEPS 20000

/* A proven comparison. Unsigned/signed greater-forms are stored swapped
 * (UGT(a,b) as ULT(b,a)); EQ and NE operands are ordered by ref.
 */
typedef struct _ir_bce_fact {
	ir_op  op;
	ir_ref x;
	ir_ref y;
} ir_bce_fact;

typedef struct _ir_bce_state {
	ir_ctx      *ctx;
	ir_bce_fact *facts;
	uint32_t     count;
	uint32_t     cap;
	int          depth;
	uint32_t     steps;
	ir_bce_fact  stack[IR_BCE_MAX_DEPTH];
} ir_bce_state;

static bool ir_bce_holds(ir_bce_state *b, ir_op op, ir_ref x, ir_ref y);
static void ir_bce_dce(ir_ctx *ctx, ir_ref ref);

static bool ir_bce_int_ref(const ir_ctx *ctx, ir_ref ref)
{
	ir_type type;

	if (ref == IR_TRUE || ref == IR_FALSE || ref == IR_NULL) {
		return 1;
	}
	if (!IR_IS_CONST_REF(ref) && ref <= 0) {
		return 0;
	}
	if (IR_IS_CONST_REF(ref) && IR_IS_SYM_CONST(ctx->ir_base[ref].op)) {
		return 0;
	}
	type = ctx->ir_base[ref].type;
	return IR_IS_TYPE_INT(type) && IR_IS_TYPE_SCALAR(type);
}

static bool ir_bce_int_const(const ir_ctx *ctx, ir_ref ref, uint64_t *u, int64_t *s)
{
	const ir_insn *insn;

	if (ref == IR_TRUE) {
		*u = 1;
		*s = 1;
		return 1;
	}
	if (ref == IR_FALSE || ref == IR_NULL) {
		*u = 0;
		*s = 0;
		return 1;
	}
	if (!IR_IS_CONST_REF(ref)) {
		return 0;
	}
	insn = &ctx->ir_base[ref];
	if (IR_IS_SYM_CONST(insn->op) || !IR_IS_TYPE_INT(insn->type) || !IR_IS_TYPE_SCALAR(insn->type)) {
		return 0;
	}
	*u = insn->val.u64;
	*s = insn->val.i64;
	return 1;
}

static ir_op ir_bce_neg(ir_op op)
{
	switch (op) {
		case IR_EQ: return IR_NE;
		case IR_NE: return IR_EQ;
		case IR_LT: return IR_GE;
		case IR_GE: return IR_LT;
		case IR_LE: return IR_GT;
		case IR_GT: return IR_LE;
		case IR_ULT: return IR_UGE;
		case IR_UGE: return IR_ULT;
		case IR_ULE: return IR_UGT;
		case IR_UGT: return IR_ULE;
		case IR_ORDERED: return IR_UNORDERED;
		case IR_UNORDERED: return IR_ORDERED;
		default: return IR_NOP;
	}
}

static void ir_bce_canon(ir_op *op, ir_ref *x, ir_ref *y)
{
	ir_ref t;

	switch (*op) {
		case IR_UGT: *op = IR_ULT; t = *x; *x = *y; *y = t; break;
		case IR_UGE: *op = IR_ULE; t = *x; *x = *y; *y = t; break;
		case IR_GT:  *op = IR_LT;  t = *x; *x = *y; *y = t; break;
		case IR_GE:  *op = IR_LE;  t = *x; *x = *y; *y = t; break;
		case IR_EQ:
		case IR_NE:
			if (*x > *y) {
				t = *x;
				*x = *y;
				*y = t;
			}
			break;
		default:
			break;
	}
}

/* 1/0 when both sides are integer constants, otherwise -1. */
static int ir_bce_cmp_const(const ir_ctx *ctx, ir_op op, ir_ref x, ir_ref y)
{
	uint64_t ux, uy;
	int64_t sx, sy;

	if (!ir_bce_int_const(ctx, x, &ux, &sx) || !ir_bce_int_const(ctx, y, &uy, &sy)) {
		return -1;
	}
	switch (op) {
		case IR_EQ: return ux == uy;
		case IR_NE: return ux != uy;
		case IR_ULT: return ux < uy;
		case IR_ULE: return ux <= uy;
		case IR_LT: return sx < sy;
		case IR_LE: return sx <= sy;
		default: return -1;
	}
}

static bool ir_bce_has(const ir_bce_state *b, ir_op op, ir_ref x, ir_ref y)
{
	uint32_t i;

	for (i = 0; i < b->count; i++) {
		if (b->facts[i].op == op && b->facts[i].x == x && b->facts[i].y == y) {
			return 1;
		}
	}
	return 0;
}

static void ir_bce_add_fact(ir_bce_state *b, ir_op op, ir_ref x, ir_ref y)
{
	ir_bce_canon(&op, &x, &y);
	if (op == IR_NOP || ir_bce_has(b, op, x, y)) {
		return;
	}
	if (b->count == b->cap) {
		uint32_t cap = b->cap ? b->cap * 2 : 16;
		b->facts = ir_mem_realloc(b->facts, cap * sizeof(ir_bce_fact));
		b->cap = cap;
	}
	b->facts[b->count].op = op;
	b->facts[b->count].x = x;
	b->facts[b->count].y = y;
	b->count++;
}

/* Integer < or <= implied by the current fact set. Signed and unsigned stay apart. */
static bool ir_bce_weaken(ir_bce_state *b, int uns, int strict, ir_ref x, ir_ref y)
{
	ir_op lt = uns ? IR_ULT : IR_LT;
	ir_op le = uns ? IR_ULE : IR_LE;
	uint32_t i;

	for (i = 0; i < b->count; i++) {
		ir_bce_fact *f = &b->facts[i];
		ir_op fop = f->op;
		ir_ref fx = f->x;
		ir_ref fy = f->y;
		ir_ref m;
		int known_strict;

		if ((fop == lt || fop == le) && fx == x) {
			m = fy;
			known_strict = (fop == lt);
			if (m == y) {
				if (!strict || known_strict) {
					return 1;
				}
			} else if (known_strict || !strict) {
				if (ir_bce_holds(b, le, m, y)
				 || ir_bce_holds(b, lt, m, y)
				 || ir_bce_holds(b, IR_EQ, m, y)) {
					return 1;
				}
			} else if (ir_bce_holds(b, lt, m, y)) {
				return 1;
			}
		} else if ((fop == lt || fop == le) && fy == y && fx != x) {
			m = fx;
			known_strict = (fop == lt);
			if (known_strict || !strict) {
				if (ir_bce_holds(b, le, x, m)
				 || ir_bce_holds(b, lt, x, m)
				 || ir_bce_holds(b, IR_EQ, x, m)) {
					return 1;
				}
			} else if (ir_bce_holds(b, lt, x, m)) {
				return 1;
			}
		} else if (fop == IR_EQ && (fx == x || fy == x)) {
			m = (fx == x) ? fy : fx;
			if (m != x && ir_bce_int_ref(b->ctx, m)
			 && ir_bce_holds(b, strict ? lt : le, m, y)) {
				return 1;
			}
		} else if (fop == IR_EQ && (fx == y || fy == y)) {
			m = (fx == y) ? fy : fx;
			if (m != y && ir_bce_int_ref(b->ctx, m)
			 && ir_bce_holds(b, strict ? lt : le, x, m)) {
				return 1;
			}
		}
	}
	return 0;
}

static bool ir_bce_eq(ir_bce_state *b, ir_ref x, ir_ref y)
{
	int cmp;
	uint32_t i;

	if (ir_bce_int_ref(b->ctx, x) && ir_bce_int_ref(b->ctx, y) && x == y) {
		return 1;
	}
	cmp = ir_bce_cmp_const(b->ctx, IR_EQ, x, y);
	if (cmp >= 0) {
		return cmp;
	}
	if (ir_bce_has(b, IR_EQ, x, y)) {
		return 1;
	}
	for (i = 0; i < b->count; i++) {
		ir_bce_fact *f = &b->facts[i];
		ir_ref fx, fy, m;

		if (f->op != IR_EQ) {
			continue;
		}
		fx = f->x;
		fy = f->y;
		if (fx == x || fy == x) {
			m = (fx == x) ? fy : fx;
			if (m != x && ir_bce_holds(b, IR_EQ, m, y)) {
				return 1;
			}
		} else if (fx == y || fy == y) {
			m = (fx == y) ? fy : fx;
			if (m != y && ir_bce_holds(b, IR_EQ, x, m)) {
				return 1;
			}
		}
	}
	return 0;
}

static bool ir_bce_ne(ir_bce_state *b, ir_ref x, ir_ref y)
{
	int cmp;

	if (ir_bce_int_ref(b->ctx, x) && ir_bce_int_ref(b->ctx, y) && x == y) {
		return 0;
	}
	cmp = ir_bce_cmp_const(b->ctx, IR_NE, x, y);
	if (cmp >= 0) {
		return cmp;
	}
	if (ir_bce_has(b, IR_NE, x, y)) {
		return 1;
	}
	if (ir_bce_int_ref(b->ctx, x) && ir_bce_int_ref(b->ctx, y)) {
		if (ir_bce_holds(b, IR_ULT, x, y) || ir_bce_holds(b, IR_ULT, y, x)
		 || ir_bce_holds(b, IR_LT, x, y) || ir_bce_holds(b, IR_LT, y, x)) {
			return 1;
		}
	}
	return 0;
}

static bool ir_bce_eval(ir_bce_state *b, ir_op op, ir_ref x, ir_ref y)
{
	int strict, uns, cmp;

	switch (op) {
		case IR_EQ:
			return ir_bce_eq(b, x, y);
		case IR_NE:
			return ir_bce_ne(b, x, y);
		case IR_ULT:
		case IR_ULE:
		case IR_LT:
		case IR_LE:
			break;
		default:
			return ir_bce_has(b, op, x, y);
	}

	if (!ir_bce_int_ref(b->ctx, x) || !ir_bce_int_ref(b->ctx, y)) {
		return ir_bce_has(b, op, x, y);
	}
	if (ir_bce_has(b, op, x, y)) {
		return 1;
	}
	strict = (op == IR_ULT || op == IR_LT);
	uns = (op == IR_ULT || op == IR_ULE);
	if (x == y) {
		return !strict;
	}
	cmp = ir_bce_cmp_const(b->ctx, op, x, y);
	if (cmp >= 0) {
		return cmp;
	}
	return ir_bce_weaken(b, uns, strict, x, y);
}

static bool ir_bce_holds(ir_bce_state *b, ir_op op, ir_ref x, ir_ref y)
{
	int i;
	bool result;

	ir_bce_canon(&op, &x, &y);
	if (++b->steps > IR_BCE_MAX_STEPS || b->depth >= IR_BCE_MAX_DEPTH) {
		return 0;
	}
	for (i = 0; i < b->depth; i++) {
		if (b->stack[i].op == op && b->stack[i].x == x && b->stack[i].y == y) {
			return 0;
		}
	}
	b->stack[b->depth].op = op;
	b->stack[b->depth].x = x;
	b->stack[b->depth].y = y;
	b->depth++;
	result = ir_bce_eval(b, op, x, y);
	b->depth--;
	return result;
}

static void ir_bce_add_value(ir_bce_state *b, ir_ref ref, bool truth)
{
	int limit = 8;

	while (ref > 0 && limit--) {
		ir_insn *insn = &b->ctx->ir_base[ref];

		if (insn->op == IR_NOT && insn->type == IR_BOOL) {
			ref = insn->op1;
			truth = !truth;
			continue;
		}
		if (insn->op >= IR_EQ && insn->op <= IR_UNORDERED) {
			ir_op op = insn->op;

			if (!truth) {
				op = ir_bce_neg(op);
				if (op == IR_NOP) {
					return;
				}
			}
			ir_bce_add_fact(b, op, insn->op1, insn->op2);
			return;
		}
		break;
	}
	if (ref > 0) {
		ir_bce_add_fact(b, truth ? IR_EQ : IR_NE, ref, IR_TRUE);
	}
}

static bool ir_bce_proves(ir_bce_state *b, ir_ref ref, bool truth)
{
	int limit = 8;

	b->steps = 0;
	b->depth = 0;
	while (ref > 0 && limit--) {
		ir_insn *insn = &b->ctx->ir_base[ref];

		if (insn->op == IR_NOT && insn->type == IR_BOOL) {
			ref = insn->op1;
			truth = !truth;
			continue;
		}
		if (insn->op >= IR_EQ && insn->op <= IR_UNORDERED) {
			ir_op op = insn->op;

			if (!truth) {
				op = ir_bce_neg(op);
				if (op == IR_NOP) {
					return 0;
				}
			}
			return ir_bce_holds(b, op, insn->op1, insn->op2);
		}
		break;
	}
	if (IR_IS_CONST_REF(ref)) {
		return ir_ref_is_true(b->ctx, ref) == truth;
	}
	if (ref > 0) {
		return ir_bce_holds(b, truth ? IR_EQ : IR_NE, ref, IR_TRUE);
	}
	return 0;
}

static int ir_bce_input_count(const ir_insn *insn)
{
	uint32_t flags = ir_op_flags[insn->op];

	if (IR_OP_HAS_VAR_INPUTS(flags) || insn->inputs_count > 0) {
		return insn->inputs_count;
	}
	return IR_INPUT_EDGES_COUNT(flags);
}

static void ir_bce_kill(ir_ctx *ctx, ir_ref ref)
{
	ir_insn *insn = &ctx->ir_base[ref];
	int n = ir_bce_input_count(insn);
	int j;
	ir_ref *inputs = n ? ir_mem_malloc((uint32_t)n * sizeof(ir_ref)) : NULL;

	for (j = 0; j < n; j++) {
		inputs[j] = ir_insn_op(insn, j + 1);
	}
	CLEAR_USES(ref);
	MAKE_NOP(insn);
	for (j = 0; j < n; j++) {
		ir_ref input = inputs[j];

		if (input > 0) {
			ir_use_list_remove_one(ctx, input, ref);
			ir_bce_dce(ctx, input);
		}
	}
	if (inputs) {
		ir_mem_free(inputs);
	}
}

static void ir_bce_dce(ir_ctx *ctx, ir_ref ref)
{
	ir_op op;

	if (ref <= 0 || ctx->use_lists[ref].count != 0) {
		return;
	}
	op = ctx->ir_base[ref].op;
	if (op == IR_NOP || !IR_IS_FOLDABLE_OP(op)) {
		return;
	}
	ir_bce_kill(ctx, ref);
}

/* Last GUARD or block start at or before ref. START becomes "no guard". */
static ir_ref ir_bce_anchor(const ir_ctx *ctx, ir_ref ref)
{
	uint32_t steps = 0;
	uint32_t limit = ctx->insns_count > 0 ? (uint32_t)ctx->insns_count : 0;

	while (ref > 0 && steps++ < limit) {
		const ir_insn *insn = &ctx->ir_base[ref];

		if (insn->op == IR_START) {
			return IR_UNUSED;
		}
		if (insn->op == IR_GUARD || insn->op == IR_GUARD_NOT || IR_IS_BB_START(insn->op)) {
			return ref;
		}
		if (insn->op1 <= 0 || insn->op1 == ref) {
			break;
		}
		ref = insn->op1;
	}
	return IR_UNUSED;
}

/* DIV/MOD keep a guard operand. Point it at the guard that remains. */
static void ir_bce_retarget_data(ir_ctx *ctx, ir_ref guard, ir_ref anchor)
{
	ir_use_list *list = &ctx->use_lists[guard];
	ir_ref n = list->count;
	ir_ref *buf, i;

	if (n <= 0) {
		return;
	}
	buf = ir_mem_malloc((uint32_t)n * sizeof(ir_ref));
	memcpy(buf, &ctx->use_edges[list->refs], (uint32_t)n * sizeof(ir_ref));
	for (i = 0; i < n; i++) {
		ir_ref use = buf[i];
		ir_insn *insn = &ctx->ir_base[use];
		uint32_t flags = ir_op_flags[insn->op];
		int k, count;

		if ((flags & IR_OP_FLAG_CONTROL) && insn->op1 == guard) {
			continue;
		}
		count = ir_bce_input_count(insn);
		for (k = 1; k <= count; k++) {
			if (ir_insn_op(insn, k) == guard) {
				ir_insn_set_op(insn, k, anchor);
				ir_use_list_remove_one(ctx, guard, use);
				if (anchor > 0) {
					ir_use_list_add(ctx, anchor, use);
				}
			}
		}
	}
	ir_mem_free(buf);
}

static void ir_bce_kill_snapshot(ir_ctx *ctx, ir_ref snapshot)
{
	ir_insn *insn = &ctx->ir_base[snapshot];
	int n = insn->inputs_count;
	int j;
	ir_ref *inputs = NULL;

	if (n > 1) {
		inputs = ir_mem_malloc((uint32_t)(n - 1) * sizeof(ir_ref));
		for (j = 2; j <= n; j++) {
			inputs[j - 2] = ir_insn_op(insn, j);
		}
	}
	CLEAR_USES(snapshot);
	MAKE_NOP(insn);
	for (j = 2; j <= n; j++) {
		ir_ref input = inputs[j - 2];

		if (input > 0) {
			ir_use_list_remove_one(ctx, input, snapshot);
			ir_bce_dce(ctx, input);
		}
	}
	if (inputs) {
		ir_mem_free(inputs);
	}
}

static void ir_bce_remove_guard(ir_ctx *ctx, ir_ref ref)
{
	ir_insn *insn = &ctx->ir_base[ref];
	ir_ref next = ir_next_control(ctx, ref);
	ir_ref prev = insn->op1;
	ir_ref cond, addr;
	ir_insn *prev_insn;
	int drop_snapshot = 0;

	IR_ASSERT(next > 0);
	IR_ASSERT(prev > 0);
	prev_insn = &ctx->ir_base[prev];
	if (prev_insn->op == IR_SNAPSHOT
	 && ctx->use_lists[prev].count == 1
	 && ctx->use_edges[ctx->use_lists[prev].refs] == ref) {
		drop_snapshot = 1;
	}

	ir_bce_retarget_data(ctx, ref, ir_bce_anchor(ctx, drop_snapshot ? prev_insn->op1 : prev));

	if (drop_snapshot) {
		ir_ref snapshot = prev;

		prev = prev_insn->op1;
		IR_ASSERT(prev > 0);
		ir_use_list_remove_one(ctx, snapshot, ref);
		ir_use_list_remove_one(ctx, ref, next);
		ir_use_list_replace_one(ctx, prev, snapshot, next);
		ctx->ir_base[next].op1 = prev;
		ir_bce_kill_snapshot(ctx, snapshot);
	} else {
		ir_use_list_remove_one(ctx, ref, next);
		ir_use_list_replace_one(ctx, prev, ref, next);
		ctx->ir_base[next].op1 = prev;
	}

	insn = &ctx->ir_base[ref];
	cond = insn->op2;
	addr = insn->op3;
	if (cond > 0) {
		ir_use_list_remove_one(ctx, cond, ref);
	}
	if (addr > 0) {
		ir_use_list_remove_one(ctx, addr, ref);
	}
	CLEAR_USES(ref);
	MAKE_NOP(insn);
	ir_bce_dce(ctx, cond);
	ir_bce_dce(ctx, addr);
}

static void ir_bce_on_control(ir_bce_state *b, ir_ref ref)
{
	ir_insn *insn = &b->ctx->ir_base[ref];
	bool pass;
	ir_ref cond;

	if (insn->op != IR_GUARD && insn->op != IR_GUARD_NOT) {
		return;
	}
	pass = insn->op == IR_GUARD;
	cond = insn->op2;
	if (ir_bce_proves(b, cond, pass)) {
		/* Record the fact before the condition instruction is deleted. */
		ir_bce_add_value(b, cond, pass);
		ir_bce_remove_guard(b->ctx, ref);
	} else if (!ir_bce_proves(b, cond, !pass)) {
		ir_bce_add_value(b, cond, pass);
	}
}

static void ir_bce_add_edge(ir_bce_state *b, ir_ref start)
{
	ir_insn *insn = &b->ctx->ir_base[start];
	ir_insn *iff;

	if ((insn->op != IR_IF_TRUE && insn->op != IR_IF_FALSE) || insn->op1 <= 0) {
		return;
	}
	iff = &b->ctx->ir_base[insn->op1];
	if (iff->op != IR_IF) {
		return;
	}
	ir_bce_add_value(b, iff->op2, insn->op == IR_IF_TRUE);
}

static void ir_bce_block(ir_bce_state *b, uint32_t b_id)
{
	ir_ctx *ctx = b->ctx;
	ir_block *bb = &ctx->cfg_blocks[b_id];
	uint32_t saved = b->count;
	uint32_t child;

	if (!(bb->flags & IR_BB_UNREACHABLE) && bb->start > 0) {
		ir_ref ref = bb->start;
		uint32_t steps = 0;
		uint32_t limit = ctx->insns_count > 0 ? (uint32_t)ctx->insns_count : 0;

		ir_bce_add_edge(b, bb->start);
		while (ref != bb->end && ref > 0 && steps++ < limit) {
			ir_ref next = ir_next_control(ctx, ref);

			ir_bce_on_control(b, ref);
			if (next <= 0 || next == ref) {
				break;
			}
			ref = next;
		}
		if (bb->end > 0) {
			ir_bce_on_control(b, bb->end);
		}
	}

	for (child = bb->dom_child; child != 0; child = ctx->cfg_blocks[child].dom_next_child) {
		ir_bce_block(b, child);
	}
	b->count = saved;
}

int ir_bce(ir_ctx *ctx)
{
	ir_bce_state b;

	if (!ctx->cfg_blocks || !ctx->use_lists || ctx->cfg_blocks_count < 1) {
		return 1;
	}
	b.ctx = ctx;
	b.facts = NULL;
	b.count = 0;
	b.cap = 0;
	b.depth = 0;
	b.steps = 0;
	ir_bce_block(&b, 1);
	if (b.facts) {
		ir_mem_free(b.facts);
	}
	return 1;
}
