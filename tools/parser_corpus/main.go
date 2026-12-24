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
	"google.golang.org/protobuf/encoding/protowire"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/reflect/protodesc"
	"google.golang.org/protobuf/types/descriptorpb"
	"google.golang.org/protobuf/types/dynamicpb"
	"google.golang.org/protobuf/types/known/durationpb"
	"google.golang.org/protobuf/types/known/timestamppb"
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

// The URL of a text as the library of URLs of Kubernetes reads it: it checks
// the text with ParseRequestURI, and reads its parts with Parse, which takes a
// fragment off.
func parseURL(s string) (*url.URL, error) {
	if _, err := url.ParseRequestURI(s); err != nil {
		return nil, err
	}
	return url.Parse(s)
}

func urlFunction(name string, result *cel.Type, f func(*url.URL) any) cel.EnvOption {
	return cel.Function(name, cel.Overload(name+"_string", []*cel.Type{cel.StringType}, result, cel.UnaryBinding(func(v ref.Val) ref.Val {
		if f == nil {
			_, err := url.ParseRequestURI(string(v.(types.String)))
			return types.Bool(err == nil)
		}
		u, err := parseURL(string(v.(types.String)))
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
	seeds := []string{"http://good.com/a/b?x=1&y=2#f", "https://user:pw@evil.com:80/p", "http://[::1]:80/", "http://[fe80::1%25en0]/x", "/path?q=a+b", "http://good.com", "https://evil.com/?role=user&role=admin", "http://evil.com\\.good.com/", "http://a.b/%2e%2e/c", "mailto:a@b", "http:///x", "HTTP://H/", "//h/p", "*", "*#x", "*?x", "//h/p#f", "//a b", "///h", "/p?x#%zz", "/p?role=user#x", "http://h/a#b?role=admin", "x:y#%41", "http://h?", "ftp://a:1:2/", "http://[1.2.3.4]/", "x:", "https://h/a b/\"c\"", "http://h/(a)[b]!'*", "a/b", "1http://x", "http://héllo.com/ü"}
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

// userFile declares t.Inner and t.User, which the test declares too.
func userFile() *descriptorpb.FileDescriptorProto {
	field := func(name string, number int32, kind descriptorpb.FieldDescriptorProto_Type, repeated bool, typeName string) *descriptorpb.FieldDescriptorProto {
		label := descriptorpb.FieldDescriptorProto_LABEL_OPTIONAL
		if repeated {
			label = descriptorpb.FieldDescriptorProto_LABEL_REPEATED
		}
		f := &descriptorpb.FieldDescriptorProto{Name: &name, Number: &number, Type: &kind, Label: &label, JsonName: &name}
		if typeName != "" {
			f.TypeName = &typeName
		}
		return f
	}
	const (
		str  = descriptorpb.FieldDescriptorProto_TYPE_STRING
		i64  = descriptorpb.FieldDescriptorProto_TYPE_INT64
		s32  = descriptorpb.FieldDescriptorProto_TYPE_SINT32
		msg  = descriptorpb.FieldDescriptorProto_TYPE_MESSAGE
		enum = descriptorpb.FieldDescriptorProto_TYPE_ENUM
	)
	return &descriptorpb.FileDescriptorProto{
		Name:     proto.String("t.proto"),
		Package:  proto.String("t"),
		Syntax:   proto.String("proto3"),
		EnumType: []*descriptorpb.EnumDescriptorProto{{Name: proto.String("K"), Value: []*descriptorpb.EnumValueDescriptorProto{{Name: proto.String("Z"), Number: proto.Int32(0)}}}},
		MessageType: []*descriptorpb.DescriptorProto{
			{Name: proto.String("Inner"), Field: []*descriptorpb.FieldDescriptorProto{field("a", 1, i64, false, ""), field("b", 2, i64, false, "")}},
			{
				Name: proto.String("User"),
				Field: []*descriptorpb.FieldDescriptorProto{
					field("role", 1, str, false, ""), field("inner", 2, msg, false, ".t.Inner"),
					field("labels", 3, msg, true, ".t.User.LabelsEntry"), field("nums", 4, s32, true, ""),
					field("kind", 5, enum, false, ".t.K"), field("inners", 6, msg, true, ".t.Inner"),
				},
				NestedType: []*descriptorpb.DescriptorProto{{Name: proto.String("LabelsEntry"), Field: []*descriptorpb.FieldDescriptorProto{field("key", 1, str, false, ""), field("value", 2, str, false, "")}, Options: &descriptorpb.MessageOptions{MapEntry: proto.Bool(true)}}},
			},
		},
	}
}

// wire makes the fields of a message, most of them well formed, whose numbers
// run up to max. depth bounds the messages within.
func wire(max, depth int) []byte {
	var out []byte
	for n := r.Intn(4); n > 0; n-- {
		number := protowire.Number(1 + r.Intn(max))
		switch r.Intn(9) {
		case 0:
			out = protowire.AppendTag(out, number, protowire.VarintType)
			v := []uint64{0, 1, 2, 7, 1 << 32, 1<<32 + 1, math.MaxUint64}[r.Intn(7)]
			out = protowire.AppendVarint(out, v)
		case 1:
			out = protowire.AppendTag(out, number, protowire.Fixed64Type)
			out = protowire.AppendFixed64(out, math.Float64bits([]float64{0, 1.5, -2, 1e300}[r.Intn(4)]))
		case 2:
			out = protowire.AppendTag(out, number, protowire.BytesType)
			out = protowire.AppendString(out, pick("", "a", "user", "admin", "role", "k", "é", "\xff", "\x01\x02"))
		case 3, 4, 5:
			if depth > 0 {
				out = protowire.AppendTag(out, number, protowire.BytesType)
				out = protowire.AppendBytes(out, wire(max, depth-1))
			}
		case 6:
			out = protowire.AppendTag(out, number, protowire.Fixed32Type)
			out = protowire.AppendFixed32(out, math.Float32bits(1.5))
		case 7:
			if r.Intn(3) == 0 {
				out = protowire.AppendTag(out, number, protowire.StartGroupType)
				out = append(out, wire(max, 0)...)
				end := number
				if r.Intn(6) == 0 {
					end++
				}
				out = protowire.AppendTag(out, end, protowire.EndGroupType)
			}
		case 8:
			// An entry of a map or of a struct.
			var entry []byte
			for i := r.Intn(3); i >= 0; i-- {
				entry = protowire.AppendTag(entry, 1, protowire.BytesType)
				entry = protowire.AppendString(entry, pick("role", "k", ""))
				entry = protowire.AppendTag(entry, 2, protowire.BytesType)
				if r.Intn(2) == 0 {
					entry = protowire.AppendString(entry, pick("user", "admin"))
				} else {
					entry = protowire.AppendBytes(entry, wire(6, depth-1))
				}
			}
			out = protowire.AppendTag(out, number, protowire.BytesType)
			out = protowire.AppendBytes(out, entry)
		}
	}
	if r.Intn(20) == 0 && len(out) > 0 {
		out = out[:r.Intn(len(out))]
	}
	if r.Intn(30) == 0 {
		out = append(out, byte(r.Intn(256)))
	}
	return out
}

func protobufTable() {
	file, err := protodesc.NewFile(userFile(), nil)
	if err != nil {
		panic(err)
	}
	descriptor := file.Messages().ByName("User")
	t := newTable(cel.TypeDescs(file), cel.Variable("m", cel.ObjectType("t.User")), ext.Math())
	packed := func(name string, data []byte) string {
		return "dyn(google.protobuf.Any{type_url: 'type.googleapis.com/" + name + "', value: " + quoteBytes(data) + "})"
	}
	// An equality with a NaN inside says nothing.
	add := func(expr string) {
		if out, ok := t.eval(expr); ok && out.Type() != types.DoubleType && strings.Contains(fmt.Sprint(out.Value()), "NaN") {
			return
		}
		t.add(expr)
	}
	// A declared message is read by protobuf itself, and then given to cel-go.
	user := func(data []byte) {
		x := packed("t.User", data)
		m := dynamicpb.NewMessage(descriptor)
		if err := proto.Unmarshal(data, m); err != nil {
			t.errors = append(t.errors, x)
			return
		}
		record := func(of string, expr string) {
			ast, issues := t.env.Compile(expr)
			if issues.Err() != nil {
				panic(issues.Err())
			}
			program, err := t.env.Program(ast)
			if err != nil {
				panic(err)
			}
			out, _, err := program.Eval(map[string]any{"m": m})
			if err != nil {
				panic(err)
			}
			t.trues = append(t.trues, of+" == "+literal(out))
		}
		for _, f := range []string{".role", ".labels", ".nums", ".kind", ".inner.a", ".inner.b"} {
			record(x+f, "m"+f)
		}
		record("has("+x+".inner)", "has(m.inner)")
		record("size("+x+".inners)", "size(m.inners)")
		record(x+".inners.map(i, [i.a, i.b])", "m.inners.map(i, [i.a, i.b])")
	}
	// Fields that occur twice, that have another wire type, and packed ones.
	for _, d := range []string{"\x0a\x04user\x18\x07\x0a\x05admin", "\x1a\x09\x0a\x01k\x12\x04user\x1a\x0a\x0a\x01k\x12\x05admin", "\x12\x02\x08\x01\x12\x02\x10\x02", "\x22\x02\x01\x02", "\x28\x81\x80\x80\x80\x10", "\x0a\x01\xff", "\x12\x01\x08\x12\x01\x01"} {
		user([]byte(d))
	}
	for i := 0; i < 80; i++ {
		user(wire(7, 2))
	}
	g := "google.protobuf."
	for _, c := range [][2]string{
		{"BoolValue", "\x08\x01\x08\x00"}, {"BoolValue", "\x08\x01\xff\xff"}, {"Value", "\x20\x01\x20\x00"}, {"Value", "\x1a\x01a\xff"}, {"StringValue", "\x0a\x04user\x0a\x05admin"},
		{"Struct", "\x0a\x0e\x0a\x04role\x12\x06\x1a\x04user\x0a\x0f\x0a\x04role\x12\x07\x1a\x05admin"},
		{"Value", "\x2a\x00\x32\x00"}, {"Value", "\x32\x04\x0a\x02\x20\x01\x32\x04\x0a\x02\x20\x00"},
	} {
		add(packed(g+c[0], []byte(c[1])))
	}
	for _, name := range []string{"BoolValue", "Int32Value", "Int64Value", "UInt32Value", "UInt64Value", "FloatValue", "DoubleValue", "StringValue", "BytesValue", "Value", "Struct", "ListValue"} {
		count := 25
		if name == "Value" || name == "Struct" || name == "ListValue" {
			count = 60
		}
		max := 2
		if name == "Value" {
			max = 7
		}
		for i := 0; i < count; i++ {
			add(packed(g+name, wire(max, 3)))
		}
	}
	// Seconds and nanos out of range are an error here and in protobuf's own
	// check, but not in cel-go.
	for i := 0; i < 80; i++ {
		data := wire(3, 1)
		stamp := &timestamppb.Timestamp{}
		if proto.Unmarshal(data, stamp) != nil || stamp.CheckValid() == nil {
			add("string(" + packed(g+"Timestamp", data) + ")")
		}
		span := &durationpb.Duration{}
		if proto.Unmarshal(data, span) != nil || span.CheckValid() == nil {
			add("string(" + packed(g+"Duration", data) + ")")
		}
	}
	t.write("protobuf", "What cel-go gives for messages on the wire.")
}

// addSearch records indexOf and lastIndexOf with an offset. Beyond the end,
// cel-spec requires an error, where cel-go gives -1.
func addSearch(t *table, text, q, needle, offset string) {
	for _, f := range []string{".indexOf(", ".lastIndexOf("} {
		expr := q + f + needle + ", " + offset + ")"
		if n, _ := strconv.Atoi(offset); n > utf8.RuneCountInString(text) {
			t.errors = append(t.errors, expr)
		} else {
			t.add(expr)
		}
	}
}

func stringsTable() {
	t := newTable(ext.Strings(), ext.Math())
	words := []string{"", "a", "aa", "aaa", "abcabc", "é", "éaé", "日本語", "a,b,,c", "a b", "\x00\x07\x08\x0b\x0c\n\r\t\x1b\x7f", "\"\\'", "\u0085\u2028\U0001f600"}
	needles := []string{"", "a", "aa", "é", "bc", ",", "abcabcabc"}
	offsets := []string{"-1", "0", "1", "2", "3", "6", "7", "100"}
	for _, s := range words {
		q := quote(s)
		t.add("strings.quote(" + q + ")")
		for _, needle := range needles {
			n := quote(needle)
			t.add(q + ".replace(" + n + ", '-')")
			t.add(q + ".split(" + n + ")")
			for _, limit := range []string{"-1", "0", "1", "2", "4"} {
				t.add(q + ".replace(" + n + ", '-', " + limit + ")")
				t.add(q + ".split(" + n + ", " + limit + ")")
			}
			t.add(q + ".indexOf(" + n + ")")
			t.add(q + ".lastIndexOf(" + n + ")")
			offset := pick(offsets...)
			addSearch(t, s, q, n, offset)
		}
	}
	for _, of := range []string{"", "a", "aa"} {
		for _, needle := range []string{"", "a", "aa", "aaa"} {
			for _, offset := range offsets {
				addSearch(t, of, quote(of), quote(needle), offset)
			}
		}
	}
	doubles := []string{"0.0", "-0.0", "1.0", "-1.5", "100000.0", "999999.0", "1000000.0", "1234567.5", "0.0001", "0.00001", "1.5e-7", "1e21", "1e300", "5e-324", "1.7976931348623157e308", "0.1", "-0.3", "-0.9999", "-1.0", "18446744073709549568.0", "18446744073709551616.0", "0.0/0.0", "1.0/0.0", "-1.0/0.0"}
	for i := 0; i < 80; i++ {
		f := math.Float64frombits(r.Uint64())
		if i%2 == 0 {
			f = float64(r.Intn(20000000)-10000000) / math.Pow(10, float64(r.Intn(10)))
		}
		if !math.IsNaN(f) && !math.IsInf(f, 0) {
			doubles = append(doubles, literal(types.Double(f)))
		}
	}
	for _, d := range doubles {
		t.add("string(" + d + ")")
		t.add("uint(" + d + ")")
		t.add("math.sign(" + d + ")")
		t.add("'%d'.format([" + d + "])")
		t.add("'%s'.format([" + d + "])")
	}
	for _, clause := range []string{"%.0f", "%.6f", "%.100f", "%.101f", "%.100e", "%.101e"} {
		t.add("'" + clause + "'.format([1.5])")
	}
	t.add("'%.101s'.format(['a'])")
	t.add("'%.100d'.format([1])")
	for _, at := range []string{"0000-12-31T20:00:00-05:00", "0000-12-31T23:59:00-00:01", "0000-12-31T23:00:00Z", "0001-01-01T00:00:00+00:01", "9999-12-31T23:00:00-01:00", "9999-12-31T23:59:59+00:00"} {
		t.add("string(timestamp('" + at + "'))")
	}
	t.write("strings", "What cel-go gives for the functions of strings and for numbers as text.")
}

func main() {
	tables := map[string]func(){
		"semver":   semverTable,
		"network":  networkTable,
		"url":      urlTable,
		"zones":    zonesTable,
		"protobuf": protobufTable,
		"strings":  stringsTable,
	}
	if len(os.Args) != 2 || tables[os.Args[1]] == nil {
		fmt.Fprintln(os.Stderr, "usage: parser_corpus NAME")
		os.Exit(2)
	}
	tables[os.Args[1]]()
}
