/// In-place editing for `bc.json.Document`: `set`, `replace`, `append`, `appendAll`, `insert`, and `remove`.
module bc.json.edit;

static import bc.json;
import bc.json : exists, indexOf, validateInvariants;
static import fp.dynarray;
import fp.dynarray : back, clear, concatenate, grow, insertUninitialized, pushBack, removeRange, reserveAtLeast, size;
static import fp.lifecycle;
static import fp.string;
static import fp.string.numbers;

@nogc nothrow:


// --- editing -----------------------------------------------------------------

/// Replaces the entire root of `document` with `value` (`bool`, integer, finite floating-point number, string, `null`, or a copied `Value` from any document).
/// Like all edit operations, an out-of-memory failure sets `document.refused` so you can perform a sequence of edits and check `document.refused` once at the end.
///
/// Params:
///   T = Supported JSON value type.
///   document = Document to replace.
///   value = New root value.
///
/// Returns: New root `Value`, or a missing value (leaving `document` unchanged and setting `document.refused`) if allocation is refused.
///
/// Examples:
/// ---
/// bc.json.Document document;
/// scope(exit) bc.json.free(document);
/// document.set("hi");
/// assert(bc.json.json(document) == `"hi"`);
/// auto list = document.setArray();
/// list.append(1);
/// assert(bc.json.json(document) == `[1]`);
/// ---
bc.json.Value set(T)(ref bc.json.Document document, T value) {
	assert(document.validateInvariants, "set needs a valid document");

	auto fragment = &document.scratch;
	scope(exit) (*fragment).reuse();
	(*fragment).add(value);
	return bc.json.Value(&document, document.splice(bc.json.noParent, 0, cast(uint) document.text.size, 0, cast(uint) document.nodes.size, *fragment));
}

// wrapper: names a JSON container kind for the generic operation
/// Replaces all of `document` with an empty object or array, and returns it as `set` does.
///
/// Params:
///   document = Document to replace.
///
/// Returns: New root container `Value`, or a missing value on allocation refusal.
///
/// Examples:
/// ---
/// bc.json.Document document;
/// scope(exit) bc.json.free(document);
/// assert(bc.json.kind(document.setObject()) == bc.json.Kind.object);
/// assert(bc.json.json(document) == "{}");
/// assert(bc.json.kind(document.setArray()) == bc.json.Kind.array);
/// assert(bc.json.json(document) == "[]");
/// ---
bc.json.Value setObject(ref bc.json.Document document) { return document.set(Empty(bc.json.Kind.object)); }

// wrapper: names a JSON container kind for the generic operation
/// Ditto
bc.json.Value setArray(ref bc.json.Document document) { return document.set(Empty(bc.json.Kind.array)); }

/// Replaces an existing `Value` `existing` in place with `value`, keeping its object key or array index.
/// After replacement, the old handle `existing` and any handles to its descendants become `Kind.missing`.
///
/// Params:
///   T = Supported JSON value type.
///   existing = Existing value to replace.
///   value = Replacement value.
///
/// Returns: New `Value`, or a missing value (leaving the document unchanged and setting `refused`) if allocation is refused.
///
/// Examples:
/// ---
/// auto parsed = bc.json.parse(`[1,{"a":2},3]`);
/// scope(exit) bc.json.free(parsed.document);
/// bc.json.root(parsed.document)[1].replace("x");
/// assert(bc.json.json(parsed.document) == `[1,"x",3]`);
/// ---
bc.json.Value replace(T)(bc.json.Value existing, T value) {
	immutable position = existing.target(bc.json.Kind.missing, "");
	auto document = existing.document;
	if (position == bc.json.dead) return bc.json.Value(document);
	assert((*document).validateInvariants, "replace needs a valid document");

	auto fragment = &document.scratch;
	scope(exit) (*fragment).reuse();
	(*fragment).add(value);
	immutable node = document.nodes[position];
	auto result = bc.json.Value(document, (*document).splice(document.indexOf(node.parent), node.start, node.end - node.start, position, node.skip - position, *fragment));

	assert((*document).validateInvariants, "replace leaves the document valid");
	return result;
}

/// Sets member `key` on JSON `object` to `value`, replacing the existing member if present or appending a new member at the end.
///
/// Params:
///   T = Supported JSON value type.
///   object = Target JSON object value.
///   key = Member key name.
///   value = Value to assign to `key`.
///
/// Returns: Member's new `Value`, or a missing value (leaving the document unchanged and setting `refused`) if allocation is refused.
///
/// Examples:
/// ---
/// bc.json.Document document;
/// scope(exit) bc.json.free(document);
/// auto record = document.setObject();
/// record.set("a", 1);
/// record.set("b", null);
/// record.set("a", "x\n");
/// assert(bc.json.json(document) == `{"a":"x\n","b":null}`);
/// ---
bc.json.Value set(T)(bc.json.Value object, const(char)[] key, T value) {
	immutable position = object.target(bc.json.Kind.object, "setting a member of something not an object");
	auto document = object.document;
	if (position == bc.json.dead) return bc.json.Value(document);
	assert((*document).validateInvariants, "set needs a valid document");

	auto existing = object[key];
	if (existing.exists) return existing.replace(value);
	auto fragment = &document.scratch;
	scope(exit) (*fragment).reuse();
	if (document.nodes[position].skip > position + 1) (*fragment).put(",");
	(*fragment).quoted(key);
	(*fragment).put(":");
	(*fragment).add(value);
	assert(document.nodes[position].end > document.nodes[position].start, "object span is non-empty");
	immutable id = (*document).splice(position, document.nodes[position].end - 1, 0, document.nodes[position].skip, 0, *fragment);

	assert((*document).validateInvariants, "set leaves the document valid");
	return bc.json.Value(document, id == bc.json.dead ? bc.json.dead : id + 1);
}

// wrapper: names a JSON container kind for the generic operation
/// Sets member `key` of `object` to an empty object or array, and returns it as `set` does.
///
/// Params:
///   object = Target JSON object value.
///   key = Member key name.
///
/// Returns: New container `Value`, or a missing value on allocation refusal.
///
/// Examples:
/// ---
/// bc.json.Document document;
/// scope(exit) bc.json.free(document);
/// auto record = document.setObject();
/// record.setArray("list").append(2);
/// record.setObject("inner").set("x", true);
/// assert(bc.json.json(document) == `{"list":[2],"inner":{"x":true}}`);
/// ---
bc.json.Value setObject(bc.json.Value object, const(char)[] key) { return object.set(key, Empty(bc.json.Kind.object)); }

// wrapper: names a JSON container kind for the generic operation
/// Ditto
bc.json.Value setArray(bc.json.Value object, const(char)[] key) { return object.set(key, Empty(bc.json.Kind.array)); }

/// Appends `value`, as `set` takes one, to `array`, which must be an array.
///
/// Params:
///   T = Supported JSON value type.
///   array = Target JSON array value.
///   value = Element value to append.
///
/// Returns: New element `Value`, or a missing value (leaving the document unchanged and setting `refused`) if allocation is refused.
///
/// Examples:
/// ---
/// auto parsed = bc.json.parse(`[1]`);
/// scope(exit) bc.json.free(parsed.document);
/// auto root = bc.json.root(parsed.document);
/// root.append(2);
/// root.appendArray().append("x");
/// root.appendObject();
/// assert(bc.json.json(parsed.document) == `[1,2,["x"],{}]`);
/// ---
bc.json.Value append(T)(bc.json.Value array, T value) {
	immutable position = array.target(bc.json.Kind.array, "appending to something not an array");
	auto document = array.document;
	if (position == bc.json.dead) return bc.json.Value(document);
	assert((*document).validateInvariants, "append needs a valid document");
	assert(document.nodes[position].end > document.nodes[position].start, "array span is non-empty");

	auto fragment = &document.scratch;
	scope(exit) (*fragment).reuse();
	if (document.nodes[position].skip > position + 1) (*fragment).put(",");
	(*fragment).add(value);
	auto result = bc.json.Value(document, (*document).splice(position, document.nodes[position].end - 1, 0, document.nodes[position].skip, 0, *fragment));

	assert((*document).validateInvariants, "append leaves the document valid");
	return result;
}

/// Appends each of `values`, a slice or input range of values as `set` takes them, to `array`, which must be an array, in one edit: far cheaper than an `append` per element.
///
/// Params:
///   R = Slice or input range type of supported JSON values.
///   array = Target JSON array value.
///   values = Elements to append.
///
/// Returns: First new element `Value`, or a missing value if `values` is empty or allocation is refused.
///
/// Examples:
/// ---
/// static import std.range;
/// auto parsed = bc.json.parse(`[0]`);
/// scope(exit) bc.json.free(parsed.document);
/// static immutable int[3] numbers = [1, 2, 3];
/// assert(bc.json.integer(bc.json.root(parsed.document).appendAll(numbers[])).get == 1);
/// bc.json.root(parsed.document).appendAll(std.range.only("a", "b"));
/// assert(bc.json.json(parsed.document) == `[0,1,2,3,"a","b"]`);
/// ---
bc.json.Value appendAll(R)(bc.json.Value array, R values) {
	immutable position = array.target(bc.json.Kind.array, "appending to something not an array");
	auto document = array.document;
	if (position == bc.json.dead) return bc.json.Value(document);
	assert((*document).validateInvariants, "appendAll needs a valid document");
	assert(document.nodes[position].end > document.nodes[position].start, "array span is non-empty");

	auto fragment = &document.scratch;
	scope(exit) (*fragment).reuse();
	bool first = document.nodes[position].skip == position + 1;
	foreach (value; values) {
		if (!first) (*fragment).put(",");
		first = false;
		(*fragment).add(value);
	}
	if (fragment.nodes.size == 0 && !fragment.refused) return bc.json.Value(document);
	auto result = bc.json.Value(document, (*document).splice(position, document.nodes[position].end - 1, 0, document.nodes[position].skip, 0, *fragment));

	assert((*document).validateInvariants, "appendAll leaves the document valid");
	return result;
}

// wrapper: names a JSON container kind for the generic operation
/// Appends an empty object or array to `array`, and returns it as `append` does.
///
/// Params:
///   array = Target JSON array value.
///
/// Returns: New container `Value`, or a missing value on allocation refusal.
///
/// Examples:
/// ---
/// bc.json.Document document;
/// scope(exit) bc.json.free(document);
/// auto list = document.setArray();
/// list.appendObject().set("k", 1);
/// assert(bc.json.json(document) == `[{"k":1}]`);
/// ---
bc.json.Value appendObject(bc.json.Value array) { return array.append(Empty(bc.json.Kind.object)); }

// wrapper: names a JSON container kind for the generic operation
/// Ditto
bc.json.Value appendArray(bc.json.Value array) { return array.append(Empty(bc.json.Kind.array)); }

/// Inserts `value`, as `set` takes one, into `array`, which must be an array, before element `i`, which may be one past the last.
/// Past that, it does nothing after an earlier refusal, which may have left the array short, and asserts otherwise.
///
/// Params:
///   T = Supported JSON value type.
///   array = Target JSON array value.
///   i = Zero-based insertion index, up to `size(array)`.
///   value = Element value to insert.
///
/// Returns: New element `Value`, or a missing value (leaving the document unchanged and setting `refused`) if allocation is refused.
///
/// Examples:
/// ---
/// auto parsed = bc.json.parse(`[1,3]`);
/// scope(exit) bc.json.free(parsed.document);
/// auto root = bc.json.root(parsed.document);
/// root.insert(1, 2);
/// root.insert(0, 0);
/// root.insertArray(4);
/// assert(bc.json.json(parsed.document) == `[0,1,2,3,[]]`);
/// ---
bc.json.Value insert(T)(bc.json.Value array, size_t i, T value) {
	immutable position = array.target(bc.json.Kind.array, "inserting into something not an array");
	auto document = array.document;
	if (position == bc.json.dead) return bc.json.Value(document);
	assert((*document).validateInvariants, "insert needs a valid document");

	immutable before = document.indexOf(array[i].id);
	if (before == bc.json.dead) {
		if (i == bc.json.size(array)) return array.append(value);
		assert(document.refused, "inserting past an array's end");
		return bc.json.Value(document);
	}
	assert(before > position, "target element follows array node");
	assert(before < document.nodes[position].skip, "target element lies inside array");
	auto fragment = &document.scratch;
	scope(exit) (*fragment).reuse();
	(*fragment).add(value);
	(*fragment).put(",");
	auto result = bc.json.Value(document, (*document).splice(position, document.nodes[before].start, 0, before, 0, *fragment));

	assert((*document).validateInvariants, "insert leaves the document valid");
	return result;
}

// wrapper: names a JSON container kind for the generic operation
/// Inserts an empty object or array into `array` before element `i`, and returns it as `insert` does.
///
/// Params:
///   array = Target JSON array value.
///   i = Zero-based insertion index.
///
/// Returns: New container `Value`, or a missing value on allocation refusal.
///
/// Examples:
/// ---
/// auto parsed = bc.json.parse(`[1]`);
/// scope(exit) bc.json.free(parsed.document);
/// bc.json.root(parsed.document).insertObject(0);
/// assert(bc.json.json(parsed.document) == `[{},1]`);
/// ---
bc.json.Value insertObject(bc.json.Value array, size_t i) { return array.insert(i, Empty(bc.json.Kind.object)); }

// wrapper: names a JSON container kind for the generic operation
/// Ditto
bc.json.Value insertArray(bc.json.Value array, size_t i) { return array.insert(i, Empty(bc.json.Kind.array)); }

/// Removes `value` from its container, with its key if it is a member; removing the root empties the document.
/// Every value inside it reads as missing from then on.
/// It never allocates.
///
/// Params:
///   value = Value to remove.
///
/// Returns: True if `value` existed and was removed, false (changing nothing) if `value` was missing.
///
/// Examples:
/// ---
/// auto parsed = bc.json.parse(`{"a":1,"b":[2,3],"c":4}`);
/// scope(exit) bc.json.free(parsed.document);
/// auto root = bc.json.root(parsed.document);
/// assert(root["b"][0].remove());
/// assert(root["a"].remove());
/// assert(bc.json.json(parsed.document) == `{"b":[3],"c":4}`);
/// assert(!root["a"].remove());
/// ---
bool remove(bc.json.Value value) {
	auto document = value.document;
	assert(document is null || (*document).validateInvariants, "remove needs a valid document");

	immutable position = document.indexOf(value.id);
	if (position == bc.json.dead) return false;
	bc.json.Fragment nothing;
	immutable node = document.nodes[position];
	if (node.parent == bc.json.noParent) {
		cast(void) (*document).splice(bc.json.noParent, 0, cast(uint) document.text.size, 0, cast(uint) document.nodes.size, nothing);
		assert(document.nodes.size == 0, "removing root empties document");
		assert((*document).validateInvariants, "removing the root leaves the document valid");
		return true;
	}
	immutable parentPosition = document.indexOf(node.parent);
	immutable first = document.nodes[parentPosition].kind == bc.json.Kind.object ? position - 1 : position;
	// Minified text puts a comma right before every sibling but the first, so take that one, or else the one after.
	uint from = document.nodes[first].start;
	uint to = node.end;
	if (first > parentPosition + 1) --from;
	else if (node.skip < document.nodes[parentPosition].skip) ++to;
	cast(void) (*document).splice(parentPosition, from, to - from, first, node.skip - first, nothing);

	assert((*document).validateInvariants, "remove leaves the document valid");
	assert(!value.exists, "removed value no longer exists");
	return true;
}


// --- helpers -----------------------------------------------------------------

// Empties `fragment` for the next edit, keeping its capacity.
private void reuse(ref bc.json.Fragment fragment) {
	fragment.text.clear();
	fragment.nodes.clear();
	fragment.refused = false;

	assert(fragment.text.size == 0, "scratch text cleared");
	assert(fragment.nodes.size == 0, "scratch nodes cleared");
}

private void put(ref bc.json.Fragment fragment, const(char)[] bytes) {
	immutable before = fragment.text.size;
	if (!fragment.refused && bytes.length && !fragment.text.concatenate(bytes)) fragment.refused = true;

	assert(fragment.refused || fragment.text.size == before + bytes.length, "fragment text grew by bytes.length");
}

private void leaf(ref bc.json.Fragment fragment, bc.json.Kind kind, const(char)[] spelling) {
	assert(kind != bc.json.Kind.missing, "leaf kind is not missing");
	assert(spelling.length > 0, "leaf spelling is non-empty");

	immutable start = cast(uint) fragment.text.size;
	immutable index = cast(uint) fragment.nodes.size;
	fragment.put(spelling);
	if (!fragment.refused && !fragment.nodes.pushBack(bc.json.Node(kind: kind, start: start, end: cast(uint) fragment.text.size, skip: index + 1, id: 0, parent: bc.json.noParent))) fragment.refused = true;

	assert(fragment.refused || fragment.nodes.back.end - fragment.nodes.back.start == spelling.length, "leaf node span matches spelling");
}

// Adds `text` as a string node, quoted and escaped.
private void quoted(ref bc.json.Fragment fragment, const(char)[] text) {
	immutable start = cast(uint) fragment.text.size;
	immutable index = cast(uint) fragment.nodes.size;
	fragment.put("\"");
	size_t from = 0;
	foreach (i, character; text) {
		const(char)[] escape;
		char[6] unicode;
		switch (character) {
			case '"':
				escape = "\\\"";
				break;
			case '\\':
				escape = "\\\\";
				break;
			case '\n':
				escape = "\\n";
				break;
			case '\r':
				escape = "\\r";
				break;
			case '\t':
				escape = "\\t";
				break;
			default:
				if (character >= 0x20) continue;
				static immutable hex = "0123456789abcdef";
				unicode = ['\\', 'u', '0', '0', hex[character >> 4], hex[character & 15]];
				escape = unicode[];
		}
		fragment.put(text[from .. i]);
		fragment.put(escape);
		from = i + 1;
	}
	fragment.put(text[from .. $]);
	fragment.put("\"");
	if (!fragment.refused && !fragment.nodes.pushBack(bc.json.Node(kind: bc.json.Kind.string_, start: start, end: cast(uint) fragment.text.size, skip: index + 1, id: 0, parent: bc.json.noParent))) fragment.refused = true;

	assert(fragment.refused || fragment.text.size - start >= text.length + 2, "quoted string at least input plus quotes");
	assert(fragment.refused || fragment.text[start] == '"', "quoted string starts with quote");
	assert(fragment.refused || fragment.text[fragment.text.size - 1] == '"', "quoted string ends with quote");
}

// Adds a deep copy of `value`, from any document; a missing one is a refusal if its document saw one.
private void copy(ref bc.json.Fragment fragment, bc.json.Value value) {
	immutable position = value.document.indexOf(value.id);
	if (position == bc.json.dead) {
		assert(value.document !is null, "missing value belongs to a document");
		assert(value.document.refused, "copying a missing value");
		fragment.refused = true;
		return;
	}
	const document = value.document;
	immutable base = cast(uint) fragment.text.size;
	immutable first = cast(uint) fragment.nodes.size;
	immutable from = document.nodes[position].start;
	fragment.put(document.text[from .. document.nodes[position].end]);
	foreach (index; position .. document.nodes[position].skip) {
		if (fragment.refused) return;
		immutable node = document.nodes[index];
		immutable parent = index == position ? bc.json.dead : document.indexOf(node.parent) - position + first;
		if (!fragment.nodes.pushBack(bc.json.Node(kind: node.kind, start: node.start - from + base, end: node.end - from + base, skip: node.skip - position + first, id: 0, parent: parent))) fragment.refused = true;
	}

	assert(fragment.refused || fragment.nodes.size - first == document.nodes[position].skip - position, "copied node count matches source subtree");
}

// An empty container to write: what `setObject` and its kin pass as a value.
private struct Empty {
	bc.json.Kind kind;
}

// Adds `value`: a bool, an integer, a string, `null`, a `Value` to copy, or an `Empty` container.
private void add(T)(ref bc.json.Fragment fragment, T value) {
	alias Frozen = immutable T;
	static if (is(Frozen == immutable bool)) {
		immutable kind = value ? bc.json.Kind.true_ : bc.json.Kind.false_;
		fragment.leaf(kind, value ? "true" : "false");
	}
	else static if (is(T == typeof(null))) fragment.leaf(bc.json.Kind.null_, "null");
	else static if (is(Frozen == immutable Empty)) fragment.leaf(value.kind, value.kind == bc.json.Kind.object ? "{}" : "[]");
	else static if (is(Frozen == immutable bc.json.Value)) fragment.copy(value);
	else static if (is(T : const(char)[])) fragment.quoted(value);
	else static if (__traits(isIntegral, T) && !is(Frozen == immutable char) && !is(Frozen == immutable wchar) && !is(Frozen == immutable dchar)) {
		char[fp.string.numbers.maxDecimalSize] buffer;
		static if (__traits(isUnsigned, T)) fragment.leaf(bc.json.Kind.number, fp.string.numbers.formatUnsigned(value, buffer));
		else fragment.leaf(bc.json.Kind.number, fp.string.numbers.formatSigned(value, buffer));
	} else static if (__traits(isFloating, T)) {
		immutable double number = cast(double) value;
		assert(number == number, "JSON numbers are not NaN");
		assert(number != double.infinity, "JSON numbers are not infinite");
		assert(number != -double.infinity, "JSON numbers are not negatively infinite");
		fp.string.String formatted;
		scope(exit) fp.string.free(formatted);
		if (!fp.string.numbers.appendFloat(formatted, number)) {
			fragment.refused = true;
			return;
		}
		fragment.leaf(bc.json.Kind.number, fp.string.slice(formatted));
	} else static assert(0, "cannot write a " ~ T.stringof);
}

// Swaps bytes [at, at+cut) and nodes [first, first+drop) inside `parent` for `fragment`.
// Returns `fragment`'s first id, or `dead`, unchanged, on refusal.
private bc.json.ValueId splice(ref bc.json.Document document, bc.json.NodeIndex parent, uint at, uint cut, bc.json.NodeIndex first, uint drop, ref const bc.json.Fragment fragment) {
	assert(document.validateInvariants, "splice needs a valid document");
	assert(parent == bc.json.noParent || parent < document.nodes.size, "parent is a node or noParent");
	assert(at <= document.text.size, "splice offset within text");
	assert(cut <= document.text.size - at, "splice cut within text");
	assert(first <= document.nodes.size, "first node index within nodes");
	assert(drop <= document.nodes.size - first, "drop count within nodes");

	immutable size_t bytes = document.text.size;
	immutable size_t count = document.nodes.size;
	immutable size_t ids = document.ids.size;
	immutable size_t added = fragment.text.size;
	immutable size_t fresh = fragment.nodes.size;
	immutable fits = withinLimits(bytes - cut + added, ids + fresh);
	if (fragment.refused || !fits || !document.reserve(bytes - cut + added, count - drop + fresh, ids + fresh)) {
		document.refused = true;
		return bc.json.dead;
	}
	// Unsigned wraparound makes adding these subtract when the splice shrinks.
	immutable byteShift = cast(uint) (added - cut);
	immutable nodeShift = cast(uint) (fresh - drop);
	for (bc.json.NodeIndex ancestor = parent; ancestor != bc.json.dead; ancestor = (&document).indexOf(document.nodes[ancestor].parent)) {
		document.nodes[ancestor].end += byteShift;
		document.nodes[ancestor].skip += nodeShift;
	}
	foreach (index; first + drop .. count) {
		document.nodes[index].start += byteShift;
		document.nodes[index].end += byteShift;
		document.nodes[index].skip += nodeShift;
	}
	foreach (index; first .. first + drop) document.ids[document.nodes[index].id] = bc.json.dead;

	if (cut) cast(void) document.text.removeRange(at, cut);
	if (added) fp.lifecycle.copy(document.text.insertUninitialized(at, added)[0 .. added], fragment.text[0 .. added]);
	if (drop) cast(void) document.nodes.removeRange(first, drop);
	if (fresh) {
		auto slots = document.nodes.insertUninitialized(first, fresh);
		immutable container = parent == bc.json.noParent ? bc.json.noParent : document.nodes[parent].id;
		foreach (inserted; 0 .. fresh) {
			bc.json.Node node = fragment.nodes[inserted];
			node.start += at;
			node.end += at;
			node.skip += first;
			node.id = cast(uint) (ids + inserted);
			node.parent = node.parent == bc.json.noParent ? container : cast(uint) ids + node.parent;
			slots[inserted] = node;
		}
		cast(void) document.ids.grow(fresh);
		foreach (inserted; 0 .. fresh) document.ids[ids + inserted] = cast(uint) (first + inserted);
	}
	foreach (index; first + fresh .. document.nodes.size) document.ids[document.nodes[index].id] = cast(uint) index;

	assert(document.validateInvariants, "splice leaves the document valid");
	return fresh ? cast(uint) ids : bc.json.dead;
}

// Whether a document of `bytes` of text and `ids` ids stays within `maxTextSize` and `maxValues`.
private bool withinLimits(size_t bytes, size_t ids) {
	return bytes <= bc.json.maxTextSize && ids <= bc.json.maxValues;
}

// Makes room for `bytes` of text, `nodes` nodes and `ids` ids in `document`; false if an allocation is refused.
private bool reserve(ref bc.json.Document document, size_t bytes, size_t nodes, size_t ids) {
	if (document.text.reserveAtLeast(bytes) is null) return false;
	if (document.nodes.reserveAtLeast(nodes) is null) return false;
	return document.ids.reserveAtLeast(ids) !is null;
}

// The node of `value` to edit, which must be of `kind` (any if missing), or `dead` after an earlier refusal left it missing.
private bc.json.NodeIndex target(bc.json.Value value, bc.json.Kind kind, string message) {
	assert(value.document !is null, "value belongs to a document");

	immutable position = value.document.indexOf(value.id);
	assert(position != bc.json.dead || value.document.refused, "editing a missing value");
	assert(position == bc.json.dead || kind == bc.json.Kind.missing || value.document.nodes[position].kind == kind, message);
	assert(value.document.scratch.text.size == 0, "edit begun while scratch is in use");
	assert(value.document.scratch.nodes.size == 0, "edit begun while scratch is in use");

	return position;
}


// --- tests -------------------------------------------------------------------

@system unittest {
	import bc.json : boolean, consistent, decode, integer, json, root, source, view;
	static import fp.string;

	bc.json.Document document;
	scope(exit) bc.json.free(document);
	auto record = document.setObject();
	assert(record.set("id", 1).exists, "set a number member");
	auto tags = record.setArray("tags");
	assert(record.set("ok", true).exists, "set a boolean member");
	assert(tags.append("a").exists, "appended to the tags array");
	auto inner = tags.appendObject();
	assert(inner.set("deep", null).exists, "set a null member");
	assert(tags.insert(0, 0u).exists, "inserted unsigned element into array");
	assert(!document.refused, "document did not refuse allocation");
	assert(document.json == `{"id":1,"tags":[0,"a",{"deep":null}],"ok":true}`, "set, append and insert build the record");
	assert(document.consistent, "document is consistent");
	assert(tags[1].view == "a", "the appended string reads back");
	assert(record["ok"].boolean.get, "the boolean member reads back");

	assert(tags.replace(-5).exists, "replaced array with integer value");
	assert(document.json == `{"id":1,"tags":-5,"ok":true}`, "replacing the array with a number drops its elements");
	assert(document.consistent, "document is consistent");
	assert(!inner.exists, "removed descendant handle is now invalid");
	assert(!inner["deep"].exists, "a removed value has no members");
	assert(tags.integer.isNull, "non-integer value returns empty integer");
	assert(record["tags"].integer.get == -5, "the replaced member reads back its new value");
	assert(record["tags"].replace(bc.json.Value(&document, record.id)).exists, "replaced a member with a copy of its own object");
	assert(document.json == `{"id":1,"tags":{"id":1,"tags":-5,"ok":true},"ok":true}`, "a member can be replaced by a copy of its own object");
	assert(document.consistent, "document is consistent");
	assert(record.set("copy", record["tags"]["tags"]).exists, "set a member to a copy of a nested value");
	assert(document.json == `{"id":1,"tags":{"id":1,"tags":-5,"ok":true},"ok":true,"copy":-5}`, "set copies a nested value");
	assert(document.consistent, "document is consistent");

	assert(record["tags"]["id"].remove(), "removed the nested id");
	assert(record["copy"].remove(), "removed the copy member");
	assert(record["tags"]["ok"].remove(), "removed the nested ok");
	assert(document.json == `{"id":1,"tags":{"tags":-5},"ok":true}`, "removing members drops them and their commas");
	assert(document.consistent, "document is consistent");
	assert(record["tags"]["tags"].remove(), "removed the nested tags");
	assert(document.json == `{"id":1,"tags":{},"ok":true}`, "removing the last member leaves an empty object");
	assert(document.consistent, "document is consistent");
	assert(record["id"].remove(), "removed the id member");
	assert(record["ok"].remove(), "removed the ok member");
	assert(document.json == `{"tags":{}}`, "removing the outer members leaves only tags");
	assert(document.consistent, "document is consistent");
	assert(record.remove(), "removed root object from document");
	assert(document.json.length == 0, "emptied document serializes to empty text");
	assert(!document.root.exists, "emptied document has no root value");
	assert(document.consistent, "document is consistent");
	assert(!record.remove(), "removing an already-removed handle returns false");

	auto list = document.setArray();
	foreach (i; 0 .. 5) list.append(i);
	assert(list[2].remove(), "removed array element at index 2");
	assert(list[0].remove(), "removed array element at index 0");
	assert(list[2].remove(), "removed array element at index 2");
	assert(document.json == `[1,3]`, "array JSON matches [1,3]");
	assert(document.consistent, "document is consistent");
	assert(!list.appendAll((int[]).init).exists, "appending an empty slice returns a missing handle");
	assert(document.json == `[1,3]`, "array JSON matches [1,3]");
	bc.json.Value[2] copies = [bc.json.Value(&document, list[1].id), bc.json.Value(&document, list.id)];
	assert(list.appendAll(copies[]).integer.get == 3, "first appended element is 3");
	assert(document.json == `[1,3,3,[1,3]]`, "appendAll copies values from the same array");
	assert(document.consistent, "document is consistent");
	auto fresh = list.appendObject().setArray("x");
	static immutable bool[2] flags = [true, false];
	assert(fresh.appendAll(flags[]).exists, "appended boolean slice to array");
	assert(fresh.append(null).exists, "appended JSON null to array");
	assert(document.json == `[1,3,3,[1,3],{"x":[true,false,null]}]`, "appendAll and append add booleans and null");
	assert(document.consistent, "document is consistent");
	assert(list[4].remove(), "removed array element at index 4");
	assert(list[3].remove(), "removed array element at index 3");
	assert(list[2].remove(), "removed array element at index 2");
	assert(document.json == `[1,3]`, "array JSON matches [1,3]");
	assert(document.consistent, "document is consistent");
	assert(list.insertArray(2).exists, "inserted nested array at index 2");
	assert(list.insertObject(1).exists, "inserted nested object at index 1");
	assert(document.set(list[2]).exists, "replaced document root with copied element");
	assert(document.json == `3`, "document JSON matches replaced scalar 3");
	assert(document.consistent, "document is consistent");
	assert(!list.exists, "old root handle is invalid after root replacement");

	auto parsed = bc.json.parse(`{"params": {"limit": 5, "trace": true}}`);
	scope(exit) bc.json.free(parsed.document);
	auto parameters = parsed.document.root["params"];
	assert(parameters.set("limit", "ten").exists, "replaced a parsed member");
	assert(parameters["trace"].remove(), "removed a parsed member");
	assert(parsed.document.json == `{"params":{"limit":"ten"}}`, "editing a parsed document minifies it");
	assert(parsed.document.consistent, "document is consistent");
	assert(parameters.set("x\ty", ulong.max).exists, "set a member whose key needs escaping");
	assert(parsed.document.json == `{"params":{"limit":"ten","x\ty":18446744073709551615}}`, "keys are escaped and ulong.max is written whole");
	assert(parameters["x\ty"].integer.isNull, "ulong.max does not fit a long");

	// Writing escapes what JSON requires, and reads back as written.
	static immutable awkward = "\x01\"\\\n\r\t\U0001F600";
	auto entry = parameters.setObject("e");
	assert(entry.set("s", awkward).exists, "set a member to text that needs escaping");
	assert(entry.setArray("a").append(1).exists, "appended to a new array member");
	assert(entry["a"].appendArray().exists, "appended a nested array");
	assert(entry.source == `{"s":"\u0001\"\\\n\r\t😀","a":[1,[]]}`, "set escapes control characters, quotes and backslashes");
	assert(parsed.document.consistent, "document is consistent");
	auto back = entry["s"].decode;
	assert(!back.isNull, "round-tripped string decoded successfully");
	scope(exit) fp.string.free(back.get);
	assert(fp.string.slice(back.get) == awkward, "decoded string matches original text");
	assert(!parsed.document.refused, "document edits succeeded without allocation refusal");

	// Copying a value an earlier refusal left missing is a refusal too.
	bc.json.Document refusedBefore;
	refusedBefore.refused = true;
	assert(!entry["a"].append(bc.json.Value(&refusedBefore)).exists, "copying a value a refusal left missing is refused");
	assert(parsed.document.refused, "document recorded allocation refusal");
	assert(parsed.document.consistent, "document is consistent");
}

@system unittest {
	import bc.json : consistent, integer, json, root;
	static import fp.testing;

	auto copied = bc.json.parse(`[1]`);
	scope(exit) bc.json.free(copied.document);
	for (size_t budget = 0;; ++budget) {
		assert(budget < bc.json.budgetLimit, "some budget lets the work finish");
		bc.json.Document document;
		scope(exit) bc.json.free(document);
		char[64] was;
		size_t wasSize;
		void mark() {
			wasSize = document.json.length;
			if (wasSize) fp.lifecycle.copy(was[0 .. wasSize], document.json);
		}
		bool unchanged() { return document.json == was[0 .. wasSize]; }
		auto previous = fp.testing.limitAllocations(budget);
		mark();
		auto list = document.setArray();
		assert(list.exists || unchanged(), "array handle stayed valid or allocation was refused cleanly");
		mark();
		auto record = list.appendObject();
		assert(record.exists || unchanged(), "object handle stayed valid or allocation was refused cleanly");
		mark();
		assert(record.set("k", "a\tbcdefghijklmnopqrstuvwxyz").exists || unchanged(), "member set succeeded or rolled back cleanly");
		mark();
		assert(list.append(copied.document.root).exists || unchanged(), "subtree append succeeded or rolled back cleanly");
		mark();
		assert(list.insert(1, true).exists || unchanged(), "insert succeeded or rolled back cleanly");
		mark();
		static immutable string[3] words = ["x", "y\n", "z"];
		assert(list.appendAll(words[]).exists || unchanged(), "appendAll succeeded or rolled back cleanly");
		immutable removed = list[0].remove();
		fp.testing.restoreAllocator(previous);
		assert(document.consistent, "document is consistent");
		if (document.refused) continue;
		assert(removed, "element removal succeeded");
		assert(document.json == `[true,[1],"x","y\n","z"]`, "a refused appendAll leaves the array unchanged");
		break;
	}

	// Edits reuse the document's scratch space, so a run of them allocates only as the document grows, not once or twice per edit.
	bc.json.Document many;
	scope(exit) bc.json.free(many);
	auto previous = fp.testing.limitAllocations(100);
	auto list = many.setArray();
	foreach (i; 0 .. 500) {
		assert(list.appendObject().set("line", i).exists, "appended an object holding a line number");
		assert(list.append("x").exists, "appended a string");
	}
	fp.testing.restoreAllocator(previous);
	assert(!many.refused, "large array built without allocation refusal");
	assert(bc.json.size(list) == 1000, "array holds 1000 appended elements");
	assert(list[998]["line"].integer.get == 499, "the 999th element holds line 499");
	assert(many.consistent, "document is consistent");

	// A fragment refused while being built is refused whole, leaving the document as it was.
	bc.json.Document fresh;
	scope(exit) bc.json.free(fresh);
	const refusing = fp.testing.limitAllocations(0);
	immutable made = fresh.set("text").exists;
	fp.testing.restoreAllocator(refusing);
	assert(!made, "a refused fragment sets nothing");
	assert(fresh.refused, "the document records the refusal");
	assert(fresh.json.length == 0, "the refused document stays empty");

	// No test can build a document past the limits, so the check splice makes is tried on sizes alone.
	assert(withinLimits(bc.json.maxTextSize, bc.json.maxValues), "a document at both limits fits");
	assert(!withinLimits(bc.json.maxTextSize + 1, 0), "text past maxTextSize does not fit");
	assert(!withinLimits(0, bc.json.maxValues + 1), "values past maxValues do not fit");
}
