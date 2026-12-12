module c3guide::test::outline;
import c3guide::compiler, c3guide::proc;
import c3guide::ts, c3guide::outline, c3guide::tools, c3guide::check, c3guide::util, c3guide::test::support;
import std::collections::list, std::os::env, std::io, std::io::file, std::io::path, std::time::clock;

const String SAMPLE = `module demo::shapes;
import std::io;

<* Area of a circle. @require r >= 0 *>
fn double circle_area(double r) => 3.14159 * r * r;

struct Point { int x; int y; }
enum Color : int { RED, GREEN }
faultdef BAD_INPUT;
macro @twice(#e) { return #e * 2; }
fn int Point.sum(&self) => self.x + self.y;
const int LIMIT = 10;
alias Pt = Point;
fn void main() { int local = 1; io::printn(local); }
`;

fn void lists_top_level_declarations_with_lines() @test
{
	String o = outline::outline_source(SAMPLE);
	assert(o.contains("5    fn double circle_area(double r)"), "line of the declaration, not of its doc comment: %s", o);
	assert(o.contains("-- Area of a circle."), "doc comment: %s", o);
	assert(o.contains("fn int Point.sum(&self)"), "method keeps its receiver: %s", o);
	assert(o.contains("struct Point") && o.contains("enum Color : int") && o.contains("faultdef BAD_INPUT"), "%s", o);
	assert(o.contains("macro @twice(#e)") && o.contains("const int LIMIT") && o.contains("alias Pt = Point"), "%s", o);
	assert(!o.contains("local"), "locals are not top-level: %s", o);
	String g = outline::outline_source("module m <Key, Value>;\nfn int f() => 1;\n");
	assert(g.contains("module m <Key, Value>") && g.contains("fn int f()") && !g.contains("=>"), "%s", g);
	assert(!o.contains("import"), "imports are not listed: %s", o);
}

fn void outlines_a_project_and_a_file() @test
{
	String own = outline::outline_path("src");
	assert(own.contains("check.c3") && own.contains("fn String c3_check("), "%s", own);
	assert(!own.contains("vendor"), "%s", own);
	String one = outline::outline_path("src/outline.c3");
	assert(one.contains("fn String outline_path("), "%s", one);
	String small = outline::outline_path("src/util.c3");
	assert(small.contains("fn String clip("), "%s", small);
	assert(outline::outline_path("nope.txt").contains("must be"));
	assert(outline::outline_path("src").len <= 6 * 1024 + 128, "capped");
}

fn Path project_dir() @local => proc::scratch_dir()!!;

fn void a_long_project_is_cut_and_says_so() @test
{
	Path dir = project_dir();
	defer (void)path::rmtree(dir);
	String root = (String)dir;
	support::sh(string::tformat("mkdir -p '%s/src'; for i in $(seq 1 60); do for j in $(seq 1 12); do echo \"fn int f${i}_${j}(int value) => value;\"; done > \"%s/src/m$i.c3\"; done", root, root));
	String o = outline::outline_path(root);
	assert(o.contains("more files not shown") && o.len <= 6 * 1024 + 128, "%d bytes: %s", (int)o.len, util::clip(o, 300));
}

fn void links_and_big_files_cannot_exhaust_the_outline() @test
{
	Path dir = project_dir();
	defer (void)path::rmtree(dir);
	String root = (String)dir;
	support::sh(string::tformat("mkdir -p '%s/src/a' && echo 'fn void ok() {}' > '%s/src/a/ok.c3' && ln -s .. '%s/src/a/loop' && ln -s . '%s/src/self' && head -c 1200000 /dev/zero | tr '\\\\0' 'a' > '%s/src/big.c3'", root, root, root, root, root));
	Clock t = clock::now();
	String o = outline::outline_path(root);
	long ms = (long)t.to_now() / 1_000_000;
	assert(ms < 3000 && !o.contains("loop") && !o.contains("self/"), "%d ms: %s", (int)ms, o);
	assert(o.contains("fn void ok()") && o.contains("big.c3") && o.contains("skipped"), "%s", o);
}

fn void a_file_that_is_not_utf8_gives_a_valid_reply() @test
{
	Path dir = project_dir();
	defer (void)path::rmtree(dir);
	String root = (String)dir;
	support::sh(string::tformat("printf 'fn void h\\377\\376() {}\\n<* doc \\342\\202 *>\\nfn void k() {}\\n' > '%s/bad.c3'", root));
	String o = outline::outline_path(string::tformat("%s/bad.c3", root));
	assert(support::valid_utf8(o) && o.contains("fn void k()"), "%s", o);
	assert(util::sanitize_utf8("a\xFFb\xE2\x82") == "a?b??", "a lone lead and a truncated sequence");
	assert(util::sanitize_utf8("h\xC3\xA9llo \U0001F980") == "h\xC3\xA9llo \U0001F980", "valid text is untouched");
	assert(util::sanitize_utf8("\xC0\x80") == "??" && util::sanitize_utf8("\xED\xA0\x80") == "???", "overlong and surrogate forms");
}

fn void a_very_deep_expression_does_not_crash_the_rewrite() @test
{
	DString code = dstring::temp();
	code.append("fn void main() { x = ");
	for (int i = 0; i < 11000; i++) code.append_char('!');
	code.append("a; }");
	String r = check::c3_check(code.str_view());
	assert(r.len > 0, "survived");
	String n = check::c3_check("usz n = $sizeof($sizeof($sizeof($sizeof($sizeof($sizeof($sizeof($sizeof($sizeof($sizeof($sizeof($sizeof($sizeof($sizeof($sizeof($sizeof($sizeof($sizeof(int))))))))))))))))));");
	assert(n.len > 0, "survived deep nesting of the old form");
}

// The .c3 files under `dir` that the vendored grammar does not parse cleanly, as paths relative to `dir`.
// This is what tells you whether the grammar has caught up with a c3c release.
fn String[] unparsed_files(String dir)
{
	List{String} files;
	files.init(tmem);
	Path? p = path::new(tmem, dir);
	if (catch p) return {};
	outline::collect(p, &files, 0);
	TSParser* parser = ts::ts_parser_new();
	defer ts::ts_parser_delete(parser);
	ts::ts_parser_set_language(parser, ts::tree_sitter_c3());
	List{String} bad;
	bad.init(tmem);
	foreach (f : files)
	{
		char[]? data = file::load_temp(f);
		if (catch data) continue;
		TSTree* tree = ts::ts_parser_parse_string(parser, null, data.ptr, (uint)data.len);
		defer ts::ts_tree_delete(tree);
		if (!ts::ts_node_has_error(ts::ts_tree_root_node(tree))) continue;
		bad.push(f.starts_with(dir) ? f[dir.len..].trim("/") : f);
	}
	return bad.array_view();
}

struct KnownUnparsed
{
	String file;        // relative to lib/std
	String construct;   // what the vendored grammar does not understand
	String since;       // the c3c release it was found with
}

// Standard library files the vendored grammar (tree-sitter-c3 v0.13.1) cannot parse yet. The test below fails for any OTHER
// file, and fails when a listed file does parse (the grammar caught up: delete its entry here). See MAINTAINING.md, "grammar".
const KnownUnparsed[*] KNOWN_UNPARSED = {
	{ "threads/thread.c3", "`$featdef NAME;` declaration (no grammar for it upstream)", "0.8.7" },
	{ "core/logging.c3", "`$featdef NAME;` declaration (no grammar for it upstream)", "0.8.7" },
	{ "core/mem.c3", "`$featdef NAME;` declaration (no grammar for it upstream)", "0.8.7" },
	{ "core/env.c3", "`$featdef NAME;` declaration (no grammar for it upstream)", "0.8.7" },
	{ "core/allocators/temp_allocator.c3", "`$featdef NAME;` declaration (no grammar for it upstream)", "0.8.7" },
	{ "_nolibc/nolibc.c3", "`$featdef NAME;` declaration (no grammar for it upstream)", "0.8.7" },
	{ "gfx/gfx.c3", "`$featdef NAME;` declaration (no grammar for it upstream)", "0.8.7" },
	{ "crypto/argon2.c3", "`$featdef NAME;` declaration (no grammar for it upstream)", "0.8.7" },
};

// the smallest program with it: while this stays incomplete, the entry above is needed
const String KNOWN_CONSTRUCT = "<* a flag *>\n$featdef MY_FLAG;\nfn void after() {}\n";

fn bool is_known(String f) @local
{
	foreach (k : KNOWN_UNPARSED) if (k.file == f) return true;
	return false;
}

fn void the_grammar_parses_the_stdlib_of_the_c3c_it_targets() @test
{
	// Run with C3_DIR=<the c3c install> (CI sets it). Skipped without it: there is no stdlib to read.
	String? dir = env::tget_var("C3_DIR");
	if (catch dir) return;
	String root = string::tformat("%s/lib/std", dir);
	String[] bad = unparsed_files(root);
	DString unknown = dstring::temp();
	int n = 0;
	foreach (f : bad) if (!is_known(f)) { n++; unknown.appendf("  %s\n", f); }
	assert(n == 0, "%d stdlib files do not parse with the vendored grammar and are not in KNOWN_UNPARSED: it has not caught up with this c3c. Keep the old grammar (git checkout vendor/) until it does, or see scripts/update_treesitter.py.\n%s", n, unknown.str_view());
	// a listed file that parses again: the grammar caught up, remove the entry
	foreach (k : KNOWN_UNPARSED)
	{
		bool still = false;
		foreach (f : bad) if (f == k.file) still = true;
		bool exists = file::is_file(string::tformat("%s/%s", root, k.file));
		assert(!exists || still, "%s parses now: remove it from KNOWN_UNPARSED (it was: %s, c3c %s)", k.file, k.construct, k.since);
	}
}

fn void the_known_unparsed_construct_is_still_unparsed() @test
{
	// without C3_DIR: the entry in KNOWN_UNPARSED is only right while this is incomplete
	assert(outline::outline_source(KNOWN_CONSTRUCT).contains("may be incomplete"), "the grammar parses `$featdef` now: remove the files with it from KNOWN_UNPARSED");
	assert(!outline::outline_source("macro int f() => $feat(WIN32 & X86_64);\nfn void after() {}\n").contains("incomplete"), "`$feat(A & B)` parses since tree-sitter-c3 v0.13.1");
	assert(!outline::outline_source("macro int f() => $feat(WIN32);\nfn void after() {}\n").contains("incomplete"), "the plain form must parse");
}

fn void a_file_the_grammar_rejects_is_marked_incomplete() @test
{
	String o = outline::outline_source("fn void ok() {}\nfn void broken( {{{ ;;; @@@\nfn void after() {}\n");
	assert(o.contains("may be incomplete") && o.contains("fn void ok()"), "%s", o);
	assert(!outline::outline_source("fn void ok() {}\n").contains("incomplete"));
}

fn void libraries_and_a_match_filter() @test
{
	Path dir = project_dir();
	defer (void)path::rmtree(dir);
	String root = (String)dir;
	// a .c3l library is a zip file of sources: one entry stored, one deflated
	support::sh(string::tformat("mkdir -p '%s/deps' && python3 -c \"import zipfile; z = zipfile.ZipFile('%s/deps/curl.c3l', 'w'); z.writestr('curl.c3', 'module curl;\\nfn int curl_easy_init() => 1;\\nfn void curl_free() {}\\n', zipfile.ZIP_STORED); z.writestr('sub/util.c3', 'module curl::util;\\nfn int helper(int x) => x;\\n' * 40, zipfile.ZIP_DEFLATED); z.writestr('README.md', 'x'); z.close()\"", root, root));
	String lib = outline::outline_path(string::tformat("%s/deps/curl.c3l", root));
	assert(lib.contains("curl.c3l!/curl.c3") && lib.contains("fn int curl_easy_init()") && lib.contains("fn int helper(int x)"), "%s", lib);
	assert(!lib.contains("README"), "only sources are listed: %s", lib);
	String found = outline::outline_path(string::tformat("%s/deps", root), "CURL_EASY");
	assert(found.contains("curl_easy_init") && !found.contains("curl_free") && !found.contains("helper"), "match is case-insensitive and filters: %s", found);
	assert(outline::outline_path(string::tformat("%s/deps", root), "no_such_function") == "no declarations found");
	String src = outline::outline_path("src/util.c3", "clip");
	assert(src.contains("fn String clip(") && !src.contains("utf8_boundary"), "%s", src);
}

const String ARCHIVE_SCRIPT = `
import sys, zipfile
root = sys.argv[1]
body = "fn void f() {}\n" * 60000                       # about 0.9 MB inflated, a few KB deflated
with zipfile.ZipFile(root + "/big.c3l", "w", zipfile.ZIP_DEFLATED) as z:
    for i in range(40):
        z.writestr("m%d.c3" % i, "module m%d;\n" % i + body)
with zipfile.ZipFile(root + "/dup.c3l", "w") as z:
    z.writestr("dup.c3", "module first;\nfn void one() {}\n")
    z.writestr("dup.c3", "module second;\nfn void two() {}\n")
with zipfile.ZipFile(root + "/many.c3l", "w") as z:
    for i in range(450):
        z.writestr("f%d.c3" % i, "fn void g%d() {}\n" % i)
`;

fn void archives_have_a_budget_and_say_what_they_skip() @test
{
	Path dir = project_dir();
	defer (void)path::rmtree(dir);
	String root = (String)dir;
	file::save(string::tformat("%s/make.py", root), ARCHIVE_SCRIPT)!!;
	support::sh(string::tformat("python3 '%s/make.py' '%s'", root, root));
	Clock t = clock::now();
	String big = outline::outline_path(string::tformat("%s/big.c3l", root), "no_such_declaration");   // nothing matches, so every entry is read
	long ms = (long)t.to_now() / 1_000_000;
	assert(big.contains("[stopped: the sources in this archive are over 8 MB]") && ms < 8000, "%d ms: %s", (int)ms, util::clip(big, 200));
	String dup = outline::outline_path(string::tformat("%s/dup.c3l", root));
	assert(dup.contains("fn void one()") && !dup.contains("fn void two()"), "the first of two entries with one name, once: %s", dup);
	String many = outline::outline_path(string::tformat("%s/many.c3l", root), "g449");
	assert(many.contains("more entries not read"), "a cut is announced: %s", many);
	String shown = outline::outline_path(string::tformat("%s/big.c3l", root));
	assert(shown.len <= 6 * 1024 + 128 && shown.contains("m0.c3"), "an archive's output is capped too: %d bytes", (int)shown.len);
}

fn void a_filter_does_not_hide_that_a_file_was_not_fully_read() @test
{
	String o = outline::outline_source("fn void alpha() {}\nfn void broken( {{{ ;;; @@@\n", "no_such_name");
	assert(o.contains("may be incomplete"), "%s", o);
	assert(outline::outline_source("fn void alpha() {}\n", "no_such_name") == "", "a clean file with no match is just empty");
}

const String LOOKUP_SRC = `module demo;
import std::io;

<* Add two numbers. *>
fn int add(int a, int b) => a + b;

struct Counter { int n; }
fn void Counter.bump(&self) { self.n = add(self.n, 1); }
fn int use_it(Counter* c, int add_me) { c.bump(); return add(add_me, 1); } // add in a comment
const int MAX_ADD = 10;
faultdef BAD_ADD, WORSE_ADD;
fn void main() { io::printn("add"); }
`;

fn Path lookup_project()
{
	Path dir = proc::scratch_dir()!!;
	String root = (String)dir;
	path::mkdir(path::new(tmem, string::tformat("%s/src", root))!!)!!;
	file::save(string::tformat("%s/project.json", root), "{ \"sources\": [\"src/**\"], \"targets\": { \"app\": { \"type\": \"executable\" } } }")!!;
	file::save(string::tformat("%s/src/a.c3", root), LOOKUP_SRC)!!;
	return dir;
}

fn void a_declared_name_is_what_the_declaration_declares() @test
{
	assert(outline::declared_name("fn int add(int a, int b)") == "add");
	assert(outline::declared_name("fn void Counter.bump(&self)") == "Counter.bump");
	assert(outline::declared_name("fn List{Type}* List{Type}.push(&self, Type v)") == "List{Type}.push");
	assert(outline::declared_name("struct Counter") == "Counter");
	assert(outline::declared_name("enum Status : int") == "Status");
	assert(outline::declared_name("const int MAX_ADD") == "MAX_ADD");
	assert(outline::declared_name("faultdef BAD_ADD, WORSE_ADD;").contains("WORSE_ADD"));
	assert(outline::name_rank("fn int add(int a, int b)", "add") == 0);
	assert(outline::name_rank("fn int Counter.bump(&self)", "bump") == 0);
	assert(outline::name_rank("fn int Counter.bump(&self)", "Counter.bump") == 0);
	assert(outline::name_rank("const int MAX_ADD", "add") == 1);
	assert(outline::name_rank("fn int use_it(Counter* c, int add_me)", "add") == 2);
}

fn void lookup_finds_declarations_by_name_best_first() @test
{
	Path dir = lookup_project();
	defer (void)path::rmtree(dir);
	int count;
	String scope;
	String r = outline::project_lookup((String)dir, "add", 10, &count, &scope);
	assert(count >= 1 && r.contains("src/a.c3:5  fn int add(int a, int b)") && r.contains("Add two numbers"), "%s", r);
	assert(!r.contains("use_it"), "a declaration that only has the name in a parameter is left out when the name is declared: %s", r);
	String m = outline::project_lookup((String)dir, "bump", 10, &count, &scope);
	assert(count == 1 && m.contains("Counter.bump"), "%s", m);
	String f = outline::project_lookup((String)dir, "worse_add", 10, &count, &scope);
	assert(count == 1 && f.contains("faultdef"), "%s", f);
	String none = outline::project_lookup((String)dir, "nothing_here", 10, &count, &scope);
	assert(count == 0 && none == "", "%s", none);
	assert(scope.contains("c3guide-"), "the scope is reported");
}

fn void lookup_by_description_needs_most_of_the_words() @test
{
	Path dir = lookup_project();
	defer (void)path::rmtree(dir);
	int count;
	String scope;
	String r = outline::project_lookup((String)dir, "add two numbers", 10, &count, &scope);
	assert(count >= 1 && r.contains("fn int add"), "%s", r);
	String no = outline::project_lookup((String)dir, "launch the rocket", 10, &count, &scope);
	assert(count == 0, "%s", no);
}

fn void lookup_reads_the_libraries_of_a_project() @test
{
	Path dir = lookup_project();
	defer (void)path::rmtree(dir);
	String root = (String)dir;
	path::mkdir(path::new(tmem, string::tformat("%s/deps/inner", root))!!, recursive: true)!!;
	file::save(string::tformat("%s/deps/inner/lib.c3", root), "module inner;\nfn int curl_easy_perform(int h) => h;\n")!!;
	int count;
	String scope;
	String r = outline::project_lookup(root, "curl_easy_perform", 10, &count, &scope);
	assert(count == 1 && r.contains("deps/inner/lib.c3"), "%s", r);
}

fn void refs_are_uses_in_code_not_in_strings_or_comments() @test
{
	Path dir = lookup_project();
	defer (void)path::rmtree(dir);
	String r = outline::refs_reply("add", (String)dir, false, 30);
	assert(r.contains("3 use(s)") || r.contains("4 use(s)"), "%s", r);
	assert(r.contains("[declaration]"), "%s", r);
	assert(!r.contains("io::printn(\"add\")"), "a string is not a use: %s", r);
	assert(!r.contains("// add in a comment") || r.contains("add(add_me, 1)"), "%s", r);
	String q = outline::refs_reply("Counter.bump", (String)dir, false, 30);
	assert(q.contains("2 use(s)"), "the last part of the name is searched: %s", q);
	assert(outline::refs_reply("zzz_unused", (String)dir, false, 30).contains("is not used"));
	assert(outline::refs_reply("two words", (String)dir, false, 30).contains("one identifier"));
}

fn void refs_search_the_installed_standard_library() @test
{
	if (compiler::stdlib_root().len == 0) return;
	String r = outline::refs_reply("is_dir", "", true, 30);
	assert(r.contains("use(s) of 'is_dir'") && r.contains("io/path.c3"), "%s", r);
}

fn void refs_search_the_library_archives_too() @test
{
	Path dir = lookup_project();
	defer (void)path::rmtree(dir);
	String root = (String)dir;
	path::mkdir(path::new(tmem, string::tformat("%s/deps", root))!!)!!;
	String script = "import sys, zipfile\nwith zipfile.ZipFile(sys.argv[1], 'w') as z:\n    z.writestr('src/lib.c3', 'module inner;\\nfn int curl_easy_perform(int h) => h;\\nfn int again() => curl_easy_perform(2);\\n')\n";
	file::save(string::tformat("%s/zip.py", root), script)!!;
	support::sh(string::tformat("python3 '%s/zip.py' '%s/deps/inner.c3l'", root, root));
	String r = outline::refs_reply("curl_easy_perform", root, false, 30);
	assert(r.contains("inner.c3l!/src/lib.c3") && r.contains("2 use(s)"), "%s", r);
}

fn void a_rename_is_a_plan_of_exact_edits_and_writes_nothing() @test
{
	Path dir = proc::scratch_dir()!!;
	defer (void)path::rmtree(dir);
	String root = (String)dir;
	path::mkdir(path::new(tmem, string::tformat("%s/src", root))!!)!!;
	file::save(string::tformat("%s/project.json", root), "{ \"sources\": [\"src/**\"], \"targets\": { \"app\": { \"type\": \"executable\" } } }")!!;
	String src = "module app;\nstruct Server { int fd; }\nstruct TcpServerSocket { Server s; }\n// Server in a comment\nfn Server make() { Server s = {}; return s; }\n";
	String file = string::tformat("%s/src/a.c3", root);
	file::save(file, src)!!;
	String r = tools::c3_refs("Server", root, false, 30, "Srv");
	assert(r.contains("Rename 'Server' to 'Srv'") && r.contains("- struct Server { int fd; }") && r.contains("+ struct Srv { int fd; }"), "%s", r);
	assert(r.contains("+ fn Srv make() { Srv s = {}; return s; }"), "%s", r);   // two uses on one line
	assert(!r.contains("TcpSrvSocket") && !r.contains("comment"), "%s", r);   // a longer name and a comment are not touched
	assert(file::load_temp(file)!! == src);   // nothing was written
	assert(tools::c3_refs("Server", root, false, 30, "bad name").contains("one identifier"));
	assert(tools::c3_refs("Server", root, true, 30, "Srv").contains("your own code"));
	assert(tools::c3_refs("Server", root, false, 30, "TcpServerSocket").contains("WARNING"));
}

fn void a_search_path_that_leaves_the_project_and_its_parent_is_not_read() @test
{
	Path dir = proc::scratch_dir()!!;
	defer (void)path::rmtree(dir);
	String root = (String)dir;
	path::mkdir(path::new(tmem, string::tformat("%s/a/proj/src", root))!!, recursive: true)!!;
	path::mkdir(path::new(tmem, string::tformat("%s/a/sibling", root))!!)!!;
	path::mkdir(path::new(tmem, string::tformat("%s/elsewhere", root))!!)!!;
	file::save(string::tformat("%s/a/sibling/s.c3", root), "module s;\nconst int SIBLING_THING = 1;\n")!!;
	file::save(string::tformat("%s/elsewhere/e.c3", root), "module e;\nconst int ELSEWHERE_THING = 1;\n")!!;
	file::save(string::tformat("%s/a/proj/src/main.c3", root), "module app;\nfn void main() {}\n")!!;
	file::save(string::tformat("%s/a/proj/project.json", root), string::tformat("{ \"sources\": [\"src/**\"], \"dependency-search-paths\": [\"../sibling\", \"%s/elsewhere\", \"../../elsewhere\"], \"targets\": { \"app\": { \"type\": \"executable\" } } }", root))!!;
	String proj = string::tformat("%s/a/proj", root);
	assert(tools::c3_lookup("SIBLING_THING", proj).contains("SIBLING_THING"));   // a folder next to the project is read
	assert(!tools::c3_lookup("ELSEWHERE_THING", proj).contains("e.c3"));   // one that leaves it is not
}

fn void a_rename_covers_macros_long_lines_and_needs_a_path() @test
{
	Path dir = proc::scratch_dir()!!;
	defer (void)path::rmtree(dir);
	String root = (String)dir;
	path::mkdir(path::new(tmem, string::tformat("%s/src", root))!!)!!;
	file::save(string::tformat("%s/project.json", root), "{ \"sources\": [\"src/**\"], \"targets\": { \"app\": { \"type\": \"executable\" } } }")!!;
	DString pad = dstring::temp();
	for (int i = 0; i < 40; i++) pad.append("int aaaa = 1; ");
	String src = string::tformat("module app;\nmacro @twice(#x) => #x;\nfn void main() { @twice(1); }\nfn void long() { %s @twice(2); }\n", pad.str_view());
	file::save(string::tformat("%s/src/a.c3", root), src)!!;
	String r = tools::c3_refs("@twice", root, false, 30, "@double");
	assert(r.contains("+ macro @double(#x) => #x;") && r.contains("+ fn void main() { @double(1); }"), "%s", r);
	assert(r.contains("a line of") && r.contains("column(s)"), "%s", r);   // the long line is located, not cut
	assert(r.contains("by name, not by scope"), "%s", r);
	assert(tools::c3_refs("@twice", root, false, 30, "double").contains("macro is renamed to a macro"));
	assert(tools::c3_refs("twice", root, false, 30, "double").contains("is not used"));   // the plain name is another name
	assert(tools::c3_refs("main", "", false, 30, "start").contains("give path"));
}

fn void a_project_whose_sources_are_not_in_src_is_searched() @test
{
	Path dir = proc::scratch_dir()!!;
	defer (void)path::rmtree(dir);
	String root = (String)dir;
	path::mkdir(path::new(tmem, string::tformat("%s/app", root))!!)!!;
	file::save(string::tformat("%s/project.json", root), "{ \"sources\": [\"app/**\"], \"targets\": { \"app\": { \"type\": \"executable\" } } }")!!;
	file::save(string::tformat("%s/app/main.c3", root), "module app;\nfn void entry_point() {}\nfn void main() { entry_point(); }\n")!!;
	assert(tools::c3_refs("entry_point", root).contains("2 use(s)"), "%s", tools::c3_refs("entry_point", root));
	assert(tools::c3_lookup("entry_point", root).contains("main.c3"));
}

// A project the way geom.c3l is laid out: `"sources": ["./*", "v2/*", "src/test/**"]`, sources at the root, in v2 and in src/test.
fn Path root_sources_project() @local
{
	Path dir = proc::scratch_dir()!!;
	String root = (String)dir;
	path::mkdir(path::new(tmem, string::tformat("%s/src/test/parser", root))!!, recursive: true)!!;
	path::mkdir(path::new(tmem, string::tformat("%s/v2", root))!!)!!;
	path::mkdir(path::new(tmem, string::tformat("%s/other", root))!!)!!;
	file::save(string::tformat("%s/project.json", root), "{ \"sources\": [\"./*\", \"v2/*\", \"src/test/**\"], \"targets\": { \"app\": { \"type\": \"executable\" } } }")!!;
	file::save(string::tformat("%s/scanner.c3", root), "module geom::scanner;\nstruct Scanner { int pos; }\nfn int? Scanner.next_token(&self) => 1;\nfn void use_it(Scanner* s) { s.next_token()!!; }\n")!!;
	file::save(string::tformat("%s/parser.c3", root), "module geom::parser;\nstruct Parser { int depth; }\nfn int Parser.next(&self) => 2;\n")!!;
	file::save(string::tformat("%s/v2/event.c3", root), "module geom::v2;\nconst int QUEUE_SIZE = 16;\nfn int Event.next(&self) => 3;\n")!!;
	file::save(string::tformat("%s/src/test/parser/queue_test.c3", root), "module geom::queue_test;\nfn void next_token_does_not_shift_the_queue() @test { Scanner s; s.next_token()!!; }\n")!!;
	file::save(string::tformat("%s/other/not_a_source.c3", root), "module geom::other;\nfn int next_token_elsewhere() => 4;\n")!!;
	return dir;
}

fn void lookup_honours_root_level_sources_and_lists_a_hit_once() @test
{
	Path dir = root_sources_project();
	defer (void)path::rmtree(dir);
	String root = (String)dir;
	int count;
	String scope;
	String r = outline::project_lookup(root, "next_token", 10, &count, &scope);
	assert(r.contains("scanner.c3:3") && r.contains("Scanner.next_token"), "the root-level source: %s", r);
	assert(r.contains("queue_test.c3:2"), "%s", r);
	// src/test/** is read twice by a naive scan (src and the pattern): the hit is listed once
	int at = 0;
	int times = 0;
	while (at >= 0)
	{
		sz? i = r[at..].index_of("queue_test.c3:2");
		if (catch i) break;
		times++;
		at += (int)i + 1;
	}
	assert(times == 1, "listed %d times: %s", times, r);
	String p = outline::project_lookup(root, "Parser.next", 10, &count, &scope);
	assert(p.contains("parser.c3:3"), "%s", p);
	// the folder `other` is not named by any pattern, and v2/* is read
	assert(!r.contains("not_a_source"), "%s", r);
	String v = outline::project_lookup(root, "Event.next", 10, &count, &scope);
	assert(v.contains("v2/event.c3:3"), "%s", v);
	// c3_refs reads the same files, each once
	String u = outline::refs_reply("next_token", root, false, 30);
	assert(u.contains("3 use(s) of 'next_token' in 2 file(s)") && u.contains("scanner.c3") && u.contains("queue_test.c3"), "%s", u);
}

fn void an_exact_library_method_comes_before_a_weak_project_hit() @test
{
	Path dir = root_sources_project();
	defer (void)path::rmtree(dir);
	String root = (String)dir;
	String r = tools::c3_lookup("File.size", path: root, examples: 0);
	sz? std_at = r.index_of("std::io::file::File.size");
	sz? proj_at = r.index_of("QUEUE_SIZE");
	assert(@ok(std_at) && @ok(proj_at), "%s", r);
	assert(std_at!! < proj_at!!, "%s", r);
	// a declaration of the project that is exactly the name stays first
	String own = tools::c3_lookup("Scanner.next_token", path: root, examples: 0);
	assert(own.starts_with("In "), "%s", own);
}

fn void a_std_qualified_query_skips_weak_project_names() @test
{
	Path dir = root_sources_project();
	defer (void)path::rmtree(dir);
	String root = (String)dir;
	file::save(string::tformat("%s/v2/files.c3", root), "module geom::files;\nfn int from_file() => 1;\nfn int check_alloc_file() => 2;\n")!!;
	String r = tools::c3_lookup("std::io::File", path: root, examples: 0);
	assert(r.contains("std::io::File") && !r.contains("from_file") && !r.contains("merely contain"), "%s", r);
	// the same name without std:: still shows the project's names after the library's
	String p = tools::c3_lookup("File.size", path: root, examples: 0);
	assert(p.contains("QUEUE_SIZE"), "%s", p);
}

// project.json names the sources: a folder it does not name is not read, with or without a src/ folder
fn void sources_without_a_src_folder_are_the_only_ones_scanned() @test
{
	Path dir = proc::scratch_dir()!!;
	defer (void)path::rmtree(dir);
	String root = (String)dir;
	path::mkdir(path::new(tmem, string::tformat("%s/v2", root))!!)!!;
	path::mkdir(path::new(tmem, string::tformat("%s/other", root))!!)!!;
	file::save(string::tformat("%s/project.json", root), "{ \"sources\": [\"v2/*\"], \"targets\": { \"app\": { \"type\": \"executable\" } } }")!!;
	file::save(string::tformat("%s/v2/foo.c3", root), "module v2;\nfn void target_foo() {}\n")!!;
	file::save(string::tformat("%s/other/secret.c3", root), "module other;\nfn void should_not_be_found() {}\n")!!;
	int count;
	String scope;
	assert(outline::project_lookup(root, "target_foo", 10, &count, &scope).contains("v2/foo.c3"));
	String r = outline::project_lookup(root, "should_not_be_found", 10, &count, &scope);
	assert(count == 0 && r == "", "%s", r);
	// the fallbacks stay: no sources key reads the whole project, and a src folder is read without sources
	file::save(string::tformat("%s/project.json", root), "{ \"targets\": { \"app\": { \"type\": \"executable\" } } }")!!;
	assert(outline::project_lookup(root, "should_not_be_found", 10, &count, &scope).contains("other/secret.c3"));
	path::mkdir(path::new(tmem, string::tformat("%s/src", root))!!)!!;
	file::save(string::tformat("%s/src/s.c3", root), "module s;\nfn void in_src() {}\n")!!;
	assert(outline::project_lookup(root, "in_src", 10, &count, &scope).contains("src/s.c3"));
	assert(outline::refs_reply("should_not_be_found", root, false, 10).contains("is not used"));
}

fn void a_file_with_a_featdef_keeps_its_other_declarations() @test
{
	// tree-sitter-c3 has no `$featdef`: the line is skipped, the declarations around it are still listed and marked incomplete
	String o = outline::outline_source("module m;\nfn void before() {}\n<* a flag *>\n$featdef MY_FLAG;\nfn void after() {}\n");
	assert(o.contains("before()") && o.contains("after()") && o.contains("may be incomplete"), "%s", o);
}
