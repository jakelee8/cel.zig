// Command regex_corpus writes src/library/regex_corpus.zig: Go's answers for
// patterns and texts that a seeded generator makes.
package main

import (
	"bufio"
	"fmt"
	"math/rand"
	"os"
	"regexp"
	"regexp/syntax"
	"strconv"
	"strings"
)

var r = rand.New(rand.NewSource(20261223))

func pick(s ...string) string { return s[r.Intn(len(s))] }

type cfg struct {
	atoms  []func() string
	texts  []string
	quant  []string
	qprob  int
	prefix func() string
}

func atomOf(s ...string) func() string { return func() string { return pick(s...) } }

func (c *cfg) expr(d int) string {
	n := 1 + r.Intn(3)
	var b strings.Builder
	for i := 0; i < n; i++ {
		var a string
		k := r.Intn(10)
		switch {
		case d < 2 && k == 0:
			a = "(" + c.expr(d+1) + ")"
		case d < 2 && k == 1:
			a = "(?:" + c.expr(d+1) + ")"
		case d < 2 && k == 2:
			a = "(" + c.expr(d+1) + "|" + c.expr(d+1) + ")"
		default:
			a = c.atoms[r.Intn(len(c.atoms))]()
		}
		b.WriteString(a)
		if r.Intn(100) < c.qprob {
			b.WriteString(pick(c.quant...))
		}
	}
	if d == 0 && r.Intn(8) == 0 {
		return b.String() + "|" + c.expr(d+1)
	}
	return b.String()
}

func text(al []string) string {
	n := r.Intn(9)
	var b strings.Builder
	for i := 0; i < n; i++ {
		b.WriteString(pick(al...))
	}
	return b.String()
}

var greedy = []string{"*", "+", "?"}
var lazy = []string{"*?", "+?", "??", "{1,3}?", "{2,}?", "{2}?", "*", "+", "?"}
var counted = []string{"{0}", "{1}", "{2}", "{0,2}", "{1,3}", "{2,}", "{0,}", "{3}", "{2,2}"}

var ascii = []string{"a", "b", "c", "A", "B", "0", "1", "9", "_", " ", "\t", "\n", "-", ".", "!", "\v", "\f", "\r", "~", "{", "}", ":", "[", "]"}

func categories() map[string]func() (string, []string) {
	lit := atomOf("a", "b", "c", "0", "1", " ", "-")
	basic := []func() string{lit, lit, atomOf(".", "[a-c]", "[^ab]", "\\d", "\\w", "\\s", "\\D", "\\W", "\\S", "[\\d_]", "[^\\s\\d]", "\\.", "\\-", "[a-]", "[]a]", "[^]a]")}
	mk := func(atoms []func() string, q []string, qp int, prefix func() string, al []string) func() (string, []string) {
		c := &cfg{atoms: atoms, quant: q, qprob: qp, prefix: prefix}
		return func() (string, []string) {
			p := ""
			if c.prefix != nil {
				p = c.prefix()
			}
			return p + c.expr(0), al
		}
	}
	posixNames := []string{"alnum", "alpha", "ascii", "blank", "cntrl", "digit", "graph", "lower", "print", "punct", "space", "upper", "word", "xdigit"}
	posix := func() string {
		neg := pick("", "", "^")
		n := "[:" + neg + pick(posixNames...) + ":]"
		return pick("["+n+"]", "[^"+n+"]", "["+n+"a0]", "["+n+"[:"+pick(posixNames...)+":]]")
	}
	uni := func() string {
		name := pick("L", "N", "Lu", "Ll", "Greek", "Latin", "Cyrillic", "Han", "Nd", "P", "S", "Z", "Any")
		var p string
		br := "{" + name + "}"
		if len(name) == 1 && r.Intn(2) == 0 {
			br = name
		}
		switch r.Intn(6) {
		case 0:
			p = "\\P" + br
		case 1:
			p = "\\p{^" + name + "}"
		default:
			p = "\\p" + br
		}
		return pick(p, p, p, "["+p+"0]", "[^"+p+" ]")
	}
	uniText := []string{"a", "Z", "é", "α", "Ω", "д", "Ж", "中", "1", "٣", "½", " ", "!", "€", "😀", "\u2003", "\n", "_"}
	oct := atomOf("\\101", "\\102", "\\060", "\\012", "\\0", "\\00", "\\141", "\\377", "\\177", "\\x41", "\\x{3b1}", "\\x{1F600}", "[\\101-\\103]", "[^\\060\\x42]", "\\1", "\\18", "\\400", "\\1234", "a", "b", "\\x7", "\\t", "\\a", "\\v", "\\f")
	octText := []string{"A", "B", "C", "0", "\n", "\x00", "a", "b", "ÿ", "\x7f", "α", "😀", "\t", "\a", "\v", "\f", "1", "8", "S", "4"}
	abc := []string{"a", "a", "a", "b", "b", "c", "0", "1", " ", "-", "\n"}
	anch := atomOf("^", "$", "\\A", "\\z", "\\b", "\\B")
	anchText := []string{"a", "b", "_", "1", " ", " ", "\n", "-", "é", "α"}
	flags := func() string {
		return pick("(?i)", "(?m)", "(?s)", "(?U)", "(?im)", "(?is)", "(?mU)", "(?ims)", "(?imsU)", "(?i-s)", "(?s-i)", "")
	}
	flagAtoms := []func() string{atomOf("a", "b", "c", "A", "K", "s", "."), atomOf("[a-c]", "[^a]", "^", "$", "\\w", "\\W", "[[:upper:]]", "\\b", "\n"), atomOf("(?i)", "(?-i)", "(?U)", "(?m)", "(?i:a)", "(?-s:.)", "(?U:a+)", "(?s:.)", "[^A-Z]")}
	flagText := []string{"a", "A", "b", "B", "c", "k", "K", "s", "S", "\u017f", "\u212a", "\n", " ", "_"}
	foldAtoms := []func() string{atomOf("é", "É", "α", "Σ", "σ", "ς", "д", "ß", "ǅ", "µ", "μ", "K", "k", "s", "ſ", "ÿ", "İ", "ı", "ω", "Ω", "a"), atomOf("[α-ω]", "[^é]", "[a-z]", "[^a-z]", "\\w", "\\W", "[[:alpha:]]", "[^[:lower:]]", "\\p{Lu}", "\\P{Ll}", "\\p{Greek}", "[À-Þ]")}
	foldText := []string{"é", "É", "α", "Α", "Σ", "σ", "ς", "д", "Д", "ß", "ẞ", "ǅ", "ǆ", "Ǆ", "µ", "μ", "Μ", "K", "k", "\u212a", "s", "S", "ſ", "ÿ", "Ÿ", "İ", "ı", "i", "I", "Ω", "ω", "\u2126", "a", "A", "1", "\u0345", "ι"}
	nonascii := []func() string{atomOf("é", "中", "文", "😀", "α", ".", "[中-龥]", "[^é]", "[😀-😂]", "\\w", "\\W", "\\b", "\\s", "a", "\\x{FFFD}", "[^a]", "\\Q.+\\E", "\\Qa*", "\\é")}
	naText := []string{"é", "中", "文", "😀", "😁", "α", "a", " ", "\u00a0", "\u2028", ".", "+", "*", "\ufffd"}
	return map[string]func() (string, []string){
		"basic":    mk(basic, greedy, 30, nil, abc),
		"posix":    mk([]func() string{posix, posix, lit}, greedy, 30, nil, ascii),
		"uniprop":  mk([]func() string{uni, uni, lit}, greedy, 30, nil, uniText),
		"octal":    mk([]func() string{oct}, greedy, 15, nil, octText),
		"lazy":     mk(basic, lazy, 55, nil, abc),
		"counted":  mk([]func() string{lit, lit, atomOf(".", "[ab]", "{", "}", "a{", "a{,3}", "a{1", "x{a}", "{2}", "a{01}", "a{1,0}", "a{1001}", "a{1000}", "(?:a{40}){30}", "(?:a{2}){3}")}, counted, 45, nil, abc),
		"anchors":  mk([]func() string{anch, lit, lit, atomOf(".", "\\w", "\\s")}, greedy, 25, func() string { return pick("", "", "(?m)") }, anchText),
		"flags":    mk(flagAtoms, []string{"*", "+", "?", "*?", "+?", "{2}"}, 30, flags, flagText),
		"groups":   mk([]func() string{lit, atomOf("()", "(?:)", "(a*)", "(a|)", "(|a)", "(?P<n>a)", "(?<m>b+)", "(a*)*", "(a*)+", "(a|b)*", "(?:a|(b))*", "((a)|b)+", "(a?)?", "((a*)b*)*")}, []string{"*", "+", "?", "*?", "{2}", "{0,2}"}, 30, nil, abc),
		"foldna":   mk(foldAtoms, greedy, 20, func() string { return pick("(?i)", "(?i)", "(?i)", "") }, foldText),
		"nonascii": mk(nonascii, greedy, 25, func() string { return pick("", "", "(?i)", "(?s)") }, naText),
	}
}

var curatedInvalid = []string{"(", ")", "[", "]", "[a", "a**", "a++", "a*+", "a?+", "(?", "(?i", "(?z)", "(?=a)", "(?!a)", "(?<=a)", "(?<!a)", "(?>a)", "(?#c)", "(?P<>a)", "(?<1>a)", "(?P<a>x)(?P<a>y)", "(?P=a)", "\\", "\\1", "\\8", "\\k", "\\C", "\\Z", "\\G", "\\c", "\\e", "\\h", "\\u0041", "\\N{x}", "\\X", "\\y", "\\q", "[z-a]", "[\\b]", "[[:foo:]]", "[:alpha:]", "\\p", "\\p{", "\\p{Foo}", "\\pX", "\\x", "\\x{}", "\\x{110000}", "\\x{D800}", "\\xG", "a{3,1}", "a{1001}", "(?:a{1000}){1000}", "x{1,1001}", "*", "+a", "?", "|*", "(*)", "^*", "$+", "\\b*", "{1}", "a{", "a{}", "a{,1}", "}", "(?i)*", "(?)", "(?-)", "(?i-)", "(?--i)", "[^]", "[]", "a|*", "(?:)*", "a{1}{2}", "a{1}*", "a*{2}", "a???", "\\Q", "\\E", "[a-\\d]", "[\\d-z]", "[--z]", "(?P<n-x>a)", "(?<é>a)", "[[=a=]]", "[[.a.]]", "\\<", "\\>", "\\z*", "a{2}?+", "(?u)a", "(?x)a", "(?R)", "[\\p{Greek}-z]", "\\p{greek}", "\\p{Script=Greek}", "\\p{sc=Greek}", "\\p{Letter}", "\\_", "\\ ", "\\é"}

func randomJunk() string {
	al := []string{"a", "b", "(", ")", "[", "]", "{", "}", "*", "+", "?", "|", "\\", "^", "$", ".", "-", ",", ":", "1", "2", "0", "?", "i", "<", ">", "P", "=", "p", "x", "Q", "d"}
	n := 1 + r.Intn(9)
	var b strings.Builder
	for i := 0; i < n; i++ {
		b.WriteString(pick(al...))
	}
	return b.String()
}

// Constructs on which the small engine is known to differ from Go.
var smallDiffers = []string{"(?:a{2}){501}", "(?:a{40}){30}", "a{2}{3}", "a{01}", "(?:a{32}){32}"}

// quote writes s as a Zig string literal.
func quote(s string) string {
	var b strings.Builder
	b.WriteByte('"')
	for _, c := range []byte(s) {
		switch {
		case c == '"' || c == '\\':
			b.WriteByte('\\')
			b.WriteByte(c)
		case c >= ' ' && c < 0x7f:
			b.WriteByte(c)
		default:
			fmt.Fprintf(&b, "\\x%02x", c)
		}
	}
	b.WriteByte('"')
	return b.String()
}

func row(w *bufio.Writer, p, t string) {
	fmt.Fprintf(w, "    .{ .pattern = %s, .text = %s", quote(p), quote(t))
	re, err := regexp.Compile(p)
	if err != nil {
		fmt.Fprintf(w, ", .groups = null, .rejection = %s },\n", quote(err.(*syntax.Error).Code.String()))
		return
	}
	var flat []string
	for _, m := range re.FindAllStringSubmatchIndex(t, -1) {
		for _, v := range m {
			flat = append(flat, strconv.Itoa(v))
		}
	}
	fmt.Fprintf(w, ", .groups = %d, .all = &.{%s} },\n", re.NumSubexp(), list(flat))
}

func list(v []string) string {
	if len(v) == 0 {
		return ""
	}
	return " " + strings.Join(v, ", ") + " "
}

func main() {
	cats := categories()
	w := bufio.NewWriter(os.Stdout)
	defer w.Flush()
	fmt.Fprint(w, header)
	for _, name := range []string{"basic", "posix", "uniprop", "octal", "lazy", "counted", "anchors", "flags", "groups", "foldna", "nonascii"} {
		for i := 0; i < 120; i++ {
			p, al := cats[name]()
			t := text(al)
			if r.Intn(3) == 0 {
				t += text(al)
			}
			row(w, p, t)
		}
	}
	for _, p := range curatedInvalid {
		row(w, p, text([]string{"a", "b", "1", "-", "{", "x", "(", "*"}))
	}
	for i := 0; i < 200; i++ {
		row(w, randomJunk(), text([]string{"a", "b", "1", "-", "{", "x", "(", "*"}))
	}
	for i := 0; i < 150; i++ {
		p := pick(".", "a.b", "[^a]", "\\W", ".+", "a", "\\x{FFFD}", "[^a]*b", "(.)(.)", "\\b.", "$", "\\S+")
		row(w, p, text([]string{"a", "b", "\xff", "\x80", "\xc3", "é", "\xe4\xb8", "\xed\xa0\x80", " "}))
	}
	for _, p := range smallDiffers {
		row(w, p, "aaaa")
	}
	fmt.Fprintln(w, "};")
}

const header = `//! Go's answers for patterns and texts of every construct: the number of
//! groups of the pattern, or null when Go rejects it, and the submatch offsets
//! of all matches, ` + "`FindAllStringSubmatchIndex`" + `. Generated, do not edit:
//!
//!     cd tools/regex_corpus && go run . > ../../src/library/regex_corpus.zig

pub const Case = struct {
    pattern: []const u8,
    text: []const u8,
    groups: ?u32,
    /// ` + "`2 * (groups + 1)`" + ` offsets for each match, -1 for a group that did not
    /// take part.
    all: []const i64 = &.{},
    /// Why Go rejects the pattern, the syntax.ErrorCode.
    rejection: []const u8 = "",
};

pub const cases = [_]Case{
`
