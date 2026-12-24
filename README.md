# cel.zig

A Zig implementation of the [Common Expression Language](https://cel.dev/) (CEL).

**2,771/2,771 conformance tests passing · cel-go parity, except for [regular expressions, IPv4-mapped addresses, size limits and an uncapped `lists.range`](#limits) · 5-21x faster · Zero hidden allocations**

![Zig 0.17](https://img.shields.io/badge/zig-0.17-f7a41d?logo=zig)
![Conformance](https://img.shields.io/badge/conformance-2%2C771%2F2%2C771-brightgreen)
![License](https://img.shields.io/badge/license-Apache--2.0-blue)

## Why CEL? Why Zig?

[CEL](https://cel.dev/) is a lightweight expression language designed for security, policy, and configuration. It's used across the cloud-native ecosystem: Kubernetes (validation rules, admission policies, CRD defaulting), Istio (authorization policies), Tekton (pipeline conditions), Google Cloud IAM (policy bindings), Firebase (security rules), Envoy (RBAC filters), and many others. Implementations exist in [Go](https://github.com/google/cel-go), [C++](https://github.com/google/cel-cpp), [Rust](https://github.com/clarkmcc/cel-rust), [Java](https://github.com/google/cel-java), and [Python](https://github.com/cloud-custodian/cel-python).

This implementation brings CEL to Zig with explicit allocator control, zero hidden heap allocations, and predictable performance. Compiled programs are immutable and safe for concurrent evaluation. Evaluation and partial evaluation may also run while another thread compiles in the same `Env`, when the `Env` was prepared first, by a compile or `cel.checker.prepareEnvironment`. Two compiles in one `Env` may not run at once. Scalar expressions evaluate with a single heap allocation vs cel-go's 3-5, and compilation is 5-21x faster.

## Features

- Parse, type-check, compile, and evaluate as separate steps
- Explicit allocator control with zero hidden allocations
- Immutable compiled programs safe for concurrent evaluation
- Reusable `EvalScratch` for allocation-free steady-state evaluation
- Cost budget, deadline and cancellation
- Partial evaluation with residualization and expression unparsing
- Constant folding optimizer
- Exhaustive evaluation mode with decorator hooks
- Comptime struct context for zero-boilerplate evaluation
- Custom type adapters with field access via vtable

### Extension Libraries

Beyond the CEL standard library:

| Library | Functions |
|---------|-----------|
| **strings** | charAt, indexOf, lastIndexOf, lowerAscii, upperAscii, replace, split, substring, trim, join, reverse, quote |
| **math** | abs, ceil, floor, round, sign, sqrt, trunc, greatest, least, isNaN, isInf, isFinite, bitAnd/Or/Xor/Not, bitShiftLeft/Right |
| **lists** | sort, sortBy, flatten, slice, distinct, reverse, range, zip, first, last, sum, min, max, indexOf, lastIndexOf, isSorted, hasAll, hasAny, hasExactly, hasOnly. `cel.listsWith(.{ .max_range = n })` caps `lists.range` |
| **sets** | contains, equivalent, intersects |
| **regex** | find, findAll, `regex.replace`, `regex.replaceN`, `regex.extract`, `regex.extractAll`; includes **re2** |
| **re2** | [RE2 syntax for `matches`](#regular-expressions) |
| **json** | marshal, unmarshal, [encode, parse, parseStrict](#json) |
| **maps** | merge |
| **format** | named and positional format strings |
| **hash** | fnv64a, md5, sha256 |
| **network** | IP/CIDR parsing, containment. A CIDR keeps its address as written, which `ip()`, `string()` and `==` read |
| **semver** | parse, compare, validate |
| **url** | parse, component access |
| **jsonpatch** | RFC 6902 patch application |
| **encoders** (standard) | base64.encode, base64.decode, base64.encodeUrl, base64.decodeUrl |
| **protos** | message construction, field presence, well-known types, proto2 extensions |
| **comprehensions** | two-variable transform macros (transformList, transformMap, transformMapEntry) |
| **optional types** (standard, [on by default](#optional-types)) | optional.of, optional.none, optional.ofNonZeroValue, optional.unwrap, unwrapOpt, hasValue, value, or, orValue, optMap, optFlatMap, `.?`, `[?`, `?` elements |

## Quick Start

```sh
zig fetch --save git+https://github.com/cel-zig/cel.zig
```

```zig
const cel = @import("cel");

var env = try cel.Env.init(allocator, &.{
    cel.variable("method", cel.StringType),
    cel.variable("path", cel.StringType),
});
defer env.deinit();

var program = try env.compile("method == 'POST' && path.contains('/api/')");
defer program.deinit();

var result = try program.evaluate(allocator, .{
    .method = "POST",
    .path = "/api/v1/pods",
}, .{});
defer result.deinit(allocator);
// result.bool == true
```

## API

### Environment

```zig
var env = try cel.Env.init(allocator, &.{
    // Message types
    cel.message("Request", &.{
        cel.field("method", cel.StringType),
        cel.field("path", cel.StringType),
        cel.field("headers", cel.MapType(cel.StringType, cel.StringType)),
    }),

    // Variables
    cel.variable("request", cel.ObjectType("Request")),
    cel.variable("items", cel.ListType(cel.StringType)),
    cel.variable("config", cel.MapType(cel.StringType, cel.IntType)),

    // Libraries
    cel.withLibrary(cel.strings),
    cel.withLibrary(cel.math),
});
defer env.deinit();

var program = try env.compile(source);
defer program.deinit();
```

`cel.container("acme.v1")` makes a name be looked up under `acme.v1`, then under `acme`, then as it is written. A name with a leading dot is only the name as it is written. A child made with `env.extend` has the options of its parent and takes more through the methods of `Env`. It also finds what its parent gets later: a variable, a function, a message field, a library. A parent must not get declarations while a child compiles or evaluates.

### Names

A compile finds what each name stands for, and the program keeps it. A later declaration, container or abbreviation changes no compiled program.

- One walk over the prefixes looks at each for a variable, a constant, a built-in type (only for the name as it is written) and a message, so the nearest scope wins: a constant `acme.limit` wins over a variable `limit` in the container `acme`.
- A program reads a variable by that full name only. An activation entry that nothing declares is not read, and a declared variable without a value is `error.UndefinedVariable`. An unknown pattern applies to the full name.
- `addConst` under a name that a constant has leaves the value of the programs that were compiled before.
- An unchecked program also asks the activation for each name that comes before the declaration in this order, or for every one when nothing declares the name.
- A field of a struct context goes to each variable that the program reads and that its name can mean under the container or an abbreviation, such as `acme.x` for `.x`, and to the name as it is written. It is a `uint` for a variable that is declared as one.
- A variable that is declared `bool` and holds another value, `null` too, is `error.TypeMismatch` where the program reads it. A nullable bool is declared as a wrapper. Values of other types are not checked against their declaration.

### Calls

The values of the arguments pick the function that a call runs, as in cel-go. A checked compile keeps every static overload that accepts the static types, over all prefixes and parents, and then the dynamic function that does. At run time the first static overload whose declared parameters fit the values runs, and else the dynamic function; no fit is `error.NoMatchingOverload`. So `k(double)` does not run for a `dyn` that holds an int. A list or a map is checked by its first element only, as in cel-go: a function still has to check the tag of each further element before it reads it.

- The type of a call is the one that its candidates agree on, else `dyn`.
- A parameter of a well-known type takes what cel-go declares it as: `Struct` a map, `ListValue` a list, `Value` and `Any` every value, a wrapper its value or `null`. Without strong enums an enum parameter also takes an int.
- Two dynamic functions cannot be told apart by values, and the first runs. An operator that a host declares is found by the exact static types.
- An unchecked compile does the same with the types that the tree shows.
- `or` and `orValue` of an optional evaluate their argument only when the optional is empty.
- `cel.bind` and the slots of `cel.block` are evaluated where they are defined, but an unknown or an error counts only where the binding is read. A binding that nothing reads still costs its units.

Code that used the library when names were looked up at each evaluation and static types alone picked a function has to expect these changes:

- An activation and an unknown pattern give a variable only under its full name.
- A constant or message of a near scope wins over a variable of an outer one.
- A function runs only for values that fit its parameters, so a call can be `NoMatchingOverload`.
- A call whose candidates disagree has the type `dyn`, which changes `Program.result_type` and what `homogeneousLiterals` reports.
- A declared `bool` that holds another value is `TypeMismatch`.
- An error or unknown of a binding that nothing reads does not count.
- `orValue` and `or` do not fail for an argument that they do not need.
- `has(x.a)` on a value without fields is false, except on a list.
- `optional.ofNonZeroValue` keeps `timestamp(0)`, `optional.of(false)` and a message with a set field.
- `Program.call_resolution` has the tags `optional_or` and `several`, and `enum_ctor` holds a name.

### Abbreviations

```zig
var env = try cel.Env.init(allocator, &.{
    cel.abbreviation("acme.types.User"),
    cel.variable("acme.types.User", cel.IntType),
});
var program = try env.compile("User > 0"); // reads acme.types.User
```

A name whose first segment is an abbreviation is looked up with its qualifier only, without the container. A name that a macro binds comes first. A child sees the abbreviations of its parent, and its own come first. `error.InvalidAbbreviation` rejects a name without a dot, with an empty segment, or whose last segment is the first segment of the container, and `error.AbbreviationExists` a second meaning for one abbreviation.

A name with a leading dot is not expanded, which differs from cel-go: here the dot means the root, and the text that the unparser and partial evaluation write depends on that.

### Validators

```zig
const validate = cel.checker.validate;
var env = try cel.Env.init(allocator, &.{
    cel.validators(&.{ validate.homogeneousLiterals, validate.nodeLimit(500) }),
});

var outcome = try cel.compileWithIssues(allocator, &env, "[1, 'a']");
defer outcome.deinit();
// outcome.program == null; outcome.issues holds "expected type 'int' but found 'string'"
```

A checked compile runs the validators of the parent environments and then its own, after the check and before any optimization. An issue of severity `err` makes the compile fail with `error.ValidationFailed`, and `compileWithDiagnostic` reports its line and column. `compileWithIssues` returns warnings too. A validator's error other than OutOfMemory is an issue with the name of the error. An unchecked compile runs none.

| Validator | Reports |
|-----------|---------|
| `homogeneousLiterals` | a list, or map keys or values, of more than one static type, also `dyn` beside `int`; not in the arguments of `format` |
| `nodeLimit(n)`, `nodeLimitValidator` | more than `n` or 10,000 nodes |
| `comprehensionDepth(n)`, `comprehensionDepthValidator` | macros nested more than `n` or 4 deep |
| `regexValidator`, `timeLiteralValidator` | a pattern, duration or timestamp literal that does not parse |

### Parse limits

```zig
var env = try cel.Env.init(allocator, &.{
    cel.parseLimits(.{ .source_bytes = 4096, .nodes = 1000 }),
});
```

| Field | Default | Above it |
|-------|--------:|----------|
| `source_bytes` | none | `ExpressionTooLarge` |
| `nodes` | none | `ExpressionTooLarge` |
| `macro_nodes`, the nodes that host macros make | 100,000 | `ExpressionTooLarge` |
| `nesting_depth` | 250 | `ExpressionNestingExceeded` |
| `stack_bytes`, see [Sizes](#sizes) | 6 MiB | `ExpressionNestingExceeded` |

Raise `nesting_depth` or `stack_bytes` only when the threads that compile and evaluate have the stack. The limits hold for a compile from source: `cel.parseExpr` and `compileParsed` do not see them. `cel.parse.parseWithOptions` parses under limits without an environment.

### Optional types

```zig
var env = try cel.Env.init(allocator, &.{cel.optionalTypes(false)});
```

Without them `.?`, `[?`, `{?` and `?` before a list item, map entry or message field are syntax errors, and no function whose parameters or result hold an optional type is found, in the standard library or any other. `optMap` and `optFlatMap` are then unknown functions.

### Macros

A macro replaces a call with another expression while the source is parsed. It returns a `cel.Template`, or null to leave the call as it is.

```zig
fn allPositive(_: ?*anyopaque, _: std.mem.Allocator, _: cel.parse.macro.CallSite) std.mem.Allocator.Error!?*const cel.Template {
    // target.all(v, v > 0)
    return &.{ .receiver_call = .{
        .target = &.target,
        .name = "all",
        .args = &.{
            &.{ .fresh = 0 },
            &.{ .binary = .{ .op = .greater, .left = &.{ .fresh = 0 }, .right = &.{ .int = 0 } } },
        },
    } };
}

var env = try cel.Env.init(allocator, &.{
    cel.macro(.{ .name = "allPositive", .receiver = true, .args = 0, .expand = allPositive }),
});
```

- `.arg = i` and `.target` take the parsed expression, and copy it on each further use. A call in a template is not expanded again: write a loop or a binding as the receiver call of `all`, `map`, `cel.bind` and the like.
- `.fresh = k` is a name that no name of the source can meet.
- `.args = null` takes any count. The nearest environment's macro wins, and within one environment an exact count before any count. `error.MacroExists` rejects a second one for the same name, style and count, and the name of a macro of the language. Calls on `cel` are never given to a host macro.
- Unparsed text holds the expansion, which can nest deeper than its source and then needs a higher `nesting_depth` to compile.

### Type parameters in type values

A function can take or return a type value and bind a type parameter to what it denotes:

```zig
// cast(dyn, type(T)) -> T
const t = try env.types.typeParamOf("T");
_ = try env.addFunctionSignature("cast", false, &.{
    .{ .value = env.types.builtins.dyn_type },
    .{ .type_value = .{ .type = t } },
}, .{ .value = t }, castImplementation);
```

`cast(x, int)` then has the type `int`, and `cast(x, type([1]))` the type `list(int)`. A `depth` of 2 is `type(type(T))`. A type value of a greater depth than the parameter leaves `T` the type `type`.

A checked compile knows what a type name, a message name, the standard `type` function and a `type(T)` result denote. It does not know what a macro variable, a variable or constant of type `type`, the name of a strong enum, a field, a list element, a conditional or a `type` function of the host denotes: `T` is then `dyn`. `Program.resultDenotes()` gives what the whole expression denotes, as types of `env.types`.

The optimizer and the residual writer leave an argument of a `type(T)` parameter as it is written, with each type value inside its `type` calls, and still rewrite the rest. An unchecked compile finds such a function as any other, and binds nothing.

### Evaluation

```zig
// Comptime struct context
var result = try program.evaluate(allocator, .{ .x = @as(i64, 10) }, .{});

// Runtime activation
var activation = cel.Activation.init(allocator);
try activation.put("x", .{ .int = 10 });
var result = try program.evaluate(allocator, &activation, .{});

// With cost budget / deadline, see "Limits"
var result = try program.evaluate(allocator, &activation, .{
    .budget = 1000,
    .deadline_ns = 5_000_000_000,
});

// The units that an evaluation spent, and a flag that another thread sets
var cost: u64 = 0;
var cancel: std.atomic.Value(bool) = .init(false);
var result = try program.evaluate(allocator, &activation, .{ .cost = &cost, .cancel = &cancel });
```

### Scratch Evaluation

Reuse internal buffers across evaluations in hot paths:

```zig
var scratch = cel.EvalScratch.init(allocator);
defer scratch.deinit();

var result = try cel.evaluateWithScratch(&scratch, &program, &activation);
defer result.deinit(allocator);

// Zero-copy variant (result valid until next eval call)
const borrowed = try cel.evaluateBorrowedWithScratch(&scratch, &program, &activation);

// Each entry point has a variant that takes EvalOptions
var limited = try cel.evaluateWithScratchOptions(&scratch, &program, &activation, .{ .budget = 1000 });
defer limited.deinit(allocator);
```

### Custom Type Provider

For types discovered at runtime (OpenAPI schemas, protobuf descriptors, CRDs):

```zig
var tp = try cel.TypeProvider.init(allocator);
_ = try tp.defineMessage("Point", &.{
    .{ .name = "x", .type = cel.IntType },
    .{ .name = "y", .type = cel.IntType },
});

var env = try cel.Env.init(allocator, &.{
    cel.customTypes(tp),
    cel.variable("origin", cel.ObjectType("Point")),
});
defer env.deinit();
```

### Partial Evaluation

```zig
var activation = cel.Activation.init(allocator);
defer activation.deinit();
try activation.addUnknownVariable("x");

var partial = try cel.eval.residual.partialEvaluate(allocator, &program, &activation);
defer partial.deinit();

// partial.residual is the simplified CEL string: "x > 0 && x < 100"
```

A residual can name a known variable, such as one that holds an empty list, so evaluate it with the known variables too. It can hold `dyn(...)` and names written from the root (`.int`). `evaluateTracked` holds no value for a node in a comprehension body.

### Expression Unparsing

```zig
const source = try cel.unparseProgram(allocator, &program);
defer allocator.free(source);
```

### Accessing Internals

All internal modules are accessible through namespaced imports:

```zig
const cel = @import("cel");

const ast = cel.parse.ast;       // AST types and walker
const lexer = cel.parse.lexer;   // tokenizer
const partial = cel.eval.partial; // partial evaluation primitives
const protobuf = cel.library.protobuf;
const TypeRef = cel.types.TypeRef;
```

## Limits

### Budget, deadline, cost and cancel

`EvalOptions.budget` is a number of units, and `deadline_ns` a time from the start of the evaluation. `compileOptimized` folds constants under a budget of its own, and leaves what does not fit in it as it is.

`EvalOptions.cost` receives the units that the evaluation spent, rounded up, also when it ends in an error. It needs no budget.

When another thread stores true in the flag of `EvalOptions.cancel`, the evaluation ends with `error.Cancelled`. It reads the flag at least once for each 64 units that it spends, so one linear function over its arguments can pass the flag.

| Work | Units |
|------|------:|
| One evaluated node | 1 |
| 1 KiB allocated or compared | 1 |
| 16 element comparisons or regular expression search steps | 1 |
| A call that names a time zone | 100 |

So a budget of 1000 also allows about 1 MiB of allocation. `estimateCost` counts nodes only: the size of the data is not in the estimate.

Out of memory, budget, deadline and cancel errors are returned even where `||`, `&&` or a macro would absorb an error.

Every registered function, of a host too, gets an allocator that charges the limits and is valid only during the call. A function that keeps an allocator in state of its own must use one that it was given at setup. Work that grows faster than the size of the arguments is charged with `cel.eval.limits.charge(allocator, steps)`, on the allocator that the function got: an allocator that wraps it hides the meter.

A deadline can be passed by one linear function over its arguments. With only a deadline, memory is bounded by time alone: pass a limited allocator for a hard cap. Two things are not charged by their size: a host value whose `clone` copies only a handle, and a value that a `before_eval` hook returns. A host value that `evaluateTracked` keeps counts as its handle.

A `wasm32-freestanding` build has no clock and no deadline. The budget, the cost and the cancel flag work there.

### Sizes

| What | Limit | Above it |
|------|-------|----------|
| Nesting of an expression | 250 levels ([`nesting_depth`](#parse-limits)) | `ExpressionNestingExceeded` |
| Height of an expression tree | 6 MiB of Debug stack ([`stack_bytes`](#parse-limits)): about 680 terms of an arithmetic or comparison chain, or 250 chained macros. `&&` and `||` chains have no such limit | `ExpressionNestingExceeded` |
| Source bytes and nodes of an expression | none ([parse limits](#parse-limits)) | `ExpressionTooLarge` |
| Nodes that host macros make | 100,000 | `ExpressionTooLarge` |
| A type that the checker derives | 256 levels or 1024 types | it is `dyn` |
| Nesting of a value that an evaluation reads | 256 lists, maps, messages and optionals | `Overflow` |
| The `json` functions | 250 levels | an error, and none from `json.parse` |
| Protobuf decoding | 100 levels | error |
| Precision in `format` | 1000 | error |
| Regular expression, small engine | groups nest to 250, a repeat count to 1000, 10,000 instructions | `TypeMismatch` |
| Regular expression, `cel.re2` | a syntax tree 250 high, repeat counts whose product is 1000, 10,000 instructions, 200,000 class ranges | `TypeMismatch` |

### Regular expressions

`matches(s, p)` and `s.matches(p)` find a match anywhere in the text. The standard library runs them on a small engine with a part of RE2 syntax. The `cel.re2` library runs them on [zoptia0regex](https://github.com/zoptia/zoptia0regex), a port of Go's `regexp` package, in the `Env` that installs it. `cel.regex` includes `cel.re2`, because its functions need captures.

```zig
try env.addLibrary(cel.re2);
```

A host function named `matches` is in front of both engines. A program keeps the engine that it was compiled with.

| | Small engine (default) | `cel.re2` |
|---|---|---|
| Syntax | anchors, `\b`, classes, Perl and POSIX classes, groups, counted repeats, flags `i m s U` | RE2, as Go accepts it up to the limits below |
| `\pL`, `\p{Greek}`, octal escapes | invalid | accepted |
| `a{`, `a{,3}`, `a{x}` | invalid | literal text |
| `(?i)` | ASCII, U+017F and U+212A; most other non-ASCII characters are invalid | all of Unicode |
| Text that is not valid UTF-8 | `TypeMismatch` | each bad byte reads as U+FFFD |
| `find`, `findAll`, `regex.*` | not available | available |

`cel.re2` has three limits of its own. A pattern is invalid when its syntax tree is higher than 250 (Go allows 1000), when its program needs more than 10,000 instructions, or when its classes append more than 200,000 ranges. In the tree, a capture group, a repeat, a concatenation and an alternation are one level each. The height limit bounds the stack: the deepest pattern compiles and matches within 1 MiB, also in a Debug build.

The small engine takes two things otherwise than RE2:

- It accepts a repeat of a repeated group whose counts multiply to more than 1000, such as `(?:a{40}){30}`, up to the 10,000 instructions.
- It reads `a{01}` as a count, where RE2 reads literal text.

`find`, `findAll` and the `regex` functions return leftmost-first matches, as RE2 does, and leave out an empty match that directly follows a match. `find` returns `""` when nothing matches.

The `regex` functions follow [cel-go](https://github.com/google/cel-go/tree/master/ext#regex):

- `regex.replace(target, pattern, replacement)` replaces every match. A fourth argument replaces at most that many, and all when it is negative. `regex.replaceN` is a second name for this form.
- In a replacement, `\0` to `\9` insert a group and `\\` a backslash. Another backslash, or a group that the pattern does not have, is an error when something matches.
- `regex.extract` returns an optional of the capture group, or of the match when there is no group. It is none when nothing matches or the group is empty. More than one group is an error.
- `regex.extractAll` returns the groups or matches, without empty groups. More than one group is an error.

The Unicode tables of `cel.re2` follow Unicode 17. A Go release with older tables differs on the characters that changed since.

Code that used `cel.regex` before these engines has to expect these changes: `matches` runs on `cel.re2`; `regex.replace` changes every match and reads backslashes; `regex.replaceN` with a negative count replaces all matches in place of an error; `regex.extract` returns an optional; `find` can return a shorter match, as for `a|ab`; an empty match directly after a match is not found; invalid UTF-8 in a text is no error.

#### Size and Unicode tables

A program without `cel.regex` and `cel.re2` holds nothing of the second engine. These are the sizes of a program that matches one pattern that it gets at run time, built with `zig build regex-sizes -Dtarget=TARGET` (`ReleaseSmall`, stripped):

| Build | x86_64-linux | wasm32-freestanding |
|-------|-------------:|--------------------:|
| Small engine | 410,184 B | 339,935 B |
| With `cel.re2` | 608,120 B | 528,568 B |
| With `cel.re2`, without Unicode tables | 490,136 B | 417,786 B |

To leave out the tables, declare this in the root file of the program:

```zig
pub const cel_options: cel.Options = .{ .regex_unicode = false };
```

`(?i)` then folds the ASCII letters, with `k` and `s` also U+212A and U+017F. A pattern with another non-ASCII letter under `(?i)`, a class that reaches one, or `\p` and `\P` is invalid, so that a deny rule does not silently fail to match.

#### Foreign code

`src/library/re2/` is zoptia0regex, under the Apache license 2.0, with its `LICENSE` and `NOTICE`. It derives from Go's `regexp`, under a BSD license, and holds Unicode data. [CHANGES.md](src/library/re2/CHANGES.md) lists each change.

### Addresses

`ip` and `cidr` reject IPv4-mapped addresses, in each spelling.

### `lists.range`

`cel.lists` puts no cap on `lists.range`: the budget of an evaluation bounds the call. The specification expects an error below 1,000,001 and calls the limit overridable, so the conformance run installs `cel.listsWith(.{ .max_range = 1_000_000 })`.

## JSON

`cel.json` has two writers. `json.marshal` writes each number as a number and takes string keys only, and rejects NaN and the infinities. `json.encode` writes what cel-go writes: an integer beyond 2^53-1, NaN and an infinity are strings, int, uint and bool map keys are written as text, `<`, `>` and `&` are escaped, and durations and timestamps have 0, 3, 6 or 9 digits of a second. A message has its field names, where cel-go writes the names of the protobuf JSON mapping.

`json.parse` and `json.parseStrict` take a string or bytes and return an optional, which holds nothing for text that is no JSON. A number is an `int` when it is written as one and fits, else a `double`, where `json.unmarshal` also gives a `uint`. `parseStrict` rejects repeated keys and unpaired surrogates, which `parse` reads as the last value and as U+FFFD.

A second argument names the type to convert to, and the result is then `optional(T)`:

```
json.parse('"18446744073709551615"', uint)
json.parse(payload, type(timestamp(0)))
```

The types are `bool`, `int`, `uint`, `double`, `string`, `bytes`, `null_type`, `list`, `map`, timestamp and duration, by the rules of cel-go. A value that does not convert gives an empty optional. A message, an enum, a wrapper, `optional_type` or a host type is an error: a function has no access to the fields of a message.

## Protobuf

Descriptor-driven protobuf support:

- Message types and field selection with proto2/proto3 presence semantics
- Well-known types: `Any`, `Struct`, `Value`, `ListValue`, `Timestamp`, `Duration`
- Wrapper types: `BoolValue`, `Int32Value`, `Int64Value`, `UInt32Value`, `UInt64Value`, `FloatValue`, `DoubleValue`, `StringValue`, `BytesValue`
- Proto2 extensions via `proto.hasExt` and `proto.getExt`

## Benchmarks

Compared against cel-go v0.27 on the same expressions and inputs (Apple M-series, single core):

| Expression | Compile (ns) | Eval (ns/iter) | Compile speedup | Eval speedup |
|------------|-------------:|---------------:|----------------:|-------------:|
| scalar-mix | 8,259 | 42 | **6.6x** | **4.9x** |
| macro-pipeline | 3,556 | 191 | **21x** | **10.9x** |
| quoted-field | 2,274 | 39 | **16x** | **6.1x** |

5-21x faster compilation. 5-11x faster evaluation. Scalar expressions evaluate with 1 heap allocation vs cel-go's 3-5.

Compile is measured once per expression. Eval is the median of 10,000 iterations using `EvalScratch` for buffer reuse.

```sh
zig build perf    # run benchmarks locally
```

## Building

Requires Zig 0.17. A native build links libc. A `wasm32-freestanding` build needs no libc unless it installs `cel.strings`, whose `format` calls `snprintf`: it has no clock, so `deadline_ns` is not enforced, and it rejects a named timezone.

The conformance suites that name the zone `US/Central` need zone data that has it, which some systems keep in a package such as `tzdata-legacy`.

```sh
zig build              # build library and perf binary
zig test src/cel.zig -lc  # run unit tests
zig build test         # run all tests including fuzz and perf regression
zig build test-conformance  # run upstream CEL conformance suite (requires git, Go and protoc)
zig build test-conformance -Dsuite=parse  # one suite
zig build perf         # run benchmarks
zig build regex-sizes  # build a program with each regex engine
```

### Examples

```sh
zig build example                 # basic usage
zig build example-typed           # comptime struct context
zig build example-protobuf        # protobuf messages
zig build example-custom-library  # building your own extension library
```

## Project Structure

```
src/
  cel.zig        # public API
  parse.zig      # parse/    index (lexer, parser, AST, unparser)
  checker.zig    # checker/  index (type checker, macro expansion)
  compiler.zig   # compiler/ index (compilation, optimization)
  env.zig        # env/      index (environment, types, values)
  eval.zig       # eval/     index (evaluator, activation, limits, cost, residual)
  library.zig    # library/  index (stdlib + all extensions)
  types.zig      # type system re-exports (TypeRef, Value, TypeProvider)
  util.zig       # util/     index (diagnostics, formatting)
test/
  conformance.zig      # upstream CEL spec conformance (2,771 cases)
  differential.zig     # cel-go differential tests
  fuzz.zig             # lexer/parser/evaluator fuzz harness
  perf.zig             # benchmarks with allocation tracking
  perf_regression.zig  # performance regression tests
```

## License

See [LICENSE](./LICENSE).

