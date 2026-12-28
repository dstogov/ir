/*
 * IR - Lightweight JIT Compilation Framework
 * (IR loader)
 * This file is part of the IR Project distributed under the MIT-style LICENSE.
 * Authors: Dmitry Stogov <dmitry@php.net>
 *
 * To generate ir_load.c use llk <https://github.com/dstogov/llk>:
 * php llk.php ir.g
 */

%start          ir
%case-sensetive true
%global-vars    false
%output         "ir_load.c"
%language       "c"
%indent         "\t"

%{
/*
 * IR - Lightweight JIT Compilation Framework
 * (IR loader)
 * This file is part of the IR Project distributed under the MIT-style LICENSE.
 * Authors: Dmitry Stogov <dmitry@php.net>
 *
 * This file is generated from "ir.g". Do not edit!
 *
 * To generate ir_load.c use llk <https://github.com/dstogov/llk>:
 * php llk.php ir.g
 */

#ifndef _GNU_SOURCE
# define _GNU_SOURCE
#endif

#include "ir.h"
#include "ir_private.h"
#include "ir_builder.h"

#include <stdio.h>
#include <stdlib.h>
#include <stdarg.h>
#include <math.h>
#include <setjmp.h>
#ifndef _WIN32
# include <unistd.h>
#endif

#define IR_MAX_OPERANDS 512

const unsigned char *yy_buf;
const unsigned char *yy_end;
const unsigned char *yy_pos;
const unsigned char *yy_text;
uint32_t yy_line;

static jmp_buf yy_jmp_buf;

typedef struct _ir_parser_ctx {
	ir_ctx    *ctx;
	uint32_t   undef_count;
	bool       bad_insns; /* some insns that might affect folding had undefined operands */
	uint32_t   value_params_count;
	ir_ref     curr_ref;
	ir_strtab  var_tab;
} ir_parser_ctx;

static ir_parser_ctx *yy_ctx = NULL; /* we keep this global only to cleanum memory on syntax errors */
static char *yy_str_buf = NULL; /* unescaped large string, also freed on syntax errors */
static ir_strtab op_tab;

#define IR_UNRESOLVED_MASK            0xc0000000
#define IR_UNRESOLVED_LIST_END        ((ir_ref)IR_UNRESOLVED_MASK)

#define IR_IS_UNRESOLVED(ref) \
	((ir_ref)(ref) <= (ir_ref)0xc0000000)
#define IR_ENCODE_UNRESOLVED_REF(ref, op) \
	((ir_ref)0xc0000000 - ((ref) * sizeof(ir_ref) + (op)))
#define IR_DECODE_UNRESOLVED_REF(ref) \
	((ir_ref)0xc0000000 - (ref))

#if defined(IR_TARGET_X64)
# define IR_SET_WIN64_CC(flags)  do {*flags |= IR_CC_X86_64_MS;} while (0)
# define IR_SET_SYSV_CC(flags)   do {*flags |= IR_CC_X86_64_SYSV;} while (0)
# define IR_SET_DARWIN_CC(flags) yy_error("__darwin calling-convention is not supported on this target")
#elif defined(IR_TARGET_AARCH64)
# define IR_SET_WIN64_CC(flags)  yy_error("__win64 calling-convention is not supported on this target")
# define IR_SET_SYSV_CC(flags)   do {*flags |= IR_CC_AARCH64_SYSV;} while (0)
# define IR_SET_DARWIN_CC(flags) do {*flags |= IR_CC_AARCH64_DARWIN;} while (0)
#else
# define IR_SET_WIN64_CC(flags)  yy_error("__win64 calling-convention is not supported on this target")
# define IR_SET_SYSV_CC(flags)   yy_error("__sysv calling-convention is not supported on this target")
# define IR_SET_DARWIN_CC(flags) yy_error("__darwin calling-convention is not supported on this target")
#endif

static ir_ref ir_use_var(ir_parser_ctx *p, uint32_t n, const char *str, size_t len) {
	ir_ref ref;
	uint32_t len32;

	IR_ASSERT(len <= 0xffffffff);
	len32 = (uint32_t)len;
	ref = ir_strtab_find(&p->var_tab, str, len32);
	if (!ref) {
		p->undef_count++;
		/* create a linked list of unresolved references with header in "var_tab" */
		ref = IR_UNRESOLVED_LIST_END; /* list terminator */
		ir_strtab_lookup(&p->var_tab, str, len32, IR_ENCODE_UNRESOLVED_REF(p->curr_ref, n));
	} else if (IR_IS_UNRESOLVED(ref)) {
		/* keep the linked list of unresolved references with header in "var_tab" */
		/* "ref" keeps the tail of the list */
		ir_strtab_update(&p->var_tab, str, len32, IR_ENCODE_UNRESOLVED_REF(p->curr_ref, n));
	}
	return ref;
}

static void ir_define_var(ir_parser_ctx *p, const char *str, size_t len, ir_ref ref) {
	ir_ref old_ref;
	uint32_t len32;

	IR_ASSERT(len <= 0xffffffff);
	len32 = (uint32_t)len;
	old_ref = ir_strtab_lookup(&p->var_tab, str, len32, ref);
	if (ref != old_ref) {
		if (IR_IS_UNRESOLVED(old_ref)) {
			IR_ASSERT(old_ref != IR_UNRESOLVED_LIST_END);
			p->undef_count--;
			/* update the linked list of unresolved references */
			do {
				ir_ref *ptr = ((ir_ref*)(p->ctx->ir_base)) + IR_DECODE_UNRESOLVED_REF(old_ref);
				old_ref = *ptr;
				*ptr = ref;
			} while (old_ref != IR_UNRESOLVED_LIST_END);
			ir_strtab_update(&p->var_tab, str, len32, ref);
		} else {
			fprintf(stderr, "ERROR: Redefined variable `%.*s` on line %d\n", (int)len32, str, yy_line);
			ir_strtab_free(&p->var_tab);
			ir_free(p->ctx);
			yy_ctx = NULL;
			longjmp(yy_jmp_buf, 2);
		}
	}
}

static void report_undefined_var(const char *str, uint32_t len, ir_str val)
{
	if (IR_IS_UNRESOLVED(val)) {
		fprintf(stderr, "ERROR: Undefined variable `%.*s`\n", (int)len, str);
	}
}

static void ir_check_undefined_vars(ir_parser_ctx *p)
{
	ir_strtab_apply(&p->var_tab, report_undefined_var);
	ir_strtab_free(&p->var_tab);
	ir_free(p->ctx);
	yy_ctx = NULL;
	longjmp(yy_jmp_buf, 2);
}

#if __has_attribute(format)
# define YY_PRINTF_FORMAT(fmt_pos, args_pos) __attribute__((format(printf, fmt_pos, args_pos)))
#else
# define YY_PRINTF_FORMAT(fmt_pos, args_pos)
#endif

/* forward declarations */
static void yy_error(const char *msg);
static void yy_error_sym(const char *msg, int sym);
static void yy_error_str(const char *msg, const char *str);
static void yy_error_fmt(const char *fmt, ...) YY_PRINTF_FORMAT(1, 2);
static void yy_error_const_type(const char *kind, ir_type t);

static char yy_unescape_char(const char *str, size_t *len)
{
	char ch;

	switch (*str) {
		case '\\': return '\\';
		case '\'': return '\'';
		case '"':  return '"';
		case 'a':  return '\a';
		case 'b':  return '\b';
		case 'e':  return 27; /* '\e'; */
		case 'f':  return '\f';
		case 'n':  return '\n';
		case 'r':  return '\r';
		case 't':  return '\t';
		case 'v':  return '\v';
		case '?':  return 0x3f;
		case '0':
		case '1':
		case '2':
		case '3':
		case '4':
		case '5':
		case '6':
		case '7':
			ch = *str - '0';
			str++;
			if (*str >= '0' && *str <= '7') {
				ch = ch * 8 + (*str - '0');
				str++;
				(*len)++;
				if (*str >= '0' && *str <= '7') {
					ch = ch * 8 + (*str - '0');
					str++;
					(*len)++;
				}
			}
			return ch;
		default:
			yy_error("unsupported escape sequence");
			return 0;
	}
}

static size_t yy_unescape_str(char *buf, const char *str, size_t len)
{
	char *p = buf;

	while (len > 0) {
		if (*str != '\\') {
			*p = *str;
		} else {
			size_t l;

			str++;
			len--;
			if (len == 0) {
				yy_error("bad escape sequence");
			}
			l = 1;
			*p = yy_unescape_char(str, &l);
			p++;
			str += l;
			len -= l;
			continue;
		}
		str++;
		p++;
		len--;
	}
	*p = 0;
	return p - buf;
}

#define YY_MAX_ALLOCA_STR 4096 /* longer strings are not unescaped on the stack */

static char *yy_alloc_str_buf(size_t len)
{
	IR_ASSERT(!yy_str_buf);
	yy_str_buf = ir_mem_malloc(len + 1);
	return yy_str_buf;
}

static void yy_free_str_buf(void)
{
	if (yy_str_buf) {
		ir_mem_free(yy_str_buf);
		yy_str_buf = NULL;
	}
}

static ir_ref ir_make_const_str(ir_ctx *ctx, const char *str, size_t len)
{
	char *buf;
	ir_ref ref;

	if (len < YY_MAX_ALLOCA_STR) {
		buf = alloca(len + 1);
	} else {
		buf = yy_alloc_str_buf(len);
		if (!buf) {
			yy_error("insufficient memory");
		}
	}
	len = yy_unescape_str(buf, str, len);
	ref = ir_const_str(ctx, ir_stringl(ctx, buf, len));
	yy_free_str_buf();
	return ref;
}

static bool ir_loader_sym_data_str(ir_loader *loader, const char *str, size_t len)
{
	char *buf;
	bool ret;

	if (len < YY_MAX_ALLOCA_STR) {
		buf = alloca(len + 1);
	} else {
		buf = yy_alloc_str_buf(len);
		if (!buf) {
			return 0;
		}
	}
	len = yy_unescape_str(buf, str, len);
	ret = loader->sym_data_str(loader, buf, len);
	yy_free_str_buf();
	return ret;
}

static uint64_t read_dec(const char *p, const char *e)
{
	uint64_t ret;
	int neg = 0;
	char ch = *p;

	if (ch == '-') {
		ch = *(++p);
		neg = 1;
	}
	IR_ASSERT(ch >= '0' && ch <= '9');
	ret = ch - '0';
	while (++p < e) {
		ch = *p;
		IR_ASSERT(ch >= '0' && ch <= '9');
		ret = (ret * 10) + (ch - '0');
	}
	if (neg) {
		ret = ~ret + 1;
	}
	return ret;
}

static uint64_t read_hex(const char *p, const char *e)
{
	uint64_t ret = 0;
	char ch = *p;

	if (ch >= '0' && ch <= '9') {
		ret = ch - '0';
	} else if (ch >= 'a' && ch <= 'f') {
		ret = ch - 'a' + 10;
	} else {
		IR_ASSERT(ch >= 'A' && ch <= 'F');
		ret = ch - 'A' + 10;
	}
	while (++p < e) {
		ch = *p;
		if (ch >= '0' && ch <= '9') {
			ret = (ret << 4) | (ch - '0');
		} else if (ch >= 'a' && ch <= 'f') {
			ret = (ret << 4) | (ch - 'a' + 10);
		} else {
			IR_ASSERT(ch >= 'A' && ch <= 'F');
			ret = (ret << 4) | (ch - 'A' + 10);
		}
	}
	return ret;
}

static void ext_int_const(uint32_t t, ir_val *val)
{
	if (t == IR_BOOL) {
		if (val->u64 > 1) yy_error("bool constant must be 0 or 1");
	} else if (IR_IS_TYPE_INT(t) && ir_type_size[t] < 8) {
		val->u64 = ir_fix_int(t, val->u64);
	}
}

%}

ir(ir_loader *loader):
	{ir_parser_ctx p;}
	{ir_ctx ctx;}
	{uint8_t ret_type;}
	{char name[256];}
	{uint32_t flags = 0;}
	{size_t size;}
	{uint32_t params_count;}
	{uint8_t param_types[IR_MAX_PROTO_PARAMS];}
	{p.ctx = &ctx;}
	{const char *str;}
	{size_t len;}
	(
		(
			"extern"
			{flags = 0;}
			(
				ir_sym(name, &flags)
				";"
				{
					if (loader->external_sym_dcl
					 && !loader->external_sym_dcl(loader, name, flags)) {
						yy_error_str("Unresolved external symbol", name);
					}
				}
			|
				{flags = 0;}
				ir_func_name(name)
				ir_func_proto(&p, &flags, &ret_type, &params_count, param_types)
				";"
				{
					if (loader->external_func_dcl
					 && !loader->external_func_dcl(loader, name, flags, ret_type, params_count, param_types)) {
						yy_error_str("Unresolved external function", name);
					}
				}
			)
		|
			{flags = 0;}
			(
				"static"
				{flags |= IR_STATIC;}
			)?
			(
				ir_sym(name, &flags) ir_sym_size(&size)
				(
					{
						if (loader->sym_dcl && !loader->sym_dcl(loader, name, flags, size)) {
							yy_error("sym_dcl error");
						}
					}
					";"
				|
					{
						flags |= IR_INITIALIZED;
						if (loader->sym_dcl && !loader->sym_dcl(loader, name, flags, size)) {
							yy_error("sym_dcl error");
						}
					}
					"=" "{" ( ir_sym_data(loader) ("," ir_sym_data(loader))* ","? )? "}" ";"
					{
						if (loader->sym_data_end && !loader->sym_data_end(loader, flags)) {
							yy_error("sym_data_end error");
						}
					}
				|
					{
						flags |= IR_INITIALIZED | IR_CONST_STRING;
						if (loader->sym_dcl && !loader->sym_dcl(loader, name, flags, size)) {
							yy_error("sym_dcl error");
						}
					}
					"=" STRING(&str, &len) ";"
					{
						if (loader->sym_data_str && !ir_loader_sym_data_str(loader, str, len)) {
							yy_error("sym_data_str error");
						}
						if (loader->sym_data_end && !loader->sym_data_end(loader, flags)) {
							yy_error("sym_data_end error");
						}
					}
				)
			|
				ir_func_name(name)
				ir_func_proto(&p, &flags, &ret_type, &params_count, param_types)
				(
					";"
					{
						if (loader->forward_func_dcl
						 && !loader->forward_func_dcl(loader, name, flags, ret_type, params_count, param_types)) {
							yy_error("forward_func_decl error");
						}
					}
				|
					{if (!loader->func_init(loader, &ctx, name)) yy_error("init_func error");}
					{ctx.flags |= flags;}
					{ctx.ret_type = ret_type;}
					ir_func(&p)
					{
						if (!ir_check_prototype(&ctx, flags, ret_type, params_count, param_types)) {
							ir_free(&ctx);
							yy_error_str("function signature mismatch for", name);
						}
					}
					{bool ok = loader->func_process(loader, &ctx, name);}
					{ir_free(&ctx);}
					{if (!ok) yy_error_str("function compilation failed for", name);}
				)
			)
		)+
	|
		{if (!loader->func_init(loader, &ctx, NULL)) yy_error("init_func error");}
		{ctx.ret_type = -1;}
		ir_func(&p)
		{bool ok = loader->func_process(loader, &ctx, NULL);}
		{ir_free(&ctx);}
		{if (!ok) yy_error("function compilation failed");}
	)
;

ir_sym(char *buf, uint32_t *flags):
	{const char *name;}
	{size_t len;}
	(
		"var"
	|
		"const"
		{*flags |= IR_CONST;}
	)
	ID(&name, &len)
	{if (len > 255) yy_error("name too long");}
	{memcpy(buf, name, len);}
	{buf[len] = 0;}
;

ir_sym_size(size_t *size):
	{ir_val val;}
	"[" DECNUMBER(IR_U64, &val) "]"
	{*size = (size_t)val.u64;}
;

ir_sym_data(ir_loader *loader):
	{uint8_t t = 0;}
	{ir_val val;}
	{void *p = NULL;}
	{const char *name;}
	{size_t name_len;}
	{char buf[256];}
	{uintptr_t offset = 0;}
	type(&t)
	(
		"sym" "(" ID(&name, &name_len) ")"
		(
			"+" const(t, &val)
			{offset = (uintptr_t)val.addr;}
		)?
		{
			if (loader->sym_data_ref) {
				if (name_len > 255) yy_error("name too long");
				memcpy(buf, name, name_len);
				buf[name_len] = 0;
				if (!loader->sym_data_ref(loader, IR_SYM, buf, offset)) {
					yy_error("sym_data_ref error");
				}
			}
		}
	|	"func" "(" ID(&name, &name_len) ")"
		{
			if (loader->sym_data_ref) {
				if (name_len > 255) yy_error("name too long");
				memcpy(buf, name, name_len);
				buf[name_len] = 0;
				if (!loader->sym_data_ref(loader, IR_FUNC, buf, 0)) {
					yy_error("sym_data_ref error");
				}
			}
		}
	|
		const(t, &val)
		{
			if (loader->sym_data) {
				switch (ir_type_size[t]) {
					case 1: p = &val.i8;  break;
					case 2: p = &val.i16; break;
					case 4: p = &val.i32; break;
					case 8: p = &val.i64; break;
					default:
						IR_ASSERT(0);
						break;
				}
				if (!loader->sym_data(loader, t, 1, p)) {
					yy_error("sym_data error");
				}
			}
		}
	)
;

ir_func(ir_parser_ctx *p):
	{p->undef_count = 0;}
	{p->bad_insns = 0;}
	{p->value_params_count = 0;}
	{ir_strtab_init(&p->var_tab, 256, 4096);}
	{yy_ctx = p;}
	"{" ( ("NOP" | ir_insn(p) ir_modifier(p)? ) ";" )* "}"
	{if (p->undef_count) ir_check_undefined_vars(p);}
	{if (p->bad_insns) p->ctx->flags |= IR_OPT_FOLDING;}
	{yy_ctx = NULL;}
	{ir_strtab_free(&p->var_tab);}
	{
		if (p->ctx->value_params) {
			uint32_t param_num = 1;
			while (p->ctx->ir_base[param_num + 2].op == IR_PARAM) param_num++;
			if (param_num != p->value_params_count) {
				p->ctx->value_params = ir_mem_realloc(p->ctx->value_params, param_num * sizeof(ir_value_param));
				memset(p->ctx->value_params + p->value_params_count, 0,
					(param_num - p->value_params_count) * sizeof(ir_value_param));
			}
		}
	}
;

ir_func_name(char *buf):
	{const char *name;}
	{size_t len;}
	"func" ID(&name, &len)
	{if (len > 255) yy_error("name too long");}
	{memcpy(buf, name, len);}
	{buf[len] = 0;}
;

ir_func_proto(ir_parser_ctx *p, uint32_t *flags, uint8_t *ret_type, uint32_t *params_count, uint8_t *param_types):
	{uint8_t t = 0;}
	{uint32_t n = 0;}
	"("
	(
		"void"
	|
		"..."
		{*flags |= IR_VARARG_FUNC;}
	|
		(
			type(&t)
			{param_types[n++] = t;}
			(
				","
				type(&t)
				{param_types[n++] = t;}
				{if (n >= IR_MAX_PROTO_PARAMS) yy_error("too many params");}
			)*
			(
				","
				"..."
				{*flags |= IR_VARARG_FUNC;}
			)?
		)
	)?
	")"
	":"
	(
		type(ret_type)
	|
		"void"
		{*ret_type = IR_VOID;}
	)
	(
		"__fastcall"
		{*flags |= IR_CC_FASTCALL;}
	|
		"__preserve_none"
		{*flags |= IR_CC_PRESERVE_NONE;}
	|
		"__win64"
		{IR_SET_WIN64_CC(flags);}
	|
		"__sysv"
		{IR_SET_SYSV_CC(flags);}
	|
		"__darwin"
		{IR_SET_DARWIN_CC(flags);}
	|
		"__builtin"
		{*flags |= IR_CC_BUILTIN;}
	)?
	(
		"__pure"
		{*flags |= IR_PURE_FUNC;}
	|
		"__const"
		{*flags |= IR_CONST_FUNC;}
	)?
	{*params_count = n;}
;

ir_insn(ir_parser_ctx *p):
	{const char *str, *str2 = NULL, *func;}
	{size_t len, len2 = 0, func_len;}
	{uint8_t op = 0;}
	{uint8_t t = 0;}
	{ir_ref op1 = IR_UNUSED;}
	{ir_ref op2 = IR_UNUSED;}
	{ir_ref op3 = IR_UNUSED;}
	{ir_ref ref = IR_UNUSED;}
	{ir_ref ref2 = IR_UNUSED;}
	{ir_val val;}
	{ir_val count;}
	{int32_t n;}
	{uint8_t ret_type;}
	{uint32_t flags;}
	{uint32_t params_count;}
	{uint8_t param_types[IR_MAX_PROTO_PARAMS];}
	{void *ptr, *end;}
	{ir_type t2;}
	(
		type(&t)
		ID(&str, &len)
		(
			","
			ID(&str2, &len2)
		)?
	|
		ID(&str, &len)
	)
	"="
	(	{if (t == IR_VOID) yy_error_fmt("constant '%.*s' has no type", (int)len, str);}
		{if (IR_IS_TYPE_VECTOR(t)) yy_error_const_type("scalar", t);}
		{val.u64 = 0;}
		const(t, &val)
		{ref = ir_const(p->ctx, val, t);}
	|	"{"
		{if (!IR_IS_TYPE_VECTOR(t)) yy_error_const_type("vector", t);}
		{ref = ir_const_vector(p->ctx, t);}
		{ptr = ir_long_const_ptr(p->ctx, ref);}
		{memset(ptr, 0, IR_VECTOR_SIZE(t));}
		{end = (char*)ptr + IR_VECTOR_SIZE(t);}
		{t2 = IR_VECTOR_BASE_TYPE(t);}
		(
			const(t2, &val)
			{
				switch (ir_type_size[t2]) {
					case 1: *(uint8_t*)ptr  = val.u8;  ptr = (char*)ptr + 1; break;
					case 2: *(uint16_t*)ptr = val.u16; ptr = (char*)ptr + 2; break;
					case 4: *(uint32_t*)ptr = val.u32; ptr = (char*)ptr + 4; break;
					case 8: *(uint64_t*)ptr = val.u64; ptr = (char*)ptr + 8; break;
					default:
						IR_ASSERT(0);
						break;
				}
			}
			(
				","
				{if (ptr == end) yy_error_fmt("too many elements in <%s*%d> constant",
					ir_type_cname[t2], IR_VECTOR_LENGTH(t));}
				const(t2, &val)
				{
					switch (ir_type_size[t2]) {
						case 1: *(uint8_t*)ptr  = val.u8;  ptr = (char*)ptr + 1; break;
						case 2: *(uint16_t*)ptr = val.u16; ptr = (char*)ptr + 2; break;
						case 4: *(uint32_t*)ptr = val.u32; ptr = (char*)ptr + 4; break;
						case 8: *(uint64_t*)ptr = val.u64; ptr = (char*)ptr + 8; break;
						default:
							IR_ASSERT(0);
							break;
					}
				}
			)*
		)?
		"}"
		{ref = ir_long_const_commit(p->ctx, ref);}
	|	"func"
		{if (t != IR_VOID && t != IR_ADDR) yy_error_const_type("function address", t);}
		(	ID(&func, &func_len)
			{flags = 0;}
			ir_func_proto(p, &flags, &ret_type, &params_count, param_types)
			{ref = ir_proto(p->ctx, flags, ret_type, params_count, param_types);}
			{ref = ir_const_func(p->ctx, ir_stringl(p->ctx, func, func_len), ref);}
		|	"*"
			(	DECNUMBER(IR_ADDR, &val)
			|	HEXNUMBER(IR_ADDR, &val)
			)
			{flags = 0;}
			ir_func_proto(p, &flags, &ret_type, &params_count, param_types)
			{ref = ir_proto(p->ctx, flags, ret_type, params_count, param_types);}
			{ref = ir_const_func_addr(p->ctx, val.addr, ref);}
		)
	|	"sym"
		{if (t != IR_VOID && t != IR_ADDR) yy_error_const_type("symbol address", t);}
		"(" ID(&func, &func_len) ")"
		{ref = ir_const_sym(p->ctx, ir_stringl(p->ctx, func, func_len));}
	|	"label"
		{if (t != IR_VOID && t != IR_ADDR) yy_error_const_type("label address", t);}
		"(" ID(&func, &func_len) ")"
		{ref = ir_const_label(p->ctx, ir_stringl(p->ctx, func, func_len));}
	|   STRING(&func, &func_len)
		{if (t != IR_VOID && t != IR_ADDR) yy_error_const_type("string", t);}
		{ref = ir_make_const_str(p->ctx, func, func_len);}
	|	func(&op)
		{
			if (p->ctx->insns_count == 1 && op != IR_START) {
				yy_error_fmt("unexpected %s, first instruction must be START", ir_op_name[op]);
			}
			switch (ir_op_flags[op] & (IR_OP_FLAG_DATA|IR_OP_FLAG_CONTROL|IR_OP_FLAG_MEM|IR_OP_FLAG_MEM_MASK)) {
				case IR_OP_FLAG_DATA:
					if (op == IR_PARAM
					 && (p->ctx->insns_count > 2 && p->ctx->ir_base[p->ctx->insns_count - 1].op != IR_PARAM)) {
						yy_error_fmt("unexpected PARAM, PARAMs must be used only right after START");
					}
					if (t == IR_VOID) yy_error_fmt("instruction %s has no type", ir_op_name[op]);
					if (str2) yy_error_fmt("instruction %s must not have control output", ir_op_name[op]);
					break;
				case IR_OP_FLAG_CONTROL|IR_OP_FLAG_MEM|IR_OP_FLAG_MEM_LOAD:
				case IR_OP_FLAG_CONTROL|IR_OP_FLAG_MEM|IR_OP_FLAG_MEM_ALLOC:
					if (t == IR_VOID) yy_error_fmt("instruction %s has no type", ir_op_name[op]);
					if (!str) yy_error_fmt("instruction %s has no control output", ir_op_name[op]);
					break;
				case IR_OP_FLAG_CONTROL:
				case IR_OP_FLAG_CONTROL|IR_OP_FLAG_MEM|IR_OP_FLAG_MEM_STORE:
					if (t != IR_VOID) yy_error_fmt("instruction %s must not have data output", ir_op_name[op]);
					break;
			}
		}
		(
			"/"
			DECNUMBER(IR_I32, &count)
			{if (op == IR_PHI || op == IR_SNAPSHOT) count.i32++;}
			{if (op == IR_CALL || op == IR_TAILCALL || op == IR_ASM) count.i32+=2;}
			{if (count.i32 < 0) yy_error("negative number of operands");}
			{if (count.i32 > IR_MAX_OPERANDS) yy_error("too many operands");}
			{ref = ref2 = ir_emit_N(p->ctx, IR_OPT(op, t), count.i32);}
			(	"("
				(
					{p->curr_ref = ref;}
					val(p, op, 1, &op1)
					{n = 1;}
					{if (n > count.i32) yy_error("too many operands");}
					{
						if (IR_IS_UNRESOLVED(op1)
						 && (p->ctx->flags & IR_OPT_FOLDING)
						 && (ir_op_flags[op] & IR_OP_FLAG_CONTROL)
						 && op != IR_LOOP_BEGIN && op != IR_MERGE && op != IR_START) {
							/* TODO: Disabling folding completely is too agressive. Try to find another solution. */
							p->ctx->flags &= ~IR_OPT_FOLDING;
							p->bad_insns = 1;
						}
					}
					{ir_set_op(p->ctx, ref, n, op1);}
					(	","
						val(p, op, n + 1, &op1)
						{n++;}
						{if (n > count.i32) yy_error("too many operands");}
						{
							if (IR_IS_UNRESOLVED(op1) && (p->ctx->flags & IR_OPT_FOLDING)) {
								if (n == 2) {
									if (op == IR_CALL
									 || op == IR_LOAD
									 || op == IR_LOAD_v
									 || op == IR_VLOAD
									 || op == IR_VLOAD_v
									 || op == IR_STORE
									 || op == IR_STORE_v
									 || op == IR_VSTORE
									 || op == IR_VSTORE_v) {
										/* TODO: Disabling folding completely is too agressive. Try to find another solution. */
										p->ctx->flags &= ~IR_OPT_FOLDING;
										p->bad_insns = 1;
									}
								} else if (n == 3) {
									if (op == IR_STORE
									 || op == IR_STORE_v
									 || op == IR_VSTORE
									 || op == IR_VSTORE_v) {
										/* TODO: Disabling folding completely is too agressive. Try to find another solution. */
										p->ctx->flags &= ~IR_OPT_FOLDING;
										p->bad_insns = 1;
									}
								}
							}
						}
						{ir_set_op(p->ctx, ref, n, op1);}
					)*
				)?
				")"
			)?
		|
			{n = 0;}
			(	"("
				(
					{p->curr_ref = p->ctx->insns_count;}
					val(p, op, 1, &op1)
					{n = 1;}
					(	","
						val(p, op, 2, &op2)
						{n = 2;}
						(	","
							val(p, op, 3, &op3)
							{n = 3;}
						)?
					)?
				)?
				")"
			)?
			{
				if (op == IR_NOT && t == IR_BOOL && n == 1 && !IR_IS_UNRESOLVED(op1)
				 && IR_IS_TYPE_FP(p->ctx->ir_base[op1].type)) {
					yy_error("boolean NOT of a floating-point value is not supported");
				}
				if (IR_IS_FOLDABLE_OP(op)) {
					if (IR_IS_UNRESOLVED(op1) || IR_IS_UNRESOLVED(op2) || IR_IS_UNRESOLVED(op3)) {
						if (op == IR_PHI) {
							goto emit;
						} else {
							goto fallback;
						}
					}
					ref = ir_fold(p->ctx, IR_OPT(op, t), op1, op2, op3);
				/* Folding for control and memory instructions */
#if 0
				} else if (op == IR_BEGIN) {
					if (IR_IS_UNRESOLVED(op1)) {
						goto fallback;
					}
					p->ctx->control = IR_UNUSED;
					_ir_BEGIN(p->ctx, op1);
					ref = p->ctx->control;
					p->ctx->control = IR_UNUSED;
#endif
				} else if (op == IR_IF) {
					if (IR_IS_UNRESOLVED(op1) || IR_IS_UNRESOLVED(op2)) {
						goto fallback;
					}
					p->ctx->control = op1;
					ref = _ir_IF(p->ctx, op2);
					p->ctx->control = IR_UNUSED;
				} else if (op == IR_GUARD) {
					if (IR_IS_UNRESOLVED(op1) || IR_IS_UNRESOLVED(op2) || IR_IS_UNRESOLVED(op3)) {
						goto fallback;
					}
					p->ctx->control = op1;
					_ir_GUARD(p->ctx, op2, op3);
					ref = p->ctx->control;
					p->ctx->control = IR_UNUSED;
				} else if (op == IR_GUARD_NOT) {
					if (IR_IS_UNRESOLVED(op1) || IR_IS_UNRESOLVED(op2) || IR_IS_UNRESOLVED(op3)) {
						goto fallback;
					}
					p->ctx->control = op1;
					_ir_GUARD_NOT(p->ctx, op2, op3);
					ref = p->ctx->control;
					p->ctx->control = IR_UNUSED;
				} else if (op == IR_VLOAD) {
					if (IR_IS_UNRESOLVED(op1) || IR_IS_UNRESOLVED(op2)) {
						goto fallback;
					}
					p->ctx->control = op1;
					ref = _ir_VLOAD(p->ctx, t, op2);
					ref2 = p->ctx->control;
					p->ctx->control = IR_UNUSED;
				} else if (op == IR_VSTORE) {
					if (IR_IS_UNRESOLVED(op1) || IR_IS_UNRESOLVED(op2) || IR_IS_UNRESOLVED(op3)) {
						goto fallback;
					}
					p->ctx->control = op1;
					_ir_VSTORE(p->ctx, op2, op3);
					ref = p->ctx->control;
					p->ctx->control = IR_UNUSED;
				} else if (op == IR_LOAD) {
					if (IR_IS_UNRESOLVED(op1) || IR_IS_UNRESOLVED(op2)) {
						goto fallback;
					}
					p->ctx->control = op1;
					ref = _ir_LOAD(p->ctx, t, op2);
					ref2 = p->ctx->control;
					p->ctx->control = IR_UNUSED;
				} else if (op == IR_STORE) {
					if (IR_IS_UNRESOLVED(op1) || IR_IS_UNRESOLVED(op2) || IR_IS_UNRESOLVED(op3)) {
						goto fallback;
					}
					p->ctx->control = op1;
					_ir_STORE(p->ctx, op2, op3);
					ref = p->ctx->control;
					p->ctx->control = IR_UNUSED;
				} else if (op == IR_CALL || op == IR_LOAD_v || op == IR_VLOAD_v) {
					if (IR_IS_UNRESOLVED(op1) || IR_IS_UNRESOLVED(op2)) {
						goto fallback;
					}
					goto emit;
				} else if (op == IR_STORE_v || op == IR_VSTORE_v) {
					if (IR_IS_UNRESOLVED(op1) || IR_IS_UNRESOLVED(op2) || IR_IS_UNRESOLVED(op3)) {
						goto fallback;
					}
					goto emit;
				} else if (ir_op_flags[op] & IR_OP_FLAG_CONTROL) {
					if (op != IR_LOOP_BEGIN && op != IR_MERGE && op != IR_START && IR_IS_UNRESOLVED(op1)) {
						goto fallback;
					}
					goto emit;
				} else {
					uint32_t opt;

					if (0) {
fallback:
						if (p->ctx->flags & IR_OPT_FOLDING) {
							/* TODO: Disabling folding completely is too agressive. Try to find another solution. */
							p->ctx->flags &= ~IR_OPT_FOLDING;
							p->bad_insns = 1;
						}
					}
emit:
					if (!IR_OP_HAS_VAR_INPUTS(ir_op_flags[op])) {
						opt = IR_OPT(op, t);
					} else {
						opt = IR_OPTX(op, t, n);
					}
					ref = ref2 = ir_emit(p->ctx, opt, op1, op2, op3);
				}
			}
		)
	)
	{ir_define_var(p, str, len, ref);}
	{if (str2) {
		if (!ref2) {
			if (IR_IS_CONST_REF(ref)) {
				yy_error("constant must not have control output");
			} else {
				yy_error_fmt("instruction %s must have control output", ir_op_name[op]);
			}
		}
		ir_define_var(p, str2, len2, ref2);
	}}
;

ir_modifier(ir_parser_ctx *p):
	{ir_val size, align;}
	"ByVal" "(" const(IR_I32, &size) "," const(IR_I32, &align) ")"
	{
		ir_ref param_ref = p->ctx->insns_count - 1;
		ir_ref param_num = param_ref - 1;

		IR_ASSERT(param_num > 0);
		if (p->ctx->ir_base[param_ref].op != IR_PARAM) yy_error("unexpected ByVal modifier");
		if (!p->ctx->value_params) {
			p->ctx->value_params = ir_mem_calloc(param_num, sizeof(ir_value_param));
		} else {
			p->ctx->value_params = ir_mem_realloc(p->ctx->value_params, param_num * sizeof(ir_value_param));
			memset(p->ctx->value_params + p->value_params_count, 0,
				(param_num - p->value_params_count) * sizeof(ir_value_param));
		}
		p->value_params_count = param_num;
		p->ctx->value_params[param_num - 1].size = size.i32;
		p->ctx->value_params[param_num - 1].align = align.i32 ? align.i32 : 1;
	}
;

simple_type(uint8_t *t):
	(	"bool"      {*t = IR_BOOL;}
	|	"uint8_t"   {*t = IR_U8;}
	|	"uint16_t"  {*t = IR_U16;}
	|	"uint32_t"  {*t = IR_U32;}
	|	"uint64_t"  {*t = IR_U64;}
	|	"uintptr_t" {*t = IR_ADDR;}
	|	"char"      {*t = IR_CHAR;}
	|	"int8_t"    {*t = IR_I8;}
	|	"int16_t"   {*t = IR_I16;}
	|	"int32_t"   {*t = IR_I32;}
	|	"int64_t"   {*t = IR_I64;}
	|	"double"    {*t = IR_DOUBLE;}
	|	"float"     {*t = IR_FLOAT;}
	)
;

type(uint8_t *t):
		simple_type(t)
	|	{ir_val val;}
		"<" simple_type(t) "*" DECNUMBER(IR_I32, &val) ">"
		{if (*t == IR_ADDR) yy_error_fmt("unsupported vector element type %s", ir_type_cname[*t]);}
		{if (val.u64 == 0 || val.u64 > 64 || (val.u64 & (val.u64 - 1)) != 0) yy_error("unsupported vector length");}
		{*t = ir_make_vector_type(*t, val.u32);}
;

func(uint8_t *op):
	{const char *str;}
	{size_t len;}
	{ir_ref ref;}
	ID(&str, &len)
	{IR_ASSERT(len <= 0xffffffff);}
	{ref = ir_strtab_find(&op_tab, str, (uint32_t)len);}
	{if (!ref) yy_error("invalid op");}
	{*op = ref - 1;}
;

val(ir_parser_ctx *p, uint8_t op, uint32_t n, ir_ref *ref):
	{const char *str;}
	{size_t len;}
	{ir_val val;}
	{uint32_t kind = IR_OPND_KIND(ir_op_flags[op], n);}
	{uint8_t ret_type;}
	{uint32_t flags;}
	{uint32_t params_count;}
	{uint8_t param_types[IR_MAX_PROTO_PARAMS];}
	(	ID(&str, &len)
		{
			if (!IR_IS_REF_OPND_KIND(kind)) {
				if (kind == IR_OPND_OPC) {
					ir_ref op = ir_strtab_find(&op_tab, str, (uint32_t)len);
					if (!op) yy_error("invalid op");
					*ref = op - 1;
				} else {
					yy_error("unexpected reference");
				}
			} else {
				*ref = ir_use_var(p, n, str, len);
			}
		}
	|   STRING(&str, &len)
		{if (kind != IR_OPND_STR) yy_error("unexpected string");}
		{*ref = ir_stringl(p->ctx, str, len);}
	|	DECNUMBER(IR_I32, &val)
		{if (kind != IR_OPND_NUM && kind != IR_OPND_OPT) yy_error("unexpected number");}
		{if (val.i64 < (int32_t)0x80000000 || val.i64 > 0x7fffffff) yy_error("number out of range");}
		{*ref = val.i32;}
	|	"null"
		{*ref = IR_UNUSED;}
	|   "func"
		{if (kind != IR_OPND_PROTO) yy_error("unexpected function prototype");}
		{flags = 0;}
		ir_func_proto(p, &flags, &ret_type, &params_count, param_types)
		{*ref = ir_proto(p->ctx, flags, ret_type, params_count, param_types);}
	)
;

const(uint8_t t, ir_val *val):
		DECNUMBER(t, val)
	|	HEXNUMBER(t, val)
	|	FLOATNUMBER(t, val)
	|	CHARACTER(t, val)
	|	"inf"
		{if (t == IR_DOUBLE) val->d = INFINITY;
		else if (t == IR_FLOAT) {val->f = INFINITY; val->u32_hi = 0;}
		else yy_error_const_type("floating-point", t);}
	|	"nan"
		(	{ir_type t2 = (t == IR_DOUBLE) ? IR_U64 : IR_U32;}
			"("
			HEXNUMBER(t2, val)
			")"
		|	/* empty */
			{if (t == IR_DOUBLE) val->d = NAN;
			else if (t == IR_FLOAT) {val->f = NAN; val->u32_hi = 0;}
			else yy_error_const_type("floating-point", t);}
		)
	|	"-"
		(	"inf"
			{if (t == IR_DOUBLE) val->d = -INFINITY;
			else if (t == IR_FLOAT) {val->f = -INFINITY; val->u32_hi = 0;}
			else yy_error_const_type("floating-point", t);}
		|	"nan"
			{if (t == IR_DOUBLE) val->d = -NAN;
			else if (t == IR_FLOAT) {val->f = -NAN; val->u32_hi = 0;}
			else yy_error_const_type("floating-point", t);}
		)
;

/* scanner rules */
ID(const char **str, size_t *len):
	/[@]?[A-Za-z_$][A-Za-z_$\.0-9]*/
	{if (yy_text[0] == '@') {*str = (const char*)yy_text + 1; *len = yy_pos - yy_text - 1;} else {*str = (const char*)yy_text; *len = yy_pos - yy_text;}}
;

DECNUMBER(uint32_t t, ir_val *val):
	/[\-]?[0-9]+/
	{if (t == IR_DOUBLE) val->d = atof((const char*)yy_text);
	else if (t == IR_FLOAT) {val->f = strtof((const char*)yy_text, NULL); val->u32_hi = 0;}
	else {val->u64 = read_dec((const char*)yy_text, (const char*)yy_pos); ext_int_const(t, val);}}
;

HEXNUMBER(uint32_t t, ir_val *val):
	/0x[0-9A-Fa-f]+/
	{val->u64 = read_hex((const char*)yy_text + 2, (const char*)yy_pos); ext_int_const(t, val);}
;

FLOATNUMBER(uint32_t t, ir_val *val):
	/[\-]?([0-9]*\.[0-9]+([Ee][\+\-]?[0-9]+)?|[0-9]+\.([Ee][\+\-]?[0-9]+)?|[0-9]+[Ee][\+\-]?[0-9]+)/
	{if (t == IR_DOUBLE) val->d = atof((const char*)yy_text);
	else if (t == IR_FLOAT) {val->f = strtof((const char*)yy_text, NULL); val->u32_hi = 0;}
	else yy_error_const_type("floating-point", t);}
;

CHARACTER(uint32_t t, ir_val *val):
	/'([^'\\]|\\.)*'/
	{
		size_t len = yy_pos - yy_text;

		if (!IR_IS_TYPE_INT(t)) yy_error_const_type("character", t);
		if (len < 3) yy_error("empty <CHARACTER> literal");
		if ((char)yy_text[1] != '\\') {
			if (len != 3) yy_error("multi-character <CHARACTER> literal");
			val->i64 = (signed char)yy_text[1];
		} else {
			size_t l = 1;
			val->i64 = (signed char)yy_unescape_char((const char*)yy_text + 2, &l);
			if (len != l + 3) yy_error("multi-character <CHARACTER> literal");
		}
		ext_int_const(t, val);
    }
;

STRING(const char **str, size_t *len):
	/"([^"\\]|\\.)*"/
	{*str = (const char*)yy_text + 1; *len = yy_pos - yy_text - 2;}
;

EOL: /\r\n|\r|\n/;
WS: /[ \t\f\v]+/;
ONE_LINE_COMMENT: /(\/\/|#)[^\r\n]*(\r\n|\r|\n)/;
COMMENT: /\/\*([^\*]|\*+[^\*\/])*\*+\//;

IGNORE: EOL | WS | ONE_LINE_COMMENT | COMMENT;

%%

static void yy_error(const char *msg) {
	fprintf(stderr, "ERROR: %s at line %d\n", msg, yy_line);
	if (yy_ctx) {
		ir_strtab_free(&yy_ctx->var_tab);
		ir_free(yy_ctx->ctx);
		yy_ctx = NULL;
	}
	longjmp(yy_jmp_buf, 2);
}

static void yy_error_sym(const char *msg, int sym) {
	fprintf(stderr, "ERROR: %s '%s' at line %d\n", msg, sym_name[sym], yy_line);
	if (yy_ctx) {
		ir_strtab_free(&yy_ctx->var_tab);
		ir_free(yy_ctx->ctx);
		yy_ctx = NULL;
	}
	longjmp(yy_jmp_buf, 2);
}

static void yy_error_str(const char *msg, const char *str) {
	fprintf(stderr, "ERROR: %s '%s' at line %d\n", msg, str, yy_line);
	if (yy_ctx) {
		ir_strtab_free(&yy_ctx->var_tab);
		ir_free(yy_ctx->ctx);
		yy_ctx = NULL;
	}
	longjmp(yy_jmp_buf, 2);
}

static void yy_error_fmt(const char *fmt, ...) {
	va_list args;

	va_start(args, fmt);
	fprintf(stderr, "ERROR: ");
	vfprintf(stderr, fmt, args);
	fprintf(stderr, " at line %d\n", yy_line);
	va_end(args);
	if (yy_ctx) {
		ir_strtab_free(&yy_ctx->var_tab);
		ir_free(yy_ctx->ctx);
		yy_ctx = NULL;
	}
	longjmp(yy_jmp_buf, 2);
}

static void yy_error_const_type(const char *kind, ir_type t) {
	if (IR_IS_TYPE_VECTOR(t)) {
		yy_error_fmt("%s constant is incompatible with <%s*%d>", kind,
			ir_type_cname[IR_VECTOR_BASE_TYPE(t)], IR_VECTOR_LENGTH(t));
	} else {
		yy_error_fmt("%s constant is incompatible with %s", kind, ir_type_cname[t]);
	}
}

int ir_load(ir_loader *loader, FILE *f) {
	long pos, end;
	size_t size;
	int ret;

	pos = ftell(f);
	if (pos < 0
	 || fseek(f, 0, SEEK_END) != 0
	 || (end = ftell(f)) < 0
	 || end < pos
	 || fseek(f, pos, SEEK_SET) != 0) {
		fprintf(stderr, "ERROR: Cannot load IR file. Failed to determine file size.\n");
		return 0;
	}
	size = (size_t)(end - pos);
	yy_buf = ir_mem_malloc(size + 1);
	if (!yy_buf) {
		fprintf(stderr, "ERROR: Cannot load IR file. Insufficient memory.\n");
		return 0;
	}
	yy_end = yy_buf + size;
	if (size > 0 && fread((void*)yy_buf, size, 1, f) != 1) {
		fprintf(stderr, "ERROR: Cannot load IR file. Failed to read file.\n");
		ir_mem_free((void*)yy_buf);
		return 0;
	}
	*(unsigned char*)yy_end = 0;

	if (setjmp(yy_jmp_buf) == 0) {
		yy_ctx = NULL;
		parse(loader);
		ret = 1;
	} else {
		ret = 0;
	}

	yy_free_str_buf();
	ir_mem_free((void*)yy_buf);

	return ret;
}

void ir_loader_init(void)
{
	ir_ref i;

	ir_strtab_init(&op_tab, IR_LAST_OP, 0);
	for (i = 0; i < IR_LAST_OP; i++) {
		ir_strtab_lookup(&op_tab, ir_op_name[i], (uint32_t)strlen(ir_op_name[i]), i + 1);
	}
}

void ir_loader_free(void)
{
	ir_strtab_free(&op_tab);
}
