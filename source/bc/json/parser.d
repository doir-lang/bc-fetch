/// Recursive-descent JSON parser, minifier, and string escape decoder for `bc.json`.
///
/// Examples:
/// ---
/// auto ok = parse(`{"id": 7, "tags": ["a", "b"]}`);
/// scope(exit) bc.json.free(ok.document);
/// assert(ok.error.kind == Status.ok);
/// assert(bc.json.json(ok.document) == `{"id":7,"tags":["a","b"]}`);
///
/// auto bad = parse("{\n  \"id\" 7\n}");
/// assert(bad.error.kind == Status.expectedColon);
/// assert(bad.error.offset == 9);
/// assert(bad.error.line == 2);
/// assert(bad.error.column == 8);
/// assert(bad.error.kind.message == "expected ':' after object key");
/// ---
module bc.json.parser;

static import bc.json;
import bc.json : validateInvariants;
static import fp.dynarray;
import fp.dynarray : growToSize, pushBack, removeLast, size;
static import fp.lifecycle;
static import fp.string;
import fp.string : trimStart;
static import fp.string.numbers;
static import fp.string.utf;

@nogc nothrow:


// --- parsing -----------------------------------------------------------------

/// Why `parse` stopped, or `ok` when it succeeded.
///
/// Examples:
/// ---
/// auto parsed = parse(`{"a" 1}`);
/// assert(parsed.error.kind == Status.expectedColon);
/// ---
enum Status : ubyte {
	ok, /// Parsing succeeded.
	outOfMemory, /// An allocation was refused.
	unexpectedEnd, /// Input ended before a value or container finished.
	unexpectedCharacter, /// A byte could not start a value.
	nestingTooDeep, /// Containers nested deeper than `maxDepth + 1`.
	expectedKey, /// An object member did not start with a quoted string key.
	expectedColon, /// Missing `:` after an object member's key.
	expectedCommaOrClose, /// Expected `,`, `]`, or `}` after an element or member.
	unterminatedString, /// Input ended before a closing `"`.
	controlCharacterInString, /// An unescaped control byte (`< 0x20`) appeared inside a string.
	trailingCharacters, /// Non-whitespace bytes followed the root value.
	tooLarge, /// The input is longer than `maxTextSize`.
}

/// Where and why `parse` failed; all fields are zero on success.
///
/// Examples:
/// ---
/// auto parsed = parse("{\n  \"a\": }");
/// assert(parsed.error.kind == Status.unexpectedCharacter);
/// assert(parsed.error.offset == 9);
/// assert(parsed.error.line == 2);
/// assert(parsed.error.column == 8);
/// ---
struct Error {
	Status kind; /// Why parsing stopped, or `Status.ok` on success.
	size_t offset; /// 0-based byte offset in the input where the error occurred.
	size_t line; /// 1-based line number of `offset`, or 0 on success.
	size_t column; /// 1-based byte column on `line`, or 0 on success.
}

/// Short human-readable description of `kind`, or empty for `Status.ok`.
///
/// Params:
///   kind = Parse status code.
///
/// Returns: Human-readable message slice, or empty string for `Status.ok`.
///
/// Examples:
/// ---
/// assert(Status.expectedColon.message == "expected ':' after object key");
/// assert(Status.ok.message.length == 0);
/// ---
const(char)[] message(Status kind) {
	final switch (kind) {
		case Status.ok: return "";
		case Status.outOfMemory: return "out of memory";
		case Status.unexpectedEnd: return "unexpected end of input";
		case Status.unexpectedCharacter: return "unexpected character";
		case Status.nestingTooDeep: return "nesting too deep";
		case Status.expectedKey: return "expected object key";
		case Status.expectedColon: return "expected ':' after object key";
		case Status.expectedCommaOrClose: return "expected ',' or closing delimiter";
		case Status.unterminatedString: return "unterminated string";
		case Status.controlCharacterInString: return "unescaped control character in string";
		case Status.trailingCharacters: return "trailing characters after value";
		case Status.tooLarge: return "input too large";
	}
}

/// What `parse` gives: the document (empty unless `error.kind == Status.ok`) and error details on failure.
///
/// Examples:
/// ---
/// Parsed parsed = parse(`[1,2]`);
/// scope(exit) bc.json.free(parsed.document);
/// assert(parsed.error.kind == Status.ok);
/// assert(bc.json.json(parsed.document) == "[1,2]");
/// ---
struct Parsed {
	bc.json.Document document; /// What was read.
	Error error; /// Where and why parsing failed, all zero on success.
}

/// Parses `text`, one JSON value with whitespace around it, into a new document holding it minified; `text` need not outlive it.
/// Containers may nest 129 deep.
///
/// Params:
///   text = JSON source text to parse.
///
/// Returns: `Parsed` containing the minified document on success, or an empty document and `error` details on failure.
///
/// Examples:
/// ---
/// auto parsed = parse(` {"a": [1, 2, {"b": null}]} `);
/// scope(exit) bc.json.free(parsed.document);
/// assert(parsed.error.kind == Status.ok);
/// assert(bc.json.json(parsed.document) == `{"a":[1,2,{"b":null}]}`);
/// auto bad = parse(`{"a":}`);
/// assert(bad.error.kind == Status.unexpectedCharacter);
/// assert(bad.error.offset == 5);
/// ---
Parsed parse(const(char)[] text) {
	Parsed result;
	if (text.length > bc.json.maxTextSize) {
		result.error = makeError(text, 0, Status.tooLarge);
		return result;
	}
	Parse parser = Parse(text, 0, &result.document);
	bool ok = text.length == 0 || result.document.text.growToSize(text.length) !is null;
	if (!ok) parser.error = Status.outOfMemory;
	else ok = parser.parseValue(bc.json.noParent);
	if (ok) {
		parser.space();
		if (parser.at != text.length) {
			parser.error = Status.trailingCharacters;
			ok = false;
		}
	}
	if (ok) {
		cast(void) result.document.text.removeLast(text.length - parser.written);
		immutable count = result.document.nodes.size;
		ok = result.document.ids.growToSize(count) !is null;
		if (!ok) parser.error = Status.outOfMemory;
		else {
			foreach (i; 0 .. count) result.document.ids[i] = cast(uint) i;
		}
	}
	if (ok) {
		assert(result.document.validateInvariants, "parse leaves the document valid");
		assert(result.error.kind == Status.ok, "successful parse leaves error status ok");
		return result;
	}
	bc.json.free(result.document);
	result.error = makeError(text, parser.at, parser.error);

	assert(result.document.validateInvariants, "parse leaves the document valid");
	assert(result.error.kind != Status.ok, "failed parse records a non-ok error status");
	return result;
}


// --- package helpers ---------------------------------------------------------

/// One escape decoded to UTF-8, and where what follows it starts.
package(bc.json) struct Unescaped {
	char[4] bytes; /// The UTF-8 bytes.
	size_t size; /// How many of `bytes` are used.
	size_t next; /// Where the text after the escape starts.
}

/// Decodes the escape at `text[i]`, a surrogate pair to one character and a broken `\u` or lone surrogate to U+FFFD.
package(bc.json) Unescaped unescape(const(char)[] text, size_t i) {
	assert(i < text.length, "escape index is within string bounds");
	assert(text[i] == '\\', "escape sequence starts with a backslash");

	immutable escape = i;
	Unescaped unescaped;
	immutable escaped = i + 1 < text.length ? text[i + 1] : '\\';
	i += 2;
	unescaped.size = 1;
	switch (escaped) {
		case 'n':
			unescaped.bytes[0] = '\n';
			break;
		case 'r':
			unescaped.bytes[0] = '\r';
			break;
		case 't':
			unescaped.bytes[0] = '\t';
			break;
		case 'b':
			unescaped.bytes[0] = '\b';
			break;
		case 'f':
			unescaped.bytes[0] = '\f';
			break;
		case 'u':
			uint code = i + 4 <= text.length ? hexDigits(text, i) : uint.max;
			if (code != uint.max) i += 4;
			else code = 0xFFFD;
			if (code >= 0xD800 && code < 0xDC00 && i + 6 <= text.length && text[i] == '\\' && text[i + 1] == 'u') {
				immutable low = hexDigits(text, i + 2);
				if (low >= 0xDC00 && low < 0xE000) {
					code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00);
					i += 6;
				}
			}
			if (code >= 0xD800 && code < 0xE000) code = 0xFFFD;
			unescaped.size = fp.string.utf.encode(code, unescaped.bytes).size;
			break;
		default: unescaped.bytes[0] = escaped;
	}
	unescaped.next = i;

	assert(unescaped.size >= 1, "decoded UTF-8 sequence has at least one byte");
	assert(unescaped.size <= unescaped.bytes.length, "decoded UTF-8 sequence fits in 4-byte buffer");
	assert(unescaped.next >= escape + 2, "escape advanced past backslash and escape tag");
	assert(unescaped.next <= escape + 12, "escape advanced at most a surrogate pair length");
	return unescaped;
}

/// Whether string bytes `raw`, escapes decoded, spell `name`.
package(bc.json) bool keyEquals(const(char)[] raw, const(char)[] name) {
	size_t at = 0;
	size_t i = 0;
	while (i < raw.length) {
		if (raw[i] != '\\') {
			if (at >= name.length || name[at] != raw[i]) return false;
			++at;
			++i;
			continue;
		}
		immutable unescaped = unescape(raw, i);
		if (name.length - at < unescaped.size || name[at .. at + unescaped.size] != unescaped.bytes[0 .. unescaped.size]) return false;
		at += unescaped.size;
		assert(unescaped.next > i, "escape decoding advanced input index");
		i = unescaped.next;
	}

	assert(at <= name.length, "matched key offset stays within key length");
	return at == name.length;
}


// --- helpers -----------------------------------------------------------------

// The four hexadecimal digits at `text[at]` as a number, or `uint.max` if they are not all digits.
private uint hexDigits(const(char)[] text, size_t at) {
	assert(at + 4 <= text.length, "four hex digits remain in input");

	auto parsed = fp.string.numbers.parseUnsigned(text[at .. at + 4], 16);

	assert(parsed.isNull || parsed.get.value <= 0xFFFF, "4-digit hex escape fits in 16 bits");
	return parsed.isNull ? uint.max : cast(uint) parsed.get.value;
}

private struct Parse {
	const(char)[] text;
	size_t at;
	bc.json.Document* document;
	size_t written;
	Status error;
	uint depth;
}

// Computes 1-based line and column of `offset` in `text`, counting `\n`, `\r\n`, and lone `\r` as line breaks.
private Error makeError(const(char)[] text, size_t offset, Status kind) {
	assert(kind != Status.ok, "error helper requires a non-ok status");
	assert(offset <= text.length, "error offset stays within input length");

	size_t line = 1;
	size_t lineStart = 0;
	for (size_t i = 0; i < offset; ++i) {
		if (text[i] == '\n') {
			++line;
			lineStart = i + 1;
		} else if (text[i] == '\r') {
			++line;
			if (i + 1 < offset && text[i + 1] == '\n') ++i;
			lineStart = i + 1;
		}
	}
	immutable column = offset - lineStart + 1;

	assert(line >= 1, "1-based line number is at least 1");
	assert(column >= 1, "1-based column number is at least 1");
	return Error(kind, offset, line, column);
}

private void space(ref Parse parser) {
	immutable from = parser.at;
	// JSON whitespace is only these four, not every ASCII whitespace character.
	parser.at = parser.text.length - parser.text[parser.at .. $].trimStart(" \t\n\r").length;

	assert(parser.at >= from, "whitespace scan did not move backward");
	assert(parser.at <= parser.text.length, "parser cursor stays within input bounds");
}

private bool literal(ref Parse parser, const(char)[] word) {
	assert(word.length > 0, "literal keyword must be non-empty");
	assert(parser.at <= parser.text.length, "parser cursor stays within input bounds");

	if (parser.text.length - parser.at < word.length || parser.text[parser.at .. parser.at + word.length] != word) return false;
	parser.at += word.length;
	return true;
}

private bool stringEnd(ref Parse parser) {
	assert(parser.at < parser.text.length, "parser cursor points at a character in input");
	assert(parser.text[parser.at] == '"', "a string token starts with a quote");

	++parser.at;
	while (parser.at < parser.text.length) {
		immutable character = parser.text[parser.at];
		if (character == '"') {
			++parser.at;
			return true;
		}
		if (character < 0x20) {
			parser.error = Status.controlCharacterInString;
			return false;
		}
		if (character == '\\') {
			if (parser.at + 1 >= parser.text.length) {
				parser.at = parser.text.length;
				parser.error = Status.unterminatedString;
				return false;
			}
			parser.at += 2;
		} else ++parser.at;
	}
	parser.error = Status.unterminatedString;
	return false;
}

private bool numberEnd(ref Parse parser) {
	immutable start = parser.at;
	if (parser.at < parser.text.length && parser.text[parser.at] == '-') ++parser.at;
	immutable digits = parser.at;
	while (parser.at < parser.text.length && ((parser.text[parser.at] >= '0' && parser.text[parser.at] <= '9') || parser.text[parser.at] == '.' || parser.text[parser.at] == 'e' || parser.text[parser.at] == 'E' || parser.text[parser.at] == '+' || parser.text[parser.at] == '-')) ++parser.at;

	assert(parser.at >= digits, "number scan did not move backward past digits");
	assert(digits >= start, "digits offset is at or after number start");
	assert(parser.at <= parser.text.length, "parser cursor stays within input bounds");
	if (parser.at > digits && parser.at > start) return true;
	parser.at = start;
	return false;
}

// Copies `bytes` into the document's text, which was sized for all of the input, so never grows.
private void emit(ref Parse parser, const(char)[] bytes) {
	assert(parser.written + bytes.length <= parser.document.text.size, "written text does not exceed preallocated buffer");

	if (bytes.length) fp.lifecycle.copy(parser.document.text[parser.written .. parser.written + bytes.length], bytes);
	parser.written += bytes.length;
}

// Parses the interior and closing delimiter of an object or array whose opening delimiter `open` was already emitted.
private bool parseContainer(ref Parse parser, bc.json.NodeIndex index, char open) {
	assert(open == '{' || open == '[', "container opens with brace or bracket");
	assert(parser.depth <= bc.json.maxDepth + 1, "nesting depth stays within bound");

	parser.space();
	immutable close = open == '{' ? '}' : ']';
	if (parser.at < parser.text.length && parser.text[parser.at] == close) {
		parser.emit(parser.text[parser.at .. parser.at + 1]);
		++parser.at;
		return true;
	}
	for (;;) {
		if (open == '{') {
			parser.space();
			if (parser.at >= parser.text.length) {
				parser.error = Status.unexpectedEnd;
				return false;
			}
			if (parser.text[parser.at] != '"') {
				parser.error = Status.expectedKey;
				return false;
			}
			if (!parser.parseValue(index)) return false;
			parser.space();
			if (parser.at >= parser.text.length) {
				parser.error = Status.unexpectedEnd;
				return false;
			}
			if (parser.text[parser.at] != ':') {
				parser.error = Status.expectedColon;
				return false;
			}
			parser.emit(":");
			++parser.at;
		}
		if (!parser.parseValue(index)) return false;
		parser.space();
		if (parser.at >= parser.text.length) {
			parser.error = Status.unexpectedEnd;
			return false;
		}
		if (parser.text[parser.at] == ',') {
			parser.emit(",");
			++parser.at;
			continue;
		}
		if (parser.text[parser.at] != close) {
			parser.error = Status.expectedCommaOrClose;
			return false;
		}
		parser.emit(parser.text[parser.at .. parser.at + 1]);
		++parser.at;
		return true;
	}
}

// bounded: maxDepth, which `parser.depth` is checked against
// One value at `parser.at`, appended minified with its descendants, inside node `parent`.
// False if malformed or refused.
private bool parseValue(ref Parse parser, bc.json.ValueId parent) {
	parser.space();
	if (parser.at >= parser.text.length) {
		parser.error = Status.unexpectedEnd;
		return false;
	}
	if (parser.depth > bc.json.maxDepth) {
		parser.error = Status.nestingTooDeep;
		return false;
	}
	immutable index = cast(uint) parser.document.nodes.size;
	if (!parser.document.nodes.pushBack(bc.json.Node(kind: bc.json.Kind.null_, start: cast(uint) parser.written, end: 0, skip: 0, id: index, parent: parent))) {
		parser.error = Status.outOfMemory;
		return false;
	}
	immutable character = parser.text[parser.at];
	immutable from = parser.at;
	bc.json.Kind kind;
	if (character == '{' || character == '[') {
		kind = character == '{' ? bc.json.Kind.object : bc.json.Kind.array;
		parser.emit(parser.text[parser.at .. parser.at + 1]);
		++parser.at;
		++parser.depth;
		scope(exit) --parser.depth;
		if (!parser.parseContainer(index, character)) return false;
	} else {
		if (character == '"') {
			kind = bc.json.Kind.string_;
			if (!parser.stringEnd()) return false;
		} else if (parser.literal("true")) kind = bc.json.Kind.true_;
		else if (parser.literal("false")) kind = bc.json.Kind.false_;
		else if (parser.literal("null")) kind = bc.json.Kind.null_;
		else if (parser.numberEnd()) kind = bc.json.Kind.number;
		else {
			parser.error = Status.unexpectedCharacter;
			return false;
		}
		parser.emit(parser.text[from .. parser.at]);
	}
	auto node = &parser.document.nodes[index];
	node.kind = kind;
	node.end = cast(uint) parser.written;
	node.skip = cast(uint) parser.document.nodes.size;

	assert(node.end > node.start, "container spans a positive byte range");
	assert(node.skip > index, "node skip index advances past the node itself");
	assert(parser.depth <= bc.json.maxDepth, "nesting depth is within maxDepth");
	return true;
}


// --- tests -------------------------------------------------------------------

@system unittest {
	import bc.json : boolean, consistent, decode, exists, integer, json, kind, root, source, view;
	static import fp.testing;

	auto parsed = parse(" {\n\t\"list\" : [0, \"a b\", {}, [ ]],\r\"n\": null } ");
	scope(exit) bc.json.free(parsed.document);
	assert(parsed.error.kind == Status.ok, "parser completed without error");
	assert(parsed.document.json == `{"list":[0,"a b",{},[]],"n":null}`, "parsing drops the whitespace");
	assert(parsed.document.consistent, "document is consistent");
	assert(parsed.document.validateInvariants, "parse leaves the document valid");
	auto rootValue = parsed.document.root;
	assert(bc.json.size(rootValue["list"]) == 4, "the list keeps its four elements");
	assert(rootValue["list"][2].kind == bc.json.Kind.object, "the third element is an object");
	assert(rootValue["n"].kind == bc.json.Kind.null_, "a JSON null parses as Kind.null_");
	assert(!rootValue["list"]["x"].exists, "indexing an array by name is missing");
	assert(!rootValue["n"][0].exists, "indexing null by position is missing");
	assert(!bc.json.Value.init["a"].exists, "indexing a default value is missing");

	struct BadCase {
		const(char)[] input;
		Status kind;
		size_t offset;
		size_t line;
		size_t column;
	}
	static immutable BadCase[15] badCases = [
		BadCase(`{`, Status.unexpectedEnd, 1, 1, 2),
		BadCase(`{"a"`, Status.unexpectedEnd, 4, 1, 5),
		BadCase(`[1`, Status.unexpectedEnd, 2, 1, 3),
		BadCase(`[1,]`, Status.unexpectedCharacter, 3, 1, 4),
		BadCase(`{"a" 1}`, Status.expectedColon, 5, 1, 6),
		BadCase(`[1 2]`, Status.expectedCommaOrClose, 3, 1, 4),
		BadCase(`"open`, Status.unterminatedString, 5, 1, 6),
		BadCase("\"trail\\", Status.unterminatedString, 7, 1, 8),
		BadCase(`tru`, Status.unexpectedCharacter, 0, 1, 1),
		BadCase(`-`, Status.unexpectedCharacter, 0, 1, 1),
		BadCase(`1 2`, Status.trailingCharacters, 2, 1, 3),
		BadCase(``, Status.unexpectedEnd, 0, 1, 1),
		BadCase(`{"a":1,}`, Status.expectedKey, 7, 1, 8),
		BadCase("\"a\nb\"", Status.controlCharacterInString, 2, 1, 3),
		BadCase(`{1:2}`, Status.expectedKey, 1, 1, 2),
	];
	foreach (badCase; badCases) {
		const failed = parse(badCase.input);
		assert(failed.error == Error(badCase.kind, badCase.offset, badCase.line, badCase.column), "each bad input reports its kind and position");
		assert(failed.error.kind.message.length > 0, "error status has a non-empty message");
		assert(failed.document.nodes.isNull, "failed parse leaves no node allocation");
		assert(failed.document.text.isNull, "failed parse leaves no text allocation");
	}
	// Multiline line/column tracking across `\n`, `\r\n`, and lone `\r`.
	const multi = parse("{\n  \"a\": 1,\r\n  \"b\": [\r  x]}");
	assert(multi.error == Error(Status.unexpectedCharacter, 24, 4, 3), "the error position counts lines and columns");
	assert(Status.ok.message == "", "ok has an empty message");

	char[2 * (bc.json.maxDepth + 2)] deep = '[';
	deep[bc.json.maxDepth + 2 .. $] = ']';
	auto deepest = parse(deep[1 .. $ - 1]);
	scope(exit) bc.json.free(deepest.document);
	assert(deepest.error.kind == Status.ok, "nesting at maxDepth parses successfully");
	const tooDeep = parse(deep[]);
	assert(tooDeep.error == Error(Status.nestingTooDeep, bc.json.maxDepth + 1, 1, bc.json.maxDepth + 2), "nesting past maxDepth reports nestingTooDeep");
	assert(tooDeep.error.kind.message == "nesting too deep", "nestingTooDeep names itself");

	auto numbers = parse(`[12, -7, 1.5, 99999999999999999999, "x", -9223372036854775808, 9223372036854775808, 1e3]`);
	scope(exit) bc.json.free(numbers.document);
	auto numbersRoot = numbers.document.root;
	assert(numbersRoot[0].integer.get == 12, "parsed positive integer is 12");
	assert(numbersRoot[1].integer.get == -7, "parsed negative integer is -7");
	assert(numbersRoot[5].integer.get == long.min, "parsed minimum 64-bit integer is long.min");
	foreach (i; [2, 3, 4, 6, 7]) assert(numbersRoot[i].integer.isNull, "out-of-range or non-integer number returns empty integer");
	assert(numbersRoot[0].boolean.isNull, "number returns empty boolean");
	assert(numbersRoot[0].view is null, "number returns null string view");
	assert(numbersRoot[9].source is null, "out-of-bounds element has null source");

	auto escaped = parse(`"éÉ\uZZZZ😀\ud83dA\ude00\/\"\\\n\r\t\b\f"`);
	scope(exit) bc.json.free(escaped.document);
	auto decoded = escaped.document.root.decode;
	assert(!decoded.isNull, "escaped string decoded successfully");
	scope(exit) fp.string.free(decoded.get);
	assert(fp.string.slice(decoded.get) == "éÉ\uFFFDZZZZ\U0001F600\uFFFDA\uFFFD/\"\\\n\r\t\b\f", "escapes decode, with bad surrogates as U+FFFD");
	assert(escaped.document.root[0].decode.get.isNull, "empty string decodes to empty String");
	auto pair = parse(`"\ud83d\ude00!"`);
	scope(exit) bc.json.free(pair.document);
	auto joined = pair.document.root.decode;
	assert(!joined.isNull, "surrogate pair decoded successfully");
	scope(exit) fp.string.free(joined.get);
	assert(fp.string.slice(joined.get) == "\U0001F600!", "a surrogate pair joins into one character");
	// A broken `\u` decodes longer than it is spelled: two bytes to U+FFFD's three.
	auto broken = parse(`"\u\u"`);
	scope(exit) bc.json.free(broken.document);
	auto grown = broken.document.root.decode;
	assert(!grown.isNull, "lone surrogate decoded with replacement character");
	scope(exit) fp.string.free(grown.get);
	assert(fp.string.slice(grown.get) == "\uFFFD\uFFFD", "lone surrogates become replacement characters");
	assert(fp.string.size(grown.get) > broken.document.root.view.length, "replacement UTF-8 is longer than raw surrogate escape");

	auto keys = parse(`{"a\"b":1,"é":2,"ab":3}`);
	scope(exit) bc.json.free(keys.document);
	assert(keys.document.root["a\"b"].integer.get == 1, "an escaped key matches its decoded name");
	assert(keys.document.root["é"].integer.get == 2, "a non-ASCII key matches");
	assert(keys.document.root["ab"].integer.get == 3, "a key spelled with an escape matches its plain spelling");
	assert(!keys.document.root["a"].exists, "a key prefix does not match");

	auto previous = fp.testing.limitAllocations(0);
	const oom = parse("[1]");
	assert(oom.error == Error(Status.outOfMemory, 0, 1, 1), "zero-budget parse reports outOfMemory at start");
	assert(oom.error.kind.message == "out of memory", "outOfMemory names itself");
	// Input past maxTextSize is refused before any byte is read, so a slice that only claims that length shows it.
	static immutable char[1] opening = ['['];
	const huge = parse(opening.ptr[0 .. bc.json.maxTextSize + 1]);
	assert(huge.error.kind == Status.tooLarge, "input past maxTextSize is refused");
	assert(huge.error.kind.message == "input too large", "tooLarge names itself");
	assert(huge.document.nodes.isNull, "a refused input gets no nodes");
	assert(escaped.document.root.decode.isNull, "decode returns empty on allocation refusal");
	assert(rootValue["list"][1].decode.isNull, "decoding fails when its allocation is refused");
	fp.testing.restoreAllocator(previous);
	for (size_t budget = 1;; ++budget) {
		assert(budget < bc.json.budgetLimit, "some budget lets the work finish");
		previous = fp.testing.limitAllocations(budget);
		auto starved = parse(`[1,{"a":[2]}]`);
		fp.testing.restoreAllocator(previous);
		scope(exit) bc.json.free(starved.document);
		if (starved.error.kind == Status.ok) break;
		assert(starved.error.kind == Status.outOfMemory, "refused allocation reports outOfMemory");
		assert(starved.document.nodes.isNull, "out-of-memory parse leaves no node allocation");
		assert(starved.document.text.isNull, "out-of-memory parse leaves no text allocation");
	}
}

@system unittest {
	import bc.json : consistent, json, pretty;
	static import fp.algorithms;
	static import fp.testing;
	static immutable string[6] scalars = [`0`, `-12.5e3`, `true`, `null`, `"a b"`, `"\u00e9\n"`];
	static immutable string[4] gaps = ["", " ", "\n\t", "\r\n  "];

	static bool writeRandom(ref fp.algorithms.Random random, ref fp.string.String out_, size_t depth) {
		bool gap() { return fp.string.concatenate(out_, gaps[fp.algorithms.randomBelow(random, gaps.length)]); }
		immutable kind = depth >= 6 ? 0 : fp.algorithms.randomBelow(random, 4);
		if (kind < 2) return gap() && fp.string.concatenate(out_, scalars[fp.algorithms.randomBelow(random, scalars.length)]) && gap();
		immutable object = kind == 2;
		immutable opener = object ? "{" : "[";
		if (!gap() || !fp.string.concatenate(out_, opener)) return false;
		immutable count = fp.algorithms.randomBelow(random, 4);
		foreach (i; 0 .. count) {
			if (i && !fp.string.concatenate(out_, ",")) return false;
			if (object && !(gap() && fp.string.append(out_, '"', "k", i, '"') && gap() && fp.string.concatenate(out_, ":"))) return false;
			if (!writeRandom(random, out_, depth + 1)) return false;
		}
		immutable closer = object ? "}" : "]";
		return gap() && fp.string.concatenate(out_, closer) && gap();
	}

	auto random = fp.algorithms.createRandom(404);
	size_t refused = 0;
	size_t malformed = 0;
	foreach (round; 0 .. 300) {
		fp.string.String text;
		scope(exit) fp.string.free(text);
		assert(writeRandom(random, text, 0), "random JSON generator wrote document");
		auto first = parse(fp.string.slice(text));
		scope(exit) bc.json.free(first.document);
		assert(first.error.kind == Status.ok, "generated JSON parsed cleanly");
		assert(first.document.consistent, "document is consistent");

		auto laidOut = first.document.pretty(gaps[1 + fp.algorithms.randomBelow(random, 3)]);
		assert(!laidOut.isNull, "generated JSON pretty-printed cleanly");
		scope(exit) fp.string.free(laidOut.get);
		auto second = parse(fp.string.slice(laidOut.get));
		scope(exit) bc.json.free(second.document);
		assert(second.error.kind == Status.ok, "pretty-printed JSON reparsed cleanly");
		assert(second.document.json == first.document.json, "pretty-printed JSON round-trips identically");
		auto third = parse(first.document.json);
		scope(exit) bc.json.free(third.document);
		assert(third.error.kind == Status.ok, "re-serialized JSON reparsed cleanly");
		assert(third.document.json == first.document.json, "compact JSON round-trips identically");

		auto previous = fp.testing.limitAllocations(fp.algorithms.randomBelow(random, 3));
		auto rationed = parse(fp.string.slice(text));
		fp.testing.restoreAllocator(previous);
		scope(exit) bc.json.free(rationed.document);
		refused += rationed.error.kind != Status.ok;
		if (rationed.error.kind == Status.ok) assert(rationed.document.json == first.document.json, "rationed parse matches original JSON");
		else {
			assert(rationed.error.kind == Status.outOfMemory, "rationed parse failure reports outOfMemory");
			assert(rationed.document.nodes.isNull, "failed rationed parse leaves no node allocation");
			assert(rationed.document.text.isNull, "failed rationed parse leaves no text allocation");
		}

		text.ptr[fp.algorithms.randomBelow(random, fp.string.size(text))] = "{}[],:\"x0 "[fp.algorithms.randomBelow(random, 10)];
		auto damaged = parse(fp.string.slice(text));
		scope(exit) bc.json.free(damaged.document);
		immutable failed = damaged.error.kind != Status.ok;
		malformed += failed;
		if (failed) assert(damaged.document.nodes.isNull, "failed damaged parse leaves no node allocation");
		else assert(damaged.document.consistent, "document is consistent");
	}
	assert(refused > 30, "rationed fuzz loop hit enough out-of-memory paths");
	assert(malformed > 100, "mutation fuzz loop rejected enough malformed inputs");
}
