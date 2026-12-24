// Command parser_corpus writes the tables of texts with Go's results that the
// parsers of data are tested with: src/library/go_NAME.zig for each NAME.
//
// The reference is cel-go 6b38501, and for the functions of Kubernetes that
// cel-go does not have, net/url of this Go. Fetch cel-go once, at the root of
// the repository:
//
//	sh tools/conformance/fetch.sh .cache/cel-go https://github.com/google/cel-go \
//		6b38501e4ad6e608a18ddaef3f261ae55ce7905b .cache/cel-go.stamp
//
// Then, in this directory: go run . NAME > ../../src/library/go_NAME.zig
package main

import (
	"fmt"
	"math"
	"math/rand"
	"os"
	"sort"
	"strconv"
	"strings"
	"unicode/utf8"

	"cel.dev/cel-go/cel"
	"cel.dev/cel-go/common/types"
	"cel.dev/cel-go/common/types/ref"
	"cel.dev/cel-go/common/types/traits"
	"cel.dev/cel-go/ext"
	"cel.dev/cel-go/ext/semver"
)

var r = rand.New(rand.NewSource(20261224))

func pick(s ...string) string { return s[r.Intn(len(s))] }

// mutate changes a few places of s: it inserts, removes and doubles pieces.
func mutate(s string, pieces []string) string {
	for n := 1 + r.Intn(3); n > 0; n-- {
		at := r.Intn(len(s) + 1)
		for at < len(s) && !utf8.RuneStart(s[at]) {
			at++
		}
		switch r.Intn(4) {
		case 0:
			if at < len(s) {
				_, w := utf8.DecodeRuneInString(s[at:])
				s = s[:at] + s[at+w:]
				continue
			}
			fallthrough
		case 1, 2:
			s = s[:at] + pick(pieces...) + s[at:]
		case 3:
			if at < len(s) {
				_, w := utf8.DecodeRuneInString(s[at:])
				s = s[:at] + pick(pieces...) + s[at+w:]
			}
		}
	}
	return s
}

// texts gives each seed and count mutations of the seeds, each text once.
func texts(seeds, pieces []string, count int) []string {
	seen := map[string]bool{}
	var out []string
	add := func(s string) {
		if !seen[s] {
			seen[s] = true
			out = append(out, s)
		}
	}
	for _, s := range seeds {
		add(s)
	}
	for limit := len(out) + count; len(out) < limit; {
		add(mutate(pick(seeds...), pieces))
	}
	return out
}

// quote writes s, which is valid UTF-8, as a CEL string literal.
func quote(s string) string {
	var b strings.Builder
	b.WriteByte('\'')
	for _, c := range s {
		switch {
		case c == '\'' || c == '\\':
			b.WriteByte('\\')
			b.WriteRune(c)
		case c >= 0x20 && c < 0x7f:
			b.WriteRune(c)
		case c < 0x80:
			fmt.Fprintf(&b, "\\x%02x", c)
		case c < 0x10000:
			fmt.Fprintf(&b, "\\u%04x", c)
		default:
			fmt.Fprintf(&b, "\\U%08x", c)
		}
	}
	b.WriteByte('\'')
	return b.String()
}

func quoteBytes(s []byte) string {
	var b strings.Builder
	b.WriteString("b'")
	for _, c := range s {
		if c >= 0x20 && c < 0x7f && c != '\'' && c != '\\' {
			b.WriteByte(c)
		} else {
			fmt.Fprintf(&b, "\\x%02x", c)
		}
	}
	b.WriteByte('\'')
	return b.String()
}

// literal writes a value as a CEL expression.
func literal(v ref.Val) string {
	switch v := v.(type) {
	case types.Bool:
		return strconv.FormatBool(bool(v))
	case types.Int:
		if v == math.MinInt64 {
			return "-9223372036854775808"
		}
		return strconv.FormatInt(int64(v), 10)
	case types.Uint:
		return strconv.FormatUint(uint64(v), 10) + "u"
	case types.Double:
		f := float64(v)
		switch {
		case math.IsInf(f, 1):
			return "double('inf')"
		case math.IsInf(f, -1):
			return "double('-inf')"
		}
		s := strconv.FormatFloat(f, 'g', -1, 64)
		if !strings.ContainsAny(s, ".e") {
			s += ".0"
		}
		return s
	case types.String:
		return quote(string(v))
	case types.Bytes:
		return quoteBytes(v)
	case types.Null:
		return "null"
	case traits.Mapper:
		var parts []string
		for it := v.Iterator(); it.HasNext() == types.True; {
			k := it.Next()
			parts = append(parts, literal(k)+": "+literal(v.Get(k)))
		}
		sort.Strings(parts)
		return "{" + strings.Join(parts, ", ") + "}"
	case traits.Lister:
		var parts []string
		for it := v.Iterator(); it.HasNext() == types.True; {
			parts = append(parts, literal(it.Next()))
		}
		return "[" + strings.Join(parts, ", ") + "]"
	}
	panic(fmt.Sprintf("no literal for %T", v))
}

// table collects what must be true and what must be an error.
type table struct {
	env    *cel.Env
	trues  []string
	errors []string
}

func newTable(options ...cel.EnvOption) *table {
	env, err := cel.NewEnv(options...)
	if err != nil {
		panic(err)
	}
	return &table{env: env}
}

func (t *table) eval(expr string) (ref.Val, bool) {
	ast, issues := t.env.Compile(expr)
	if issues.Err() != nil {
		return nil, false
	}
	program, err := t.env.Program(ast)
	if err != nil {
		panic(err)
	}
	out, _, err := program.Eval(cel.NoVars())
	return out, err == nil
}

// add records what Go gives for expr.
func (t *table) add(expr string) {
	out, ok := t.eval(expr)
	switch {
	case !ok:
		t.errors = append(t.errors, expr)
	case out == types.True:
		t.trues = append(t.trues, expr)
	case out == types.False:
		t.trues = append(t.trues, "!("+expr+")")
	case out.Type() == types.DoubleType && math.IsNaN(float64(out.(types.Double))):
		t.trues = append(t.trues, "math.isNaN("+expr+")")
	default:
		t.trues = append(t.trues, expr+" == "+literal(out))
	}
}

func list(name string, exprs []string) {
	fmt.Printf("\npub const %s = [_][]const u8{\n", name)
	for _, e := range exprs {
		fmt.Printf("    \"%s\",\n", strings.NewReplacer("\\", "\\\\", "\"", "\\\"").Replace(e))
	}
	fmt.Println("};")
}

func (t *table) write(name, what string) {
	fmt.Printf("//! %s\n//! Generated, do not edit:\n//!\n//!     cd tools/parser_corpus && go run . %s > ../../src/library/go_%s.zig\n", what, name, name)
	list("trues", t.trues)
	list("errors", t.errors)
}

func semverTable() {
	t := newTable(semver.Library(), ext.Math())
	seeds := []string{"1.2.3", "v1.2.3", "0.0.0", "1.2.3-alpha.1", "1.2.3+build.5", "1.2.3-rc.1+b", "10.20.30", "01.2.3", "1.02.3", "1.2.03", "1.2", "1", "v01.002", "1.2-rc", "", "v", "1..0", "1.2.", "1_0.2.3", "1.0.0-99999999999999999999a", "1.0.0-99999999999999999999", "1.0.0-18446744073709551615", "18446744073709551615.0.0", "18446744073709551616.0.0", "9223372036854775808.0.0", "1.0.0-01", "1.0.0-0a", "1.0.0-", "1.0.0+", "00.00.00", "00a.0.0", "1.2.3.4", "1.0.0--", "1.0.0-a..b"}
	pieces := []string{"0", "1", "9", ".", "-", "+", "v", "a", "Z", "_", " ", "00", "é", "."}
	all := texts(seeds, pieces, 250)
	for _, s := range all {
		q := quote(s)
		for _, args := range []string{q, q + ", true"} {
			t.add("isSemver(" + args + ")")
			if _, ok := t.eval("semver(" + args + ")"); ok {
				for _, part := range []string{"major", "minor", "patch"} {
					t.add("semver(" + args + ")." + part + "()")
				}
			}
		}
	}
	var valid []string
	for _, s := range []string{"1.0.0", "1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-alpha.beta", "1.0.0-beta", "1.0.0-beta.2", "1.0.0-beta.11", "1.0.0-rc.1", "1.0.0-99999999999999999999a", "1.0.0-1", "1.0.0-2", "1.0.0-a-b", "1.0.0+x", "0.9.9", "2.0.0", "1.1.0", "1.0.1"} {
		valid = append(valid, quote(s))
	}
	for _, a := range valid {
		for _, b := range valid {
			t.add("semver(" + a + ").compareTo(semver(" + b + "))")
		}
		t.add("semver(" + a + ") == semver(" + pick(valid...) + ")")
	}
	t.write("semver", "What cel-go gives for version texts and comparisons.")
}

func networkTable() {
	t := newTable(ext.Network(), ext.Math())
	seeds := []string{"1.2.3.4", "0.0.0.0", "255.255.255.255", "240.0.0.1", "224.0.0.1", "239.1.2.3", "127.0.0.1", "169.254.1.1", "01.2.3.4", "1.2.3", "1.2.3.4.5", "256.1.1.1", "::", "::1", "1::", "1::2", "1::2::3", "1:2:3:4::5:6:7:8", "1:2:3:4:5:6:7:8", "1:2:3:4:5:6:7::", "::2:3:4:5:6:7:8", "1:2:3:4:5:6::8", "1:2:3:4:5:6:1.2.3.4", "::1.2.3.4", "1::1.2.3.4", "1.2.3.4::", "::ffff:1.2.3.4", "::ffff:c0a8:1", "64:ff9b::7f00:1", "2001:db8::1", "2001:DB8::1", "2001:0db8::0001", "fe80::1", "ff02::1", "fe80::1%eth0", "1:0:0:2:0:0:0:3", "1:0:0:0:2:0:0:3", ":::", ":1", "1:", "12345::", "g::", ""}
	pieces := []string{"0", "1", "f", "F", "2", "9", ":", "::", ".", "/", "%", " ", "00", "ffff", "g"}
	for _, s := range texts(seeds, pieces, 250) {
		q := quote(s)
		t.add("isIP(" + q + ")")
		if _, ok := t.eval("ip(" + q + ")"); ok {
			t.add("string(ip(" + q + "))")
			t.add("ip.isCanonical(" + q + ")")
			for _, f := range []string{"family", "isUnspecified", "isLoopback", "isGlobalUnicast", "isLinkLocalMulticast", "isLinkLocalUnicast"} {
				t.add("ip(" + q + ")." + f + "()")
			}
		} else {
			t.add("ip(" + q + ")")
		}
	}
	var cidrs []string
	for _, s := range seeds {
		cidrs = append(cidrs, s+"/"+pick("0", "8", "24", "32", "33", "64", "128", "129"))
	}
	for _, s := range texts(cidrs, []string{"0", "1", "3", "8", "+", "-", "/", ":", ".", " ", "00"}, 150) {
		q := quote(s)
		t.add("isCIDR(" + q + ")")
		if _, ok := t.eval("cidr(" + q + ")"); ok {
			for _, f := range []string{"string(cidr(X))", "string(cidr(X).masked())", "string(cidr(X).ip())", "cidr(X).prefixLength()", "cidr(X).isMask()"} {
				t.add(strings.Replace(f, "X", q, 1))
			}
		}
	}
	t.write("network", "What cel-go gives for address and CIDR texts.")
}

func main() {
	tables := map[string]func(){
		"semver":  semverTable,
		"network": networkTable,
	}
	if len(os.Args) != 2 || tables[os.Args[1]] == nil {
		fmt.Fprintln(os.Stderr, "usage: parser_corpus NAME")
		os.Exit(2)
	}
	tables[os.Args[1]]()
}
