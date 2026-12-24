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
	"errors"
	"fmt"
	"math"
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
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/reflect/protodesc"
	"google.golang.org/protobuf/types/descriptorpb"
	"google.golang.org/protobuf/types/dynamicpb"
)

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

// Each table holds one text for each class of a grammar and its rejected
// neighbour.

func semverTable() {
	t := newTable(semver.Library())
	for _, s := range []string{
		"1.2.3", "1.2.3-alpha.1+build.5", "18446744073709551615.0.0", "1.0.0-99999999999999999999a", "1.0.0-0a",
		"01.2.3", "1.2", "1.2.3.4", "1_0.2.3", "18446744073709551616.0.0", "1.0.0-99999999999999999999",
		"1.0.0-01", "1.0.0-", "1.0.0+", "1.0.0-a..b", "",
		// With normalization.
		"v01.002", "1.2-rc", "00a.0.0", "1.2.00-a", "1..0", "1.2.",
	} {
		for _, args := range []string{quote(s), quote(s) + ", true"} {
			t.add("isSemver(" + args + ")")
			if _, ok := t.eval("semver(" + args + ")"); ok {
				x := "semver(" + args + ")."
				t.add("[" + x + "major(), " + x + "minor(), " + x + "patch()]")
			}
		}
	}
	// Each version is below the next, but for the last two, which differ in
	// their build metadata alone.
	versions := []string{"0.9.9", "1.0.0-1", "1.0.0-2", "1.0.0-99999999999999999999a", "1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-b", "1.0.0", "1.0.1", "1.1.0", "2.0.0", "2.0.0+x"}
	for i, a := range versions[1:] {
		below := "semver(" + quote(versions[i]) + ")"
		above := "semver(" + quote(a) + ")"
		t.add("[" + below + ".compareTo(" + above + "), " + above + ".compareTo(" + below + ")]")
		t.add(below + " == " + above)
	}
	t.write("semver", "What cel-go gives for version texts and comparisons.")
}

func networkTable() {
	t := newTable(ext.Network())
	for _, s := range []string{
		"1.2.3.4", "0.0.0.0", "255.255.255.255", "224.0.0.1", "239.1.2.3", "240.0.0.1", "127.0.0.1", "169.254.1.1",
		"::", "::1", "fe80::1", "ff02::1", "2001:DB8::0001", "64:ff9b::7f00:1", "1:0:0:2:0:0:0:3", "1:0:0:0:2:0:0:3",
		"1:2:3:4:5:6:1.2.3.4", "1:2:3:4:5:6:7::",
		"01.2.3.4", "1.2.3", "1.2.3.4.5", "256.1.1.1", "1::2::3", "1:2:3:4::5:6:7:8", "1:2:3:4:5:6:7", "::1.2.3",
		"1.2.3.4::", "::ffff:1.2.3.4", "fe80::1%eth0", ":1", "1:", "12345::", "g::", "",
	} {
		q := quote(s)
		t.add("isIP(" + q + ")")
		if _, ok := t.eval("ip(" + q + ")"); !ok {
			t.add("ip(" + q + ")")
			continue
		}
		x := "ip(" + q + ")."
		t.add("string(ip(" + q + "))")
		t.add("ip.isCanonical(" + q + ")")
		t.add("[" + x + "family() == 4, " + x + "isUnspecified(), " + x + "isLoopback(), " + x + "isGlobalUnicast(), " + x + "isLinkLocalMulticast(), " + x + "isLinkLocalUnicast()]")
	}
	for _, s := range []string{
		"10.1.2.3/8", "1.2.3.4/32", "1.2.3.4/0", "2001:db8::1/64", "::/128",
		"1.2.3.4/33", "::/129", "1.2.3.4/08", "1.2.3.4/+8", "1.2.3.4/", "1.2.3.4", "1::2::3/64",
	} {
		q := quote(s)
		t.add("isCIDR(" + q + ")")
		if _, ok := t.eval("cidr(" + q + ")"); ok {
			x := "cidr(" + q + ")"
			t.add("[string(" + x + "), string(" + x + ".masked()), string(" + x + ".ip()), string(" + x + ".prefixLength()), string(" + x + ".isMask())]")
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

func urlTable() {
	t := newTable(cel.Function("isURL", cel.Overload("isURL_string", []*cel.Type{cel.StringType}, cel.BoolType, cel.UnaryBinding(func(v ref.Val) ref.Val {
		_, err := url.ParseRequestURI(string(v.(types.String)))
		return types.Bool(err == nil)
	}))))
	for _, s := range []string{
		"https://user:pw@evil.com:80/p", "HTTP://H/", "http://[::1]:80/", "http://[fe80::1%25en0]/x", "ftp://a:1:2/",
		"/path?q=a+b", "//h/p", "///h", "*", "mailto:a@b", "x:", "http:///x", "http://h?", "http://héllo.com/%C3%A9",
		"https://h/a b/\"c\"", "/p?role=user#x", "http://h/a#b?role=admin", "/a%2Fb", "/?k=1&k=2&e&s=;",
		"a/b", "1http://x", "*#x", "//a b", "/p?x#%zz", "/%zz", "http://[1.2.3.4]/", "http://h:8_0/", "http://h:+80/",
		"http://a.com:8:80/", "http://evil.com\\.good.com/", "http://evil.com%2f.good.com/", "http://a@b c/", "http://a b@h/", "http://[fe80::1%25]/", "/\x00",
	} {
		q := quote(s)
		t.add("isURL(" + q + ")")
		u, err := parseURL(s)
		if err != nil {
			t.errors = append(t.errors, "url("+q+")")
			continue
		}
		x := "url(" + q + ")."
		fields := []string{x + "getScheme()", x + "getHost()", x + "getHostname()", x + "getPort()"}
		values := []string{quote(u.Scheme), quote(u.Host), quote(u.Hostname()), quote(u.Port())}
		// Go spells the whole path again when it holds a byte that a path
		// cannot hold. Here each escape of the text stays.
		if u.RawPath == "" || u.EscapedPath() == u.RawPath || !strings.ContainsAny(u.RawPath, "%!'()*[]") {
			fields = append(fields, x+"getEscapedPath()")
			values = append(values, quote(u.EscapedPath()))
		}
		t.trues = append(t.trues, "["+strings.Join(fields, ", ")+"] == ["+strings.Join(values, ", ")+"]")
		query := u.Query()
		if len(query) != 0 {
			t.trues = append(t.trues, x+"getQuery() == "+literal(types.DefaultTypeAdapter.NativeToValue(map[string][]string(query))))
		}
	}
	t.write("url", "What net/url of Go, with which Kubernetes reads a URL, gives for URL texts.")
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
		"EST5EDT,M3.2.0,M11.1.0", "EST5EDT", "IST-1GMT0,M10.5.0,M3.5.0/1", "<+0330>-3:30<+0430>,J79/24,J263/24",
		"XXX3YYY,59,300", "XXX-3:30:15", "XXX3,junk",
	}
	bad := []string{
		"garbage", "XXX", "XXX3YY", "XXX3YYY,1", "XXX3YYY,M13.1.0,M1.1.0", "XXX3:60", "XXX169",
	}
	base := []zoneType{{-17762, false}, {-14400, true}, {-18000, false}}
	instants := []int64{-62135596800, -5000000000, 0, 253402300799}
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
	times := []int64{-2717650800, -1633280400, -1615140000, 1143961200, 2000000000}
	// A footer and none after the transitions, and a first transition into
	// daylight saving.
	zones = append(zones,
		zone{"EST5EDT,M3.2.0,M11.1.0", tzif(base, times, []byte{2, 1, 2, 1, 2}, "EST5EDT,M3.2.0,M11.1.0")},
		zone{"", tzif(base, times, []byte{2, 1, 2, 1, 2}, "")},
		zone{"", tzif(base, times, []byte{1, 2, 1, 2, 1}, "")},
	)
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
		// 2044 is a leap year.
		for _, year := range []int{1969, 2044, 2045} {
			t := time.Date(year, 1, 1, 0, 0, 0, 0, time.UTC)
			for n := 0; n < 2; n++ {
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
	for _, name := range []string{
		"", "UTC", "0:30", "+05:30", "-05:30", "-00:30", "23:59", "1:+5", "Z", "24:00", "1:60", "1:", "1:2:3", "1_0:00",
		"Nowhere/Zone", "../etc/passwd",
	} {
		x := "timestamp('2024-03-10T23:40:00Z')."
		t.add("[" + x + "getHours(" + quote(name) + "), " + x + "getMinutes(" + quote(name) + ")]")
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
	// A declared message is read by protobuf itself, and then given to cel-go.
	// `of` names what of the message the payload is about.
	user := func(of, data string) {
		x := packed("t.User", []byte(data))
		m := dynamicpb.NewMessage(descriptor)
		if err := proto.Unmarshal([]byte(data), m); err != nil {
			t.errors = append(t.errors, x)
			return
		}
		ast, issues := t.env.Compile(strings.ReplaceAll(of, "$", "m"))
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
		t.trues = append(t.trues, strings.ReplaceAll(of, "$", x)+" == "+literal(out))
	}
	// A field again, a field of another wire type, and a group.
	user("$.role", "\x0a\x04user\x0a\x05admin")
	user("$.role", "\x0a\x04user\x18\x07\x0a\x05admin")
	user("$.role", "\x08\x01")
	user("$.role", "\x3b\x08\x01\x3c\x0a\x01a")
	user("$.role", "\x3b\x44")
	user("[has($.inner), $.inner.a, $.inner.b]", "\x12\x02\x08\x01\x12\x02\x10\x02")
	user("$.labels", "\x1a\x09\x0a\x01k\x12\x04user\x1a\x0a\x0a\x01k\x12\x05admin")
	user("$.labels", "\x1a\x02\x08\x01")
	// Numbers packed and not, the second cut off.
	user("$.nums", "\x22\x02\x01\x02\x20\x03")
	user("$.nums", "\x22\x01\x80")
	user("$.kind", "\x28\x81\x80\x80\x80\x10")
	user("$.inners.map(i, [i.a, i.b])", "\x32\x02\x08\x01\x32\x02\x10\x02")
	user("$.role", "\x0a\x01\xff")
	user("$.role", "\x0a\x05a")
	// Two messages are equal by what Go's proto.Equal says of them.
	equal := func(a, b string) {
		x, y := dynamicpb.NewMessage(descriptor), dynamicpb.NewMessage(descriptor)
		if err := errors.Join(proto.Unmarshal([]byte(a), x), proto.Unmarshal([]byte(b), y)); err != nil {
			panic(err)
		}
		expr := packed("t.User", []byte(a)) + " == " + packed("t.User", []byte(b))
		if !proto.Equal(x, y) {
			expr = "!(" + expr + ")"
		}
		t.trues = append(t.trues, expr)
	}
	// Fields 7 and 8 are unknown, and so is `role` as a number.
	equal("\x38\x01", "")
	equal("\x38\x01\x40\x02", "\x40\x02\x38\x01")
	equal("\x38\x01\x38\x02", "\x38\x02\x38\x01")
	equal("\x3b\x08\x01\x3c", "")
	equal("\x08\x01", "")
	equal("\x32\x02\x38\x01", "\x32\x00")
	g := "google.protobuf."
	for _, c := range [][2]string{
		{"BoolValue", "\x08\x01\x08\x00"}, {"BoolValue", "\x08\x01\xff\xff"}, {"StringValue", "\x0a\x04user\x0a\x05admin"},
		{"BytesValue", "\x08\x01\x0a\x01\xff"}, {"Int32Value", "\x08\x81\x80\x80\x80\x10"}, {"UInt32Value", "\x08\xff\xff\xff\xff\xff\x01"},
		{"FloatValue", "\x0d\x00\x00\xc0\x3f"}, {"DoubleValue", "\x09\x00\x00\x00\x00\x00\x00\xf8\x3f"},
		// The member of a Value that is set last, and a struct or a list
		// that merges with it.
		{"Value", ""}, {"Value", "\x20\x01\x20\x00"}, {"Value", "\x1a\x01a\xff"}, {"Value", "\x2a\x00\x1a\x01a"},
		{"Value", "\x32\x04\x0a\x02\x20\x01\x32\x04\x0a\x02\x20\x00"}, {"Value", "\x2a\x00\x32\x00"},
		{"Value", "\x2a\x01\x08\x1a\x01a"},
		{"Struct", "\x0a\x0e\x0a\x04role\x12\x06\x1a\x04user\x0a\x0f\x0a\x04role\x12\x07\x1a\x05admin"},
		{"Struct", "\x0a\x03\x0a\x01k"},
		{"ListValue", "\x0a\x02\x20\x01\x10\x05\x0a\x00"},
		{"Any", "\x0a\x01\xff"},
	} {
		t.add(packed(g+c[0], []byte(c[1])))
	}
	// Seconds and nanos out of range are an error here and in protobuf's own
	// check, but not in cel-go, so only those in range.
	for _, name := range []string{"Timestamp", "Duration"} {
		t.add("string(" + packed(g+name, []byte("\x08\x01\x08\x64\x10\x05\x18\x01")) + ")")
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
	t.add("strings.quote(" + quote("a\x00\x07\x08\x0b\x0c\n\r\t\x1b\x7f\"\\'é\u2028\U0001f600") + ")")
	for _, c := range [][2]string{{"abcabc", "bc"}, {"aaa", "aa"}, {"éaé", ""}, {"", ""}, {"a,b,,c", ","}} {
		q, needle := quote(c[0]), quote(c[1])
		for _, limit := range []string{"", ", -1", ", 0", ", 1", ", 2"} {
			t.add(q + ".replace(" + needle + ", '-'" + limit + ")")
			t.add(q + ".split(" + needle + limit + ")")
		}
	}
	for _, c := range [][2]string{{"abcabc", "bc"}, {"é日é", "é"}, {"a", "aa"}, {"abc", ""}} {
		q, needle := quote(c[0]), quote(c[1])
		t.add(q + ".indexOf(" + needle + ")")
		t.add(q + ".lastIndexOf(" + needle + ")")
		end := utf8.RuneCountInString(c[0])
		for _, offset := range []int{-1, 0, 2, end, end + 1} {
			addSearch(t, c[0], q, needle, strconv.Itoa(offset))
		}
	}
	for _, d := range []string{
		"0.0", "-0.0", "999999.0", "1000000.0", "0.0001", "0.00001", "5e-324", "-0.3", "-1.0",
		"18446744073709551616.0", "0.0/0.0", "1.0/0.0", "-1.0/0.0",
	} {
		t.add("string(" + d + ")")
		t.add("uint(" + d + ")")
		t.add("math.sign(" + d + ")")
		t.add("'%d'.format([" + d + "])")
	}
	for _, expr := range []string{"'%.100f'.format([1.5])", "'%.101f'.format([1.5])", "'%.101e'.format([1.5])", "'%.101s'.format(['a'])", "'%.100d'.format([1])"} {
		t.add(expr)
	}
	for _, at := range []string{"0000-12-31T20:00:00-05:00", "0000-12-31T23:00:00Z", "9999-12-31T23:00:00-01:00"} {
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
