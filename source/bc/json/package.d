/// JSON for `-betterC`, which has no Phobos.
/// A `Document` is minified JSON text with an index of its values over it: `parse` reads one, `json` gives its text and `pretty` lays that out for reading.
/// A `Value` names one value of a document; look further in with `v["key"]` and `v[i]`.
///
/// Examples:
/// ---
/// auto p = parse(`{ "params": {"limit": 5, "trace": true} }`);
/// scope(exit) free(p.document);
/// assert(p.error.kind == Status.ok);
/// assert(p.document.json == `{"params":{"limit":5,"trace":true}}`);
/// auto params = p.document.root["params"];
/// assert(params["limit"].integer.get == 5);
/// assert(params["trace"].boolean.get);
/// assert(!params["trace"]["deeper"].exists);
/// ---
module bc.json;

public import bc.json.parser;

static import std.typecons;

static import fp.dynarray;
import fp.dynarray : size, slice;
static import fp.string;
import fp.string : concatenate;
static import fp.string.numbers;
static import fp.tree;
static import std.typecons;

@nogc nothrow:


// --- documents ---------------------------------------------------------------

/// What a value is: `missing` for a `Value` that names none.
///
/// Examples:
/// ---
/// auto p = parse(`{"a":1}`);
/// scope(exit) free(p.document);
/// assert(p.document.root.kind == Kind.object);
/// assert(p.document.root["a"].kind == Kind.number);
/// assert(p.document.root["b"].kind == Kind.missing);
/// ---
enum Kind : ubyte { missing, null_, false_, true_, number, string_, array, object }

/// One value of a document, in preorder after its container, so its next sibling is `nodes[i].skip`.
/// An object's members are a key `string_` node followed by its value.
/// Its bytes in the document's `text` are its JSON, a string's quotes and escapes included.
///
/// Examples:
/// ---
/// auto p = parse(`[1]`);
/// scope(exit) free(p.document);
/// Node rootNode = p.document.nodes[0];
/// assert(rootNode.kind == Kind.array);
/// assert(rootNode.skip == 2);
/// ---
struct Node {
	Kind kind; /// What it is; never `missing`.
	uint start; /// Its first byte.
	uint end; /// Past its last byte.
	uint skip; /// The index of the node after its descendants.
	uint id; /// Its stable id: `ids[id]` is its index.
	uint parent; /// Its container's id, or `uint.max` for the root.
}

/// A JSON document: its minified text and its values in preorder over it, the first the root.
/// Plain data, released by `free`; `Document.init` is empty and has no root.
///
/// Examples:
/// ---
/// Document d;
/// scope(exit) free(d);
/// assert(d.validateInvariants);
/// assert(d.json.length == 0);
/// ---
struct Document {
	fp.dynarray.DynamicArray!char text; /// Its JSON, minified.
	fp.dynarray.DynamicArray!Node nodes; /// Its values in preorder.
	fp.dynarray.DynamicArray!uint ids; /// Each id's current node index, `uint.max` once its node is removed.
}

/// One value of a document, or none: a `missing` value, which every lookup through it gives too.
/// Plain data; it does not own its document, which must not move while it is used.
///
/// Examples:
/// ---
/// auto p = parse(`{"a":[10]}`);
/// scope(exit) free(p.document);
/// Value v = p.document.root["a"][0];
/// assert(v.integer.get == 10);
/// ---
struct Value {
@nogc nothrow:
	Document* document; /// The document it is in.
	uint id = dead; /// Its node's id.

	/// Member `name`'s value, comparing keys with their escapes decoded; missing if there is none or this is not an object.
	///
	/// Params:
	///   name = Unescaped object member key to look up.
	///
	/// Returns: Matching member `Value`, or a missing `Value`.
	///
	/// Examples:
	/// ---
	/// auto p = parse(`{"a":{"b!":2}}`);
	/// scope(exit) free(p.document);
	/// assert(p.document.root["a"]["b!"].integer.get == 2);
	/// assert(!p.document.root["x"]["y"].exists);
	/// ---
	Value opIndex(const(char)[] name) {
		immutable o = document.indexOf(id);
		if (o == dead || document.nodes[o].kind != Kind.object) return Value(document);
		for (uint k = o + 1; k < document.nodes[o].skip; k = document.nodes[k + 1].skip) {
			assert(k + 1 < document.nodes[o].skip, "object key without its value");
			immutable key = document.nodes[k];
			assert(key.kind == Kind.string_, "object key node is a string");
			assert(key.end - key.start >= 2, "key string includes quotes");
			if (bc.json.parser.keyEquals(document.text[key.start + 1 .. key.end - 1], name)) return Value(document, document.nodes[k + 1].id);
		}
		return Value(document);
	}

	/// Element `i`; missing past the end or if this is not an array.
	///
	/// Params:
	///   i = Zero-based array element index.
	///
	/// Returns: Element `Value` at `i`, or a missing `Value`.
	///
	/// Examples:
	/// ---
	/// auto p = parse(`[10,[20]]`);
	/// scope(exit) free(p.document);
	/// assert(p.document.root[1][0].integer.get == 20);
	/// assert(!p.document.root[2].exists);
	/// ---
	Value opIndex(size_t i) {
		immutable a = document.indexOf(id);
		if (a == dead || document.nodes[a].kind != Kind.array) return Value(document);
		uint e = a + 1;
		for (; e < document.nodes[a].skip && i; --i) {
			assert(document.nodes[e].skip > e, "node skip advances forward");
			e = document.nodes[e].skip;
		}

		assert(e <= document.nodes[a].skip, "element cursor within array bounds");
		return e < document.nodes[a].skip ? Value(document, document.nodes[e].id) : Value(document);
	}
}

/// Releases `d`'s text, nodes and ids, leaving it empty.
///
/// Params:
///   d = Document to free.
///
/// Examples:
/// ---
/// auto p = parse("[1]");
/// free(p.document);
/// assert(p.document.nodes.isNull);
/// assert(p.document.json.length == 0);
/// ---
void free(ref Document d) {
	assert(d.ids.isNull || d.ids.size >= d.nodes.size, "id table covers all nodes");

	fp.dynarray.free(d.text);
	fp.dynarray.free(d.nodes);
	fp.dynarray.free(d.ids);
	d = Document.init;

	assert(d.validateInvariants, "freed document invariants hold");
}

/// Whether `d`'s nodes and ids agree with one another and with its text: each node lies within the text and within its parent, its descendants follow it up to its `skip`, the root's run covers every node, and `ids` maps each live id to the node holding it.
/// It reads only `d`, so every parse asserts it.
///
/// Params:
///   d = Document to validate.
///
/// Returns: True if all structural invariants hold.
///
/// Examples:
/// ---
/// auto p = parse(`{"a":[1,2]}`);
/// scope(exit) free(p.document);
/// assert(p.document.validateInvariants);
/// p.document.nodes[1].skip = 9;
/// assert(!p.document.validateInvariants);
/// ---
bool validateInvariants(ref const Document d) @trusted {
	immutable count = d.nodes.size;
	immutable bytes = d.text.size;
	immutable ids = d.ids.size;
	if (count == 0) return bytes == 0;
	if (d.nodes[0].parent != dead || d.nodes[0].skip != count) return false;
	foreach (k; 0 .. count) {
		const n = &d.nodes[k];
		if (n.kind == Kind.missing || n.start > n.end || n.end > bytes || n.skip <= k || n.skip > count) return false;
		if (n.id >= ids || d.ids[n.id] != k) return false;
		if (k == 0) continue;
		if (n.parent >= ids || d.ids[n.parent] >= k) return false;
		const parent = &d.nodes[d.ids[n.parent]];
		if (n.start < parent.start || n.end > parent.end || n.skip > parent.skip) return false;
	}
	foreach (id; 0 .. ids)
		if (d.ids[id] != dead && (d.ids[id] >= count || d.nodes[d.ids[id]].id != id)) return false;
	return true;
}


// --- reading -----------------------------------------------------------------

/// `d`'s root value; missing if `d` is empty.
///
/// Params:
///   d = Document to read.
///
/// Returns: Root `Value`, or a missing `Value` if `d` is empty.
///
/// Examples:
/// ---
/// Document d;
/// assert(!d.root.exists);
/// ---
Value root(ref Document d) {
	assert(d.validateInvariants, "document invariants hold");
	assert(d.nodes.size == 0 || d.nodes[0].parent == dead, "root node has no parent");

	return Value(&d, d.nodes.size ? d.nodes[0].id : dead);
}

/// `d`'s JSON text, minified; empty for an empty document.
/// It stays valid until the next edit.
///
/// Params:
///   d = Document to read.
///
/// Returns: Minified JSON text slice, or null if empty.
///
/// Examples:
/// ---
/// auto p = parse("[ true ,null ]");
/// scope(exit) free(p.document);
/// assert(p.document.json == "[true,null]");
/// ---
const(char)[] json(ref const Document d) {
	assert(d.validateInvariants, "document invariants hold");
	assert(d.nodes.size > 0 || d.text.size == 0, "empty document has empty text");

	return d.text.isNull ? null : d.text.slice;
}

/// What `v` is: `Kind.missing` if it names no value.
///
/// Params:
///   v = Value handle to inspect.
///
/// Returns: `Kind` of `v`, or `Kind.missing`.
///
/// Examples:
/// ---
/// auto p = parse(`{"a":"x"}`);
/// scope(exit) free(p.document);
/// assert(p.document.root.kind == Kind.object);
/// assert(p.document.root["a"].kind == Kind.string_);
/// assert(p.document.root["b"].kind == Kind.missing);
/// ---
Kind kind(Value v) {
	immutable n = v.document.indexOf(v.id);
	assert(n == dead || v.document.nodes[n].kind != Kind.missing, "live node has non-missing kind");

	return n == dead ? Kind.missing : v.document.nodes[n].kind;
}

/// Whether `v` names a value, `null` included.
///
/// Params:
///   v = Value handle to inspect.
///
/// Returns: True if `v` refers to a live node.
///
/// Examples:
/// ---
/// auto p = parse(`{"a":null}`);
/// scope(exit) free(p.document);
/// assert(p.document.root["a"].exists);
/// assert(!p.document.root["b"].exists);
/// ---
bool exists(Value v) {
	return v.kind != Kind.missing;
}

/// The number of elements of an array or members of an object; 0 for anything else.
///
/// Params:
///   v = Value handle to measure.
///
/// Returns: Element or member count, or 0 for non-containers.
///
/// Examples:
/// ---
/// auto p = parse(`[[],{"a":1,"b":2},3]`);
/// scope(exit) free(p.document);
/// assert(p.document.root.size == 3);
/// assert(p.document.root[1].size == 2);
/// assert(p.document.root[2].size == 0);
/// ---
size_t size(Value v) {
	assert(v.document is null || (*v.document).validateInvariants, "document invariants hold");

	immutable n = v.document.indexOf(v.id);
	if (n == dead || (v.document.nodes[n].kind != Kind.array && v.document.nodes[n].kind != Kind.object)) return 0;
	immutable step = v.document.nodes[n].kind == Kind.object ? 1 : 0;
	size_t count = 0;
	for (uint k = n + 1; k < v.document.nodes[n].skip; k = v.document.nodes[k + step].skip) ++count;

	assert(count * (1 + step) <= v.document.nodes[n].skip - n - 1, "counted children fit within container skip");
	return count;
}

/// `v`'s JSON text, minified; null if it is missing.
/// It stays valid until the next edit.
///
/// Params:
///   v = Value handle to slice.
///
/// Returns: Minified JSON source slice for `v`, or null if missing.
///
/// Examples:
/// ---
/// auto p = parse(`{"id": [1, "x"]}`);
/// scope(exit) free(p.document);
/// assert(p.document.root["id"].source == `[1,"x"]`);
/// assert(p.document.root["no"].source is null);
/// ---
const(char)[] source(Value v) {
	immutable n = v.document.indexOf(v.id);
	assert(n == dead || v.document.nodes[n].start <= v.document.nodes[n].end, "node span is ordered");
	assert(n == dead || v.document.nodes[n].end <= v.document.text.size, "node span fits in text");

	return n == dead ? null : v.document.text[v.document.nodes[n].start .. v.document.nodes[n].end];
}

/// A string's bytes between its quotes, escapes left as written, without allocating; null if `v` is not a string.
/// It stays valid until the next edit.
///
/// Params:
///   v = Value handle to view.
///
/// Returns: Raw string contents without surrounding quotes, or null if not a string.
///
/// Examples:
/// ---
/// auto p = parse(`["a\"b", 1]`);
/// scope(exit) free(p.document);
/// assert(p.document.root[0].view == `a\"b`);
/// assert(p.document.root[1].view is null);
/// ---
const(char)[] view(Value v) {
	if (v.kind != Kind.string_) return null;
	auto s = v.source;

	assert(s.length >= 2, "string token includes quotes");
	assert(s[0] == '"', "string token starts with quote");
	assert(s[$ - 1] == '"', "string token ends with quote");
	return s[1 .. $ - 1];
}

/// `v` as an integer; null if it is not a number, has a fraction or exponent, or does not fit in a `long`.
///
/// Params:
///   v = Value handle to parse as a signed integer.
///
/// Returns: Parsed `long`, or an empty `Nullable`.
///
/// Examples:
/// ---
/// auto p = parse(`[-7, 1.5, "x"]`);
/// scope(exit) free(p.document);
/// assert(p.document.root[0].integer.get == -7);
/// assert(p.document.root[1].integer.isNull);
/// assert(p.document.root[2].integer.get(3) == 3);
/// ---
std.typecons.Nullable!long integer(Value v) {
	alias Result = typeof(return);
	if (v.kind != Kind.number) return Result.init;
	auto parsed = fp.string.numbers.parseSigned(v.source);
	return parsed.isNull ? Result.init : Result(parsed.get.value);
}

/// `v` as a finite floating-point number; null unless it is a JSON number that fits in a finite `double`.
///
/// Params:
///   v = Value handle to inspect.
///
/// Returns: Finite floating-point value, or an empty `Nullable`.
///
/// Examples:
/// ---
/// auto p = parse(`[1.5, -2e3, "x"]`);
/// scope(exit) free(p.document);
/// assert(p.document.root[0].floating.get == 1.5);
/// assert(p.document.root[1].floating.get == -2000.0);
/// assert(p.document.root[2].floating.isNull);
/// ---
std.typecons.Nullable!double floating(Value v) {
	alias Result = typeof(return);
	if (v.kind != Kind.number) return Result.init;
	immutable parsed = fp.string.numbers.parseFloat(v.source);
	if (parsed.isNull) return Result.init;
	immutable value = parsed.get.value;
	if (value != value || value == double.infinity || value == -double.infinity) return Result.init;
	return Result(value);
}

/// `v` as a boolean; null unless it is `true` or `false`.
///
/// Params:
///   v = Value handle to inspect.
///
/// Returns: Boolean value, or an empty `Nullable`.
///
/// Examples:
/// ---
/// auto p = parse(`[false, 0]`);
/// scope(exit) free(p.document);
/// assert(p.document.root[0].boolean.get == false);
/// assert(p.document.root[1].boolean.isNull);
/// ---
std.typecons.Nullable!bool boolean(Value v) {
	alias Result = typeof(return);
	immutable k = v.kind;
	return k == Kind.true_ || k == Kind.false_ ? Result(k == Kind.true_) : Result.init;
}

/// A string's value with its escapes decoded, `\u` surrogate pairs included, as a new `fp.string.String` the caller frees.
/// The empty string, or anything not a string, gives an empty `String`.
///
/// Params:
///   v = String value handle to decode.
///
/// Returns: Decoded `fp.string.String`, or an empty `Nullable` if allocation is refused.
///
/// Examples:
/// ---
/// static import fp.string;
/// auto p = parse(`"a\nbé😀"`);
/// scope(exit) free(p.document);
/// auto s = p.document.root.decode;
/// assert(!s.isNull);
/// scope(exit) fp.string.free(s.get);
/// assert(fp.string.slice(s.get) == "a\nbé\U0001F600");
/// ---
std.typecons.Nullable!(fp.string.String) decode(Value v) {
	alias Result = typeof(return);
	auto s = v.view;
	fp.string.String out_;
	size_t from = 0;
	size_t i = 0;
	while (i < s.length) {
		if (s[i] != '\\') {
			++i;
			continue;
		}
		immutable u = bc.json.parser.unescape(s, i);
		assert(u.next > i, "unescape advances cursor");
		assert(u.next <= s.length, "unescape stays within string");
		if (!out_.concatenate(s[from .. i]) || !out_.concatenate(u.bytes[0 .. u.size])) {
			fp.string.free(out_);
			return Result.init;
		}
		i = from = u.next;
	}
	if (!out_.concatenate(s[from .. $])) {
		fp.string.free(out_);
		return Result.init;
	}

	// The longest growth is a broken `\u`, two bytes decoding to U+FFFD's three.
	assert(fp.string.size(out_) <= s.length + s.length / 2 + 1, "decoded length within worst-case bound");
	return Result(out_);
}

/// `d`'s JSON laid out for reading: one member or element per line, each nesting level indented by `indent` once more, `": "` after keys, and empty containers kept as `{}` and `[]`.
/// A new `fp.string.String` the caller frees; an empty `String` for an empty document.
///
/// Returns an empty `Nullable` if an allocation is refused.
///
/// Examples:
/// ---
/// static import fp.string;
/// auto p = parse(`{"a":[1,{}],"b":"x"}`);
/// scope(exit) free(p.document);
/// auto s = p.document.pretty("  ");
/// assert(!s.isNull);
/// scope(exit) fp.string.free(s.get);
/// assert(fp.string.slice(s.get) == "{\n  \"a\": [\n    1,\n    {}\n  ],\n  \"b\": \"x\"\n}");
/// ---
std.typecons.Nullable!(fp.string.String) pretty(ref const Document d, const(char)[] indent = "\t") {
	assert(d.validateInvariants, "document invariants hold");

	alias Result = typeof(return);
	fp.string.String out_;
	if (d.nodes.size && !d.layOut(indent, out_)) {
		fp.string.free(out_);
		return Result.init;
	}

	assert(fp.string.size(out_) >= d.text.size, "pretty output is at least as long as minified text");
	return Result(out_);
}


// --- iterating ---------------------------------------------------------------

/// An array's elements front to back, from `elements`.
/// Removing the front element ends it early.
///
/// Examples:
/// ---
/// auto p = parse(`[1,2]`);
/// scope(exit) free(p.document);
/// Elements e = p.document.root.elements;
/// assert(e.front.integer.get == 1);
/// ---
struct Elements {
@nogc nothrow:
	Value front; /// The element at the front.

	/// Whether every element has been seen.
	///
	/// Returns: True when no elements remain.
	///
	/// Examples:
	/// ---
	/// auto p = parse(`[1,2]`);
	/// scope(exit) free(p.document);
	/// auto e = p.document.root.elements;
	/// e.popFront();
	/// assert(!e.empty);
	/// assert(e.front.integer.get == 2);
	/// e.popFront();
	/// assert(e.empty);
	/// ---
	bool empty() { return !front.exists; }

	/// Ditto
	void popFront() {
		auto d = front.document;
		immutable n = d.indexOf(front.id);
		if (n == dead) return;
		immutable next = d.nodes[n].skip;
		assert(next > n, "node skip advances forward");
		front = next < d.nodes.size && d.nodes[next].parent == d.nodes[n].parent ? Value(d, d.nodes[next].id) : Value(d);
	}
}

/// The elements of array `v`; none if it is not an array.
///
/// Params:
///   v = Array value handle to iterate.
///
/// Returns: `Elements` range over `v`, or an empty range if not an array.
///
/// Examples:
/// ---
/// auto p = parse(`[1,2,3]`);
/// scope(exit) free(p.document);
/// long sum = 0;
/// foreach (e; p.document.root.elements) sum += e.integer.get;
/// assert(sum == 6);
/// ---
Elements elements(Value v) {
	immutable n = v.document.indexOf(v.id);
	if (n == dead || v.document.nodes[n].kind != Kind.array || v.document.nodes[n].skip == n + 1) return Elements(Value(v.document));

	assert(v.document.nodes[n + 1].parent == v.id, "first child links back to array");
	return Elements(Value(v.document, v.document.nodes[n + 1].id));
}

/// One member of an object: its key as written, escapes and all, valid until the next edit, and its value.
///
/// Examples:
/// ---
/// auto p = parse(`{"a":1}`);
/// scope(exit) free(p.document);
/// Member m = p.document.root.members.front;
/// assert(m.key == "a");
/// assert(m.value.integer.get == 1);
/// ---
struct Member {
	const(char)[] key; /// The key between its quotes.
	Value value; /// Its value.
}

/// An object's members in order, from `members`.
/// Removing the front member ends it early.
///
/// Examples:
/// ---
/// auto p = parse(`{"a":1}`);
/// scope(exit) free(p.document);
/// Members m = p.document.root.members;
/// assert(!m.empty);
/// assert(m.front.key == "a");
/// ---
struct Members {
@nogc nothrow:
	Value value; /// The front member's value.

	/// Whether every member has been seen.
	///
	/// Returns: True when no members remain.
	///
	/// Examples:
	/// ---
	/// auto p = parse(`{"a":1}`);
	/// scope(exit) free(p.document);
	/// auto m = p.document.root.members;
	/// assert(!m.empty);
	/// assert(m.front.key == "a");
	/// assert(m.front.value.integer.get == 1);
	/// m.popFront();
	/// assert(m.empty);
	/// ---
	bool empty() { return !value.exists; }

	/// Ditto
	Member front() {
		assert(!empty, "members range is non-empty");

		immutable key = value.document.nodes[value.document.indexOf(value.id) - 1];

		assert(key.kind == Kind.string_, "object key node is a string");
		assert(key.end - key.start >= 2, "key string includes quotes");
		return Member(value.document.text[key.start + 1 .. key.end - 1], value);
	}

	/// Ditto
	void popFront() {
		auto d = value.document;
		immutable n = d.indexOf(value.id);
		if (n == dead) return;
		immutable next = d.nodes[n].skip;
		assert(next > n, "node skip advances forward");
		assert(next >= d.nodes.size || d.nodes[next].parent != d.nodes[n].parent || next + 1 < d.nodes.size, "next sibling key has a following value");
		value = next < d.nodes.size && d.nodes[next].parent == d.nodes[n].parent ? Value(d, d.nodes[next + 1].id) : Value(d);
	}
}

/// The members of object `v`; none if it is not an object.
///
/// Params:
///   v = Object value handle to iterate.
///
/// Returns: `Members` range over `v`, or an empty range if not an object.
///
/// Examples:
/// ---
/// auto p = parse(`{"a":1,"b":2}`);
/// scope(exit) free(p.document);
/// size_t count = 0;
/// foreach (m; p.document.root.members) if (m.key == "b") count += m.value.integer.get;
/// assert(count == 2);
/// ---
Members members(Value v) {
	immutable n = v.document.indexOf(v.id);
	if (n == dead || v.document.nodes[n].kind != Kind.object || v.document.nodes[n].skip == n + 1) return Members(Value(v.document));

	assert(v.document.nodes[n].skip >= n + 3, "non-empty object has at least one key-value pair");
	assert(v.document.nodes[n + 1].kind == Kind.string_, "first child of object is a key string");
	assert(v.document.nodes[n + 2].parent == v.id, "first value links back to object");
	return Members(Value(v.document, v.document.nodes[n + 2].id));
}


/// Whether `d`'s nodes and ids agree with one another and with its text: each node lies within the text and within its parent, its descendants follow it up to its `skip`, the root's run covers every node, and `ids` maps each live id to the node holding it.
/// It reads only `d`, so every parse and edit asserts it.
///
/// Params:
///   d = Document to validate.
///
/// Returns: True if all structural invariants hold.
///
/// Examples:
/// ---
/// auto p = parse(`{"a":[1,2]}`);
/// scope(exit) free(p.document);
/// assert(p.document.validateInvariants);
/// p.document.nodes[1].skip = 9;
/// assert(!p.document.validateInvariants);
/// ---
bool validateInvariants(ref const Document d) @trusted {
	immutable count = d.nodes.size;
	immutable bytes = d.text.size;
	immutable ids = d.ids.size;
	if (count == 0) return bytes == 0;
	if (d.nodes[0].parent != dead || d.nodes[0].skip != count) return false;
	foreach (k; 0 .. count) {
		const n = &d.nodes[k];
		if (n.kind == Kind.missing || n.start > n.end || n.end > bytes || n.skip <= k || n.skip > count) return false;
		if (n.id >= ids || d.ids[n.id] != k) return false;
		if (k == 0) continue;
		if (n.parent >= ids || d.ids[n.parent] >= k) return false;
		const parent = &d.nodes[d.ids[n.parent]];
		if (n.start < parent.start || n.end > parent.end || n.skip > parent.skip) return false;
	}
	foreach (id; 0 .. ids)
		if (d.ids[id] != dead && (d.ids[id] >= count || d.nodes[d.ids[id]].id != id)) return false;
	return true;
}


// --- helpers -----------------------------------------------------------------

/// Sentinel for a removed or missing node id or index.
package(bc.json) enum uint dead = uint.max;

/// Maximum container nesting depth `parse` and `pretty` accept (fits WebAssembly's 64 KiB stack).
package(bc.json) enum uint maxDepth = 128;

/// The current node index `id` names in `d`, or `dead`.
package(bc.json) uint indexOf(const(Document)* d, uint id) {
	immutable index = d is null || id >= d.ids.size ? dead : d.ids[id];

	assert(index == dead || index < d.nodes.size, "resolved node index is dead or within node array bounds");
	assert(index == dead || d.nodes[index].id == id, "resolved node id matches requested handle id");
	return index;
}

// A document's nodes as a tree for `fp.tree`, by index; an object's children are its keys and values in turn.
private struct NodeTree {
	const(Node)* nodes;
	alias Index = uint;
	enum size_t maxDepth = .maxDepth;

	// wrapper: fp.tree.isTreeView protocol
	NodeChildren children(uint n) @nogc nothrow { return NodeChildren(nodes, n + 1, nodes[n].skip); }
}

private struct NodeChildren {
	const(Node)* nodes;
	uint next;
	uint end;
	bool empty() const @nogc nothrow { return next >= end; }
	uint front() const @nogc nothrow { return next; }
	void popFront() @nogc nothrow { next = nodes[next].skip; }
}

// Appends `d` laid out to `out_`.
// False if refused or nested deeper than `maxDepth`.
private bool layOut(ref const Document d, const(char)[] indent, ref fp.string.String out_) {
	assert(d.validateInvariants, "invariants hold");
	assert(d.nodes.size > 0, "live document contains at least a root node");

	bool line(size_t level) {
		if (!out_.concatenate("\n")) return false;
		foreach (_; 0 .. level) if (!out_.concatenate(indent)) return false;
		return true;
	}
	auto w = fp.tree.walk(NodeTree(d.nodes.ptr), 0);
	foreach (step; w) {
		immutable node = d.nodes[step.index];
		immutable open = (node.kind == Kind.object || node.kind == Kind.array) && node.skip > step.index + 1;
		bool written;
		final switch (step.event) {
			case fp.tree.Event.enter:
				if (open) written = out_.concatenate(node.kind == Kind.object ? "{" : "[") && line(step.depth + 1);
				else written = out_.concatenate(d.text[node.start .. node.end]);
				break;
			case fp.tree.Event.between:
				// An object's odd children are keys, so what follows one is its value.
				written = node.kind == Kind.object && step.child % 2 == 1 ? out_.concatenate(": ") : out_.concatenate(",") && line(step.depth + 1);
				break;
			case fp.tree.Event.leave:
				written = !open || (line(step.depth) && out_.concatenate(node.kind == Kind.object ? "}" : "]"));
		}
		if (!written) return false;
	}
	return w.status == fp.tree.Status.ok;
}


// --- tests -------------------------------------------------------------------

version (unittest) {
	static import fp.testing;

	/// Whether `d`'s nodes, ids and parents agree with parsing its text again.
	package(bc.json) bool consistent(ref Document d) {
		if (d.nodes.size == 0) return d.json.length == 0;
		auto again = parse(d.json);
		scope(exit) free(again.document);
		if (again.error.kind != Status.ok || again.document.nodes.size != d.nodes.size) return false;
		foreach (k; 0 .. d.nodes.size) {
			immutable a = d.nodes[k];
			immutable b = again.document.nodes[k];
			if (a.kind != b.kind || a.start != b.start || a.end != b.end || a.skip != b.skip || d.ids[a.id] != k) return false;
			if (a.parent == dead ? b.parent != dead : (&d).indexOf(a.parent) != b.parent) return false;
		}
		return true;
	}
}

@system unittest {
	auto p = parse(`{"a":[1,[]],"b":{"c":"x"},"d":{}}`);
	scope(exit) free(p.document);
	auto s = p.document.pretty();
	assert(!s.isNull, "pretty-printing succeeded");
	scope(exit) fp.string.free(s.get);
	assert(fp.string.slice(s.get) == "{\n\t\"a\": [\n\t\t1,\n\t\t[]\n\t],\n\t\"b\": {\n\t\t\"c\": \"x\"\n\t},\n\t\"d\": {}\n}", "JSON string value matches expected");
	Document empty;
	assert(empty.pretty().get.isNull, "pretty-printing empty document yields empty string");
	auto previous = fp.testing.limitAllocations(0);
	assert(p.document.pretty().isNull, "pretty-printing returns empty on allocation refusal");
	fp.testing.restoreAllocator(previous);

	char[8] seen;
	size_t count = 0;
	foreach (m; p.document.root.members) seen[count++] = m.key[0];
	assert(seen[0 .. count] == "abd", "HTTP/JSON assertion holds");
	count = 0;
	foreach (e; p.document.root["a"].elements) ++count;
	assert(count == 2, "object iteration visited 2 members");
	assert(p.document.root.elements.empty, "object has no array elements");
	assert(p.document.root["a"].members.empty, "HTTP/JSON assertion holds");
}
