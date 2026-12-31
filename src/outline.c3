module c3guide::outline;
import c3guide::compiler;
import std::io, std::io::file, std::io::path, std::collections::list, std::sort, std::compression::zip;
import std::encoding::json, std::collections::object;
import c3guide::util, c3guide::context;
import c3::parser, c3::lexer;

const sz MAX_OUTLINE = 6 * 1024;
const sz MAX_FILES = 400;
const sz MAX_CONTEXT_FILES = 60;   // a project's imports are in its first files; reading all of a big one is not worth it
const long MAX_ARCHIVE = 32 * 1024 * 1024;
const long MAX_ARCHIVE_BYTES = 8 * 1024 * 1024;   // all the sources of one archive once inflated: a small .c3l can hold far more

// The top-level declarations the outline lists.
fn bool is_declaration(NodeKind kind)
{
	switch (kind)
	{
		case MODULE:
		case FN_DECL:
		case MACRO_DECL:
		case ATTRMACRO_DECL:
		case STRUCT_DECL:
		case UNION_DECL:
		case BITSTRUCT_DECL:
		case ENUM_DECL:
		case INTERFACE_DECL:
		case TYPEDEF_DECL:
		case ALIAS_DECL:
		case CONST_DECL:
		case GLOBAL_DECL:
		case FAULTDEF:
		case ATTRDEF:
		case CONSTDEF:
		case CONSTSET:
			return true;
		default:
			return false;
	}
}

// The first token of a declaration, with the `extern` and the like that the parser leaves in front of it.
fn uint declaration_start(TokenList* toks, uint first)
{
	for (; first > 0; first--)
	{
		lexer::TokenType t = toks.type_at(first - 1);
		if (t != EXTERN && t != STATIC && t != TLOCAL && t != INLINE) break;
	}
	return first;
}

// Where the header of a declaration ends: before the body of a function, macro, struct, enum..., else after its last token.
fn sz header_end(ParseResult* r, NodeId id)
{
	Node* d = r.ast.node(id);
	lexer::Token last = r.toks.tok(d.last_tok);
	sz end = last.offset + last.len;
	switch (d.kind)
	{
		case FN_DECL:
		case MACRO_DECL:
			if (d.rhs == parser::NONE) return end;
			uint after = r.ast.node(d.lhs).last_tok + 1;
			lexer::TokenType t = r.toks.type_at(after);
			return r.toks.tok(t == LBRACE || t == IMPLIES ? after : r.ast.node(d.rhs).first_tok).offset;
		case STRUCT_DECL:
		case UNION_DECL:
		case BITSTRUCT_DECL:
		case ENUM_DECL:
		case INTERFACE_DECL:
		case CONSTDEF:
		case CONSTSET:
			// the `{` after the name and after whatever the header holds (`: List{int}`, attributes, parameters)
			uint from = d.tok;
			foreach (kid : r.ast.children(id))
			{
				if (kid == parser::NONE) continue;
				Node* k = r.ast.node(kid);
				// only what a header can hold: anything else, an error included, is part of the body
				bool header = k.kind.is_type() || k.kind == ATTR || k.kind == PARAM || k.kind == IDENT || k.kind == GENERIC_EXTEND;
				if (header && k.last_tok > from) from = k.last_tok;
			}
			for (uint i = from + 1; i <= d.last_tok; i++)
			{
				if (r.toks.type_at(i) == LBRACE) return r.toks.tok(i).offset;
			}
			return end;
		default:
			return end;
	}
}

// The first line of a doc comment, without its `<*` / `*>` markers.
fn String doc_line(String text)
{
	foreach (line : text.tsplit("\n"))
	{
		String t = line.trim(" \t\r*<>");
		sz tag = t.index_of(" @") ?? t.len;   // `@param`, `@require`... are the contract, not the summary
		t = t[:tag].trim(" ");
		if (t.len > 0 && !t.starts_with("@")) return util::clip(t, 100);
	}
	return "";
}

// One line per top-level declaration of `source`: "line  header  -- first line of its doc comment".
fn String outline_source(String source, String match = "")
{
	String needle = match.to_lower_tcopy();
	ParseResult r = parser::parse(mem, source);
	defer r.free();
	DString out = dstring::temp();
	foreach (id : r.ast.children(r.ast.root))
	{
		if (id == parser::NONE) continue;
		Node* d = r.ast.node(id);
		if (!is_declaration(d.kind)) continue;
		uint head = declaration_start(&r.toks, d.first_tok);
		lexer::Token first = r.toks.tok(head);
		sz row = first.ln;
		String doc = "";
		uint contract = r.toks.contract_before(head);
		if (contract != parser::NO_TOKEN) doc = util::sanitize_utf8(doc_line(r.toks.all[contract].text));
		String header = source[first.offset:header_end(&r, id) - first.offset].trim(" \t\r\n;{");
		// one line: runs of whitespace become a single space
		DString line = dstring::temp();
		bool space = false;
		foreach (c : header)
		{
			if (c == ' ' || c == '\t' || c == '\n' || c == '\r') { space = true; continue; }
			if (space && line.len() > 0) line.append_char(' ');
			space = false;
			line.append_char(c);
		}
		String shown = util::sanitize_utf8(line.str_view());
		// a constant's value is rarely what you are looking for, and can be a page long
		if (d.kind == CONST_DECL || d.kind == GLOBAL_DECL) shown = shown[:shown.index_of(" = ") ?? shown.len];
		if (shown.len > 160) shown = string::tformat("%s...", shown[:util::utf8_boundary(shown, 160)]);
		if (needle.len > 0 && !shown.to_lower_tcopy().contains(needle)) continue;
		out.appendf("  %-4d %s", (int)row, shown);
		if (doc.len > 0) out.appendf("  -- %s", doc);
		out.append("\n");
		if (out.len() >= MAX_OUTLINE)   // a generated file can have a hundred thousand declarations
		{
			out.append("  [more declarations not shown; use match to narrow the list]\n");
			break;
		}
	}
	// say so when something was not understood, instead of listing less without a word
	bool incomplete = r.has_errors();
	// an open contract swallows the rest without an error; an open `/*` does that in c3c too
	foreach (t : r.toks.all) if (t.unterminated && t.type != BLOCK_COMMENT) incomplete = true;
	if (incomplete) out.append("  (the parser did not accept all of this file: the list may be incomplete)\n");
	return out.str_view();
}

fn bool is_archive(String name) => name.ends_with(".c3l");   // a library: a zip file of .c3 sources

// Directories that hold other people's code or build output, not the project's own.
fn bool skipped_dir(String name) => name == "build" || name == "deps" || name == "lib" || name == "vendor" || name.starts_with(".");

fn void collect(Path dir, List{String}* files, int depth)
{
	if (depth > 8) return;
	PathList? entries = path::ls(tmem, dir, no_dirs: false, relative: true);
	if (catch entries) return;
	foreach (e : entries)
	{
		String name = e.basename();
		Path? full = dir.tappend(name);
		if (catch full) continue;
		if (files.len() >= MAX_FILES) return;
		if (path::is_link(full)) continue;   // a link can point back up the tree: the walk would never end
		if (path::is_dir(full))
		{
			if (!skipped_dir(name)) collect(full, files, depth + 1);
		}
		else if (util::is_c3_file(name) || is_archive(name))
		{
			files.push(string::tformat("%s", (String)full));
		}
	}
}

// The declarations of a project directory, a .c3 file, a .c3l library or a directory of libraries (what c3_lookup shows
// for a path without a query).
fn String outline_path(String path, String match = "")
{
	if (path.len == 0 || path.len > 4096) return "give a path: a project directory, a .c3 file or a .c3l library";
	Path? p = path::new(tmem, path);
	if (catch p) return "invalid path";
	Path? abs = p.absolute(tmem);
	if (catch abs) return "invalid path";
	String root = (String)abs;
	DString out = dstring::temp();
	// a folder or a file inside a project: say which project it belongs to
	String enclosing = "";
	if (path::is_dir(abs)) { if (!file::exists(string::tformat("%s/project.json", root))) enclosing = enclosing_project(string::tformat("%s/x", root)); }
	else if (util::is_c3_file(root)) { enclosing = enclosing_project(root); }
	if (enclosing.len > 0)
	{
		context::note_project_dir(enclosing);
		out.appendf("(%s is inside the project in %s)\n", util::clip(path, 100), enclosing);
	}
	if (!path::is_dir(abs))
	{
		if (!(util::is_c3_file(root) || is_archive(root)) || !file::exists(root)) return "path must be a project directory, a .c3 file or a .c3l library";
		if (util::is_c3_file(root)) context::note_file(root);
		String one = is_archive(root) ? archive_outline(root, root, match) : outline_file(root, root, match);
		return one.len > 0 ? util::clip(string::tformat("%s%s", out.str_view(), one), MAX_OUTLINE) : "no declarations found";
	}
	note_project(root);
	Path base = abs;
	if (try src = abs.tappend("src")) { if (path::is_dir(src)) base = src; }
	List{String} files;
	files.init(tmem);
	collect(base, &files, 0);
	if (files.len() == 0) return "no .c3 files found (looked in src/, skipping build, deps, lib, vendor)";
	String[] sorted = files.array_view();
	sort::quicksort(sorted, fn int(String a, String b) => a.compare_to(b));
	// each file is read and parsed in its own memory pool: a long list of big files must not add up
	DString acc;
	acc.init(mem);
	defer acc.free();
	int unread = 0;
	foreach (i, f : sorted)
	{
		if (acc.len() >= MAX_OUTLINE) { unread = (int)(sorted.len - i); break; }   // parse only what can be shown
		String shown = f.starts_with(root) && f.len > root.len + 1 ? f[root.len + 1..] : f;
		if (!append_outline(f, shown, match, &acc)) { unread = (int)(sorted.len - i); break; }
	}
	if (unread > 0) acc.appendf("[%d more files not shown; give a subdirectory or a file to see them]\n", unread);
	if (files.len() >= MAX_FILES) acc.appendf("[stopped at %d files]\n", (int)MAX_FILES);
	return acc.len() == 0 ? "no declarations found" : string::tformat("%s%s", out.str_view(), acc.str_view());
}

// The directory of the project.json above `file` (up to six levels), "" when there is none.
fn String enclosing_project(String file)
{
	String dir = file[:file.rindex_of("/") ?? 0];
	for (int up = 0; up < 6 && dir.len > 1; up++)
	{
		if (file::exists(string::tformat("%s/project.json", dir))) return dir;
		dir = dir[:dir.rindex_of("/") ?? 0];
	}
	return "";
}

// The standard library modules a project's own sources import, as context for the searches (a directory with a
// project.json only: a `deps` or library directory is not what the session works on).
fn void note_project(String root) => @pool()
{
	if (!file::exists(string::tformat("%s/project.json", root))) return;
	Path? p = path::new(tmem, root);
	if (catch p) return;
	Path? abs = p.absolute(tmem);
	if (try a = abs) context::note_project_dir((String)a);
	Path base = p;
	if (try src = p.tappend("src")) { if (path::is_dir(src)) base = src; }
	List{String} files;
	files.init(tmem);
	collect(base, &files, 0);
	foreach (i, f : files) { if (i >= MAX_CONTEXT_FILES) break; context::note_file(f); }
}

// The outline of one file or archive appended to `out` (a heap string), false when it does not fit any more.
fn bool append_outline(String f, String shown, String match, DString* out) => @pool()
{
	String part = is_archive(f) ? archive_outline(f, shown, match) : outline_file(f, shown, match);
	if (out.len() + part.len > MAX_OUTLINE) return false;
	out.append(part);
	return true;
}


fn String outline_file(String file_path, String shown, String match = "")
{
	long? size = file::get_size(file_path);
	if (catch size) return "";
	if (size > (long)util::MAX_SOURCE) return string::tformat("%s\n  (skipped: %d KB is more than the %d KB limit)\n", shown, (int)(size / 1024), (int)(util::MAX_SOURCE / 1024));
	char[]? data = file::load_temp(file_path);
	if (catch data) return "";
	String body = outline_source((String)data, match);
	if (body.len == 0) return "";
	return string::tformat("%s\n%s", shown, body);
}

// The sources inside a library archive (.c3l is a zip file), listed as "archive!/path/in/it".
fn String archive_outline(String archive, String shown, String match)
{
	long? size = file::get_size(archive);
	if (catch size) return "";
	if (size > MAX_ARCHIVE) return string::tformat("%s\n  (skipped: larger than %d MB)\n", shown, (int)(MAX_ARCHIVE / 1024 / 1024));
	ZipArchive? z = zip::open(tmem, archive);
	if (catch z) return "";
	defer (void)z.close();
	DString acc;
	acc.init(mem);
	defer acc.free();
	List{String} seen;   // an entry name can occur twice in a zip, and reading by name finds the first one every time
	seen.init(tmem);
	long used = 0;
	sz read = 0;
	sz entries = z.count();
	for (sz i = 0; i < entries; i++)
	{
		ZipEntry? e = z.stat_at(i);
		if (catch e) continue;
		if (e.is_directory || e.is_encrypted || !util::is_c3_file(e.name) || e.uncompressed_size > (long)util::MAX_SOURCE) continue;
		bool dup = false;
		foreach (name : seen) if (name == e.name) dup = true;
		if (dup) continue;
		if (read >= MAX_FILES || acc.len() >= MAX_OUTLINE) { acc.appendf("[%d more entries not read]\n", (int)(entries - i)); break; }
		if (used + e.uncompressed_size > MAX_ARCHIVE_BYTES)
		{
			acc.appendf("[stopped: the sources in this archive are over %d MB]\n", (int)(MAX_ARCHIVE_BYTES / 1024 / 1024));
			break;
		}
		seen.push(e.name);
		read++;
		used += outline_entry(&z, &e, shown, match, &acc);
	}
	return string::tformat("%s", acc.str_view());
}

// One source file of an archive, read and parsed in its own memory pool. Returns the bytes it inflated to.
fn long outline_entry(ZipArchive* z, ZipEntry* e, String shown, String match, DString* out) => @pool()
{
	char[]? data = z.read_file_all(tmem, e.name);
	if (catch data) return 0;
	String body = outline_source((String)data, match);
	if (body.len > 0) out.appendf("%s!/%s\n%s", shown, util::sanitize_utf8(e.name), body);
	return (long)data.len;
}


// ---------------------------------------------------------------------------------------------------------------
// Looking a name up in the project's own code and its libraries (c3_lookup), and where a name is used (c3_refs).

struct Found
{
	int rank;      // 0: the declared name is the query, 1: it contains it, 2: the query is elsewhere in the declaration
	int seq;
	String file;
	String row;
	String text;
}

// The name a declaration line declares: `HashMap.init` for a method, `Entry` for a struct, `A, B` for faultdef.
// `header` is the declaration as the outline prints it (without the row number and the doc part).
fn String declared_name(String header)
{
	String h = header.trim();
	String[] words = h.tsplit(" ", 3);
	if (words.len < 2) return "";
	String kw = words[0];
	if (kw == "module") return "";
	if (kw == "fn" || kw == "macro")
	{
		sz paren = -1;
		int depth = 0;
		foreach (i, c : h)
		{
			if (c == '{') depth++;
			if (c == '}') depth--;
			if (c == '(' && depth == 0) { paren = i; break; }
		}
		if (paren < 0) return "";
		sz end = paren;
		sz start = end;
		int back = 0;
		while (start > 0)
		{
			char c = h[start - 1];
			if (c == '}') back++;
			if (c == '{') back--;
			if (back == 0 && (c == ' ' || c == '\t')) break;
			start--;
		}
		return h[start:end - start];
	}
	if (kw == "faultdef" || kw == "excuse") return h[kw.len..].trim(" {};");
	if (kw == "struct" || kw == "enum" || kw == "bitstruct" || kw == "union" || kw == "alias" || kw == "interface" || kw == "typedef" || kw == "distinct" || kw == "attrdef" || kw == "attrmacro" || kw == "constdef" || kw == "constset")
	{
		String rest = h[kw.len..].trim();
		sz stop = rest.len;
		foreach (i, c : rest) if (c == ' ' || c == '{' || c == ':' || c == '(' || c == '=') { stop = i; break; }
		return rest[:stop];
	}
	// const / extern / a global: "const int MAX", "int counter"
	String last = words[0];
	foreach (w : h.tsplit(" ")) if (w.len > 0) last = w;
	return last.trim(" ;");
}

// 0 = exact, 1 = contained in the declared name, 2 = elsewhere in the line
fn int name_rank(String header, String query)
{
	String q = util::last_part(query).to_lower_tcopy();
	String full = query[((query.rindex_of("::") ?? -2) + 2)..].to_lower_tcopy();
	foreach (nm : declared_name(header).tsplit(","))
	{
		String n = nm.trim().to_lower_tcopy();
		if (n.len == 0) continue;
		String l = util::last_part(n);
		bool qualified = full.contains(".");
		if (n == full || (l == q && (!qualified || n.ends_with(full)))) return 0;
	}
	foreach (nm : declared_name(header).tsplit(","))
	{
		if (nm.trim().to_lower_tcopy().contains(q)) return 1;
	}
	return 2;
}

// Collect the declaration lines of an outline text into `acc`. `terms` set: a description (words), else a name.
fn void rank_into(String text, String query, String[] terms, List{Found}* acc)
{
	String file = "";
	foreach (line : text.tsplit("\n"))
	{
		if (line.len == 0) continue;
		if (line[0] != ' ') { file = line; continue; }
		String t = line.trim();
		if (t.len == 0 || t[0] == '(' || t[0] == '[') continue;
		sz sp = t.index_of(" ") ?? t.len;
		String row = t[:sp];
		String rest = t[sp..].trim();
		if (row.len == 0 || row[0] < '0' || row[0] > '9') continue;
		sz doc_at = rest.index_of("  -- ") ?? rest.len;
		String header = rest[:doc_at];
		int rank;
		if (terms.len > 0)
		{
			String low = rest.to_lower_tcopy();
			int hit = 0;
			foreach (w : terms) if (low.contains(w)) hit++;
			int need = terms.len <= 2 ? terms.len : (terms.len * 2 + 2) / 3;
			if (hit < need) continue;
			rank = (int)terms.len - hit;
		}
		else
		{
			rank = name_rank(header, query);
		}
		acc.push({ rank, (int)acc.len(), file, row, rest });
	}
}

// The directories a path stands for: a project is its src/ plus its libraries (dependency-search-paths of project.json,
// else deps/); anything else is the path itself.
// `deep`: the folder and everything below it (`dir/**`), else only the files in it (`dir/*`, `./*`). A `dir` that is a file
// is that one source (`sources` may name one).
struct Base
{
	String dir;
	bool deep;
}

fn void scan_roots(String root, List{Base}* bases)
{
	String manifest = string::tformat("%s/project.json", root);
	if (!file::exists(manifest))
	{
		bases.push({ root, true });
		return;
	}
	String src = string::tformat("%s/src", root);
	bool has_deps = false;
	bool named = false;   // project.json says what the sources are: nothing else is read as one
	char[]? data = file::load_temp(manifest);
	if (try data)
	{
		Object*? m = json::parse(tmem, (String)data);
		if (try m)
		{
			// the folders `sources` names (`app/**` is app/), when they are inside the project and not src/ already (without a
			// src/ the whole project is read, and they are in it)
			Object*? sources = m.get("sources");
			if (try sources)
			{
				if (sources.is_array())
				{
					named = sources.get_len() > 0;
					for (sz i = 0; i < sources.get_len(); i++)
					{
						Object* one = sources.get_at(i);
						if (!one.is_string() || one.s.len == 0 || util::path_form(one.s, env::WIN32) != RELATIVE) continue;
						String pattern = one.s;
						sz cut = pattern.index_of_char('*') ?? pattern.len;
						String folder = string::tformat("%s/%s", root, pattern[:cut]);
						String real = util::canonical(folder);
						String home = util::canonical(root);
						if (real.len == 0 || !util::inside(home, real)) continue;
						bool deep = pattern.ends_with("**");
						bool wildcard = cut < pattern.len;
						// `./*` and `*` are the project's own folder (its files, not what is below), `**` all of it
						if (file::is_dir(real) && real != home) { bases.push({ real, deep }); }
						else if (real == home && wildcard && file::is_dir(real)) { bases.push({ real, deep }); }
						else if (!wildcard && file::is_file(real) && util::is_c3_file(real)) { bases.push({ real, false }); }
					}
				}
			}
			Object*? paths = m.get("dependency-search-paths");
			if (try paths)
			{
				if (paths.is_array())
				{
					for (sz i = 0; i < paths.get_len(); i++)
					{
						Object* one = paths.get_at(i);
						if (!one.is_string()) continue;
						String d = one.s;
						if (d.len == 0) continue;
						String full = util::join_root(root, d, env::WIN32);
						// a project.json can name any directory: read only the project and its sibling folders (libraries next to it)
						String real = util::canonical(full);
						String home = util::canonical(root);
						String parent = util::dir_of(home, env::WIN32);
						if (real.len == 0 || !(util::inside(home, real) || (parent.len > 1 && util::inside(parent, real) && real != "/"))) continue;
						if (file::is_dir(full)) { bases.push({ full, true }); has_deps = true; }
					}
				}
			}
		}
	}
	if (!named) bases.push({ file::is_dir(src) ? src : root, true });   // no manifest sources: src, else the whole project
	if (!has_deps)
	{
		foreach (name : (String[]){ "deps", "lib" })
		{
			String dir = string::tformat("%s/%s", root, name);
			if (file::is_dir(dir)) bases.push({ dir, true });
		}
	}
}

// The source files and library archives a path stands for, each once: a project's `src` and the folders and files its
// `sources` name (`./*` the project's own folder), its libraries; a file or any other folder as it is.
fn void scan_files(String base, List{String}* files)
{
	if (!file::is_dir(base))
	{
		files.push(base);
		return;
	}
	List{Base} bases;
	bases.init(tmem);
	scan_roots(base, &bases);
	foreach (b : bases)
	{
		if (!file::is_dir(b.dir))
		{
			push_unique(files, b.dir);
			continue;
		}
		Path? bp = path::new(tmem, b.dir);
		if (catch bp) continue;
		List{String} found;
		found.init(tmem);
		if (b.deep) { collect(bp, &found, 0); }
		else { collect_here(bp, &found); }
		foreach (f : found) push_unique(files, f);
	}
}

fn void push_unique(List{String}* files, String f)
{
	foreach (x : files) if (x == f) return;
	files.push(f);
}

// The sources and archives directly in `dir`.
fn void collect_here(Path dir, List{String}* files)
{
	PathList? entries = path::ls(tmem, dir, no_dirs: true, relative: true);
	if (catch entries) return;
	foreach (e : entries)
	{
		String name = e.basename();
		Path? full = dir.tappend(name);
		if (catch full) continue;
		if (files.len() >= MAX_FILES) return;
		if (path::is_link(full) || path::is_dir(full)) continue;
		if (util::is_c3_file(name) || is_archive(name)) files.push(string::tformat("%s", (String)full));
	}
}

const int MAX_FOUND = 200;

// Declarations in the project at `root` (a project directory, or any path) that match `query`: a name or a description.
// Best matches first, at most `max` lines of the form "file:row  declaration -- doc". *count gets how many matched, *best_rank
// how well the best one matches a name (0 declares it, 1 contains it, 2 mentions it).
fn String project_lookup(String root_arg, String query, int max, int* count, String* scope, int* best_rank = null)
{
	String root = root_arg.len > 0 ? root_arg : context::project();
	*count = 0;
	if (root.len == 0) return "";
	Path? p = path::new(tmem, root);
	if (catch p) return "";
	Path? abs = p.absolute(tmem);
	if (catch abs) return "";
	String r = (String)abs;
	if (!file::exists(r)) return "";
	*scope = r;
	String[] terms = {};
	if (query.contains(" "))
	{
		List{String} w;
		w.init(tmem);
		foreach (x : query.to_lower_tcopy().tsplit(" ")) if (x.len >= 3) w.push(x);
		terms = w.array_view();
	}
	String needle = terms.len > 0 ? "" : util::last_part(query);
	List{Found} acc;
	acc.init(tmem);
	if (!path::is_dir(abs))
	{
		String text = is_archive(r) ? archive_outline(r, r, needle) : outline_file(r, r, needle);
		rank_into(text, query, terms, &acc);
	}
	else
	{
		List{String} files;
		files.init(tmem);
		scan_files(r, &files);
		int scanned = 0;
		foreach (f : files)
		{
			if (scanned++ >= (int)MAX_FILES || acc.len() >= MAX_FOUND) break;
			String shown = f.starts_with(r) && f.len > r.len + 1 ? f[r.len + 1..] : f;
			String text = is_archive(f) ? archive_outline(f, shown, needle) : outline_file(f, shown, needle);
			rank_into(text, query, terms, &acc);
		}
	}
	if (acc.len() == 0) return "";
	Found[] sorted = acc.array_view();
	sort::quicksort(sorted, fn int(Found a, Found b) => a.rank != b.rank ? a.rank - b.rank : a.seq - b.seq);
	int best = sorted[0].rank;
	if (best_rank) *best_rank = terms.len > 0 ? 0 : best;   // 0 = a declaration of exactly this name (a description has no such thing: 0)
	// declarations that merely mention the name in their parameters are shown only when nothing declares it
	DString out = dstring::temp();
	foreach (f : sorted)
	{
		if (terms.len == 0 && best < 2 && f.rank == 2) break;
		(*count)++;
		if (*count <= max) out.appendf("  %s:%s  %s\n", f.file, f.row, util::clip(f.text, 200));
	}
	if (*count > max) out.appendf("  [%d more; give a path to narrow it]\n", *count - max);
	return out.str_view();
}

struct Ref
{
	uint row;
	uint col;   // byte offset in the line
	bool decl;
}

// Notes the tokens (by their place in `toks.all`) that declare a name. Struct members, enum constants, parameters and the
// bindings of `foreach`, `try` and `catch` are not marked.
struct Marks
{
	TokenList* toks;
	bool[] declared;
}

fn void Marks.mark(&self, uint code_tok)
{
	if ((sz)code_tok < self.toks.code.len()) self.declared[self.toks.code[code_tok]] = true;
}

fn bool mark_declared(Ast* ast, NodeId id, any ctx)
{
	Marks* marks = (Marks*)ctx.ptr;
	Node* n = ast.node(id);
	switch (n.kind)
	{
		case FN_DECL:
		case MACRO_DECL:
		case STRUCT_DECL:
		case UNION_DECL:
		case ENUM_DECL:
		case INTERFACE_DECL:
		case TYPEDEF_DECL:
		case ALIAS_DECL:
		case CONST_DECL:
		case ATTRDEF:
		case ATTRMACRO_DECL:
		case CONSTDEF:
		case CONSTSET:
		case VAR_DECL:
			marks.mark(n.tok);
		case BITSTRUCT_DECL:
			marks.mark(n.tok);
			foreach (kid : ast.children(id)) if (ast.kind(kid) == MEMBER) marks.mark(ast.node(kid).tok);
		case GLOBAL_DECL:
			// the type, the initializer, then the names
			foreach (i, kid : ast.children(id)) if (i >= 2 && ast.kind(kid) == IDENT) marks.mark(ast.node(kid).tok);
		case FAULTDEF:
			foreach (kid : ast.children(id)) if (ast.kind(kid) == IDENT) marks.mark(ast.node(kid).tok);
		case TRY_EXPR:
		case CATCH_EXPR:
			return false;
		default:
			break;
	}
	return true;
}

fn bool is_identifier(lexer::TokenType type)
{
	switch (type)
	{
		case IDENT:
		case TYPE_IDENT:
		case CONST_IDENT:
		case AT_IDENT:
		case AT_TYPE_IDENT:
		case AT_CONST_IDENT:
			return true;
		default:
			return false;
	}
}

// A piece of C3 code inside a doc comment, as byte offsets in the source.
struct ContractCode
{
	sz start;
	sz end;
	bool expression;   // a condition of `@require` / `@ensure`
}

// The code in a doc comment: the parameter named by `@param`, the conditions of `@require` / `@ensure` and the faults of
// `@return?`, up to their `:` description. The rest is prose.
fn void contract_code(String src, String contract, List{ContractCode}* out)
{
	if (contract.len < 4) return;
	ContractLexer contracts;
	contracts.init(contract);
	bool line_start = true;
	bool code = false;    // the tokens here are C3, not words
	bool param = false;   // `@param`: the name only
	bool expression = false;
	bool open = false;    // the last entry of `out` is still growing
	int depth = 0;        // brackets
	int ternaries = 0;    // `a ? b : c`: that `:` starts no description
	while (try t = contracts.next())
	{
		if (t.type == EOL)
		{
			line_start = true;
			continue;
		}
		if (line_start && t.type == AT_IDENT)
		{
			line_start = false;
			param = t.text == "@param";
			expression = t.text == "@require" || t.text == "@ensure";
			code = param || expression;
			open = false;
			depth = 0;
			ternaries = 0;
			if (t.text == "@return")
			{
				if (try q = contracts.next())
				{
					code = q.type == QUESTION;
					line_start = q.type == EOL;
				}
			}
			continue;
		}
		line_start = false;
		if (!code) continue;
		switch (t.type)
		{
			case LPAREN:
			case LBRACKET:
			case LBRACE:
				depth++;
			case RPAREN:
			case RBRACKET:
			case RBRACE:
				depth--;
			case QUESTION:
			case CT_TERNARY:
				if (expression && depth <= 0) ternaries++;
			case COLON:
				if (depth <= 0 && ternaries-- <= 0) code = false;
			default:
				break;
		}
		if (!code || (param && (depth > 0 || !is_identifier(t.type)))) continue;   // `[&in]` comes before the name
		sz start = (sz)((iptr)t.text.ptr - (iptr)src.ptr);
		if (!open)
		{
			out.push({ start, start + t.text.len, expression });
			open = true;
		}
		(*out)[out.len() - 1].end = start + t.text.len;
		if (param) code = false;
	}
}

// The uses of `name` in the code of a doc comment.
fn void refs_in_contract(String src, String contract, String name, List{sz}* at)
{
	if (!contract.contains(name)) return;
	List{ContractCode} parts;
	parts.init(mem);
	defer parts.free();
	// the contract lexer takes the closing `*>` for granted and would cut two bytes off a contract without it
	bool closed = contract.ends_with("*>");
	String whole = closed ? contract : string::tformat("%s*>", contract);
	contract_code(whole, whole, &parts);
	sz base = (sz)((iptr)contract.ptr - (iptr)src.ptr);
	foreach (part : parts)
	{
		lexer::Lexer lex;
		lex.init(whole[part.start:part.end - part.start]);
		while (try t = lex.next())
		{
			if (is_identifier(t.type) && t.text == name) at.push(base + part.start + t.offset);
		}
	}
}

// The uses of `name` in one source: row, whether it is a declaration.
fn void refs_in(String src, String name, List{Ref}* out)
{
	if (!src.contains(name)) return;
	ParseResult r = parser::parse(mem, src);
	defer r.free();
	Marks marks = { &r.toks, mem::new_array(bool, r.toks.all.len() + 1) };
	defer mem::free(marks.declared);
	parser::walk(&r.ast, r.ast.root, &mark_declared, &marks);
	uint row = 0;
	sz line = 0;   // where line `row` starts
	sz scanned = 0;
	List{sz} at;   // byte offsets of the uses in one token
	at.init(mem);
	defer at.free();
	foreach (i, t : r.toks.all)
	{
		at.clear();
		if (t.type == CONTRACT) { refs_in_contract(src, t.text, name, &at); }
		else if (is_identifier(t.type) && t.text == name) { at.push(t.offset); }
		foreach (offset : at)
		{
			for (; scanned < offset; scanned++)
			{
				if (src[scanned] != '\n') continue;
				row++;
				line = scanned + 1;
			}
			out.push({ row, (uint)(offset - line), marks.declared[i] });
		}
	}
}

struct RefState
{
	DString* out;
	int limit;
	int total;
	int shown;
	int files;
	String rename_to;   // set: the output is the edits that rename the name, nothing is written
	int collisions;     // uses of rename_to that already exist in the files read
	int lines;          // rename: how many lines change
}

// The uses of `name` in one source, appended to the reply as "file (n)" and one line per line that uses it.
fn void refs_emit(RefState* st, String shown_name, String src, String name)
{
	List{Ref} hits;
	hits.init(tmem);
	refs_in(src, name, &hits);
	if (hits.len() == 0) return;
	st.files++;
	String[] lines = src.tsplit("\n");
	if (st.rename_to.len > 0)
	{
		List{Ref} existing;
		existing.init(tmem);
		refs_in(src, st.rename_to, &existing);
		st.collisions += (int)existing.len();
		rename_lines(st, shown_name, lines, &hits, name);
		return;
	}
	int rows = 0;
	foreach (i, h : hits) if (i == 0 || hits[i - 1].row != h.row) rows++;
	if (st.shown < st.limit) st.out.appendf("%s (%d)\n", shown_name, rows);
	uint prev = uint::max;
	foreach (h : hits)
	{
		if (h.row == prev) continue;
		prev = h.row;
		st.total++;
		if (st.shown >= st.limit) continue;
		st.shown++;
		String text = h.row < lines.len ? lines[h.row].trim() : "";
		st.out.appendf("  %d: %s%s\n", (int)h.row + 1, util::clip(util::sanitize_utf8(text), 150), h.decl ? "   [declaration]" : "");
	}
}

const sz MAX_PLAN_LINE = 200;

// One "- old line / + new line" pair for each line that uses the name; every use on the line is renamed.
fn void rename_lines(RefState* st, String shown_name, String[] lines, List{Ref}* hits, String name)
{
	if (st.shown < st.limit) st.out.appendf("%s\n", shown_name);
	sz i = 0;
	while (i < hits.len())
	{
		uint row = (*hits)[i].row;
		DString fresh = dstring::temp();
		DString columns = dstring::temp();
		sz at = 0;
		String old = row < lines.len ? lines[row] : "";
		for (; i < hits.len() && (*hits)[i].row == row; i++)
		{
			sz col = (*hits)[i].col;
			if (col < at || col + name.len > old.len || old[col:name.len] != name) continue;
			fresh.append(old[at:col - at]);
			fresh.append(st.rename_to);
			at = col + name.len;
			columns.appendf("%s%d", columns.len() > 0 ? ", " : "", (int)col + 1);
			st.total++;
		}
		fresh.append(old[at..]);
		st.lines++;
		if (st.shown >= st.limit) continue;
		st.shown++;
		if (old.len > MAX_PLAN_LINE)   // a line cut for display would hide the edit: say where it is instead
		{
			st.out.appendf("  %d: a line of %d bytes; the name is at column(s) %s\n", (int)row + 1, (int)old.len, columns.str_view());
			continue;
		}
		st.out.appendf("  %d:\n    - %s\n    + %s\n", (int)row + 1, util::sanitize_utf8(old.trim_right()), util::sanitize_utf8(fresh.str_view().trim_right()));
	}
}

// The sources inside a library archive, each in its own memory pool.
fn void refs_in_archive(String archive, String shown, String name, RefState* st) => @pool()
{
	long? size = file::get_size(archive);
	if (catch size) return;
	if (size > MAX_ARCHIVE) return;
	ZipArchive? z = zip::open(tmem, archive);
	if (catch z) return;
	defer (void)z.close();
	long used = 0;
	sz entries = z.count();
	for (sz i = 0; i < entries; i++)
	{
		ZipEntry? e = z.stat_at(i);
		if (catch e) continue;
		if (e.is_directory || e.is_encrypted || !util::is_c3_file(e.name) || e.uncompressed_size > (long)util::MAX_SOURCE) continue;
		used += e.uncompressed_size;
		if (used > MAX_ARCHIVE_BYTES) return;
		refs_entry(&z, &e, shown, name, st);
	}
}

fn void refs_entry(ZipArchive* z, ZipEntry* e, String shown, String name, RefState* st) => @pool()
{
	char[]? data = z.read_file_all(tmem, e.name);
	if (catch data) return;
	refs_emit(st, string::tformat("%s!/%s", shown, util::sanitize_utf8(e.name)), (String)data, name);
}

// Where `query` (an identifier, `Type.name` and `mod::name` search the last part) is used, as the lexer sees it: strings
// and comments are not uses. `root_arg`: the project (default the session's); stdlib: the installed standard library.
fn String refs_reply(String query, String root_arg, bool stdlib, int limit, String rename_to = "")
{
	String name = util::last_part(query.trim());
	if (name.len == 0) return "give query: the name to find, e.g. 'new_server' or 'HashMap.init'";
	bool is_macro = name.starts_with("@");   // a macro is written @name and is found by that
	foreach (k, c : name) if (!(util::ident_char(c) || (k == 0 && is_macro && name.len > 1))) return "query must be one identifier (a name, @macro, or Type.name / module::name)";
	if (rename_to.len > 0)
	{
		if (stdlib) return "rename_to edits your own code; stdlib=true only reads the standard library";
		if (root_arg.len == 0) return "give path (the project to edit) with rename_to: a rename is never planned for the project you used last";
		if (rename_to == name) return "rename_to is the name it already has";
		if (rename_to.starts_with("@") != is_macro) return "a macro is renamed to a macro: give both as @name";
		foreach (k, c : rename_to) if (!(util::ident_char(c) || (k == 0 && is_macro)) || (k == (is_macro ? 1 : 0) && c.is_digit())) return "rename_to must be one identifier";
	}
	List{String} files;
	files.init(tmem);
	String base;
	String label;
	if (stdlib)
	{
		String root = compiler::stdlib_root();
		if (root.len == 0) return "cannot find the standard library sources of the installed c3c";
		base = string::tformat("%s/lib/std", root);
		label = "the standard library";
	}
	else
	{
		String root = root_arg.len > 0 ? root_arg : context::default_project();
		if (root.len == 0) return "give path (a project directory), or check one first; stdlib=true searches the standard library";
		Path? p = path::new(tmem, root);
		if (catch p) return "invalid path";
		Path? abs = p.absolute(tmem);
		if (catch abs) return "invalid path";
		base = (String)abs;
		if (!file::exists(base)) return string::tformat("'%s' does not exist", util::clip(root, 100));
		label = base;
	}
	DString out = dstring::temp();
	if (stdlib)
	{
		Path? bp = path::new(tmem, base);
		if (try bp) collect(bp, &files, 0);
	}
	else { scan_files(base, &files); }
	RefState st = { .out = &out, .limit = limit, .rename_to = rename_to };
	int archives = 0;
	foreach (f : files)
	{
		String shown_name = f.starts_with(base) && f.len > base.len + 1 ? f[base.len + 1..] : f;
		if (is_archive(f))
		{
			archives++;
			refs_in_archive(f, shown_name, name, &st);
			continue;
		}
		long? size = file::get_size(f);
		if (catch size) continue;
		if (size > (long)util::MAX_SOURCE) continue;
		char[]? data = file::load_temp(f);
		if (catch data) continue;
		refs_emit(&st, shown_name, (String)data, name);
	}
	int total = st.total;
	int shown = st.shown;
	int file_count = st.files;
	if (total == 0) return string::tformat("'%s' is not used in %s (%d files%s read). It may be spelled differently there: c3_lookup lists declarations that contain it.", name, label, (int)files.len(), archives > 0 ? string::tformat(", %d library archive(s)", archives) : "");
	if (rename_to.len > 0)
	{
		String warn = st.collisions > 0 ? string::tformat("WARNING: '%s' already occurs %d time(s) in these files; check for a clash first.\n", rename_to, st.collisions) : "";
		String archive_note = archives > 0 ? "Uses inside library archives are not editable and are not in this plan.\n" : "";
		String cut = st.lines > shown ? string::tformat("INCOMPLETE: %d of %d changed lines are shown; raise limit (at most 100) or give a narrower path.\n", shown, st.lines) : "";
		return string::tformat("Rename '%s' to '%s': %d edit(s) on %d line(s) in %d file(s) of %s. Nothing is written. The plan goes by name, not by scope: a local or a field with the same name is in it too. Make the edits, then c3_check.\n%s%s%s%s", name, rename_to, total, st.lines, file_count, label, cut, warn, archive_note, out.str_view());
	}
	if (total > shown) out.appendf("[%d more uses in this search; raise limit or give a narrower path]\n", total - shown);
	return string::tformat("%d use(s) of '%s' in %d file(s) of %s:\n%s", total, name, file_count, label, out.str_view());
}
