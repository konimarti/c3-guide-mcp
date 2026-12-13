module c3guide::util;
import std::os::env;

extern fn CInt chmod(ZString, uint) @if(!env::WIN32);

// `std::io::File.read` -> `read`, `io::printn` -> `printn`: the last part of a qualified name.
fn String last_part(String name)
{
	String s = name[((name.rindex_of("::") ?? -2) + 2)..];
	return s[((s.rindex_of(".") ?? -1) + 1)..];
}

const sz MAX_SOURCE = 1024 * 1024;   // a bigger .c3 file is generated or hostile: it is not parsed

fn bool is_c3_file(String name) => name.ends_with(".c3") || name.ends_with(".c3i");

// Owner-only (0o600) or executable (0o755) mode for a file this server created. No-op on Windows.
fn void set_mode(String file, uint mode)
{
	$if !env::WIN32:
		chmod(file.zstr_tcopy(), mode);
	$endif
}

// Largest n <= max such that s[:n] does not end inside a UTF-8 sequence (a cut in the middle of a
// character would make the whole JSON-RPC line invalid for the client).
fn sz utf8_boundary(String s, sz max)
{
	if (s.len <= max) return s.len;
	sz n = max;
	while (n > 0 && (s[n] & 0xC0) == 0x80) n--;   // s[n] is a continuation byte: step back to its lead byte
	return n;
}

// Like clip, but keeps the last `tail` bytes (from a line start): test output ends with the summary line.
fn String clip_keep_tail(String s, sz max, sz tail)
{
	if (s.len <= max) return s;
	String head = s[:utf8_boundary(s, max - tail)];
	sz cut = head.rindex_of("\n") ?? head.len;
	String end = s[s.len - tail..];
	sz nl = end.index_of("\n") ?? 0;   // start at a line, never in the middle of one (or of a character)
	return string::tformat("%s\n[...cut]\n%s", head[:cut], end[nl + 1..]);
}

// Cut `s` below `max` bytes at a line boundary (else at a character boundary), marking the cut.
fn String clip(String s, sz max)
{
	if (s.len <= max) return s;
	String head = s[:utf8_boundary(s, max)];
	sz cut = head.rindex_of("\n") ?? head.len;
	return string::tformat("%s\n[...cut]", head[:cut]);
}

// The length of `s` without a trailing UTF-8 sequence that was cut in the middle.
fn sz cut_utf8(String s)
{
	sz j = s.len;
	int back = 0;
	while (j > 0 && back < 3 && (s[j - 1] & 0xC0) == 0x80) { j--; back++; }
	if (j == 0) return s.len;
	char lead = s[j - 1];
	sz need = lead >= 0xF0 ? 4 : (lead >= 0xE0 ? 3 : (lead >= 0xC0 ? 2 : 1));
	return s.len - (j - 1) < need ? j - 1 : s.len;
}

fn bool ident_char(char c) @inline => (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';

// `s` with every byte that is not part of well-formed UTF-8 replaced by '?'. Source files can hold anything, and
// a reply with an invalid byte makes the whole JSON-RPC line unreadable for the client.
fn String sanitize_utf8(String s)
{
	DString out = dstring::temp();
	sz i = 0;
	while (i < s.len)
	{
		char c = s[i];
		sz need = c < 0x80 ? 0 : (c >= 0xC2 && c <= 0xDF ? 1 : (c >= 0xE0 && c <= 0xEF ? 2 : (c >= 0xF0 && c <= 0xF4 ? 3 : -1)));
		bool ok = need >= 0 && i + need < s.len;   // the whole sequence is inside the string
		if (need > 0 && ok)
		{
			for (sz k = 1; k <= need; k++) if ((s[i + k] & 0xC0) != 0x80) ok = false;
			if (ok && c == 0xE0 && s[i + 1] < 0xA0) ok = false;    // overlong
			if (ok && c == 0xED && s[i + 1] >= 0xA0) ok = false;   // surrogate
			if (ok && c == 0xF0 && s[i + 1] < 0x90) ok = false;    // overlong
			if (ok && c == 0xF4 && s[i + 1] >= 0x90) ok = false;   // beyond U+10FFFF
		}
		if (need < 0 || !ok)
		{
			out.append_char('?');
			i++;
			continue;
		}
		out.append(s[i:need + 1]);
		i += need + 1;
	}
	return out.str_view();
}

extern fn char* realpath(char*, char*) @if(!env::WIN32);

// The path as the system sees it (links and `..` resolved); "" when it does not exist.
fn String canonical(String p)
{
	$if env::WIN32:
		return p;
	$else
		char[4096] buf;
		char* r = realpath(p.zstr_tcopy(), &buf);
		if (!r) return "";
		return string::tformat("%s", (ZString)&buf);
	$endif
}

enum PathForm { RELATIVE, ROOTED, DRIVE_RELATIVE }

// How `p` starts, for the platform given (a pure function, so every platform can be tested anywhere). ROOTED: `/x`; on
// Windows also `\x` (the root of the current drive), `C:\x`, `C:/x`, `\\server\share`, `//server/share`, `\\?\C:\x`.
// DRIVE_RELATIVE (Windows only): `C:x` and `C:`, which depend on the current folder of a drive and cannot be resolved.
fn PathForm path_form(String p, bool windows)
{
	if (p.len == 0) return RELATIVE;
	if (p[0] == '/') return ROOTED;
	if (!windows) return RELATIVE;
	if (p[0] == '\\') return ROOTED;
	bool drive = p.len >= 2 && p[1] == ':' && ((p[0] >= 'a' && p[0] <= 'z') || (p[0] >= 'A' && p[0] <= 'Z'));
	if (!drive) return RELATIVE;
	return p.len >= 3 && (p[2] == '/' || p[2] == '\\') ? ROOTED : DRIVE_RELATIVE;
}

// True when a component of `p` is `..` (on Windows a backslash separates as well).
fn bool has_dotdot(String p, bool windows)
{
	sz start = 0;
	for (sz i = 0; i <= p.len; i++)
	{
		if (i == p.len || p[i] == '/' || (windows && p[i] == '\\'))
		{
			if (i - start == 2 && p[start] == '.' && p[start + 1] == '.') return true;
			start = i + 1;
		}
	}
	return false;
}

// `p` when it is rooted (or drive-relative: it is not joined to anything), else `root` and `p` joined.
fn String join_root(String root, String p, bool windows) => path_form(p, windows) != RELATIVE ? p : string::tformat("%s/%s", root, p);

// "" when `arg` (a path written in source) can be joined to a folder and checked with `canonical`/`inside`; else why it
// cannot. On Windows `canonical` resolves nothing, so a rooted path or a `..` cannot be shown to stay inside: refused.
fn String unprovable_path(String arg, bool windows)
{
	PathForm f = path_form(arg, windows);
	if (f == DRIVE_RELATIVE) return "drive-relative path (depends on the current folder of a drive)";
	if (!windows) return "";
	if (f == ROOTED) return "absolute path on Windows (cannot be shown to stay inside the project)";
	if (has_dotdot(arg, true)) return "path with .. on Windows (cannot be shown to stay inside the project)";
	return "";
}

// True when `target` is `root` or below it (both canonical).
fn bool inside(String root, String target) => inside_on(root, target, env::WIN32);

// The same for a platform given (on Windows a backslash separates as well).
fn bool inside_on(String root, String target, bool windows) => target == root || (target.len > root.len && target.starts_with(root) && (target[root.len] == '/' || (windows && target[root.len] == '\\')));

// The name after the last separator of `p` (all of it when there is none).
fn String last_part_on(String p, bool windows)
{
	for (sz i = p.len; i > 0; i--) if (p[i - 1] == '/' || (windows && p[i - 1] == '\\')) return p[i..];
	return p;
}

// The folder part of a file path: up to its last separator ("" when it has none; on Windows a backslash separates as well).
fn String dir_of(String f, bool windows)
{
	for (sz i = f.len; i > 0; i--) if (f[i - 1] == '/' || (windows && f[i - 1] == '\\')) return f[:i - 1];
	return "";
}

// Replace every `needle` in `s` by `replacement`. (std String.replace returned corrupted bytes for a 4 KB
// string without a match in c3c 0.8.5, hence the small loop.)
fn String redact(String s, String needle, String replacement)
{
	if (needle.len == 0) return s;
	DString out = dstring::temp();
	while (true)
	{
		sz? at = s.index_of(needle);
		if (catch at) break;
		out.append(s[:at]);
		out.append(replacement);
		s = s[at + needle.len..];
	}
	out.append(s);
	return out.str_view();
}

// ---- scanning C3 text without reading comments and strings as code ----

// Past whitespace and comments (line, nested block, and <* doc *>) from `i`.
fn sz skip_blank(String s, sz i)
{
	while (i < s.len)
	{
		char c = s[i];
		if (c == ' ' || c == '\t' || c == '\n' || c == '\r') { i++; continue; }
		if (c == '/' && i + 1 < s.len && s[i + 1] == '/')
		{
			while (i < s.len && s[i] != '\n') i++;
			continue;
		}
		if (c == '/' && i + 1 < s.len && s[i + 1] == '*')
		{
			int depth = 1;
			i += 2;
			while (i < s.len && depth > 0)
			{
				if (s[i] == '/' && i + 1 < s.len && s[i + 1] == '*') { depth++; i += 2; }
				else if (s[i] == '*' && i + 1 < s.len && s[i + 1] == '/') { depth--; i += 2; }
				else { i++; }
			}
			continue;
		}
		if (c == '<' && i + 1 < s.len && s[i + 1] == '*')
		{
			i += 2;
			while (i + 1 < s.len && !(s[i] == '*' && s[i + 1] == '>')) i++;
			i = i + 2 < s.len ? i + 2 : s.len;
			continue;
		}
		break;
	}
	return i;
}

// Past the string or character literal that starts at `i` (a `"`, `'` or backtick); `*plain` says it held no escape.
fn sz skip_literal(String s, sz i, bool* plain)
{
	char q = s[i++];
	*plain = true;
	while (i < s.len && s[i] != q)
	{
		if (s[i] == '\\' && q != '`') { *plain = false; i++; }
		i++;
	}
	return i < s.len ? i + 1 : s.len;
}
