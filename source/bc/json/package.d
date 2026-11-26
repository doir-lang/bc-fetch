/// `-betterC` JSON parser, document model, and in-place editor.
/// A `Document` stores minified JSON text alongside a preorder node index: parse with `parse`, mutate in place with `set`, `append`, `insert`, `replace`, and `remove`, and read back minified or formatted text with `json` and `pretty`.
/// A `Value` is a stable handle to a node inside a `Document` that survives edits and safely reads as `Kind.missing` if removed; navigate nested values with `value["key"]` and `value[index]`.
///
/// Examples:
/// ---
/// Document document;
/// scope(exit) free(document);
/// auto root = document.setObject();
/// root.set("id", 1);
/// auto tags = root.setArray("tags");
/// root.set("ok", true);
/// tags.append("a");
/// assert(!document.refused);
/// assert(document.json == `{"id":1,"tags":["a"],"ok":true}`);
///
/// auto parsed = parse(`{ "params": {"limit": 5, "trace": true} }`);
/// scope(exit) free(parsed.document);
/// assert(parsed.error.kind == Status.ok);
/// assert(parsed.document.json == `{"params":{"limit":5,"trace":true}}`);
/// auto parameters = parsed.document.root["params"];
/// parameters.set("limit", 10);
/// assert(parameters["trace"].remove());
/// assert(parameters["limit"].integer.get == 10);
/// assert(!parameters["trace"]["deeper"].exists);
/// ---
module bc.json;

public import bc.json.edit;
public import bc.json.parser;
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
/// auto parsed = parse(`{"a":1}`);
/// scope(exit) free(parsed.document);
/// assert(parsed.document.root.kind == Kind.object);
/// assert(parsed.document.root["a"].kind == Kind.number);
/// assert(parsed.document.root["b"].kind == Kind.missing);
/// ---
enum Kind : ubyte { missing, null_, false_, true_, number, string_, array, object }

/// The most bytes a document's text may hold, since node offsets are `uint`s; `parse` refuses longer input, and an edit that would pass it is refused.
///
/// Examples:
/// ---
/// static assert(maxTextSize == uint.max - 1);
/// ---
enum size_t maxTextSize = uint.max - 1;

/// The most values a document may hold, since their ids are `uint`s below `dead`; an edit that would pass it is refused.
///
/// Examples:
/// ---
/// static assert(maxValues == uint.max - 1);
/// ---
enum size_t maxValues = uint.max - 1;

/// Names a value for as long as it exists, across edits that move it; `dead` once it is removed.
alias ValueId = uint;

/// A node's current position in `Document.nodes`, which edits before it change.
alias NodeIndex = uint;

/// The `parent` of the root, which no container holds.
/// It equals the id of a removed value, so looking it up finds no node, as looking up a removed one does.
enum ValueId noParent = dead;

/// One value of a document, in preorder after its container, so its next sibling is `nodes[i].skip`.
/// An object's members are a key `string_` node followed by its value.
/// Its bytes in the document's `text` are its JSON, a string's quotes and escapes included.
///
/// Examples:
/// ---
/// auto parsed = parse(`[1]`);
/// scope(exit) free(parsed.document);
/// Node rootNode = parsed.document.nodes[0];
/// assert(rootNode.kind == Kind.array);
/// assert(rootNode.skip == 2);
/// ---
struct Node {
	uint start; /// Its first byte.
	uint end; /// Past its last byte.
	NodeIndex skip; /// The index of the node after its descendants.
	ValueId id; /// Its stable id: `ids[id]` is its index.
	ValueId parent; /// Its container's id, or `noParent` for the root.
	Kind kind; /// What it is; never `missing`.
}

/// A JSON document: its minified text and its values in preorder over it, the first the root.
/// Plain data, released by `free`; `Document.init` is empty and has no root.
///
/// Examples:
/// ---
/// Document document;
/// scope(exit) free(document);
/// assert(document.validateInvariants);
/// assert(document.json.length == 0);
/// ---
struct Document {
	fp.dynarray.DynamicArray!char text; /// Its JSON, minified.
	fp.dynarray.DynamicArray!Node nodes; /// Its values in preorder.
	fp.dynarray.DynamicArray!NodeIndex ids; /// Each id's current node index, `uint.max` once its node is removed.
	bool refused; /// Set when an edit's allocation is refused; that edit changed nothing.
	/// Scratch fragment reused across edits to avoid repeated allocations.
	Fragment scratch;
}

/// Handle pointing to a single JSON value inside a `Document`, or to nothing (`Kind.missing`).
/// Chained lookups (`value["a"]["b"]`) on a missing value simply return another missing value rather than failing.
/// Remains valid across edits until its node is removed or the owning `Document` is freed or moved.
///
/// Examples:
/// ---
/// auto parsed = parse(`{"a":[10]}`);
/// scope(exit) free(parsed.document);
/// Value value = parsed.document.root["a"][0];
/// assert(value.integer.get == 10);
/// ---
struct Value {
@nogc nothrow:
	Document* document; /// The document it is in.
	ValueId id = dead; /// Its node's id.

	/// Member `name`'s value, comparing keys with their escapes decoded; missing if there is none or this is not an object.
	///
	/// Params:
	///   name = Unescaped object member key to look up.
	///
	/// Returns: Matching member `Value`, or a missing `Value`.
	///
	/// Examples:
	/// ---
	/// auto parsed = parse(`{"a":{"b!":2}}`);
	/// scope(exit) free(parsed.document);
	/// assert(parsed.document.root["a"]["b!"].integer.get == 2);
	/// assert(!parsed.document.root["x"]["y"].exists);
	/// ---
	Value opIndex(const(char)[] name) {
		immutable position = document.indexOf(id);
		if (position == dead || document.nodes[position].kind != Kind.object) return Value(document);
		for (NodeIndex keyPosition = position + 1; keyPosition < document.nodes[position].skip; keyPosition = document.nodes[keyPosition + 1].skip) {
			assert(keyPosition + 1 < document.nodes[position].skip, "object key without its value");
			immutable key = document.nodes[keyPosition];
			assert(key.kind == Kind.string_, "object key node is a string");
			assert(key.end - key.start >= 2, "key string includes quotes");
			if (bc.json.parser.keyEquals(document.text[key.start + 1 .. key.end - 1], name)) return Value(document, document.nodes[keyPosition + 1].id);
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
	/// auto parsed = parse(`[10,[20]]`);
	/// scope(exit) free(parsed.document);
	/// assert(parsed.document.root[1][0].integer.get == 20);
	/// assert(!parsed.document.root[2].exists);
	/// ---
	Value opIndex(size_t i) {
		immutable position = document.indexOf(id);
		if (position == dead || document.nodes[position].kind != Kind.array) return Value(document);
		NodeIndex cursor = position + 1;
		for (; cursor < document.nodes[position].skip && i; --i) {
			assert(document.nodes[cursor].skip > cursor, "node skip advances forward");
			cursor = document.nodes[cursor].skip;
		}

		assert(cursor <= document.nodes[position].skip, "element cursor within array bounds");
		return cursor < document.nodes[position].skip ? Value(document, document.nodes[cursor].id) : Value(document);
	}
}

/// Releases `document`'s text, nodes and ids, and the space its edits reuse, leaving it empty.
///
/// Params:
///   document = Document to free.
///
/// Examples:
/// ---
/// auto parsed = parse("[1]");
/// free(parsed.document);
/// assert(parsed.document.nodes.isNull);
/// assert(parsed.document.json.length == 0);
/// ---
void free(ref Document document) {
	assert(document.ids.isNull || document.ids.size >= document.nodes.size, "id table covers all nodes");

	fp.dynarray.free(document.text);
	fp.dynarray.free(document.nodes);
	fp.dynarray.free(document.ids);
	document.scratch.release();
	document = Document.init;

	assert(document.validateInvariants, "free leaves the document valid");
}

// --- reading -----------------------------------------------------------------

/// `document`'s root value; missing if `document` is empty.
///
/// Params:
///   document = Document to read.
///
/// Returns: Root `Value`, or a missing `Value` if `document` is empty.
///
/// Examples:
/// ---
/// Document document;
/// assert(!document.root.exists);
/// ---
Value root(ref Document document) {
	assert(document.validateInvariants, "root needs a valid document");
	assert(document.nodes.size == 0 || document.nodes[0].parent == noParent, "root node has no parent");

	return Value(&document, document.nodes.size ? document.nodes[0].id : dead);
}

/// `document`'s JSON text, minified; empty for an empty document.
/// It stays valid until the next edit.
///
/// Params:
///   document = Document to read.
///
/// Returns: Minified JSON text slice, or null if empty.
///
/// Examples:
/// ---
/// auto parsed = parse("[ true ,null ]");
/// scope(exit) free(parsed.document);
/// assert(parsed.document.json == "[true,null]");
/// ---
const(char)[] json(ref const Document document) {
	assert(document.validateInvariants, "json needs a valid document");
	assert(document.nodes.size > 0 || document.text.size == 0, "empty document has empty text");

	return document.text.isNull ? null : document.text.slice;
}

/// What `value` is: `Kind.missing` if it names no value.
///
/// Params:
///   value = Value handle to inspect.
///
/// Returns: `Kind` of `value`, or `Kind.missing`.
///
/// Examples:
/// ---
/// auto parsed = parse(`{"a":"x"}`);
/// scope(exit) free(parsed.document);
/// assert(parsed.document.root.kind == Kind.object);
/// assert(parsed.document.root["a"].kind == Kind.string_);
/// assert(parsed.document.root["b"].kind == Kind.missing);
/// ---
Kind kind(Value value) {
	immutable position = value.document.indexOf(value.id);
	assert(position == dead || value.document.nodes[position].kind != Kind.missing, "live node has non-missing kind");

	return position == dead ? Kind.missing : value.document.nodes[position].kind;
}

/// Whether `value` names a value, `null` included.
///
/// Params:
///   value = Value handle to inspect.
///
/// Returns: True if `value` refers to a live node.
///
/// Examples:
/// ---
/// auto parsed = parse(`{"a":null}`);
/// scope(exit) free(parsed.document);
/// assert(parsed.document.root["a"].exists);
/// assert(!parsed.document.root["b"].exists);
/// ---
bool exists(Value value) {
	return value.kind != Kind.missing;
}

/// The number of elements of an array or members of an object; 0 for anything else.
///
/// Params:
///   value = Value handle to measure.
///
/// Returns: Element or member count, or 0 for non-containers.
///
/// Examples:
/// ---
/// auto parsed = parse(`[[],{"a":1,"b":2},3]`);
/// scope(exit) free(parsed.document);
/// assert(parsed.document.root.size == 3);
/// assert(parsed.document.root[1].size == 2);
/// assert(parsed.document.root[2].size == 0);
/// ---
size_t size(Value value) {
	assert(value.document is null || (*value.document).validateInvariants, "size needs a valid document");

	immutable position = value.document.indexOf(value.id);
	if (position == dead || (value.document.nodes[position].kind != Kind.array && value.document.nodes[position].kind != Kind.object)) return 0;
	immutable step = value.document.nodes[position].kind == Kind.object ? 1 : 0;
	size_t count = 0;
	for (NodeIndex child = position + 1; child < value.document.nodes[position].skip; child = value.document.nodes[child + step].skip) ++count;

	assert(count * (1 + step) <= value.document.nodes[position].skip - position - 1, "counted children fit within container skip");
	return count;
}

/// `value`'s JSON text, minified; null if it is missing.
/// It stays valid until the next edit.
///
/// Params:
///   value = Value handle to slice.
///
/// Returns: Minified JSON source slice for `value`, or null if missing.
///
/// Examples:
/// ---
/// auto parsed = parse(`{"id": [1, "x"]}`);
/// scope(exit) free(parsed.document);
/// assert(parsed.document.root["id"].source == `[1,"x"]`);
/// assert(parsed.document.root["no"].source is null);
/// ---
const(char)[] source(Value value) {
	immutable position = value.document.indexOf(value.id);
	assert(position == dead || value.document.nodes[position].start <= value.document.nodes[position].end, "node span is ordered");
	assert(position == dead || value.document.nodes[position].end <= value.document.text.size, "node span fits in text");

	return position == dead ? null : value.document.text[value.document.nodes[position].start .. value.document.nodes[position].end];
}

/// A string's bytes between its quotes, escapes left as written, without allocating; null if `value` is not a string.
/// It stays valid until the next edit.
///
/// Params:
///   value = Value handle to view.
///
/// Returns: Raw string contents without surrounding quotes, or null if not a string.
///
/// Examples:
/// ---
/// auto parsed = parse(`["a\"b", 1]`);
/// scope(exit) free(parsed.document);
/// assert(parsed.document.root[0].view == `a\"b`);
/// assert(parsed.document.root[1].view is null);
/// ---
const(char)[] view(Value value) {
	if (value.kind != Kind.string_) return null;
	auto text = value.source;

	assert(text.length >= 2, "string token includes quotes");
	assert(text[0] == '"', "string token starts with quote");
	assert(text[$ - 1] == '"', "string token ends with quote");
	return text[1 .. $ - 1];
}

/// `value` as an integer; null if it is not a number, has a fraction or exponent, or does not fit in a `long`.
///
/// Params:
///   value = Value handle to parse as a signed integer.
///
/// Returns: Parsed `long`, or an empty `Nullable`.
///
/// Examples:
/// ---
/// auto parsed = parse(`[-7, 1.5, "x"]`);
/// scope(exit) free(parsed.document);
/// assert(parsed.document.root[0].integer.get == -7);
/// assert(parsed.document.root[1].integer.isNull);
/// assert(parsed.document.root[2].integer.get(3) == 3);
/// ---
std.typecons.Nullable!long integer(Value value) {
	alias Result = typeof(return);
	if (value.kind != Kind.number) return Result.init;
	auto parsed = fp.string.numbers.parseSigned(value.source);
	return parsed.isNull ? Result.init : Result(parsed.get.value);
}

/// `value` as a finite floating-point number; null unless it is a JSON number that fits in a finite `double`.
///
/// Params:
///   value = Value handle to inspect.
///
/// Returns: Finite floating-point value, or an empty `Nullable`.
///
/// Examples:
/// ---
/// auto parsed = parse(`[1.5, -2e3, "x"]`);
/// scope(exit) free(parsed.document);
/// assert(parsed.document.root[0].floating.get == 1.5);
/// assert(parsed.document.root[1].floating.get == -2000.0);
/// assert(parsed.document.root[2].floating.isNull);
/// ---
std.typecons.Nullable!double floating(Value value) {
	alias Result = typeof(return);
	if (value.kind != Kind.number) return Result.init;
	immutable parsed = fp.string.numbers.parseFloat(value.source);
	if (parsed.isNull) return Result.init;
	immutable number = parsed.get.value;
	if (number != number || number == double.infinity || number == -double.infinity) return Result.init;
	return Result(number);
}

/// `value` as a boolean; null unless it is `true` or `false`.
///
/// Params:
///   value = Value handle to inspect.
///
/// Returns: Boolean value, or an empty `Nullable`.
///
/// Examples:
/// ---
/// auto parsed = parse(`[false, 0]`);
/// scope(exit) free(parsed.document);
/// assert(parsed.document.root[0].boolean.get == false);
/// assert(parsed.document.root[1].boolean.isNull);
/// ---
std.typecons.Nullable!bool boolean(Value value) {
	alias Result = typeof(return);
	immutable found = value.kind;
	immutable isBoolean = found == Kind.true_ || found == Kind.false_;
	return isBoolean ? Result(found == Kind.true_) : Result.init;
}

/// A string's value with its escapes decoded, `\u` surrogate pairs included, as a new `fp.string.String` the caller frees.
/// The empty string, or anything not a string, gives an empty `String`.
///
/// Params:
///   value = String value handle to decode.
///
/// Returns: Decoded `fp.string.String`, or an empty `Nullable` if allocation is refused.
///
/// Examples:
/// ---
/// static import fp.string;
/// auto parsed = parse(`"a\nbé😀"`);
/// scope(exit) free(parsed.document);
/// auto text = parsed.document.root.decode;
/// assert(!text.isNull);
/// scope(exit) fp.string.free(text.get);
/// assert(fp.string.slice(text.get) == "a\nbé\U0001F600");
/// ---
std.typecons.Nullable!(fp.string.String) decode(Value value) {
	alias Result = typeof(return);
	auto text = value.view;
	fp.string.String out_;
	size_t from = 0;
	size_t i = 0;
	while (i < text.length) {
		if (text[i] != '\\') {
			++i;
			continue;
		}
		immutable unescaped = bc.json.parser.unescape(text, i);
		assert(unescaped.next > i, "unescape advances cursor");
		assert(unescaped.next <= text.length, "unescape stays within string");
		if (!out_.concatenate(text[from .. i]) || !out_.concatenate(unescaped.bytes[0 .. unescaped.size])) {
			fp.string.free(out_);
			return Result.init;
		}
		i = from = unescaped.next;
	}
	if (!out_.concatenate(text[from .. $])) {
		fp.string.free(out_);
		return Result.init;
	}

	// The longest growth is a broken `\u`, two bytes decoding to U+FFFD's three.
	assert(fp.string.size(out_) <= text.length + text.length / 2 + 1, "decoded length within worst-case bound");
	return Result(out_);
}

/// `document`'s JSON laid out for reading: one member or element per line, each nesting level indented by `indent` once more, `": "` after keys, and empty containers kept as `{}` and `[]`.
/// A new `fp.string.String` the caller frees; an empty `String` for an empty document.
///
/// Params:
///   document = Document to format.
///   indent = Indentation string repeated per nesting level.
///
/// Returns: Formatted `fp.string.String`, or an empty `Nullable` if allocation is refused or nesting exceeds `maxDepth`.
///
/// Examples:
/// ---
/// static import fp.string;
/// auto parsed = parse(`{"a":[1,{}],"b":"x"}`);
/// scope(exit) free(parsed.document);
/// auto text = parsed.document.pretty("  ");
/// assert(!text.isNull);
/// scope(exit) fp.string.free(text.get);
/// assert(fp.string.slice(text.get) == "{\n  \"a\": [\n    1,\n    {}\n  ],\n  \"b\": \"x\"\n}");
/// ---
std.typecons.Nullable!(fp.string.String) pretty(ref const Document document, const(char)[] indent = "\t") {
	assert(document.validateInvariants, "pretty needs a valid document");

	alias Result = typeof(return);
	fp.string.String out_;
	if (document.nodes.size && !document.layOut(indent, out_)) {
		fp.string.free(out_);
		return Result.init;
	}

	assert(fp.string.size(out_) >= document.text.size, "pretty output is at least as long as minified text");
	return Result(out_);
}


// --- iterating ---------------------------------------------------------------

/// An array's elements front to back, from `elements`.
/// Removing the front element ends it early.
///
/// Examples:
/// ---
/// auto parsed = parse(`[1,2]`);
/// scope(exit) free(parsed.document);
/// Elements elements = parsed.document.root.elements;
/// assert(elements.front.integer.get == 1);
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
	/// auto parsed = parse(`[1,2]`);
	/// scope(exit) free(parsed.document);
	/// auto elements = parsed.document.root.elements;
	/// elements.popFront();
	/// assert(!elements.empty);
	/// assert(elements.front.integer.get == 2);
	/// elements.popFront();
	/// assert(elements.empty);
	/// ---
	bool empty() { return !front.exists; }

	/// Ditto
	void popFront() {
		auto document = front.document;
		immutable position = document.indexOf(front.id);
		if (position == dead) return;
		immutable next = document.nodes[position].skip;
		assert(next > position, "node skip advances forward");
		immutable hasSibling = next < document.nodes.size && document.nodes[next].parent == document.nodes[position].parent;
		front = hasSibling ? Value(document, document.nodes[next].id) : Value(document);
	}
}

/// The elements of array `value`; none if it is not an array.
///
/// Params:
///   value = Array value handle to iterate.
///
/// Returns: `Elements` range over `value`, or an empty range if not an array.
///
/// Examples:
/// ---
/// auto parsed = parse(`[1,2,3]`);
/// scope(exit) free(parsed.document);
/// long sum = 0;
/// foreach (element; parsed.document.root.elements) sum += element.integer.get;
/// assert(sum == 6);
/// ---
Elements elements(Value value) {
	immutable position = value.document.indexOf(value.id);
	if (position == dead || value.document.nodes[position].kind != Kind.array || value.document.nodes[position].skip == position + 1) return Elements(Value(value.document));

	assert(value.document.nodes[position + 1].parent == value.id, "first child links back to array");
	return Elements(Value(value.document, value.document.nodes[position + 1].id));
}

/// One member of an object: its key as written, escapes and all, valid until the next edit, and its value.
///
/// Examples:
/// ---
/// auto parsed = parse(`{"a":1}`);
/// scope(exit) free(parsed.document);
/// Member member = parsed.document.root.members.front;
/// assert(member.key == "a");
/// assert(member.value.integer.get == 1);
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
/// auto parsed = parse(`{"a":1}`);
/// scope(exit) free(parsed.document);
/// Members remaining = parsed.document.root.members;
/// assert(!remaining.empty);
/// assert(remaining.front.key == "a");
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
	/// auto parsed = parse(`{"a":1}`);
	/// scope(exit) free(parsed.document);
	/// auto remaining = parsed.document.root.members;
	/// assert(!remaining.empty);
	/// assert(remaining.front.key == "a");
	/// assert(remaining.front.value.integer.get == 1);
	/// remaining.popFront();
	/// assert(remaining.empty);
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
		auto document = value.document;
		immutable position = document.indexOf(value.id);
		if (position == dead) return;
		immutable next = document.nodes[position].skip;
		assert(next > position, "node skip advances forward");
		assert(next >= document.nodes.size || document.nodes[next].parent != document.nodes[position].parent || next + 1 < document.nodes.size, "next sibling key has a following value");
		immutable hasSibling = next < document.nodes.size && document.nodes[next].parent == document.nodes[position].parent;
		value = hasSibling ? Value(document, document.nodes[next + 1].id) : Value(document);
	}
}

/// The members of object `value`; none if it is not an object.
///
/// Params:
///   value = Object value handle to iterate.
///
/// Returns: `Members` range over `value`, or an empty range if not an object.
///
/// Examples:
/// ---
/// auto parsed = parse(`{"a":1,"b":2}`);
/// scope(exit) free(parsed.document);
/// size_t count = 0;
/// foreach (member; parsed.document.root.members) if (member.key == "b") count += member.value.integer.get;
/// assert(count == 2);
/// ---
Members members(Value value) {
	immutable position = value.document.indexOf(value.id);
	if (position == dead || value.document.nodes[position].kind != Kind.object || value.document.nodes[position].skip == position + 1) return Members(Value(value.document));

	assert(value.document.nodes[position].skip >= position + 3, "non-empty object has at least one key-value pair");
	assert(value.document.nodes[position + 1].kind == Kind.string_, "first child of object is a key string");
	assert(value.document.nodes[position + 2].parent == value.id, "first value links back to object");
	return Members(Value(value.document, value.document.nodes[position + 2].id));
}


/// Whether `document`'s nodes and ids agree with one another and with its text: each node lies within the text and within its parent, its descendants follow it up to its `skip`, the root's run covers every node, and `ids` maps each live id to the node holding it.
/// It reads only `document`, so every parse and edit asserts it.
///
/// Params:
///   document = Document to validate.
///
/// Returns: True if all structural invariants hold.
///
/// Examples:
/// ---
/// auto parsed = parse(`{"a":[1,2]}`);
/// scope(exit) free(parsed.document);
/// assert(parsed.document.validateInvariants);
/// parsed.document.nodes[1].skip = 9;
/// assert(!parsed.document.validateInvariants);
/// ---
bool validateInvariants(ref const Document document) @trusted {
	immutable count = document.nodes.size;
	immutable bytes = document.text.size;
	immutable ids = document.ids.size;
	if (count == 0) return bytes == 0;
	if (document.nodes[0].parent != noParent || document.nodes[0].skip != count) return false;
	foreach (index; 0 .. count) {
		const node = &document.nodes[index];
		if (node.kind == Kind.missing || node.start > node.end || node.end > bytes || node.skip <= index || node.skip > count) return false;
		if (node.id >= ids || document.ids[node.id] != index) return false;
		if (index == 0) continue;
		if (node.parent >= ids || document.ids[node.parent] >= index) return false;
		const parent = &document.nodes[document.ids[node.parent]];
		if (node.start < parent.start || node.end > parent.end || node.skip > parent.skip) return false;
	}
	foreach (id; 0 .. ids)
		if (document.ids[id] != dead && (document.ids[id] >= count || document.nodes[document.ids[id]].id != id)) return false;
	return true;
}


// --- package helpers ---------------------------------------------------------

/// Sentinel for a removed or missing node id or index.
package(bc.json) enum uint dead = uint.max;

/// Maximum container nesting depth `parse` and `pretty` accept (fits WebAssembly's 64 KiB stack).
package(bc.json) enum uint maxDepth = 128;

/// Bytes and nodes staged for an in-place splice; a parent of `noParent` is the target container.
package(bc.json) struct Fragment {
	fp.dynarray.DynamicArray!char text; /// The JSON to splice in.
	fp.dynarray.DynamicArray!Node nodes; /// Its nodes, with offsets into `text` and parents among themselves.
	bool refused; /// An allocation was refused while staging, so the splice must be refused too.
}

/// Frees the staging buffers of `fragment`.
package(bc.json) void release(ref Fragment fragment) {
	fp.dynarray.free(fragment.text);
	fp.dynarray.free(fragment.nodes);

	assert(fragment.text.isNull, "freed document text buffer is null");
	assert(fragment.nodes.isNull, "freed document node buffer is null");
}

/// The current node index `id` names in `document`, or `dead`.
package(bc.json) NodeIndex indexOf(const(Document)* document, ValueId id) {
	immutable known = document !is null && id < document.ids.size;
	immutable index = known ? document.ids[id] : dead;

	assert(index == dead || index < document.nodes.size, "resolved node index is dead or within node array bounds");
	assert(index == dead || document.nodes[index].id == id, "resolved node id matches requested handle id");
	return index;
}


// --- helpers -----------------------------------------------------------------

// A document's nodes as a tree for `fp.tree`, by index; an object's children are its keys and values in turn.
private struct NodeTree {
	const(Node)* nodes;
	alias Index = NodeIndex;
	enum size_t maxDepth = .maxDepth;

	// wrapper: fp.tree.isTreeView protocol
	NodeChildren children(NodeIndex node) @nogc nothrow { return NodeChildren(nodes, node + 1, nodes[node].skip); }
}

private struct NodeChildren {
	const(Node)* nodes;
	NodeIndex next;
	NodeIndex end;
	bool empty() const @nogc nothrow { return next >= end; }
	NodeIndex front() const @nogc nothrow { return next; }
	void popFront() @nogc nothrow { next = nodes[next].skip; }
}

// Appends `document` laid out to `out_`.
// False if refused or nested deeper than `maxDepth`, which edits, unlike `parse`, allow.
private bool layOut(ref const Document document, const(char)[] indent, ref fp.string.String out_) {
	assert(document.validateInvariants, "layOut needs a valid document");
	assert(document.nodes.size > 0, "live document contains at least a root node");

	bool line(size_t level) {
		if (!out_.concatenate("\n")) return false;
		foreach (_; 0 .. level) {
			if (!out_.concatenate(indent)) return false;
		}
		return true;
	}
	auto walker = fp.tree.walk(NodeTree(document.nodes.ptr), 0);
	foreach (step; walker) {
		immutable node = document.nodes[step.index];
		immutable open = (node.kind == Kind.object || node.kind == Kind.array) && node.skip > step.index + 1;
		bool written;
		final switch (step.event) {
			case fp.tree.Event.enter:
				immutable opener = node.kind == Kind.object ? "{" : "[";
				if (open) written = out_.concatenate(opener) && line(step.depth + 1);
				else written = out_.concatenate(document.text[node.start .. node.end]);
				break;
			case fp.tree.Event.between:
				// An object's odd children are keys, so what follows one is its value.
				immutable afterKey = node.kind == Kind.object && step.child % 2 == 1;
				written = afterKey ? out_.concatenate(": ") : out_.concatenate(",") && line(step.depth + 1);
				break;
			case fp.tree.Event.leave:
				immutable closer = node.kind == Kind.object ? "}" : "]";
				written = !open || (line(step.depth) && out_.concatenate(closer));
		}
		if (!written) return false;
	}
	return walker.status == fp.tree.Status.ok;
}


// --- tests -------------------------------------------------------------------

version (unittest) {
	static import fp.testing;

	/// More allocations than any one test document needs, so a loop raising the budget always ends.
	package(bc.json) enum size_t budgetLimit = 256;

	/// Whether `document`'s nodes, ids and parents agree with parsing its text again.
	package(bc.json) bool consistent(ref Document document) {
		if (document.nodes.size == 0) return document.json.length == 0;
		auto again = parse(document.json);
		scope(exit) free(again.document);
		if (again.error.kind != Status.ok || again.document.nodes.size != document.nodes.size) return false;
		foreach (index; 0 .. document.nodes.size) {
			immutable kept = document.nodes[index];
			immutable reparsed = again.document.nodes[index];
			if (kept.kind != reparsed.kind || kept.start != reparsed.start || kept.end != reparsed.end || kept.skip != reparsed.skip || document.ids[kept.id] != index) return false;
			if (kept.parent == noParent ? reparsed.parent != noParent : (&document).indexOf(kept.parent) != reparsed.parent) return false;
		}
		return true;
	}
}

@system unittest {
	auto parsed = parse(`{"a":[1,[]],"b":{"c":"x"},"d":{}}`);
	scope(exit) free(parsed.document);
	auto text = parsed.document.pretty();
	assert(!text.isNull, "pretty-printing succeeded");
	scope(exit) fp.string.free(text.get);
	assert(fp.string.slice(text.get) == "{\n\t\"a\": [\n\t\t1,\n\t\t[]\n\t],\n\t\"b\": {\n\t\t\"c\": \"x\"\n\t},\n\t\"d\": {}\n}", "pretty-printed text indents each level with a tab");

	auto numbers = parse(`[1.5, -2e3, "x", 1e999]`);
	scope(exit) free(numbers.document);
	assert(numbers.document.root[0].floating.get == 1.5, "a fraction reads as a double");
	assert(numbers.document.root[1].floating.get == -2000, "an exponent reads as a double");
	assert(numbers.document.root[2].floating.isNull, "a string is not a floating-point number");
	assert(numbers.document.root[3].floating.isNull, "a number beyond double's range is not finite");
	Document empty;
	assert(empty.pretty().get.isNull, "pretty-printing empty document yields empty string");
	auto previous = fp.testing.limitAllocations(0);
	assert(parsed.document.pretty().isNull, "pretty-printing returns empty on allocation refusal");
	fp.testing.restoreAllocator(previous);

	Document deep;
	scope(exit) free(deep);
	auto innermost = deep.setArray();
	foreach (_; 0 .. maxDepth) innermost = innermost.appendArray();
	auto deepest = deep.pretty();
	assert(!deep.refused, "deeply nested array built without refusal");
	assert(!deepest.isNull, "maximum-depth document pretty-printed successfully");
	fp.string.free(deepest.get);
	cast(void) innermost.appendArray();
	assert(!deep.refused, "deeply nested array built without refusal");
	assert(deep.pretty().isNull, "over-depth document refused pretty-printing");

	char[8] seen;
	size_t count = 0;
	foreach (member; parsed.document.root.members) seen[count++] = member.key[0];
	assert(seen[0 .. count] == "abd", "members iterate in document order");
	count = 0;
	foreach (element; parsed.document.root["a"].elements) ++count;
	assert(count == 2, "object iteration visited 2 members");
	assert(parsed.document.root.elements.empty, "object has no array elements");
	assert(parsed.document.root["a"].members.empty, "an empty object has no members");
}
