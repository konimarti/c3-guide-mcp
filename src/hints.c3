module c3guide::hints;
import c3guide::tools, c3guide::util, c3guide::corpus, c3guide::outline;
import c3::parser, c3::lexer;
import std::collections::list, std::sort;

// Two things the compiler's message alone does not give a model:
//  - hints:   what the error means in C3 0.8 and where the answer is (a stdlib signature, a release note)
//  - rewrite: the mechanical 0.7 -> 0.8 syntax changes, applied to the code

const sz MAX_ERRORS_HINTED = 5;

// needle: part of the compiler's message. require: when set, that text must also appear in the compiler's
// output (which echoes the source line), so a generic message only gets the hint when the old syntax is there.
struct StaticHint
{
	String needle;
	String require;
	String hint;
}

const StaticHint[*] STATIC_HINTS = {
	{ "cannot be used with arch/os", "", "A library lists the platforms it supports in a `targets` map of its manifest.json: add this platform, e.g. `\"targets\": { \"linux-x64\": {} }`. c3c 0.8.5 requires the map; 0.8.6 does not, so the same library can pass with one compiler and fail with the other." },
	{ "A valid member name was expected here", "?", "A struct field cannot be optional (`T? name;`). Optionals are for return values and local variables: keep the value and a `bool` for \"is set\" in the struct, or return `T?` from a function." },
	{ "is a keyword and not an expression", "??", "`??` needs a value on its right, not `continue`, `return` or `break`. Give a default, `int x = f() ?? 0;`, or leave before using it: `int? v = f(); if (catch v) continue;` (after that `v` is a plain int), or `if (catch err = f()) { return; }`." },
	{ "Expected ')'", "catch AND ||", "A `catch` cannot be combined with `||` or `&&` in one condition: `if (catch err = f()) { ... }` stands alone. Handle the error in its own `if`, then test the other condition." },
	{ "'@private' modifiers are ignored for method declarations", "", "`@private` has no effect on a method: it is visible wherever its type is. For module-private code use a free function, `fn int helper(Cat* c) @private`." },
	{ "must use '{ }'", "", "C3 0.8: an `if` with an `else` needs braces on both branches: `if (c) { a(); } else { b(); }`." },
	{ "This doesn't seem to be a valid literal", "", "C3 0.8 removed the `i64`/`u8` style literal suffixes: use `5L`, `5UL` or a cast, `(long)5`." },
	{ "Expected a type here", "isz", "`isz` is `sz` since 0.8 (`usz` is unchanged). `c3_check` rewrites it when it gets the code as `code`." },
	{ "Expected a type here", "float128", "`float128` was removed in c3c 0.8.7: use `double`, or `int128` / `uint128` when the width of the value matters." },
	{ "Expected ';'", "$typeof(", "`$typeof(x)` is spelled `$Typeof(x)` where a type is expected (`$Typeof(x) y = 4;`)." },
	{ "A type name was expected here", "!", "Optionals are written `int?` (not `int!`) since 0.8: `fn int? f()`, `int? x = f();`." },
	{ "did you forget 'const'", "fault ", "Fault declarations are `faultdef A, B;` since 0.8 (`fault E { A }` is gone). Use them as `A?` or `return A~;`." },
	{ "An expression was expected", "(<", "Generics use braces since 0.7: `List{int}`, not `List(<int>)`." },
	{ "A type name was expected, but this looks a variable or function name", "def ", "`def` is `alias` since 0.7: `alias Foo = int;`." },
	{ "not a known valid attribute name", "@require(", "Contracts are not attributes: write them in a doc comment above the function, `<* @require x > 0 *>`." },
	{ "not a known valid attribute name", "@ensure(", "Contracts are not attributes: write them in a doc comment above the function, `<* @ensure return > 0 *>`." },
	{ "Expected a ':' before the description", "", "In a contract the description follows a colon: `@param x : \"what it is\"`, `@require x > 0 : \"must be positive\"`." },
	{ "It is not possible to cast from", "?'", "An optional is not a plain value: `x ?? default`, `x!!` (panics), `if (try v = f()) { ... }`, or return `T?` and call `f()!` (rethrow)." },
	{ "was expected for the parameter '$Type'", "", "`mem::alloc(Type)` takes a type, not a size: `mem::alloc(int)`, `mem::alloc_array(int, n)`, or `mem::malloc(bytes)`." },
	{ "You cannot cast 'String' to 'Allocator'", "", "A String is an immutable view. The allocating functions take an allocator first (`s.concat(mem, other)`), the `t`-prefixed ones use the temp allocator (`s.tconcat(other)`); use `DString` to build text." },
};

const String[*] OLD_PROPERTIES = { "sizeof", "alignof", "nameof", "max", "min", "elements", "associated", "lookup", "kindof", "typeid", "qnameof", "extnameof" };

// First 'quoted' word of a compiler message, "" when there is none.
fn String quoted(String msg)
{
	sz a = msg.index_of("'") ?? msg.len;
	if (a >= msg.len) return "";
	String rest = msg[a + 1..];
	sz b = rest.index_of("'") ?? rest.len;
	return b >= rest.len ? "" : rest[:b];
}

fn bool is_name(String s)
{
	if (s.len == 0 || s.len > 80) return false;
	foreach (c : s) if (!(c >= 'a' && c <= 'z') && !(c >= 'A' && c <= 'Z') && !(c >= '0' && c <= '9') && c != '_' && c != ':' && c != '.') return false;
	return true;
}

fn String static_hint(String msg, String output)
{
	foreach (h : STATIC_HINTS)
	{
		if (!msg.contains(h.needle)) continue;
		bool all = true;
		if (h.require.len > 0) foreach (part : h.require.tsplit(" AND ")) if (!output.contains(part)) all = false;   // every part must be there
		if (!all) continue;
		return string::tformat("  %s\n", h.hint);
	}
	return "";
}

// Is `name` in the compiler's own list of type properties (`size`, `max`, `inf`, `nan`, `len`...)?
fn bool is_type_property(String name)
{
	foreach (&e : corpus::entries)
	{
		if (e.kind != "list" || e.title != "type-properties") continue;
		foreach (line : e.body.tsplit("\n")) if (line == name) return true;
	}
	return false;
}

fn String hint_for(String msg, String output)
{
	String fixed = static_hint(msg, output);
	if (fixed.len > 0) return fixed;
	String name = quoted(msg);
	String old = tools::legacy_note(name);   // `$sizeof`, `$vacount`...: the one table of names that were replaced
	if (old.len > 0) return string::tformat("  %s", old);
	if (msg.contains("Did you mean")) return "";   // the compiler already names the fix
	String marker = "member or method '";
	sz m = msg.index_of(marker) ?? msg.len;
	if (m < msg.len)
	{
		name = quoted(msg[m + marker.len - 1..]);   // the member, not the type before it
		// an old property name, or one the compiler lists today (`double.inf` is `double::inf`)
		bool property = is_type_property(name);
		foreach (p : OLD_PROPERTIES) if (name == p) property = true;
		if (property)
		{
			bool fixable = false;
			foreach (pair : PROPERTY_RENAMES) if (pair[0] == name) fixable = true;
			return string::tformat("  Type properties are written with `::` since 0.8 (`int::size`, `Foo::name`, `int::max`, `double::inf`), not `.%s`.%s c3_search scope=syntax lists them (type-properties).\n", name, fixable ? " `c3_check` rewrites it when it gets the code as `code`." : "");
		}
	}
	// 'x' could not be found / has no member 'x': the name is often a guessed stdlib function
	if (!is_name(name) || !(msg.contains("could not be found") || msg.contains("member or method") || msg.contains("field or method") || msg.contains("is not a function")))
	{
		return "";
	}
	foreach (t : BUILTIN_TYPES) if (t == name) return "";
	// `free`, `init`, `len`: dozens of methods of that name say nothing about the one that was meant
	if (!name.contains("::") && tools::exact_matches(name) > 3) return "";
	// when the compiler itself proposes a name, the signature of that name is the useful answer
	String proposed = quoted_after(msg, "perhaps want '");
	String s = tools::symbol_reply(is_name(proposed) ? proposed : name);   // the reply itself, without the notes c3_lookup adds
	// a name that is not in the stdlib and has no close name is the user's own: say nothing
	if (s.contains("does not exist") && !s.contains("Similar names") && !s.contains("Symbols matching")) return "";
	return string::tformat("  c3_lookup '%s':\n%s\n", is_name(proposed) ? proposed : name, compact(s));
}

// The word between the quotes right after `marker`, "" when the marker is absent.
fn String quoted_after(String msg, String marker)
{
	sz at = msg.index_of(marker) ?? msg.len;
	if (at >= msg.len) return "";
	return quoted(msg[at + marker.len - 1..]);
}

const int HINT_ENTRIES = 3;

// What a hint needs from a c3_lookup reply: where the name went (similar names, a rename in the release notes)
// and the first signatures. Not the doc comments, and not the sentence repeating the question.
fn String compact(String reply)
{
	DString out = dstring::temp();
	int entries = 0;
	bool listing = false;      // true once the entries start
	bool exact = false;        // an exact hit: "### title (loc)", then the signature unindented; a list: title, then an indented signature
	bool want_signature = false;
	foreach (line : reply.tsplit("\n"))
	{
		if (line.contains(" does not exist in the standard library")) continue;
		if (line.starts_with("Symbols matching")) { listing = true; continue; }
		if (!listing && line.starts_with("### ")) { listing = true; exact = true; }
		if (!listing)
		{
			if (line.trim().len > 0) out.appendf("  %s\n", line);   // similar names, release notes
			continue;
		}
		if (line.trim().len == 0) continue;
		bool title = exact ? line.starts_with("### ") : !line.starts_with(" ");
		if (title)
		{
			if (entries >= HINT_ENTRIES) break;
			entries++;
			sz loc = line.index_of("  (") ?? line.len;   // the file and line are not needed to pick a name
			out.appendf("  %s\n", exact ? line[4:loc - 4] : line[:loc]);
			want_signature = true;
		}
		else if (want_signature)
		{
			out.appendf("    %s\n", line.trim());
			want_signature = false;
		}
	}
	return util::clip(out.str_view(), 900);
}

<*
 Hints for the first few `error:` lines of the compiler output, "" when there are none.
*>
fn String diagnostics(String compiler_output)
{
	DString out = dstring::temp();
	String[5] seen;
	int n = 0;
	foreach (line : compiler_output.tsplit("\n"))
	{
		sz at = line.index_of(": error: ") ?? line.len;
		bool warning = false;
		if (at >= line.len)
		{
			at = line.index_of(": warning: ") ?? line.len;   // a warning gets a hint only when the table has one for it
			warning = true;
		}
		if (at >= line.len || n >= MAX_ERRORS_HINTED) continue;
		String msg = line[at + (warning ? 11 : 9)..];
		bool dup = false;
		for (int i = 0; i < n; i++) if (seen[i] == msg) dup = true;
		if (dup) continue;
		seen[n++] = msg;
		String h = warning ? static_hint(msg, compiler_output) : hint_for(msg, compiler_output);
		if (h.len > 0) out.append(h);
	}
	if (out.len() == 0) return "";
	return util::clip(string::tformat("\nHints:\n%s", out.str_view()), 2400);
}

// ---------------------------------------------------------------- 0.7 -> 0.8 rewrites

const String[*] BUILTIN_TYPES = { "bool", "char", "ichar", "short", "ushort", "int", "uint", "long", "ulong", "int128", "uint128", "sz", "usz", "iptr", "uptr", "float", "double", "float16", "bfloat16", "typeid", "String" };
const String[2][*] PROPERTY_RENAMES = { { "sizeof", "size" }, { "alignof", "alignment" }, { "nameof", "name" }, { "max", "max" }, { "min", "min" } };

struct Rewrite
{
	String code;
	int count;
	String notes;
}

fn void note(DString* notes, String what)
{
	String s = notes.str_view();
	if (s.contains(what)) return;
	if (notes.len() > 0) notes.append(", ");
	notes.append(what);
}

struct Edit
{
	sz start;
	sz end;
	String text;
	String what;   // for the notes
}

// The code with the edits made. They do not overlap.
fn String apply(String code, Edit[] edits)
{
	sort::quicksort(edits, fn int(Edit a, Edit b) => (int)(a.start - b.start));
	DString out = dstring::temp();
	sz at = 0;
	foreach (e : edits)
	{
		out.append(code[at:e.start - at]);
		out.append(e.text);
		at = e.end;
	}
	out.append(code[at..]);
	return out.str_view();
}

struct Span
{
	sz start;
	sz end;
}

// The part of the source a node stands for.
fn Span span_of(ParseResult* r, uint first_tok, uint last_tok)
{
	lexer::Token first = r.toks.tok(first_tok);
	lexer::Token last = r.toks.tok(last_tok);
	return { first.offset, last.offset + last.len };
}

struct ErrorSpans
{
	ParseResult* r;
	List{Span} spans;
}

fn bool find_errors(Ast* ast, NodeId id, any ctx)
{
	ErrorSpans* e = (ErrorSpans*)ctx.ptr;
	Node* n = ast.node(id);
	if (!n.kind.is_error()) return true;
	e.spans.push(span_of(e.r, n.first_tok, n.last_tok));
	return false;
}

// Does the code declare a variable, parameter or member called `isz`? Where `isz` is meant as a type, the parser makes
// none of these out of it.
fn bool declares_isz(ParseResult* r)
{
	foreach (i, n : r.ast.nodes)
	{
		NodeId[] kids = r.ast.children((NodeId)i);
		if (n.kind == GLOBAL_DECL)   // the type, the initializer, then the names
		{
			foreach (k, kid : kids) if (k >= 2 && r.toks.text_at(r.ast.node(kid).tok) == "isz") return true;
			continue;
		}
		if (r.toks.text_at(n.tok) != "isz") continue;
		switch (n.kind)
		{
			case VAR_DECL:
			case MEMBER:
				return true;
			case PARAM:   // `f(isz n)` reads as a parameter `isz` without a type
				if (kids.len > 0 && kids[0] != parser::NONE) return true;
			case IDENT:   // a `foreach` variable with its type
				if (n.lhs != parser::NONE) return true;
			default:
				break;
		}
	}
	return false;
}

// `isz`, `$vacount` and `$vasplat` are single words, found in the tokens: code with them often does not parse. A change
// is kept only where the changed code parses.
fn String rewrite_words(String code, bool isz_is_a_name, DString* notes, int* count)
{
	ParseResult old = parser::parse(mem, code);
	defer old.free();
	List{Edit} edits;
	edits.init(tmem);
	lexer::TokenType before = EOF;
	for (uint i = 0; i < old.toks.len(); i++)
	{
		lexer::Token t = old.toks.tok(i);
		if (t.type == IDENT && t.text == "isz" && before != DOT && !isz_is_a_name) edits.push({ t.offset, t.offset + t.len, "sz", "isz -> sz" });
		if (t.type == CT_IDENT && t.text == "$vacount") edits.push({ t.offset, t.offset + t.len, "$vaarg.len", "$vacount -> $vaarg.len" });
		if (t.type == CT_IDENT && t.text == "$vasplat") edits.push({ t.offset, t.offset + t.len, "...$vaarg", "$vasplat -> ...$vaarg" });
		before = t.type;
	}
	if (edits.len() == 0) return code;

	ParseResult fixed = parser::parse(mem, apply(code, edits.array_view()));
	defer fixed.free();
	ErrorSpans errors = { .r = &fixed };
	errors.spans.init(tmem);
	parser::walk(&fixed.ast, fixed.ast.root, &find_errors, &errors);
	// not every error leaves a node behind
	foreach (err : fixed.errors) if ((sz)err.tok < fixed.toks.len()) errors.spans.push(span_of(&fixed, err.tok, err.tok));
	List{Edit} kept;
	kept.init(tmem);
	sz shift = 0;   // how far the edits before this one moved it
	foreach (e : edits)
	{
		sz at = e.start + shift;
		shift += e.text.len - (e.end - e.start);
		bool broken = false;
		foreach (span : errors.spans) if (at < span.end && at + e.text.len > span.start) broken = true;
		if (broken) continue;
		kept.push(e);
		note(notes, e.what);
		*count += 1;
	}
	return apply(code, kept.array_view());
}

struct TreeRewrite
{
	ParseResult* r;
	List{Edit} edits;
	DString* notes;
	int* count;
}

// `$sizeof(x)` / `$alignof(x)`: only the text around `x` changes, so what is inside is rewritten on its own.
fn void rewrite_operator(TreeRewrite* w, Ast* ast, NodeId id)
{
	NodeId[] kids = ast.children(id);
	Node* n = ast.node(id);
	if (kids.len != 2 || kids[0] == parser::NONE || kids[1] == parser::NONE) return;
	String name = w.r.toks.text_at(ast.node(kids[0]).tok);
	if (name != "$sizeof" && name != "$alignof") return;
	if (n.last_tok < n.tok + 2 || w.r.toks.type_at(n.tok) != LPAREN || w.r.toks.type_at(n.last_tok) != RPAREN) return;
	Span call = span_of(w.r, n.first_tok, n.last_tok);
	String prop = name == "$sizeof" ? "size" : "alignment";
	// `$sizeof(x)` took a type or an expression; `T::size` needs a type
	bool is_type = ast.kind(kids[1]).is_type();
	// `T::size` takes the type without grouping parentheses, `$Typeof(x)` the expression as written
	Node* arg = ast.node(kids[1]);
	Span inner = is_type ? span_of(w.r, arg.first_tok, arg.last_tok) : span_of(w.r, n.tok + 1, n.last_tok - 1);
	String what = string::tformat("%s(T) -> T::%s", name, prop);
	w.edits.push({ call.start, inner.start, is_type ? "" : "$Typeof(", what });
	w.edits.push({ inner.end, call.end, string::tformat("%s::%s", is_type ? "" : ")", prop), what });
	note(w.notes, what);
	*w.count += 1;
}

// `T.sizeof` and the other type properties: a type on the left is what the parser made of it (`x.max` is a value).
fn void rewrite_property(TreeRewrite* w, Ast* ast, NodeId id)
{
	Node* n = ast.node(id);
	if (n.lhs == parser::NONE || n.rhs == parser::NONE || !ast.kind(n.lhs).is_type() || w.r.toks.type_at(n.tok) != DOT) return;
	if (ast.node(n.lhs).last_tok + 1 != n.tok) return;   // `(Foo).sizeof`: the `)` is no part of the type
	String prop = w.r.toks.text_at(ast.node(n.rhs).tok);
	foreach (pair : PROPERTY_RENAMES)
	{
		if (pair[0] != prop) continue;
		Span left = span_of(w.r, ast.node(n.lhs).first_tok, ast.node(n.lhs).last_tok);
		w.edits.push({ left.end, span_of(w.r, n.first_tok, n.last_tok).end, string::tformat("::%s", pair[1]), "" });
		note(w.notes, string::tformat(".%s -> ::%s", pair[0], pair[1]));
		*w.count += 1;
		return;
	}
}

// The changes that need to know what the code is. What the parser could not read is left alone.
fn bool find_old_syntax(Ast* ast, NodeId id, any ctx)
{
	TreeRewrite* w = (TreeRewrite*)ctx.ptr;
	NodeKind kind = ast.kind(id);
	if (kind.is_error()) return false;
	if (kind == CALL) rewrite_operator(w, ast, id);
	if (kind == MEMBER_ACCESS) rewrite_property(w, ast, id);
	return true;
}

fn String rewrite_tree(String code, DString* notes, int* count)
{
	ParseResult r = parser::parse(mem, code);
	defer r.free();
	TreeRewrite w = { .r = &r, .notes = notes, .count = count };
	w.edits.init(tmem);
	parser::walk(&r.ast, r.ast.root, &find_old_syntax, &w);
	return apply(code, w.edits.array_view());
}

// `return io::EOF?;` -> `return io::EOF~;` (0.8 creates an optional with `~`). Only the exact shape `return`, a name, `?`, `;`
// outside strings, characters and comments: `return a ? b : c;` never has `?` straight after the name and before `;`.
fn String fault_returns(String code, int* count)
{
	DString out = dstring::temp();
	sz i = 0;
	while (i < code.len)
	{
		sz blank = util::skip_blank(code, i);   // whitespace and comments (nested, doc) are copied as they are
		if (blank > i)
		{
			out.append(code[i:blank - i]);
			i = blank;
			continue;
		}
		char c = code[i];
		if (c == '"' || c == '\'' || c == '`')   // string, character or raw string literal
		{
			bool plain;
			sz j = util::skip_literal(code, i, &plain);
			out.append(code[i:j - i]);
			i = j;
			continue;
		}
		bool word_start = (c.is_alpha() || c == '_') && (i == 0 || !(code[i - 1].is_alnum() || code[i - 1] == '_' || code[i - 1] == '$' || code[i - 1] == '@'));
		if (word_start && code[i..].starts_with("return") && i + 6 < code.len && (code[i + 6] == ' ' || code[i + 6] == '\t'))
		{
			sz j = i + 6;
			while (j < code.len && (code[j] == ' ' || code[j] == '\t')) j++;
			sz name = j;
			while (j < code.len && (code[j].is_alnum() || code[j] == '_' || code[j] == ':')) j++;
			sz q = j;
			while (q < code.len && (code[q] == ' ' || code[q] == '\t')) q++;
			if (j > name && code[j - 1] != ':' && j < code.len && code[j] == '?' && j + 1 < code.len)
			{
				sz e = j + 1;
				while (e < code.len && (code[e] == ' ' || code[e] == '\t')) e++;
				if (e < code.len && code[e] == ';')
				{
					out.append(code[i:j - i]);
					out.append("~");
					*count += 1;
					i = j + 1;
					continue;
				}
			}
		}
		out.append(c);
		i++;
	}
	return out.str_view();
}

// The conditions of `@require` and `@ensure`: each is rewritten as the arguments of a call.
fn String rewrite_contracts(String code, DString* notes, int* count)
{
	const String HEAD = "fn void f() { f(";
	const String TAIL = "); }";
	ParseResult r = parser::parse(mem, code);
	defer r.free();
	bool isz_is_a_name = declares_isz(&r);
	List{outline::ContractCode} parts;
	parts.init(tmem);
	foreach (t : r.toks.all) if (t.type == CONTRACT && !t.unterminated) outline::contract_code(code, t.text, &parts);
	List{Edit} edits;
	edits.init(tmem);
	foreach (part : parts)
	{
		if (!part.expression) continue;
		String old = code[part.start:part.end - part.start];
		// `return` is the result in `@ensure` and a keyword outside the comment: it stands in as a name `old` does not have
		String result = "retur_";
		while (old.contains(result)) result = string::tformat("%s_", result);
		String source = string::tformat("%s%s%s", HEAD, old.treplace("return", result), TAIL);
		String changed = rewrite_tree(rewrite_words(source, isz_is_a_name, notes, count), notes, count);
		if (changed == source) continue;
		edits.push({ part.start, part.end, changed[HEAD.len:changed.len - HEAD.len - TAIL.len].treplace(result, "return"), "" });
	}
	return apply(code, edits.array_view());
}

<*
 Apply the mechanical C3 0.7 -> 0.8 changes outside strings and comments:
 `T.sizeof` -> `T::size` (also alignof, nameof, max, min), `$sizeof(T)` -> `T::size`, `$alignof(T)`,
 `isz` -> `sz`, `$vacount` -> `$vaarg.len`, `$vasplat` -> `...$vaarg`.
 `isz` is not a type in 0.8, so code that uses it does not parse as a whole: it goes first, then the rest is
 read from the tree of the repaired code. What the parser still cannot read is left alone.
*>
fn Rewrite rewrite(String code)
{
	DString notes = dstring::temp();
	int total = 0;
	// `return FAULT?;` does not parse in 0.8 (the tree has no node for it): a text pass, before the tree is read
	int faults = 0;
	code = fault_returns(code, &faults);
	if (faults > 0)
	{
		note(&notes, "return FAULT?; -> return FAULT~;");
		total += faults;
	}
	ParseResult before = parser::parse(mem, code);
	bool isz_is_a_name = declares_isz(&before);
	before.free();
	code = rewrite_words(code, isz_is_a_name, &notes, &total);
	code = rewrite_tree(code, &notes, &total);
	code = rewrite_contracts(code, &notes, &total);
	return { code, total, notes.str_view() };
}
