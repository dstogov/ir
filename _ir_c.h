/* This file should be used to compile C files produced by IR --emit-c
 *
 * $ gcc -include _ir_c.h <file.c>
 *
 */

#define bool      _Bool

#define ptr_t     void *

#define size_t    __SIZE_TYPE__
#define ptrdiff_t __PTRDIFF_TYPE__
#define uintptr_t __UINTPTR_TYPE__
#define intptr_t  __INTPTR_TYPE__

#define int8_t    __INT8_TYPE__
#define uint8_t   __UINT8_TYPE__
#define int16_t   __INT16_TYPE__
#define uint16_t  __UINT16_TYPE__
#define int32_t   __INT32_TYPE__
#define uint32_t  __UINT32_TYPE__
#define int64_t   __INT64_TYPE__
#define uint64_t  __UINT64_TYPE__

#define alloca    __builtin_alloca

#define va_list   __builtin_va_list
#define va_start  __builtin_va_start
#define va_arg    __builtin_va_arg
#define va_copy   __builtin_va_copy
#define va_end    __builtin_va_end

#define fabs      __builtin_fabs
#define fabsf     __builtin_fabsf

#if defined(__aarch64__) || defined(_M_ARM64)
# define __fastcall
#elif defined(__x86_64__) || defined(__x86_64) || defined(_M_X64) || defined(_M_AMD64) || defined (_WIN64)
# define __fastcall
#elif defined(i386) || defined(__i386) || defined(__i386__) || defined(_M_IX86)
#endif

#if defined(__clang__)
# pragma GCC diagnostic error   "-Wimplicit-function-declaration"
# pragma GCC diagnostic error   "-Wint-conversion"
# pragma GCC diagnostic ignored "-Wmain"
# pragma GCC diagnostic ignored "-Wmain"
# pragma GCC diagnostic ignored "-Wincompatible-library-redeclaration"
# pragma GCC diagnostic ignored "-Wincompatible-pointer-types-discards-qualifiers"
#elif defined(__GNUC__)
# pragma GCC diagnostic error   "-Wimplicit-function-declaration"
# pragma GCC diagnostic error   "-Wint-conversion"
# pragma GCC diagnostic ignored "-Wmain"
# pragma GCC diagnostic ignored "-Wbuiltin-declaration-mismatch"
# pragma GCC diagnostic ignored "-Wdiscarded-array-qualifiers"
# pragma GCC diagnostic ignored "-Wdiscarded-qualifiers"
#endif
