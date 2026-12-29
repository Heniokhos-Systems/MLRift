# MLRift Formal Grammar

EBNF grammar for the MLRift language as implemented by `src/parser.mlr` and
`src/lexer.mlr`. The parser is a hand-written recursive-descent parser with
Pratt precedence for expressions. Anywhere this document and the parser
disagree, the parser is authoritative — file an issue.

Notation:
- `A = B C` — sequence
- `A | B`    — alternation
- `A*`       — zero or more
- `A+`       — one or more
- `A?`       — optional
- `"lit"`    — literal keyword or punctuation
- UPPER      — lexer token class
- lower      — grammar non-terminal

## Lexical tokens

```
IDENT       = [A-Za-z_] [A-Za-z0-9_]*
INT_LIT     = DEC_LIT | HEX_LIT | BIN_LIT
DEC_LIT     = [0-9] [0-9_]*
HEX_LIT     = ("0x" | "0X") ( [0-9A-Fa-f] | "_" )*    (* at least one hex digit *)
BIN_LIT     = ("0b" | "0B") ( [01] | "_" )*           (* at least one binary digit *)
(* A literal must fit in 64 bits. *)
FLOAT_LIT   = [0-9] [0-9_]* "." [0-9] [0-9_]* ([eE] [+-]? [0-9]+)? "f"?
            | [0-9] [0-9_]* [eE] [+-]? [0-9]+ "f"?
STR_LIT     = '"' (char_escape | [^"\\])* '"'
CHAR_LIT    = "'" (char_escape | [^'\\]) "'"
FSTR        = f"..." with embedded { expr } holes  (see Expressions)
char_escape = "\\" ( "n" | "t" | "r" | "\\" | "'" | '"' | "0"
                   | "a" | "b" | "f" | "v" | "e"
                   | "x" HEX HEX )
COMMENT     = "//" [^\n]*                     (discarded)
```

This block matches KernRift's `docs/GRAMMAR.md` token for token: the two
lexers are kept identical (see LANGUAGE.md §17, "Lexical and import parity").

**There are no block comments.** `/* ... */` is not a comment — the lexer
(`skip_whitespace_and_comments` in `src/lexer.mlr`) recognises `//` and nothing
else, so `/*` lexes as a `/` followed by a `*`. Inside a function body the
parser reports `error: unexpected '/' in expression`; between declarations it
reports `error: expected a declaration at top level (...), got '/'` (LANGUAGE.md
§1; until register item 99 was fixed it skipped them without a word and
compiled any declaration written between the `/*` and the `*/`). Use `//` on
each line.

**A literal must end where its digits end.** A letter, a stray digit or a
quote glued onto a number (`5x`, `0b1012`, `10.5fx`, `1_f"x"`) is one
malformed literal, refused by the lexer with `malformed number literal
'<text>'`; a prefix with no digits (`0x`, `0b_`) likewise. Lexical errors --
these and an unterminated string, character or f-string literal -- are
reported as `file:line:col: error: ...` and stop the compile before parsing.
Each imported file is lexed on its own, so no literal crosses into the next
file. The f-string segments take the same `char_escape` set as `STR_LIT`, plus
`\{` and `\}`. The set is enforced: any other byte after a backslash, and a
`\x` not followed by exactly two hex digits, is `error: invalid escape
'<text>'` at the backslash. A file may begin with a `#lang` line (LANGUAGE.md
§22); a file that begins with a UTF-8 byte-order mark is refused. Past 20
lexical errors the rest are counted, not printed, and the count of the held-back
ones is printed as `(N more errors not shown)`; the parser does the same past
its own 20.

**Octal (`0o...`) literals and `\u{...}` escapes are not implemented.**
`0o17` is a malformed literal, and `'\u{41}'` is an invalid escape.

Whitespace (spaces, tabs, CR, LF) is a token separator; no significant
indentation. The lexer emits ~112 token kinds; only the subset relevant to
grammar is referenced below.

## Keywords

```
fn return if else while for in break continue match unsafe volatile asm
static const struct enum type true false sizeof extern device at
u8 u16 u32 u64 i8 i16 i32 i64 f32 f64 bool char float double
```

`float` is an alias for `f32`; `double` for `f64`.

## Module

```
module      = import_decl* top_item*
import_decl = "import" IMPORT_PATH      (* on ONE line *)
IMPORT_PATH = '"' [^"\\\n\r\0]+ '"'          (* no escapes, no backslash, non-empty *)
top_item    = annotation* fn_decl
            | extern_decl
            | const_decl
            | static_decl
            | struct_decl
            | enum_decl
            | type_alias
            | device_decl
```

## Annotations

```
annotation  = "@" IDENT ( "(" anno_args ")" )?
anno_args   = (IDENT | STR_LIT | INT_LIT) ("," (IDENT | STR_LIT | INT_LIT))*
```

Each name may stand only before the declarations listed:

| Name | Before |
|------|--------|
| `noreturn`, `naked`, `kernel`, `section`, `builtin_fallback` | `fn` |
| `export` | `fn`, `static` or `const` |
| `packed` | `struct` |
| `dynamic` | `extern fn` |

An unknown name, a name before a declaration it does not apply to, `@`
with no name after it, an annotation at the end of a file and arguments
whose `(` is never closed are compile errors (LANGUAGE.md §1 says which
of the accepted uses change nothing in the output).

## Declarations

```
fn_decl     = "fn" IDENT generics? ("." IDENT)? param_list return_type? block
generics    = "<" IDENT ("," IDENT)* ">"         (* purely syntactic *)
param_list  = "(" (param ("," param)*)? ")"
param       = type IDENT
            | "[" type "]" IDENT                 (* slice / fat pointer *)
return_type = "->" type

extern_decl = "extern" "fn" IDENT param_list return_type? ";"?

const_decl  = "const" type IDENT ("=" const_init)?
static_decl = "static" type IDENT ("=" const_init)?
            | "static" type "[" INT_LIT "]" IDENT ("=" const_init)?
const_init  = INT_LIT | CHAR_LIT | "true" | "false"   (* only literals honoured *)

struct_decl = "struct" IDENT "{" field* "}"
field       = type IDENT ";"?  ","?

enum_decl   = "enum" IDENT "{" enum_field ("," enum_field)* ","? "}"
enum_field  = IDENT ("=" INT_LIT)?

type_alias  = "type" IDENT "=" type

device_decl = "device" IDENT "at" INT_LIT "{" dev_field* "}"
dev_field   = IDENT "at" INT_LIT ":" type access? ";"?  ","?
access      = "rw" | "ro" | "wo"
            (* parsed and ignored *)

(* The base address and every field offset are INT_LIT (decimal, 0x or 0b);
   a named constant, `const` included, is refused there. A field type that is
   not an integer type parses and becomes a 64-bit access. See LANGUAGE.md
   section 13. *)
```

## Types

```
type        = primitive | IDENT                  (* struct / type-alias name *)
primitive   = "u8" | "u16" | "u32" | "u64"
            | "i8" | "i16" | "i32" | "i64"
            | "f32" | "f64" | "float" | "double"
            | "bool" | "char"
```

## Statements

```
block       = "{" stmt* "}"
stmt        = var_decl
            | struct_var_decl
            | tuple_destruct
            | return_stmt
            | if_stmt
            | while_stmt
            | loop_stmt
            | for_stmt
            | match_stmt
            | break_stmt
            | continue_stmt
            | defer_stmt
            | unsafe_block
            | volatile_block
            | asm_stmt
            | assign_stmt
            | compound_assign
            | expr_stmt
            | ";"                                (* empty *)

defer_stmt  = "defer" block
            (* Body runs in LIFO order at every function exit — every
               `return`, the 2-tuple and 3-tuple return forms, and the
               implicit fall-through at the end of the body. `exit(n)`
               syscalls bypass defer (they're calls, not `return`s).
               Requires the IR backend — `--legacy` rejects it. *)

var_decl        = type IDENT ("=" expr)?
                | type "[" INT_LIT "]" IDENT    (* stack array *)
struct_var_decl = IDENT IDENT ("=" expr)?       (* IDENT is known struct *)
                | IDENT "[" INT_LIT "]" IDENT   (* struct array *)
tuple_destruct  = "(" type IDENT "," type IDENT ("," type IDENT)? ")" "=" expr

return_stmt = "return" expr?
            | "return" "(" expr "," expr ("," expr)? ")"   (* 2- or 3-tuple *)

if_stmt     = "if" expr block ("else" (if_stmt | block))?
while_stmt  = "while" expr block
loop_stmt   = "loop" block                                  (* desugars to while 1 == 1 *)
for_stmt    = "for" IDENT "in"? expr (".." | "..=") expr block
            (* `in` is optional — both `for i 0..10` and `for i in 0..10` parse.
               `..=` is the inclusive form: the loop visits `end` as well.
               Desugared to a VarDecl + While with `<` or `<=` as the guard. *)
break_stmt  = "break"
continue_stmt = "continue"

match_stmt  = "match" expr "{" match_arm* "}"
match_arm   = pattern ("," pattern)* "=>" block
            (* Multiple comma-separated patterns fire the body if *any*
               matches. Range patterns require the IR backend
               (the default); --legacy rejects them. *)
pattern     = expr
            | "_"                                  (* wildcard *)
            | expr ".." expr                       (* exclusive range *)
            | expr "..=" expr                      (* inclusive range *)

unsafe_block   = "unsafe" "{" ptr_op "}"
volatile_block = "volatile" "{" ptr_op "}"
ptr_op     = "*" "(" expr "as" type ")" "->" IDENT          (* load  *)
           | "*" "(" expr "as" type ")" "=" expr            (* store *)
           | "*" "(" expr "as" type ")" assign_op expr      (* compound store *)
assign_op  = "+=" | "-=" | "*=" | "/=" | "%=" | "&=" | "|=" | "^=" | "<<=" | ">>="

asm_stmt   = "asm" "(" STR_LIT ")" asm_clause*
           | "asm" "{" (STR_LIT ";"?)* "}" asm_clause*
asm_clause = "in"       "(" (IDENT "->" IDENT ("," IDENT "->" IDENT)*)? ")"
           | "out"      "(" (IDENT "->" IDENT ("," IDENT "->" IDENT)*)? ")"
           | "clobbers" "(" (IDENT ("," IDENT)*)? ")"

assign_stmt     = lvalue "=" expr
compound_assign = lvalue ("+=" | "-=" | "*=" | "/=" | "%="
                        | "&=" | "|=" | "^=" | "<<=" | ">>=") expr
lvalue      = IDENT | IDENT "[" expr "]" | IDENT ("." IDENT)+

expr_stmt   = expr
```

Statement terminators are optional — a newline or the start of the next
statement terminates the previous one. A bare `;` is allowed as a separator.

## Expressions

Precedence (low → high), all left-associative except as noted:

| Prec | Operators                         | Kind       |
|------|-----------------------------------|------------|
|   1  | `\|\|`                            | logical    |
|   2  | `&&`                              | logical    |
|   3  | `==` `!=`                         | equality   |
|   4  | `<` `<=` `>` `>=`                 | compare    |
|   5  | `+` `-`                           | additive   |
|   6  | `*` `/` `%`                       | multiplicative |
|   7  | `<<` `>>`                         | shift      |
|   8  | `&` `\|` `^`                      | bitwise    |
|  —   | prefix `!` `-` `~`                | unary (right-assoc) |

```
expr        = binary_expr
binary_expr = unary (binop unary)*                (* Pratt, see table *)
unary       = ("!" | "-" | "~")* primary
primary     = INT_LIT | FLOAT_LIT | STR_LIT | CHAR_LIT
            | "true" | "false"
            | fstring
            | "(" expr ")"
            | "sizeof" "(" type ")"
            | postfix

postfix     = IDENT call_suffix?
            | IDENT generics? "(" arg_list? ")"
            | IDENT "[" expr "]" ("." IDENT)?
            | IDENT ("." IDENT)+ ("(" arg_list? ")")?   (* chained / method call *)
            | IDENT "{" struct_init "}"                 (* struct literal *)

call_suffix = "(" arg_list? ")"
arg_list    = expr ("," expr)*
struct_init = named_fields | positional_fields
named_fields      = (IDENT ":" expr) ("," IDENT ":" expr)* ","?
positional_fields = expr ("," expr)* ","?

fstring     = FSTR_BEGIN (STR_PART | expr)* FSTR_END
```

`sizeof` accepts a type keyword or struct name. Method-call form
`obj.method(args)` is sugar for `method(obj, args)`.

## Operator list (tokens)

```
+  -  *  /  %        &  |  ^  ~  <<  >>
==  !=  <  <=  >  >=
&&  ||  !
=   +=  -=  *=  /=  %=  &=  |=  ^=  <<=  >>=
->  =>  ..  .  ,  ;  :
(  )  [  ]  {  }
```

## Reserved / built-in identifiers

These bind to compiler-provided intrinsics, not user functions:

```
alloc  dealloc  memcpy  memset  memcmp  memzero
read  write  open  close  mmap  munmap  exit
load8 load16 load32 load64  store8 store16 store32 store64
vload8 vload16 vload32 vload64  vstore8 vstore16 vstore32 vstore64
atomic_load atomic_store atomic_cas atomic_add atomic_sub atomic_and atomic_or atomic_xor
dmb dsb isb  dcache_flush icache_invalidate
time_ns  rdrand  cpuid
```

The stdlib (`std/*.mlr`) layers additional helpers (`str_len`, `opt_some`,
`realloc`, `alloc_aligned`, …) on top of these.

## Grammar notes and foot-guns

1. **Struct-vs-variable ambiguity.** `Foo x` parses as a variable declaration
   only if `Foo` is already registered as a struct. Forward references are
   not supported — declare the struct first.
2. **Type aliases are name-only.** `type Age = u32` makes `Age x` work, but
   the alias has no compile-time distinct identity; `Age` and `u32` are
   interchangeable in all expressions.
3. **Generics are purely syntactic.** `fn foo<T>(T x)` parses and erases to
   `fn foo(uint64 x)` — there is no monomorphization and no type parameter
   lookup.
4. **Static initializers accept literals only.** A non-literal RHS (including
   `alloc(...)`) is silently discarded, leaving the slot zero-initialized.
   Tracked as roadmap item #53.
5. **Assignment is a statement, not an expression.** You cannot write
   `while (x = next()) != 0`; extract the assignment first.
6. **`for` is desugared.** `for i in 0..n { ... }` becomes a `while` with an
   incrementing `u64` induction variable. No iterator protocol. The `in`
   keyword is optional (`for i 0..n` also parses), and the range can be
   inclusive (`..=`) or exclusive (`..`). Identifier endpoints work:
   `for i a..b` and `for i 0..=n` both parse correctly.
7. **`match` requires `=>` and blocks.** `match x { 1 => { ... } 2 => { ... } }`
   — no bare-expression arms. Arms do not fall through.
8. **`unsafe` / `volatile` blocks wrap exactly one pointer op.** They are
   statement forms, not expression wrappers.
