module c3guide::test::hints_test;
import c3guide::hints;

fn void return_fault_question_mark_is_rewritten() @test
{
	hints::Rewrite r = hints::rewrite("fn int? f(int x)\n{\n\tif (x < 0) return BAD?;\n\treturn io::EOF? ;\n}");
	assert(r.count == 2 && r.code.contains("return BAD~;") && r.code.contains("return io::EOF~ ;"), "%s", r.code);
	hints::Rewrite k = hints::rewrite("fn int f(int a, int b)\n{\n\t// return X?;\n\tString s = \"return Y?;\";\n\treturn a ? b : 0;\n}");
	assert(k.count == 0 && k.code.contains("// return X?;") && k.code.contains("\"return Y?;\""), "%s", k.code);
}

fn void a_raw_string_or_a_nested_comment_is_not_rewritten() @test
{
	hints::Rewrite r = hints::rewrite("String s = `return io::EOF?;`;\n/* outer /* inner */ return io::EOF?; */\nfn int? f() { return io::EOF?; }");
	assert(r.count == 1 && r.code.contains("`return io::EOF?;`") && r.code.contains("return io::EOF?; */") && r.code.contains("{ return io::EOF~; }"), "%s", r.code);
}

fn void what_the_parser_cannot_read_is_left_alone() @test
{
	hints::Rewrite r = hints::rewrite("fn void f() { int a = int.max; }\nfn void g() { @@@ int.max isz ;;; }\n");
	assert(r.count == 1 && r.code.contains("int a = int::max;") && r.code.contains("@@@ int.max isz"), "%s", r.code);
	hints::Rewrite d = hints::rewrite("usz n = $sizeof((a + 1));\nusz m = $alignof( Foo );");
	assert(d.code == "usz n = $Typeof((a + 1))::size;\nusz m = Foo::alignment;", "%s", d.code);
}

fn void the_conditions_of_a_contract_are_rewritten_and_its_words_are_not() @test
{
	hints::Rewrite r = hints::rewrite("<*\n Holds int.max.\n @require n < int.max, $sizeof(n) > 2 : \"int.max\"\n @ensure return < isz.max\n*>\nfn int f(int n) => n;");
	assert(r.code == "<*\n Holds int.max.\n @require n < int::max, $Typeof(n)::size > 2 : \"int.max\"\n @ensure return < sz::max\n*>\nfn int f(int n) => n;", "%s", r.code);
}

fn void a_parenthesized_type_is_left_alone() @test
{
	hints::Rewrite r = hints::rewrite("usz n = (Foo).sizeof + (int*).sizeof;");
	assert(r.count == 0, "%s", r.code);
}

fn void a_ternary_in_parentheses_does_not_hide_the_description() @test
{
	hints::Rewrite r = hints::rewrite("<*\n @require (n > 0 ? n : 1) < int.max : \"text\"\n*>\nfn void f(int n) {}");
	assert(r.code.contains("(n > 0 ? n : 1) < int::max : \"text\""), "%s", r.code);
}

fn void parentheses_around_a_type_are_dropped() @test
{
	hints::Rewrite r = hints::rewrite("usz a = $sizeof((int)) + $alignof(((Foo*))) + $sizeof((a + 1));");
	assert(r.code == "usz a = int::size + Foo*::alignment + $Typeof((a + 1))::size;", "%s", r.code);
}

fn void an_unterminated_contract_is_not_rewritten() @test
{
	hints::Rewrite r = hints::rewrite("<* @require int.max == 100\n");
	assert(r.count == 0, "%s", r.code);
}

fn void a_name_that_is_isz_stays() @test
{
	hints::Rewrite r = hints::rewrite("<* @require isz > 0 *>\nfn int f(int isz) { return isz + (int)int.sizeof; }");
	assert(r.code == "<* @require isz > 0 *>\nfn int f(int isz) { return isz + (int)int::size; }", "%s", r.code);
	hints::Rewrite v = hints::rewrite("macro m(int $vacount) {}");
	assert(v.count == 0, "an error without an error node: %s", v.code);
}

fn void every_way_to_declare_a_name_called_isz_keeps_it() @test
{
	foreach (String code : (String[]){ "int isz;", "int q, isz;", "fn void f() { var isz = 1; }", "fn void f() { int a, isz; }", "fn void f() { foreach (int isz : x) {} }", "struct Ss { int a, isz; }" })
	{
		hints::Rewrite r = hints::rewrite(string::tformat("%s\nfn int g() => isz;", code));
		assert(r.count == 0, "%s", r.code);
	}
	hints::Rewrite t = hints::rewrite("isz a, b;\nstruct Ss { isz c, d; }\nfn void f() { for (isz i = 0; i < 1; i++) {} }");
	assert(t.code == "sz a, b;\nstruct Ss { sz c, d; }\nfn void f() { for (sz i = 0; i < 1; i++) {} }", "the type: %s", t.code);
}

fn void a_name_like_the_stand_in_for_return_is_kept() @test
{
	hints::Rewrite r = hints::rewrite("<* @ensure retur_ok && return < int.max && retur__ *>\nfn int f(bool retur_ok) => 1;");
	assert(r.code.contains("@ensure retur_ok && return < int::max && retur__ *>"), "%s", r.code);
}
