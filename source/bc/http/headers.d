/// Ordered case-insensitive HTTP header fields for `bc.http`.
module bc.http.headers;

static import bc.http.message;
public import bc.http.message : Header;
static import fp.dynarray;
import fp.dynarray : back, grow, pushBack, removeAt, removeLast;
static import fp.lifecycle;
static import fp.string.ascii;
import fp.string.ascii : equalIgnoringCase;
static import std.typecons;

@nogc nothrow:


// --- headers -----------------------------------------------------------------

/// Header fields: an ordered multimap from case-insensitive names to values, owning copies of both.
/// Plain data, released by `free`.
///
/// Examples:
/// ---
/// Headers headers;
/// scope(exit) free(headers);
/// assert(headers.append("Accept", "*/*"));
/// assert(headers.size == 1);
/// assert(headers.get("accept").get.value == "*/*");
/// ---
struct Headers {
	/// Concatenated raw name and value bytes for all fields.
	fp.dynarray.DynamicArray!char text;
	/// Offset and length records indexing into `text`.
	fp.dynarray.DynamicArray!Field fields;
}

/// Adds the field `name: value` after the others, even if one already has that name.
///
/// Params:
///   headers = Header collection to append to.
///   name = Valid HTTP header field name.
///   value = Valid HTTP header field value.
///
/// Returns: True if appended, false (leaving `headers` unchanged) if `name` or `value` is invalid or allocation was refused.
///
/// Examples:
/// ---
/// Headers headers;
/// scope(exit) free(headers);
/// assert(headers.append("Accept", "text/html"));
/// assert(headers.append("Accept", "text/plain"));
/// assert(!headers.append("Bad Name", "x"));
/// assert(!headers.append("X", "a\r\nb"));
/// assert(headers.size == 2);
/// ---
bool append(ref Headers headers, const(char)[] name, const(char)[] value) @trusted {
	assert(headers.validateInvariants, "append needs valid headers");

	if (!bc.http.message.validName(name) || !bc.http.message.validValue(value)) return false;
	immutable at = fp.dynarray.size(headers.text);
	immutable total = name.length + value.length;
	if (total && headers.text.grow(total) is null) return false;
	if (name.length) fp.lifecycle.copy(headers.text[at .. at + name.length], name);
	if (value.length) fp.lifecycle.copy(headers.text[at + name.length .. at + total], value);
	if (!headers.fields.pushBack(Field(at, name.length, value.length))) {
		cast(void) headers.text.removeLast(total);
		assert(fp.dynarray.size(headers.text) == at, "rolled back text buffer size");
		assert(headers.validateInvariants, "append leaves the headers valid");
		return false;
	}

	assert(headers.validateInvariants, "append leaves the headers valid");
	assert(headers.at(headers.size - 1).name == name, "appended field name matches");
	assert(headers.at(headers.size - 1).value == value, "appended field value matches");
	return true;
}

/// Removes every field named `name`, ignoring case.
///
/// Params:
///   headers = Header collection to modify.
///   name = Field name to remove, matched case-insensitively.
///
/// Examples:
/// ---
/// Headers headers;
/// scope(exit) free(headers);
/// assert(headers.append("A", "1"));
/// assert(headers.append("B", "2"));
/// assert(headers.append("a", "3"));
/// headers.remove("A");
/// assert(headers.size == 1);
/// assert(headers.at(0).name == "B");
/// ---
void remove(ref Headers headers, const(char)[] name) {
	assert(headers.validateInvariants, "remove needs valid headers");

	for (size_t i = headers.size; i-- > 0;)
		if (headers.at(i).name.equalIgnoringCase(name)) cast(void) headers.fields.removeAt(i);

	assert(headers.validateInvariants, "remove leaves the headers valid");
	assert(headers.get(name).isNull, "removed field no longer present");
}

/// Makes `name: value` the only field named `name`, after the others.
///
/// Params:
///   headers = Header collection to modify.
///   name = Valid HTTP header field name.
///   value = Valid HTTP header field value.
///
/// Returns: True if set, false (leaving `headers` unchanged) if `name` or `value` is invalid or allocation was refused.
///
/// Examples:
/// ---
/// Headers headers;
/// scope(exit) free(headers);
/// assert(headers.append("A", "1"));
/// assert(headers.append("B", "2"));
/// assert(headers.set("a", "3"));
/// assert(headers.size == 2);
/// assert(headers.at(1) == Header("a", "3"));
/// ---
bool set(ref Headers headers, const(char)[] name, const(char)[] value) {
	assert(headers.validateInvariants, "set needs valid headers");

	if (!headers.append(name, value)) return false;
	for (size_t i = headers.size - 1; i-- > 0;)
		if (headers.at(i).name.equalIgnoringCase(name)) cast(void) headers.fields.removeAt(i);

	assert(headers.validateInvariants, "set leaves the headers valid");
	assert(headers.get(name).get.value == value, "set field value matches");
	return true;
}

/// The first field named `name`, ignoring case; its name and value stay valid until `headers` next changes.
///
/// Params:
///   headers = Header collection to search.
///   name = Field name to find, matched case-insensitively.
///
/// Returns: First matching `Header`, or an empty `Nullable` if none exists.
///
/// Examples:
/// ---
/// Headers headers;
/// scope(exit) free(headers);
/// assert(headers.append("Content-Type", "text/plain"));
/// assert(headers.get("content-type").get.value == "text/plain");
/// assert(headers.get("Accept").isNull);
/// ---
std.typecons.Nullable!Header get(ref const Headers headers, const(char)[] name) {
	assert(headers.validateInvariants, "get needs valid headers");

	foreach (i; 0 .. headers.size) {
		auto field = headers.at(i);
		if (field.name.equalIgnoringCase(name)) return typeof(return)(field);
	}
	return typeof(return).init;
}


/// How many fields `headers` has, counting repeated names separately.
///
/// Params:
///   headers = Header collection to query.
///
/// Returns: Number of stored header fields.
///
/// Examples:
/// ---
/// Headers headers;
/// scope(exit) free(headers);
/// assert(headers.append("A", "1"));
/// assert(headers.append("a", "2"));
/// assert(headers.size == 2);
/// ---
size_t size(ref const Headers headers) {
	assert(fp.dynarray.size(headers.fields) == 0 || !headers.text.isNull || headers.fields.back.nameSize + headers.fields.back.valueSize == 0, "non-empty field text is backed by text buffer");

	return fp.dynarray.size(headers.fields);
}

/// Field `i` of `headers`, in the order they were added; its text stays valid until `headers` next changes.
///
/// Params:
///   headers = Header collection to index.
///   i = Zero-based field index below `headers.size`.
///
/// Returns: Header field at index `i`.
///
/// Examples:
/// ---
/// Headers headers;
/// scope(exit) free(headers);
/// assert(headers.append("Accept", "*/*"));
/// assert(headers.at(0) == Header("Accept", "*/*"));
/// ---
Header at(ref const Headers headers, size_t i) @trusted {
	assert(i < headers.size, "field index within bounds");

	immutable field = headers.fields[i];

	assert(field.at + field.nameSize + field.valueSize <= fp.dynarray.size(headers.text), "field slice within text buffer");
	return Header(headers.text[field.at .. field.at + field.nameSize], headers.text[field.at + field.nameSize .. field.at + field.nameSize + field.valueSize]);
}

/// Whether every field in `headers` lies within `headers.text` and both backing arrays are valid.
///
/// Params:
///   headers = Header collection to validate.
///
/// Returns: True if all structural invariants hold.
///
/// Examples:
/// ---
/// Headers headers;
/// scope(exit) free(headers);
/// assert(headers.validateInvariants);
/// assert(headers.append("Accept", "*/*"));
/// assert(headers.validateInvariants);
/// ---
bool validateInvariants(ref const Headers headers) @trusted {
	if (!fp.dynarray.validateInvariants(headers.text) || !fp.dynarray.validateInvariants(headers.fields)) return false;
	immutable textSize = fp.dynarray.size(headers.text);
	foreach (i; 0 .. fp.dynarray.size(headers.fields)) {
		immutable field = headers.fields[i];
		if (field.at > textSize || field.nameSize > textSize - field.at || field.valueSize > textSize - field.at - field.nameSize) return false;
	}
	return true;
}

/// Releases `headers`'s fields, leaving it empty.
///
/// Params:
///   headers = Header collection to free.
///
/// Examples:
/// ---
/// Headers headers;
/// assert(headers.append("A", "1"));
/// free(headers);
/// assert(headers.size == 0);
/// ---
void free(ref Headers headers) {
	assert(headers.validateInvariants, "free needs valid headers");

	fp.dynarray.free(headers.text);
	fp.dynarray.free(headers.fields);
	headers = Headers.init;

	assert(headers.validateInvariants, "free leaves the headers valid");
	assert(headers.size == 0, "freed headers are empty");
}


// --- package helpers ---------------------------------------------------------

/// Appends a copy of each of `from`'s fields to `to`; false, with `to` partly filled, if an allocation was refused.
package(bc.http) bool appendAll(ref Headers to, ref const Headers from) {
	assert(&to !is &from, "appending headers to themselves");
	assert(to.validateInvariants, "appendAll needs a valid destination");
	assert(from.validateInvariants, "appendAll needs a valid source");

	immutable before = to.size;
	foreach (i; 0 .. from.size) {
		auto field = from.at(i);
		if (!to.append(field.name, field.value)) return false;
	}

	assert(to.size == before + from.size, "destination grew by source field count");
	return true;
}


// --- helpers -----------------------------------------------------------------

// Where one field's name and value are in its `Headers.text`; offsets, since the text moves as it grows.
private struct Field {
	size_t at;
	size_t nameSize;
	size_t valueSize;
}


// --- tests -------------------------------------------------------------------

@system unittest {
	static import fp.testing;
	Headers headers;
	scope(exit) free(headers);
	assert(headers.get("a").isNull, "empty headers return null");
	assert(headers.size == 0, "empty headers have size 0");
	assert(headers.append("A", "1"), "append A succeeds");
	assert(headers.append("B", ""), "append B with empty value succeeds");
	assert(headers.append("a", "3"), "append duplicate name succeeds");
	assert(headers.get("A").get.value == "1", "get returns first matching value");
	assert(headers.get("b").get.value == "", "get matches case-insensitively");
	assert(headers.size == 3, "three fields stored");
	assert(headers.set("A", "4"), "set replaces existing fields");
	assert(headers.size == 2, "duplicate A removed by set");
	assert(headers.at(0) == Header("B", ""), "B remains first");
	assert(headers.at(1) == Header("A", "4"), "new A appended at end");
	headers.remove("missing");
	headers.remove("b");
	assert(headers.size == 1, "removing B leaves one field");
	assert(headers.get("a").get.value == "4", "A value preserved after removing B");
	assert(!headers.append("", "x"), "empty name rejected");
	assert(!headers.set("A", "\n"), "newline in value rejected");
	assert(headers.get("a").get.value == "4", "failed set leaves A unchanged");

	auto previous = fp.testing.limitAllocations(0);
	assert(!headers.append("Some-Long-Name", "a value long enough to need more room"), "append fails when allocation refused");
	assert(!headers.set("A", "a value long enough to need more room"), "set fails when allocation refused");
	fp.testing.restoreAllocator(previous);
	assert(headers.size == 1, "failed edits keep size unchanged");
	assert(headers.get("a").get.value == "4", "failed edits keep value unchanged");

	// Room for the text but not the field takes the text back.
	Headers fresh;
	previous = fp.testing.limitAllocations(1);
	assert(!fresh.append("A", "1"), "append fails when field array allocation refused");
	fp.testing.restoreAllocator(previous);
	scope(exit) free(fresh);
	assert(fresh.size == 0, "failed append leaves size 0");
	assert(fp.dynarray.size(fresh.text) == 0, "failed append rolls back text buffer");
}
