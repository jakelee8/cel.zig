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
	"encoding/binary"
	"fmt"
	"math"
	"math/rand"
	"net/url"
	"os"
	"sort"
	"strconv"
	"strings"
	"time"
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

// The functions of Kubernetes, as its library of URLs reads a text.
func parseURL(s string) (*url.URL, error) {
	u, err := url.ParseRequestURI(s)
	if err != nil {
		return nil, err
	}
	if !u.IsAbs() && !strings.HasPrefix(s, "/") {
		return nil, url.InvalidHostError("")
	}
	return u, nil
}

func urlFunction(name string, result *cel.Type, f func(*url.URL) any) cel.EnvOption {
	return cel.Function(name, cel.Overload(name+"_string", []*cel.Type{cel.StringType}, result, cel.UnaryBinding(func(v ref.Val) ref.Val {
		u, err := parseURL(string(v.(types.String)))
		if f == nil {
			return types.Bool(err == nil)
		}
		if err != nil {
			return types.WrapErr(err)
		}
		return types.DefaultTypeAdapter.NativeToValue(f(u))
	})))
}

func urlTable() {
	t := newTable(
		urlFunction("isURL", cel.BoolType, nil),
		urlFunction("getScheme", cel.StringType, func(u *url.URL) any { return u.Scheme }),
		urlFunction("getHost", cel.StringType, func(u *url.URL) any { return u.Host }),
		urlFunction("getHostname", cel.StringType, func(u *url.URL) any { return u.Hostname() }),
		urlFunction("getPort", cel.StringType, func(u *url.URL) any { return u.Port() }),
		urlFunction("getEscapedPath", cel.StringType, func(u *url.URL) any { return u.EscapedPath() }),
		urlFunction("getQuery", cel.DynType, func(u *url.URL) any { return map[string][]string(u.Query()) }),
	)
	seeds := []string{"http://good.com/a/b?x=1&y=2#f", "https://user:pw@evil.com:80/p", "http://[::1]:80/", "http://[fe80::1%25en0]/x", "/path?q=a+b", "http://good.com", "https://evil.com/?role=user&role=admin", "http://evil.com\\.good.com/", "http://a.b/%2e%2e/c", "mailto:a@b", "http:///x", "HTTP://H/", "//h/p", "*", "http://h?", "ftp://a:1:2/", "http://[1.2.3.4]/", "x:", "https://h/a b/\"c\"", "http://h/(a)[b]!'*", "a/b", "1http://x", "http://héllo.com/ü"}
	pieces := []string{"/", "\\", "@", ":", "#", "?", "%2f", "%00", "%40", "%5c", "%", "[", "]", " ", "\t", "\n", "..", ".", "a", "%C3%A9", "é", ":80", ":8_0", ":+80", "::1", "%25", "&", "=", "+", ";", "//", "%+1", "%-0", "http:", "0", "\"", "<", "{", "|", "^"}
	for _, s := range texts(seeds, pieces, 400) {
		q := quote(s)
		t.add("isURL(" + q + ")")
		u, err := parseURL(s)
		if err != nil {
			t.errors = append(t.errors, "url("+q+")")
			continue
		}
		for _, name := range []string{"getScheme", "getHost", "getHostname", "getPort", "getEscapedPath"} {
			out, ok := t.eval(name + "(" + q + ")")
			// Go spells the whole path again when it holds a byte that a path
			// cannot hold. Here each escape of the text stays.
			if name == "getEscapedPath" && u.RawPath != "" && u.EscapedPath() != u.RawPath && strings.ContainsAny(u.RawPath, "%!'()*[]") {
				continue
			}
			if !ok || !utf8.ValidString(string(out.(types.String))) {
				continue
			}
			t.trues = append(t.trues, "url("+q+")."+name+"() == "+literal(out))
		}
		// A query with an invalid escape stays text here, and a value of
		// bytes that are no UTF-8 has no literal.
		if values, err := url.ParseQuery(u.RawQuery); err == nil && validQuery(values) {
			out, _ := t.eval("getQuery(" + q + ")")
			t.trues = append(t.trues, "url("+q+").getQuery() == "+literal(out))
		}
	}
	t.write("url", "What net/url of Go, with which Kubernetes reads a URL, gives for URL texts.")
}

func validQuery(values url.Values) bool {
	for key, list := range values {
		if !utf8.ValidString(key) || !utf8.ValidString(strings.Join(list, "")) {
			return false
		}
	}
	return true
}

type zoneType struct {
	offset int32
	dst    bool
}

// tzif writes a file of version 2, whose first block is empty.
func tzif(types []zoneType, times []int64, indexes []byte, footer string) []byte {
	var out []byte
	header := func(timecnt, typecnt int) {
		out = append(out, "TZif2"...)
		out = append(out, make([]byte, 15)...)
		for _, n := range []int{0, 0, 0, timecnt, typecnt, 4} {
			out = binary.BigEndian.AppendUint32(out, uint32(n))
		}
	}
	block := func(types []zoneType) {
		for _, t := range types {
			out = binary.BigEndian.AppendUint32(out, uint32(t.offset))
			dst := byte(0)
			if t.dst {
				dst = 1
			}
			out = append(out, dst, 0)
		}
		out = append(out, "abc\x00"...)
	}
	header(0, 1)
	block([]zoneType{{0, false}})
	header(len(times), len(types))
	for _, at := range times {
		out = binary.BigEndian.AppendUint64(out, uint64(at))
	}
	out = append(out, indexes...)
	block(types)
	return append(out, "\n"+footer+"\n"...)
}

// validFooter reports whether the rule of a footer answers: Go ignores a
// footer that does not parse, and then keeps the type of the file.
func validFooter(footer string) bool {
	const marker = 12345
	loc, err := time.LoadLocationFromTZData("x", tzif([]zoneType{{marker, false}}, nil, nil, footer))
	if err != nil {
		return false
	}
	_, offset := time.Unix(0, 0).In(loc).Zone()
	return offset != marker
}

func zigBytes(data []byte) string {
	var b strings.Builder
	b.WriteByte('"')
	for _, c := range data {
		if c >= 0x20 && c < 0x7f && c != '"' && c != '\\' {
			b.WriteByte(c)
		} else {
			fmt.Fprintf(&b, "\\x%02x", c)
		}
	}
	b.WriteByte('"')
	return b.String()
}

func zonesTable() {
	footers := []string{
		"EST5EDT,M3.2.0,M11.1.0", "GMT0BST,M3.5.0/1,M10.5.0", "IST-1GMT0,M10.5.0,M3.5.0/1",
		"<+1030>-10:30<+11>-0:30,M10.1.0,M4.1.0", "AEST-10AEDT,M10.1.0,M4.1.0/3", "<-02>2<-01>,M3.5.0/-1,M10.5.0/0",
		"NZST-12NZDT,M9.5.0,M4.1.0/3", "<+0330>-3:30<+0430>,J79/24,J263/24", "EST5EDT", "XXX3", "XXX-3:30:15",
		"XXX3YYY,0/0,J365/25", "XXX3YYY,59,300", "XXX4YYY,J60/167,J300/-167", "<+00>0<+02>-2,M3.5.0/1,M10.5.0/3",
		"XXX3YYY4,M1.1.0,M12.5.6", "XXX168", "XXX3YYY4;M2.5.0,M2.4.0", "XXX3,junk", "XXX3YYY2:30,J1,J1",
	}
	bad := []string{
		"garbage", "AB1", "XXX", "XXX3YY", "XXX3YYY,", "XXX3YYY,M13.1.0,M1.1.0", "XXX3YYY,M1.6.0,M1.1.0",
		"XXX3YYY,M1.1.7,M1.1.0", "XXX3YYY,J0,J1", "XXX3YYY,366,1", "XXX3YYY,1", "XXX3YYY,1,2,3", "XXX169",
		"XXX3:60", "<+03-3", "XXX3YYY/1,2", "3",
	}
	base := []zoneType{{-17762, false}, {-14400, true}, {-18000, false}}
	instants := []int64{-5000000000, -2717650800, -1, 0, 1, 5000000000, 253402300799, -62135596800}
	for i := 0; i < 60; i++ {
		instants = append(instants, r.Int63n(7000000000)-2000000000)
	}
	type zone struct {
		footer string
		data   []byte
	}
	var zones []zone
	for _, footer := range footers {
		if !validFooter(footer) {
			panic("footer: " + footer)
		}
		zones = append(zones, zone{footer, tzif([]zoneType{{0, false}}, nil, nil, footer)})
	}
	// Transitions, then a footer or none, and a first transition into
	// daylight saving.
	times := []int64{-2717650800, -1633280400, -1615140000, 1143961200, 2000000000}
	for _, indexes := range [][]byte{{2, 1, 2, 1, 2}, {1, 2, 1, 2, 1}} {
		for _, footer := range []string{"EST5EDT,M3.2.0,M11.1.0", "", "XXX3"} {
			zones = append(zones, zone{footer, tzif(base, times, indexes, footer)})
		}
	}
	zones = append(zones, zone{"", tzif([]zoneType{{3600, true}, {7200, false}}, nil, nil, "")})
	fmt.Println("//! What time.Location of Go gives for TZif files, and cel-go for names of zones.\n//! Generated, do not edit:\n//!\n//!     cd tools/parser_corpus && go run . zones > ../../src/library/go_zones.zig")
	fmt.Println("\n/// A file and the offset at each of some times.\npub const Zone = struct { footer: []const u8, data: []const u8, offsets: []const [2]i64 };")
	fmt.Println("\npub const zones = [_]Zone{")
	for _, z := range zones {
		loc, err := time.LoadLocationFromTZData("x", z.data)
		if err != nil {
			panic(err)
		}
		at := append([]int64{}, instants...)
		for _, t := range times {
			at = append(at, t-1, t, t+1)
		}
		// Around each change of the rule.
		for _, year := range []int{1969, 2037, 2038, 2044, 2045, 2100} {
			t := time.Date(year, 1, 1, 0, 0, 0, 0, time.UTC)
			for n := 0; n < 4; n++ {
				_, end := t.In(loc).ZoneBounds()
				if end.IsZero() || end.Year() > year+1 {
					break
				}
				at = append(at, end.Unix()-1, end.Unix())
				t = end
			}
		}
		var offsets []string
		for _, s := range at {
			_, offset := time.Unix(s, 0).In(loc).Zone()
			offsets = append(offsets, fmt.Sprintf(".{ %d, %d }", s, offset))
		}
		fmt.Printf("    .{ .footer = %s, .data = %s, .offsets = &.{ %s } },\n", zigBytes([]byte(z.footer)), zigBytes(z.data), strings.Join(offsets, ", "))
	}
	fmt.Println("};\n\n/// Files with a footer that does not parse.\npub const bad = [_][]const u8{")
	for _, footer := range bad {
		if validFooter(footer) {
			panic("good footer: " + footer)
		}
		fmt.Printf("    %s,\n", zigBytes(tzif([]zoneType{{0, false}}, nil, nil, footer)))
	}
	fmt.Println("};")

	t := newTable()
	names := []string{"", "UTC", "Z", "z", "utc", "0:30", "00:30", "+05:30", "-05:30", "05:45", "-00:30", "+0:5", "5:5", "23:59", "24:00", "-23:59", "-24:00", "1:60", "1:-0", "1:+5", "-0:00", "1:", ":1", ":", "1:2:3", "+-1:00", "1_0:00", " 1:00", "01:00 ", "+1", "0530", "Nowhere/Zone", "../etc/passwd", "/etc/localtime", "-:5"}
	for _, name := range names {
		for _, getter := range []string{"getHours", "getMinutes", "getDate"} {
			t.add("timestamp('2024-03-10T23:40:00Z')." + getter + "(" + quote(name) + ")")
		}
	}
	list("trues", t.trues)
	list("errors", t.errors)
}

func main() {
	tables := map[string]func(){
		"semver":  semverTable,
		"network": networkTable,
		"url":     urlTable,
		"zones":   zonesTable,
	}
	if len(os.Args) != 2 || tables[os.Args[1]] == nil {
		fmt.Fprintln(os.Stderr, "usage: parser_corpus NAME")
		os.Exit(2)
	}
	tables[os.Args[1]]()
}
