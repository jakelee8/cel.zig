# Changes to zoptia0regex

These sources are `src/*.zig` of <https://github.com/zoptia/zoptia0regex> at commit `5c9c780`, without `demo.zig`, with its `LICENSE` and `NOTICE`. Each changed file says so at its top.

## The search takes a `Scratch`

A search charges the meter of the allocator of its `Scratch`, so a budget, a deadline or a cancel flag of an evaluation stops it.

- The forms that wrap a caller's allocator are gone: `match`, `matchString`, `find`, `findIndex`, `findSubmatch`, `findSubmatchIndex`, `findAll`, `findAllIndex`, `findAllSubmatch`, `findAllSubmatchIndex`, `matches`, `split`, `splitIterator` and the package-level `match`. `replaceAll` and its variants and `expand`, which only they used, are gone too, and so is `unicode.isLetterOrDigit`, which read the names of a template.
- The export `syntax.compileProg`, which nothing used, is gone.
- `matchesScratchN` is public.
- Each step of the Pike VM, the one-pass engine and the bitstate backtracker charges one regex step. Each copy or clear of capture slots and of visit marks charges its bytes. A plain literal pattern is found by a substring search, which charges nothing and is linear in the text.
- A search can return `CostBudgetExceeded`, `DeadlineExceeded` and `Cancelled`.
- The arenas of `regexp.zig` and `onepass.zig` sit on `limits.arenaChild`, so what a compile charges does not depend on the addresses that it gets.

## Limits of a pattern

- A pattern whose syntax tree is higher than 250 is `NestingDepth`, where Go's limit is 1000. A capture group, a repeat, a concatenation and an alternation are one level each, and a group that does not capture is none. The passes over the tree recurse once per level, so the limit bounds their stack. The small engine has the same limit for groups.
- A pattern whose program would need more than 10,000 instructions is `TooLarge`. The instructions are counted on the parsed pattern, before the repeats are written out (`compile.zig`, `size`).
- A pattern whose classes append more than 200,000 ranges is `TooLarge`, and the parser stops there. A range counts when the parser appends it, the ranges of case folds included.
- The one-pass analysis gives up when its dispatch tables pass 200,000 ranges, and another engine runs the pattern with the same result.
- The parser looks for `:]` only where the pattern has one after the `[:`, so a pattern of many `[:` compiles in linear time.

## Stack

Two passes recurse in proportion to something that the height does not bound, and hold their open nodes on the heap:

- `compile.zig`: a counted repeat makes a tree as deep as its count.
- `onepass.zig`: a chain of instructions that consume nothing can be as long as the program.

## Case folding

The folding of a class walks the entries of the fold table inside each range, and not each code point. The class is the same.

## Unicode tables can be left out

With `cel_options.regex_unicode = false` in the root file (`../../options.zig`), the program holds no Unicode table. Flag `i` then folds the ASCII letters, with `k` and `s` also U+212A and U+017F. A pattern with another character under flag `i` that may have a fold, or with `\p` or `\P`, is an error.

## Tests

- `testing.zig` is new: searches with their own `Scratch` for the tests.
- The tests of replacement and splitting are gone.
- Upstream tests that the corpus against Go (`../regex_corpus.zig`) or another test covers are gone, and others are merged.
- The tests with programs above 10,000 instructions use smaller programs, and one of them expects `TooLarge`.
- The tests of the height boundary use 250 in place of 1000.
- In place of patterns of millions of characters, a test reads the parser's node count for a long literal, and the test of long alternations bounds the memory of the parse arena.
