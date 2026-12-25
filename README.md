# cel.zig

A Zig implementation of the [Common Expression Language](https://cel.dev/) (CEL).

**2,771/2,771 conformance tests passing · [differences from cel-go](#differences-from-cel-go) · 5-21x faster · Zero hidden allocations**

![Zig 0.17](https://img.shields.io/badge/zig-0.17-f7a41d?logo=zig)
![Conformance](https://img.shields.io/badge/conformance-2%2C771%2F2%2C771-brightgreen)
![License](https://img.shields.io/badge/license-Apache--2.0-blue)

## Why CEL? Why Zig?

[CEL](https://cel.dev/) is a lightweight expression language designed for security, policy, and configuration. It's used across the cloud-native ecosystem: Kubernetes (validation rules, admission policies, CRD defaulting), Istio (authorization policies), Tekton (pipeline conditions), Google Cloud IAM (policy bindings), Firebase (security rules), Envoy (RBAC filters), and many others. Implementations exist in [Go](https://github.com/google/cel-go), [C++](https://github.com/google/cel-cpp), [Rust](https://github.com/clarkmcc/cel-rust), [Java](https://github.com/google/cel-java), and [Python](https://github.com/cloud-custodian/cel-python).

This implementation brings CEL to Zig with explicit allocator control, zero hidden heap allocations, and predictable performance. Compiled programs are immutable and safe for concurrent evaluation. When the `Env` that has no parent was prepared first, by a compile in it or `cel.prepareEnvironment`, any number of threads may at once compile in it and in the children below it, extend them and evaluate. The allocator of an `Env` that threads share must be safe for concurrent use. Scalar expressions evaluate with a single heap allocation vs cel-go's 3-5, and compilation is 5-21x faster.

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
| **strings** | charAt, indexOf, lastIndexOf, lowerAscii, upperAscii, replace, split, substring, trim, join, reverse, format ([text](#strings-and-numbers-as-text)), `strings.quote` |
| **math** | abs, ceil, floor, round, sign, sqrt, trunc, greatest, least, isNaN, isInf, isFinite, bitAnd/Or/Xor/Not, bitShiftLeft/Right |
| **lists** | sort, sortBy, flatten, slice, distinct, reverse, range, zip, first, last, sum, min, max, indexOf, lastIndexOf, isSorted, `list.range` (a second name of `lists.range`), hasAll, hasAny, hasExactly, hasOnly, `lists.setAtIndex`, `lists.insertAtIndex`, `lists.removeAtIndex`. `cel.listsWith(.{ .max_range = n })` is this library with a cap for `lists.range` |
| **sets** | contains, equivalent, intersects |
| **regex** | find, findAll, `regex.replace`, `regex.replaceN`, `regex.extract`, `regex.extractAll`; includes **re2** |
| **re2** | [RE2 syntax for `matches`](#regular-expressions) |
| **json** | marshal, unmarshal, [encode, parse, parseStrict](#json) |
| **maps** | merge |
| **format** | the named formats of Kubernetes, such as `format.dns1123Label`, `format.uri` and `format.uuid`, `format.named` and validate |
| **hash** | fnv64a, md5, sha256 |
| **network** | [ip](#addresses), cidr, isIP, isCIDR, `ip.isCanonical`, string, family, isUnspecified, isLoopback, isGlobalUnicast, isLinkLocalMulticast, isLinkLocalUnicast, containsIP, containsCIDR, masked, isMask, prefixLength. A CIDR keeps its address as written, which `ip()`, `string()` and `==` read |
| **semver** | [semver](#semantic-versions), isSemver, string, major, minor, patch, compareTo, isGreaterThan, isLessThan |
| **url** | [url](#urls), isURL, getScheme, getHost, getHostname, getPort, getEscapedPath, getQuery |
| **jsonpatch** | `jsonpatch.escapeKey`, which escapes a key for a JSON Pointer. It builds and applies no patch |
| **encoders** (standard) | base64.encode, base64.decode, base64.encodeUrl, base64.decodeUrl |
| **protos** | `proto.hasExt` and `proto.getExt` for proto2 extensions |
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
try std.testing.expect(result.bool);
```

## API

### Environment

```zig
var env = try cel.Env.init(allocator, &.{
    // Message types
    cel.message("Request", &.{
        cel.field("method", cel.StringType),
        cel.field("path", cel.StringType),
    }),

    // Variables
    cel.variable("request", cel.ObjectType("Request")),
    cel.variable("headers", cel.MapType(cel.StringType, cel.StringType)),
    cel.variable("items", cel.ListType(cel.StringType)),
    cel.variable("config", cel.MapType(cel.StringType, cel.IntType)),

    // Libraries
    cel.withLibrary(cel.strings),
    cel.withLibrary(cel.math),
});
defer env.deinit();

var program = try env.compile("request.method == 'GET' && 'admin' in items");
defer program.deinit();
```

A field of `cel.message` holds a bool, an int, a uint, a double, a string, bytes or a message, a timestamp and a duration included, or a list of these, or a map of these with bool, int, uint or string keys. A list or map field is present when it is not empty. A scalar or message field has explicit presence, so one that holds its default differs from an absent one.

`Env.init` takes the value of each `cel.constant` option and frees it, also when `Env.init` fails.

`compileOptimized` runs a function or operator during the compile only when it is pure: it gives the same result for the same arguments and has no effects. The libraries of cel.zig say so. A host's function is not pure unless a library with `.pure = true` adds it.

An `Env` installs a library name once, and counts what its parents hold. A library that is installed again is left as it is, and another library under an installed name, such as `cel.listsWith` beside `cel.lists` or two different caps, is `error.LibraryExists`. After `addLibrary` fails, the `Env` can hold a part of the library, so free it, as `Env.init` does for a library option; a provider that the host gave with `cel.customTypes` keeps the types that the library added.

`cel.container("acme.v1")` makes a name be looked up under `acme.v1`, then under `acme`, then as it is written. A name with a leading dot is only the name as it is written. A child made with `env.extend` has the options of its parent and takes more through the methods of `Env`. It also finds what its parent gets later: a variable, a function, a message field, a library. Threads may at once compile and evaluate in a prepared parent and in its children and extend them, but no `Env` of them may get declarations then.

### Names

A compile finds what each name stands for, and the program keeps it. A later declaration, container or abbreviation changes no compiled program.

- One walk over the prefixes looks at each for a variable, a constant, a built-in type (only for the name as it is written) and a message, so the nearest scope wins: a constant `acme.limit` wins over a variable `limit` in the container `acme`.
- A program reads a variable by that full name only. An activation entry that nothing declares is not read, and a declared variable without a value is `error.UndefinedVariable`. An unknown pattern applies to the full name.
- `addConst` under a name that a constant has leaves the value of the programs that were compiled before.
- An unchecked program also asks the activation for each name that comes before the declaration in this order, or for every one when nothing declares the name.
- A field of a struct context goes to each variable that the program reads and that its name can mean under the container or an abbreviation, such as `acme.x` for `.x`. When several fields can mean one variable, the longest name wins. A field whose name is not the full name of such a variable is also given under the name as it is written. A value is a `uint` for a variable that is declared as one.
- A variable that is declared `bool` and holds another value, `null` too, is `error.TypeMismatch` where the program reads it. A nullable bool is declared as a wrapper. Values of other types are not checked against their declaration.

### Calls

The values of the arguments pick the function that a call runs, as in cel-go. A checked compile keeps every static overload that accepts the static types, over all prefixes and parents, and then the dynamic function that does. At run time the first static overload whose declared parameters fit the values runs, and else the dynamic function; no fit is `error.NoMatchingOverload`. So `k(double)` does not run for a `dyn` that holds an int. A list or a map is checked by its first element only, as in cel-go: a function still has to check the tag of each further element before it reads it.

- The type of a call is the one that its candidates agree on, else `dyn`.
- A parameter of a well-known type takes what cel-go declares it as: `Struct` a map, `ListValue` a list, `Value` and `Any` every value, a wrapper its value or `null`. Without strong enums an enum parameter also takes an int.
- A call finds each overload whose parameters accept the types of the [values](#protobuf), and the first declared one that accepts the values runs, so a host declares the specific overload first: with `f(Any)` before `f(int)`, `f(1)` runs `f(Any)`. A wrapper argument fits a parameter of its scalar too: with `f(int)` before `f(wrapper(int))`, a wrapper runs the one for a value and the other for `null`. A matcher of a dynamic function gets the scalar of a wrapper argument.
- An operator of a host is declared on the types of the values, so a parameter that holds a well-known message other than `Timestamp` and `Duration` is `error.InvalidOperator`. An operator of a host runs only where the built-in rule does not accept the operands, except in these cases, where the host's runs first: `==` and `!=`, a `+` of strings or bytes with a wrapper, `<`, `<=`, `>` and `>=` of numbers of two different types, such as `1 < 2.0`, and `in` where the type of the value is not that of the element and neither is `dyn`, such as a `list(dyn)` in a `list(list(int))`.
- An unchecked compile does the same with the types that the tree shows.
- `or` and `orValue` of an optional evaluate their argument only when the optional is empty.
- `cel.bind` and the slots of `cel.block` are evaluated where they are defined, but an unknown or an error counts only where the binding is read.

[Differences from cel-go](#functions-and-calls) says which functions a call can find.

### Abbreviations

```zig
var env = try cel.Env.init(allocator, &.{
    cel.abbreviation("acme.types.User"),
    cel.variable("acme.types.User", cel.IntType),
});
defer env.deinit();

var program = try env.compile("User > 0"); // reads acme.types.User
defer program.deinit();
```

A name whose first segment is an abbreviation is looked up with its qualifier only, without the container. A name that a macro binds comes first. A child sees the abbreviations of its parent, and its own come first. `error.InvalidAbbreviation` rejects a name without a dot, with an empty segment, or whose last segment is the first segment of the container, and `error.AbbreviationExists` a second meaning for one abbreviation.

A name with a leading dot is not expanded, which differs from cel-go: here the dot means the root, and the text that the unparser and partial evaluation write depends on that.

### Validators

```zig
const validate = cel.checker.validate;
var env = try cel.Env.init(allocator, &.{
    cel.validators(&.{ validate.homogeneousLiterals, validate.nodeLimit(500) }),
});
defer env.deinit();

var outcome = try cel.compileWithIssues(allocator, &env, "[1, 'a']");
defer outcome.deinit();
try std.testing.expect(outcome.program == null);
try std.testing.expectEqualStrings(
    "expected type 'int' but found 'string'",
    outcome.issues.issues.items[0].message,
);
```

A checked compile runs the validators of the parent environments and then its own, after the check and before any optimization. An issue of severity `err` makes the compile fail with `error.ValidationFailed`, and `compileWithDiagnostic` reports its line and column. `compileWithIssues` returns warnings too. A validator's error other than OutOfMemory is an issue with the name of the error. An unchecked compile runs none.

| Validator | Reports |
|-----------|---------|
| `homogeneousLiterals` | a list, or map keys or values, of more than one static type, also `dyn` beside `int`, a wrapper counting as its scalar; not in the arguments of `format` |
| `nodeLimit(n)`, `nodeLimitValidator` | more than `n` or 10,000 nodes |
| `comprehensionDepth(n)`, `comprehensionDepthValidator` | macros nested more than `n` or 4 deep |
| `regexValidator`, `timeLiteralValidator` | a pattern, duration or timestamp literal that does not parse |

### Parse limits

```zig
var env = try cel.Env.init(allocator, &.{
    cel.parseLimits(.{ .source_bytes = 4096, .nodes = 1000 }),
});
defer env.deinit();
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
defer env.deinit();
```

Without them `.?`, `[?`, `{?` and `?` before a list item, map entry or message field are syntax errors, and no function whose parameters or result hold an optional type is found, in the standard library or any other. `optMap` and `optFlatMap` are then unknown functions. `compileParsed` refuses a tree that holds this syntax with the same `error.UnexpectedToken`.

### Macros

A macro replaces a call with another expression while the source is parsed. It returns a `cel.Template`, or null to leave the call as it is.

```zig top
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
```

```zig
var env = try cel.Env.init(allocator, &.{
    cel.macro(.{ .name = "allPositive", .receiver = true, .args = 0, .expand = allPositive }),
});
defer env.deinit();

var program = try env.compile("[1, 2].allPositive()");
defer program.deinit();
```

- `.arg = i` and `.target` take the parsed expression, and copy it on each further use. A call in a template is not expanded again: write a loop or a binding as the receiver call of `all`, `map`, `cel.bind` and the like.
- `.fresh = k` is a name that no name of the source can meet.
- `.args = null` takes any count. The nearest environment's macro wins, and within one environment an exact count before any count. `error.MacroExists` rejects a second one for the same name, style and count, and the name of a macro of the language. Calls on `cel` are never given to a host macro.
- Text that cel.zig wrote, a residual or an unparsed program, holds the expansion. `cel.compileExpanded`, or `cel.compileExpandedUnchecked` for the text of an unchecked program, reads it without the host macros, which could expand one of its calls once more, so `cel.compile` reads such text only for an `Env` without host macros. The expansion can nest deeper than its source and then needs a higher `nesting_depth`.
- A template with a double that is not finite, with a string that is not UTF-8, or with a name that holds a backtick is `error.InvalidMacro`: CEL cannot write it.

### Type parameters in type values

A function can take or return a type value and bind a type parameter to what it denotes:

<!--zig top
fn castImplementation(a: std.mem.Allocator, args: []const cel.Value) cel.env.EvalError!cel.Value {
    return args[0].clone(a);
}
-->
<!--zig
var env = try cel.Env.init(allocator, &.{cel.variable("x", cel.DynType)});
defer env.deinit();
-->
```zig
// cast(dyn, type(T)) -> T
const t = try env.types.typeParamOf("T");
_ = try env.addFunctionSignature("cast", false, &.{
    .{ .value = env.types.builtins.dyn_type },
    .{ .type_value = .{ .type = t } },
}, .{ .value = t }, castImplementation);
```
<!--zig
var program = try env.compile("cast(x, int) + 1");
defer program.deinit();
-->

`cast(x, int)` then has the type `int`, and `cast(x, type([1]))` the type `list(int)`. A `depth` of 2 is `type(type(T))`. A type value of a greater depth than the parameter leaves `T` the type `type`.

A checked compile knows what a type name, a message name, the standard `type` function and a `type(T)` result denote. It does not know what a macro variable, a variable or constant of type `type`, the name of a strong enum, a field, a list element, a conditional or a `type` function of the host denotes: `T` is then `dyn`. `Program.resultDenotes()` gives what the whole expression denotes, as types of `env.types`.

The optimizer and the residual writer leave an argument of a `type(T)` parameter as it is written, with each type value inside its `type` calls, and still rewrite the rest. An unchecked compile finds such a function as any other, and binds nothing.

### Evaluation

<!--zig
var env = try cel.Env.init(allocator, &.{cel.variable("x", cel.IntType)});
defer env.deinit();
var program = try env.compile("x + 1");
defer program.deinit();
-->
```zig
// Comptime struct context
var from_struct = try program.evaluate(allocator, .{ .x = @as(i64, 10) }, .{});
defer from_struct.deinit(allocator);

// Runtime activation
var activation = cel.Activation.init(allocator);
defer activation.deinit();
try activation.put("x", .{ .int = 10 });
var result = try program.evaluate(allocator, &activation, .{});
defer result.deinit(allocator);

// With cost budget / deadline, see "Limits"
var bounded = try program.evaluate(allocator, &activation, .{
    .budget = 1000,
    .deadline_ns = 5_000_000_000,
});
defer bounded.deinit(allocator);

// The units that an evaluation spent, and a flag that another thread sets
var cost: u64 = 0;
var cancel: std.atomic.Value(bool) = .init(false);
var measured = try program.evaluate(allocator, &activation, .{ .cost = &cost, .cancel = &cancel });
defer measured.deinit(allocator);
```

### Scratch Evaluation

Reuse internal buffers across evaluations in hot paths:

<!--zig
var env = try cel.Env.init(allocator, &.{cel.variable("x", cel.IntType)});
defer env.deinit();
var program = try env.compile("x + 1");
defer program.deinit();
var activation = cel.Activation.init(allocator);
defer activation.deinit();
try activation.put("x", .{ .int = 10 });
-->
```zig
var scratch = cel.EvalScratch.init(allocator);
defer scratch.deinit();

var result = try cel.evaluateWithScratch(&scratch, &program, &activation);
defer result.deinit(allocator);

// Zero-copy variant (result valid until next eval call)
const borrowed = try cel.evaluateBorrowedWithScratch(&scratch, &program, &activation);
try std.testing.expectEqual(11, borrowed.int);

// Each entry point has a variant that takes EvalOptions
var limited = try cel.evaluateWithScratchOptions(&scratch, &program, &activation, .{ .budget = 1000 });
defer limited.deinit(allocator);
```

### Custom Type Provider

For types discovered at runtime (OpenAPI schemas, protobuf descriptors, CRDs):

```zig
var tp = try cel.TypeProvider.init(allocator);
defer tp.deinit();
_ = try tp.defineMessage("Point", &.{
    .{ .name = "x", .type = cel.IntType },
    .{ .name = "y", .type = cel.IntType },
});

var env = try cel.Env.init(allocator, &.{
    cel.customTypes(&tp),
    cel.variable("origin", cel.ObjectType("Point")),
});
defer env.deinit();
```

### Partial Evaluation

<!--zig
var env = try cel.Env.init(allocator, &.{cel.variable("x", cel.IntType)});
defer env.deinit();
var program = try env.compile("x > 0 && x < 100");
defer program.deinit();
-->
```zig
var activation = cel.Activation.init(allocator);
defer activation.deinit();
try activation.addUnknownVariable("x");

var partial = try cel.eval.residual.partialEvaluate(allocator, &program, &activation);
defer partial.deinit();

// The simplified CEL string
try std.testing.expectEqualStrings("x > 0 && x < 100", partial.residual);
```

`cel.compileExpanded` reads the residual of a checked program, and `cel.compileExpandedUnchecked` that of an unchecked one, which a checked compile could give another function. Both read it in the `Env` of its program, under its [parse limits](#parse-limits): a residual that holds known values can be longer than its source, so it can be `ExpressionTooLarge` where `source_bytes` or `nodes` is set. A residual can name a known variable, such as one that holds an empty list, so evaluate it with the known variables too.

A value stands in a residual only as text that means it there. The writer adds names from the root (`.int`, `.timestamp(...)`, `.dyn(...)`), and only when the root of the `Env` gives that name the type, message, enum or standard function; `dyn(...)` keeps the static type of a part. The text of a value is no taller than `nesting_depth` and `stack_bytes` allow. Else the expression that gave the value stays.

A rewrite could take away the part that gives an empty literal its type: `[]` beside `[1]` in a conditional, or a binding such as `cel.bind(x, [], ...)` that a later `x + [1]` types. No rewrite puts such a branch in place of its conditional. A program with such a binding is not rewritten: its residual is its unparsed text, and `compileOptimized` folds nothing in it.

`evaluateTracked` holds no value for a node in a comprehension body.

### Expression Unparsing

<!--zig
var env = try cel.Env.init(allocator, &.{});
defer env.deinit();
var program = try env.compile("1 + 2");
defer program.deinit();
-->
```zig
const source = try cel.unparseProgram(allocator, &program);
defer allocator.free(source);
```

A host can change a parsed tree before `cel.compileParsed` or `cel.compileParsedUnchecked` takes it. The types of a tree leave no place for a name or a literal that has no text:

- A name is a `NameId`. `tree.strings.internName` gives one, or null for a text that holds a backtick. An identifier and a function have one name, and `a.b` is a select. Only the name of a message has segments, which `tree.appendMessageName` takes.
- A string literal is a `TextId`. `tree.strings.internText` gives one, or null for bytes that are not UTF-8.
- A double literal is a `cel.parse.ast.Double`. `Double.of` gives one, or null for NaN. An infinity is written `1e999`, which cel-go does not read.

A declared message can have a field whose name holds a backtick. No select and no message literal can name it, and `proto.hasExt` and `proto.getExt` read it.

### Accessing Internals

All internal modules are accessible through namespaced imports. Their declarations change with the implementation:

```zig top
const cel = @import("cel");

const ast = cel.parse.ast;       // AST types and walker
const lexer = cel.parse.lexer;   // tokenizer
const partial = cel.eval.partial; // partial evaluation primitives
const protobuf = cel.library.protobuf;
const TypeRef = cel.types.TypeRef;
```

### Errors and options that a host's `switch` names

A `switch` without `else` names every tag, so it has to name these too:

- `cel.env.EvalError`: `Cancelled`
- `cel.checker.Error`: `ValidationFailed` and `ExpressionTooLarge`
- `cel.EnvOption`: `abbreviation`, `validators`, `parse_limits`, `optional_types` and `macro`

Code that used these internal declarations has to expect that they are gone: `cel.eval.scratch.LocalBinding`; `compiler.program.bindingMatchesIdent`; the `block_index` tag of `compiler.program.BindingRef`; `joinNameRef`, `isLocalBinding` and `buildScopedName` of `checker/resolve.zig`; `appendName`, `appendValueOperand`, `appendValueLiteral` and `absolute_names` of `parse.unparse.Writer`; `Env.qualifiesNames`; `lookupTypeMapping` and `setTypeMapping` of `checker/typing.zig`; `findFirst`, `findAll` and `Match` of `library/cel_regex.zig`; `tagName` of `parse/token.zig`; `NameRef` and `Ast.appendName` of `parse/ast.zig`. `EvalState.initBorrowed` takes no `eval_counts`.

## Limits

### Budget, deadline, cost and cancel

`EvalOptions.budget` is a number of units, and `deadline_ns` a time from the start of the evaluation. `compileOptimized` folds constants under a budget of its own, and leaves what does not fit in it as it is. It prepares the literal patterns of `matches` within 32 MiB of allocation for one program; the other calls compile their pattern at each evaluation, under the limits of the evaluation.

`EvalOptions.cost` receives the units that the evaluation spent, rounded down, also when it ends in an error. It needs no budget. A budget gives a part of a unit for free, so the cost of an evaluation that succeeds is never above its budget, and is enough as its budget.

One evaluation costs the same with every allocator. A function that builds an arena on its allocator builds it on `cel.eval.limits.arenaChild(allocator)`: else what the arena asks for depends on the addresses that it gets. The cost depends on the build mode. `evaluateTracked` and `partialEvaluate` keep a state, and also charge each value that they capture.

When another thread stores true in the flag of `EvalOptions.cancel`, the evaluation ends with `error.Cancelled`. It reads the flag at least once for each 64 units that it spends, so one linear function over its arguments can pass the flag.

| Work | Units |
|------|------:|
| One evaluated node | 1 |
| 1 KiB allocated or compared. A value that grows is allocated anew at its new size | 1 |
| 16 element comparisons or regular expression search steps | 1 |
| A call that names a time zone | 100 |

So a budget of 1000 also allows about 1 MiB of allocation.

`cel.estimateCost` reads the program only: the size of the data is not in the estimate. `min` is a count of nodes that no evaluation which returns a value can stay under, one that is no error and no unknown, and whose `before_eval` hooks give no value. It takes each range as empty and each branch that can be skipped as skipped. `max` is a weight for a gate: a call, list, map or message counts more than one node, and a macro counts 1000 elements.

Out of memory, budget, deadline and cancel errors are returned even where `||`, `&&` or a macro would absorb an error.

Every registered function, of a host too, gets an allocator that charges the limits and is valid only during the call. A function that keeps an allocator in state of its own must use one that it was given at setup. Work that grows faster than the size of the arguments is charged with `cel.eval.limits.charge(allocator, steps)`, on the allocator that the function got: an allocator that wraps it hides the meter.

A deadline can be passed by one linear function over its arguments. With only a deadline, memory is bounded by time alone: pass a limited allocator for a hard cap.

A comparison of two host values, and a value that `evaluateTracked` keeps, are charged by the `size` of the `HostValueVTable`: the bytes that a value holds and that `eql` can read. The host types of cel.zig give it. A host type without it is charged as its handle, and so is a value that a `before_eval` hook returns.

A `wasm32-freestanding` build has no clock and no deadline. The budget, the cost and the cancel flag work there.

### Sizes

| What | Limit | Above it |
|------|-------|----------|
| Nesting of an expression | 250 levels ([`nesting_depth`](#parse-limits)) | `ExpressionNestingExceeded` |
| Height of an expression tree | 6 MiB of Debug stack ([`stack_bytes`](#parse-limits)): about 680 terms of an arithmetic or comparison chain, or 250 chained macros. `&&` and `||` chains have no such limit. A value of up to 256 levels recurses below the deepest node, so a thread of a Debug build needs `stack_bytes` plus 1 MiB, which is 7 MiB with the default. In ReleaseSafe 6 MiB are enough with the default. A host with smaller threads lowers `stack_bytes` | `ExpressionNestingExceeded` |
| Source bytes and nodes of an expression | none ([parse limits](#parse-limits)) | `ExpressionTooLarge` |
| Nodes that host macros make | 100,000 | `ExpressionTooLarge` |
| A type that the checker derives | 256 levels or 1024 types | it is `dyn` |
| Nesting of a value that an evaluation reads | 256 lists, maps, messages and optionals | `Overflow` |
| The `json` functions | 250 levels | an error, and none from `json.parse` |
| Protobuf decoding | 100 levels | error |
| Precision in `format` | 100 | error |
| Regular expression, small engine | groups nest to 250, a repeat count to 1000, 10,000 instructions | `TypeMismatch` |
| Regular expression, `cel.re2` | a syntax tree 250 high, repeat counts whose product is 1000, 10,000 instructions, 200,000 class ranges | `TypeMismatch` |

### Regular expressions

`matches(s, p)` and `s.matches(p)` find a match anywhere in the text. The standard library runs them on a small engine with a part of RE2 syntax. The `cel.re2` library runs them on [zoptia0regex](https://github.com/zoptia/zoptia0regex), a port of Go's `regexp` package, in the `Env` that installs it. `cel.regex` includes `cel.re2`, because its functions need captures.

<!--zig
var env = try cel.Env.init(allocator, &.{});
defer env.deinit();
-->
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
| Small engine | 434,368 B | 361,324 B |
| With `cel.re2` | 632,096 B | 550,080 B |
| With `cel.re2`, without Unicode tables | 514,320 B | 439,314 B |

To leave out the tables, declare this in the root file of the program:

```zig top
pub const cel_options: cel.Options = .{ .regex_unicode = false };
```

`(?i)` then folds the ASCII letters, with `k` and `s` also U+212A and U+017F. A pattern with another non-ASCII letter under `(?i)`, a class that reaches one, or `\p` and `\P` is invalid, so that a deny rule does not silently fail to match.

#### Foreign code

`src/library/re2/` is zoptia0regex, under the Apache license 2.0, with its `LICENSE` and `NOTICE`. It derives from Go's `regexp`, under a BSD license, and holds Unicode data. [CHANGES.md](src/library/re2/CHANGES.md) lists each change.

### Addresses

`ip`, `cidr` and the functions that take their text read an address as cel-go does, by the rules of Go's `netip`, and `string` writes it in the form of `netip`. They reject zones, and IPv4-mapped addresses in each spelling.

### `lists.range`

`cel.lists` puts no cap on `lists.range`: the budget of an evaluation bounds the call. The specification expects an error below 1,000,001 and calls the limit overridable, so the conformance run installs `cel.listsWith(.{ .max_range = 1_000_000 })`.

## Differences from cel-go

These are the differences that are left. cel.zig follows cel-spec where the two disagree.

### Compile

`2 == li`, `true != [0.1][0]` and `(b ? 1 : 'a')` are accepted. `{1.5: 2}`, which cel-spec forbids, `--s1` for a string, `null['a']`, and `optional.of(2)` below a macro variable `optional` are rejected. `optional.of(1).orValue(dyn('s'))` has the type `int`, and `dyn` in cel-go. With `iv` a wrapper of an int, `[1, iv]` and `b ? 1 : iv` have the type of the wrapper, where cel-go has `int`. `--(-9223372036854775808)` is an overflow, where cel-go drops the two signs.

```zig
var env = try cel.Env.init(allocator, &.{
    cel.variable("li", comptime cel.ListType(cel.IntType)),
    cel.variable("b", cel.BoolType),
    cel.variable("s1", cel.StringType),
});
defer env.deinit();
for ([_][]const u8{ "2 == li", "true != [0.1][0]", "b ? 1 : 'a'" }) |source| {
    var program = try env.compile(source);
    program.deinit();
}
try std.testing.expectError(error.InvalidMapKeyType, env.compile("{1.5: 2}"));
try std.testing.expectError(error.InvalidUnaryOperand, env.compile("--s1"));
try std.testing.expectError(error.InvalidIndexOperand, env.compile("null['a']"));
try std.testing.expectError(error.InvalidCall, env.compile("[1].map(optional, optional.of(2))"));
```

### Functions and calls

- An overload is searched under every prefix of the container, not only under the nearest one that has the name.
- Two dynamic functions of a host cannot be told apart by values, and the first runs.
- An operator that a host declares is found by the exact static types.
- Two overloads whose parameters have one type of values, such as `Int32Value` and `Int64Value`, or `Struct` and `map(string, dyn)`, are accepted, and the first runs. cel-go refuses such a pair at the declaration.
- An argument whose type nothing has fixed, such as `o.value()` of a `dyn` that holds an optional, leaves every overload of the function a candidate. cel-go keeps the first declared one that accepts the argument: with a host's `f(int)` before `f(string)`, a string finds none.
- Without strong enums, an enum parameter accepts every `int`.

```zig top
fn one(_: std.mem.Allocator, _: []const cel.Value) cel.env.EvalError!cel.Value {
    return .{ .int = 1 };
}
fn two(_: std.mem.Allocator, _: []const cel.Value) cel.env.EvalError!cel.Value {
    return .{ .int = 2 };
}
fn anyInt(env: *const cel.Env, _: []const cel.types.TypeRef) ?cel.types.TypeRef {
    return env.types.builtins.int_type;
}
fn intOf(env: *cel.Env, source: []const u8, activation: *const cel.Activation) !i64 {
    var program = try env.compile(source);
    defer program.deinit();
    var result = try program.evaluate(allocator, activation, .{});
    defer result.deinit(allocator);
    return result.int;
}
```

```zig
var env = try cel.Env.init(allocator, &.{
    cel.container("acme"),
    cel.variable("flag", cel.BoolType),
});
defer env.deinit();
const t = env.types.builtins;
var activation = cel.Activation.init(allocator);
defer activation.deinit();

// `acme.f` takes no int, so `f` of the root runs.
_ = try env.addFunction("acme.f", false, &.{t.string_type}, t.int_type, two);
_ = try env.addFunction("f", false, &.{t.int_type}, t.int_type, one);
try std.testing.expectEqual(1, try intOf(&env, "f(1)", &activation));

_ = try env.addDynamicFunction("g", false, anyInt, one);
_ = try env.addDynamicFunction("g", false, anyInt, two);
try std.testing.expectEqual(1, try intOf(&env, "g(true)", &activation));

// `bool + bool` of the host does not run for a `dyn` operand.
_ = try env.addBinaryOperator(.add, t.bool_type, t.bool_type, t.int_type, one);
try activation.put("flag", .{ .bool = true });
try std.testing.expectEqual(1, try intOf(&env, "flag + flag", &activation));
try std.testing.expectError(error.TypeMismatch, intOf(&env, "dyn(flag) + flag", &activation));

try env.addEnumValue("acme.Color", "RED", 1);
_ = try env.addFunction("paint", false, &.{try env.addEnum("acme.Color")}, t.int_type, one);
try std.testing.expectEqual(1, try intOf(&env, "paint(dyn(7))", &activation));
```

### Values

- A repeated key of a map is an error, as cel-spec requires, where cel-go keeps the last value.
- Numbers compare exactly for equality, where cel-go rounds an int to a double first.
- `math.greatest` and `math.least` pass over NaN, where cel-go gives an error. `sort` and `sortBy` of a list with NaN are an error, where cel-go gives a list.
- A duration can be longer than the 292 years of Go.
- A binding that nothing reads still costs its units.
- `has(x.a)` on a value without fields is an error, as cel-spec requires, where cel-go gives `false`, except for a list.
- An invalid escape in a query stays literal text, see [URLs](#urls).

```zig
var env = try cel.Env.init(allocator, &.{
    cel.message("t.M", &.{ cel.field("d", cel.DoubleType), cel.field("nums", comptime cel.ListType(cel.IntType)) }),
    cel.withLibrary(cel.math),
    cel.withLibrary(cel.lists),
});
defer env.deinit();
for ([_][]const u8{
    "9007199254740993 != 9007199254740992.0",
    "math.greatest(1.0, 0.0 / 0.0) == 1.0",
    "duration('2600000h') > duration('1h')",
    "t.M{nums: []} == t.M{}",
    "t.M{d: 0.0} != t.M{}",
}) |source| {
    var program = try env.compile(source);
    defer program.deinit();
    var result = try program.evaluate(allocator, .{}, .{});
    defer result.deinit(allocator);
    try std.testing.expect(result.bool);
}

var repeated = try env.compile("{'a': 1, 'a': 2}");
defer repeated.deinit();
try std.testing.expectError(error.DuplicateMapKey, repeated.evaluate(allocator, .{}, .{}));

var no_fields = try env.compile("has(dyn(1).a)");
defer no_fields.deinit();
try std.testing.expectError(error.NoSuchField, no_fields.evaluate(allocator, .{}, .{}));

var costs: [2]u64 = undefined;
for ([_][]const u8{ "1", "cel.bind(unread, lists.range(1000), 1)" }, &costs) |source, *cost| {
    var program = try env.compile(source);
    defer program.deinit();
    var result = try program.evaluate(allocator, .{}, .{ .cost = cost });
    result.deinit(allocator);
}
try std.testing.expect(costs[1] > costs[0]);
```

### Strings

- `indexOf` and `lastIndexOf` with an offset beyond the end are an error, as cel-spec requires, where cel-go gives -1, or the end for an empty text.
- Some functions refuse text that is not UTF-8, see [Strings and numbers as text](#strings-and-numbers-as-text).

```zig
var env = try cel.Env.init(allocator, &.{cel.withLibrary(cel.strings)});
defer env.deinit();
for ([_][]const u8{ "'abc'.indexOf('a', 10)", "'abc'.lastIndexOf('a', 10)" }) |source| {
    var program = try env.compile(source);
    defer program.deinit();
    try std.testing.expectError(error.InvalidIndex, program.evaluate(allocator, .{}, .{}));
}
```

### Data

- The time zone `Local` is an error, see [Time zones](#time-zones).
- [URLs](#urls) differ in two results.
- A typed `json.parse` gives an empty optional for a quoted number that text follows, see [JSON](#json).
- Seconds and nanos of a protobuf `Timestamp` or `Duration` out of their range are refused, see [Protobuf](#protobuf).

```zig
var env = try cel.Env.init(allocator, &.{cel.withLibrary(cel.json)});
defer env.deinit();
var local = try env.compile("timestamp(0).getHours('Local')");
defer local.deinit();
try std.testing.expectError(error.TypeMismatch, local.evaluate(allocator, .{}, .{}));
var parsed = try env.compile("json.parse('\"1}\"', int).hasValue()");
defer parsed.deinit();
var result = try parsed.evaluate(allocator, .{}, .{});
defer result.deinit(allocator);
try std.testing.expect(!result.bool);
```

### Names

- A name with a leading dot is the name as it is written, also when its first segment is an [abbreviation](#abbreviations).
- `json.encode` writes the field names of a message as they are declared, see [JSON](#json).
- A declared message has no `oneof`, see [Protobuf](#protobuf).

```zig
var env = try cel.Env.init(allocator, &.{
    cel.abbreviation("acme.User"),
    cel.variable("acme.User", cel.IntType),
    cel.variable("User", cel.StringType),
});
defer env.deinit();
var program = try env.compile(".User + 'a'");
program.deinit();
```

### Limits that differ

[Regular expressions](#regular-expressions), [size limits](#sizes), [IPv4-mapped addresses](#addresses) and the [uncapped `lists.range`](#listsrange). Some values drop the [unknown fields](#protobuf) of the wire, where cel-spec compares them.

## Changes that a caller has to expect

Code that used an earlier version of the library has to expect these:

- A program reads a variable by the full name that the compile resolved: with `acme.x` declared and `x` compiled in the container `acme`, an activation that fills only `x` gets `UndefinedVariable`. An unknown pattern applies to the full name.
- A constant or message of a near scope wins over a variable of an outer one.
- A function runs only for values that fit its parameters, so `k(double)` with a `dyn` that holds an int is `NoMatchingOverload`. A call whose candidates disagree has the type `dyn`, which changes `Program.result_type` and what `homogeneousLiterals` reports.
- A declared `bool` that holds another value, `null` too, is `TypeMismatch`.
- An error or unknown of a binding that nothing reads does not count. `orValue` and `or` do not fail for an argument that they do not need.
- `has(x.a)` on a value without fields is `NoSuchField`, and `has` of a proto3 `double` field that holds -0.0 is `true`.
- `optional.ofNonZeroValue` keeps `timestamp(0)` and `optional.of(false)`.
- `==`, `!=`, `in`, `distinct`, the set functions and `optional.ofNonZeroValue` see the [unknown fields](#protobuf) of a message from the wire. A host that declares only a part of its schema meets this. `DynamicMessage.fields` of such a message has an entry with the empty name.
- A declaration of a field with an empty name is the error `EmptyFieldName`.
- A field, variable, constant, parameter or result that is declared with a well-known message has in a compile the type of its [values](#protobuf), which changes `Program.result_type`, `Program.resultDenotes()`, the types of nodes and what a matcher of a dynamic function gets.
- A static call finds an overload with a parameter `Any`, `Value`, `Struct`, `ListValue` or a wrapper, and the first declared one that accepts the arguments runs: with `f(Any)` before `f(int)`, `f(1)` runs `f(Any)`, and with `f(Any)` before `f(t.M)`, so does `f(t.M{})`. A wrapper argument also finds an overload of its scalar.
- An operator of a host on a well-known message other than `Timestamp` and `Duration` is `InvalidOperator`.
- `null` for a field or a parameter of `Struct` or `ListValue` is a compile error, and so is a select on a value of a wrapper message or on a `ListValue`. `proto.hasExt` and `proto.getExt` refuse a `Struct`, a `ListValue` or a wrapper.
- The parser groups an `&&` or `||` chain so that its tree is as low as the operands allow. Unparsed text writes the chain without parentheses, and a number before a call, select or index in them: `(5).f()`. The parentheses of a number count no nesting.
- A minus and a number are one literal, as in cel-go: `-5.f()` is `(-5).f()`, where it was `-(5.f())`, and `-5` is one `literal_int` node.
- `proto.hasExt` is false for a declared field without presence that holds its default, and `proto.getExt` of a declared field that is not set gives its default.
- Messages are equal by proto3: a field without presence that holds its default equals an absent one, so `t.User{nums: []} == t.User{}`. Its default differs from each other value of the field, so `t.M{d: -0.0} != t.M{d: 0.0}`.
- `string(1e6)` is `'1e+06'`, and the infinities are `'+Inf'` and `'-Inf'`.
- The time zone `Z` and a precision above 100 are errors.
- `isURL`, `url`, `format.uri`, `isIP`, `ip`, `cidr`, `isSemver` and `semver` refuse texts that Go refuses. Wire data that protobuf refuses is refused, and a field that occurs twice is read as protobuf reads it.
- `lastIndexOf` gives -1 when the text does not fit any more at the offset. `indexOf` and `lastIndexOf` search for a text that is not UTF-8 with U+FFFD for each bad byte, not by its bytes. `replace` of `''` inserts the text, and `''.split('', 1)` is `[]`. `strings.quote` writes control characters as cel-go does. `math.sign` of NaN is NaN, `uint(-0.3)` is an error, `%d` takes a double, and `json.parse` gives U+FFFD for invalid UTF-8.
- `getScheme` is lower case, `isGlobalUnicast` is true for `240.0.0.0/4`, and `string(ip)` writes `64:ff9b::/96` without dots.
- The reported cost is rounded down, and a growth of memory costs more, so a budget that is just enough can be too small.
- `compileOptimized` does not run a host function with constant arguments unless its library is pure.
- A second library under an installed name with another installer is `LibraryExists`. `Env.init` owns the constants that it gets, also when it fails.
- A template literal that has no text is `InvalidMacro`, and so is a template name that holds a backtick.
- A name in a tree is a `StringTable.NameId`: `strings.internName` makes it and `strings.getName` reads it. A string literal is a `StringTable.TextId`, with `strings.internText` and `strings.getText`. A double literal is an `ast.Double`, with `of` and `value`. A token holds its id as `name`, `text` or `bytes`.
- An identifier and a call hold an `ast.Name`, and a message literal an `ast.MessageName`.
- `compileParsed` and `compileParsedUnchecked` refuse the syntax of optional types in an `Env` without them.
- A reserved word in backticks is an identifier or the name of a function, as in `` `if` + 1 ``. cel-go takes no name in backticks there.
- The names that a residual adds have a leading dot.
- `Program.call_resolution` has the tags `optional_or` and `several`, and `enum_ctor` holds a name.

## JSON

`cel.json` has two writers. `json.marshal` writes each number as a number and takes string keys only, and rejects NaN and the infinities. `json.encode` writes what cel-go writes: an integer beyond 2^53-1, NaN and an infinity are strings, int, uint and bool map keys are written as text, `<`, `>` and `&` are escaped, and durations and timestamps have 0, 3, 6 or 9 digits of a second. A message has its field names, where cel-go writes the names of the protobuf JSON mapping.

`json.parse` and `json.parseStrict` take a string or bytes and return an optional, which holds nothing for text that is no JSON. A number is an `int` when it is written as one and fits, else a `double`, where `json.unmarshal` also gives a `uint`. `parseStrict` rejects repeated keys, unpaired surrogates and invalid UTF-8, which `parse` reads as the last value and as U+FFFD. Bytes that are no UTF-8 give an empty optional from both.

A second argument names the type to convert to, and the result is then `optional(T)`:

```
json.parse('"18446744073709551615"', uint)
json.parse(payload, type(timestamp(0)))
```

The types are `bool`, `int`, `uint`, `double`, `string`, `bytes`, `null_type`, `list`, `map`, timestamp and duration, by the rules of cel-go. A value that does not convert gives an empty optional, also a string with text after the number, such as `"1}"`, which cel-go reads as 1. A message, an enum, a wrapper, `optional_type` or a host type is an error: a function has no access to the fields of a message.

## Strings and numbers as text

The strings functions and the conversions follow cel-go. `string` of a double writes it as `%g` of Go, with an exponent below 1e-4 and from 1e6 on, and as `NaN`, `+Inf` or `-Inf`, so `double()` reads it back. `format` writes its own text, `Infinity` for one.

The strings of an activation are not checked for UTF-8. `strings.quote`, the replacement of `regex.replace` and `json.parse` write U+FFFD for a byte that is no UTF-8, as cel-go does. Of the other functions, `size`, `charAt`, `indexOf`, `lastIndexOf` and `substring` reject such a text, and `indexOf` and `lastIndexOf` search for a text that is not UTF-8 with U+FFFD for each of its bad bytes, as cel-go does, and `lowerAscii`, `upperAscii` and `reverse` keep its bytes, where cel-go reads each as U+FFFD.

## Time zones

A timestamp accessor takes `UTC`, an offset such as `-05:30` or `1:00`, or the name of an IANA time zone, which is read from `/usr/share/zoneinfo` or `/var/db/timezone/zoneinfo` on each call. A zone is read as Go reads it: its transitions, and after the last one the rule of its footer. `Local`, which cel-go reads as the zone of the host, is an error.

## URLs

`url` and `isURL` read a text as Kubernetes does. `url.ParseRequestURI` of Go says whether it is a URL: an absolute URL, a path that starts with `/`, or `*`. `url.Parse` of Go then reads the parts for `url`, so what follows a `#` is no part of the path or the query, and `//` without a scheme starts a host. `url` is an error for the few texts that only the first of the two accepts, such as `/p#%zz`. `format.uri` accepts the texts of `isURL`, and the scheme is given in lower case.

Two results differ from Go. `getEscapedPath` keeps each `%XX` of the text, so that `%2F` does not become a separator, where Go spells the whole path again when it holds a byte that a path cannot hold. `getQuery` keeps an invalid escape as text, where Go drops the pair. It drops a pair with `;`, as Go does, and has no limit on the number of pairs.

## Semantic versions

`semver` and `isSemver` read a version as cel-go does, with and without normalization, and `string` writes it as cel-go does, with its prerelease and build metadata. Each number of a version, and of its prerelease, fits 64 unsigned bits. `major`, `minor` and `patch` are an error above the range of an `int`.

## Protobuf

Descriptor-driven protobuf support:

- Message types and field selection with proto2/proto3 presence semantics
- Well-known types: `Any`, `Struct`, `Value`, `ListValue`, `Timestamp`, `Duration`. A declaration of a field, variable, constant, parameter or result keeps the message that the host names, which says how a field is encoded, and a compile has the type of its values: `dyn` for `Any` and `Value`, `null_type` for `NullValue`, `map(string, dyn)` for `Struct`, `list(dyn)` for `ListValue` and `wrapper` of the scalar for a wrapper, also inside a list, map or optional. `Timestamp` and `Duration` stay. A wrapper is read as its scalar wherever one is wanted. Where a list, map or conditional holds both a wrapper and its scalar, the type that they share is the wrapper, which holds `null` too
- Wrapper types: `BoolValue`, `Int32Value`, `Int64Value`, `UInt32Value`, `UInt64Value`, `FloatValue`, `DoubleValue`, `StringValue`, `BytesValue`
- Proto2 extensions via `proto.hasExt` and `proto.getExt`

A message on the wire, from an `Any`, is read as protobuf reads it. The last value of a scalar field wins, a message field that occurs again is merged, and a map entry replaces the one of its key. A field with another wire type than its declaration is an unknown field. Repeated numbers are read packed or not. An enum keeps 32 bits, and a string must be UTF-8. An `Any` of a type that the `Env` does not have stays as its `type_url` and `value`, and one of a known type whose payload does not decode is an error. The seconds and nanos of a `Timestamp` or `Duration` must be in their range, as protobuf requires, where cel-go carries the nanos over.

A message keeps the fields of the wire that its declaration does not read, and `==` compares them as bytes: each tag in its shortest form, each payload as it stands, the fields in the order of their numbers and those of one number as they came. They are one entry of `DynamicMessage.fields`, with the empty name `cel.value.unknown_fields_name`, which `has` and a select cannot name and JSON leaves out. No literal holds them, so a residual keeps the expression of such a message. A `Struct`, `Value`, `ListValue`, wrapper, `Timestamp` or `Duration` becomes a value of CEL, which has no place for them, and an `Any` and a map entry drop their own.

A declared message has no `oneof`, so two members of one can both be present.

Messages are equal as in proto3: a field without presence that holds its default equals an absent one, and differs from one that holds any other value, -0.0 too. A host that builds a message value by hand sets `MessageField.implicit` on such a field for this; without it, the field equals only one that holds the same value. `has` of a proto3 `double` field that holds -0.0 is true.

`proto.hasExt` and `proto.getExt` of a field that the message's declaration has are `has` and a select of it, so an unset one gives its default. Of any other name they read what the message holds, such as an extension that a host set and nothing declares, and `proto.getExt` of one that it does not hold is `NoSuchField`.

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

`zig build test` and `zig build test-readme` compile and run each Zig example of this page.

```sh
zig build              # build library and perf binary
zig test src/cel.zig -lc  # run unit tests
zig build test         # run all tests including fuzz and perf regression
zig build test-conformance  # run upstream CEL conformance suite (requires git, Go and protoc)
zig build test-conformance -Dsuite=parse  # one suite
zig build perf         # run benchmarks
zig build regex-sizes  # build a program with each regex engine
make fuzz TARGET=eval  # fuzz one target: lexer, parser or eval
make coverage          # line coverage of the tests (requires kcov); run zig build conformance-data first to count the conformance cases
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
  regex_program.zig    # the builds of the regex engines
  differential.zig     # cel-go differential tests
  fuzz.zig             # lexer/parser/evaluator fuzz harness
  perf.zig             # benchmarks with allocation tracking
  perf_regression.zig  # performance regression tests
```

## License

See [LICENSE](./LICENSE).

