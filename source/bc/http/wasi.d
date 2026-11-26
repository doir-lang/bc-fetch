/// WASI host bridge backend for `bc.http`, delegating to `js/bc-fetch.mjs`.
module bc.http.wasi;

version (WASI):

static import bc.http;
import bc.http : validateInvariants;
static import bc.http.headers;
import bc.http.headers : append, at;
static import bc.http.message;
static import fp.dynarray;
import fp.dynarray : clear, concatenate, growToSize, size, slice;
static import ldc.attributes;

@nogc nothrow:


// --- package helpers ---------------------------------------------------------

/// A web exchange: the host's number for it, 0 once closed.
package(bc.http) struct Exchange {
	/// Host-assigned exchange handle, or 0 once closed.
	int id;
}

// wrapper: isolates WASI host clock import behind the backend interface
/// Host monotonic clock in milliseconds.
package(bc.http) ulong nowMilliseconds() {
	return cast(ulong) hostNow();
}

/// Releases the host handle for `exchange`.
package(bc.http) void release(ref Exchange exchange) {
	assert(exchange.id >= 0, "exchange id is non-negative");

	if (exchange.id) hostClose(exchange.id);
	exchange.id = 0;

	assert(exchange.id == 0, "exchange id cleared after release");
}

/// Marks `fetching` as failed and closes its host handle.
package(bc.http) void fail(ref bc.http.Fetch fetching, bc.http.Failure why) {
	assert(why != bc.http.Failure.none, "failure reason is specified");

	fetching.state = bc.http.State.failed;
	fetching.failure = why;
	fetching.exchange.release();

	assert(fetching.validateInvariants, "fail leaves the fetch valid");
}

/// Serializes `request` and starts it through the WASI host bridge.
package(bc.http) bool begin(ref bc.http.Fetch fetching, ref const bc.http.Request request, const(char)[] method) {
	assert(fetching.state == bc.http.State.pending, "fetch starts pending");
	assert(fetching.urlText.isNull, "urlText starts null");
	assert(bc.http.message.validName(method), "HTTP method is valid");

	fp.dynarray.DynamicArray!char serialized;
	scope(exit) fp.dynarray.free(serialized);
	if (!serialized.serialize(request, method) || !fetching.urlText.concatenate(request.url)) return false;
	fetching.url = fetching.urlText.slice;
	fetching.exchange.id = hostStart(serialized.ptr, serialized.size);

	assert(fetching.exchange.id > 0, "host assigned positive exchange id");
	return true;
}

/// Polls the host state for `fetching` and ingests its head once available.
package(bc.http) void advance(ref bc.http.Fetch fetching) {
	assert(fetching.validateInvariants, "advance needs a valid fetch");
	assert(fetching.exchange.id > 0, "exchange is active");

	scope(exit) assert(fetching.validateInvariants, "advance leaves the fetch valid");

	immutable state = hostState(fetching.exchange.id);
	if (state == HostState.failed) return fetching.fail(cast(bc.http.Failure) hostFailure(fetching.exchange.id));
	if (fetching.state == bc.http.State.pending && state != HostState.pending) fetching.readHead();
	if (fetching.state == bc.http.State.head && state == HostState.done) fetching.state = bc.http.State.done;
}

/// Number of response body bytes buffered in the host for `fetching`.
package(bc.http) size_t buffered(ref const bc.http.Fetch fetching) {
	assert(fetching.exchange.id >= 0, "exchange id is non-negative");

	return fetching.exchange.id ? hostBuffered(fetching.exchange.id) : 0;
}

/// Copies up to `into.length` buffered body bytes from the host into `into`.
package(bc.http) size_t take(ref bc.http.Fetch fetching, char[] into) {
	assert(fetching.exchange.id >= 0, "exchange id is non-negative");
	assert(into.ptr !is null || into.length == 0, "non-empty output slice has non-null pointer");

	immutable taken = fetching.exchange.id ? hostRead(fetching.exchange.id, into.ptr, into.length) : 0;

	assert(taken <= into.length, "taken bytes fit in output slice");
	return taken;
}

/// Waits for any fetch in `fetches` to make progress or until `timeoutMilliseconds` elapses.
package(bc.http) bool waitFor(bc.http.Fetch*[] fetches, int timeoutMilliseconds) {
	assert(fetches.length <= bc.http.maxWaited, "fetch count within maxWaited");

	// The generation is read before the fetches are looked at, so a change made while looking still ends the wait at once.
	immutable generation = hostGeneration();
	foreach (fetching; fetches) {
		if ((fetching.state != bc.http.State.pending && fetching.state != bc.http.State.head) || (*fetching).buffered) return true;
		immutable state = hostState(fetching.exchange.id);
		if (state == HostState.failed || (fetching.state == bc.http.State.pending && state != HostState.pending) || (fetching.state == bc.http.State.head && state == HostState.done)) return true;
	}
	return hostWait(generation, timeoutMilliseconds) != 0;
}


// --- helpers -----------------------------------------------------------------

// The imports js/bc-fetch.mjs provides; it runs each exchange with the host's fetch, keeping its head and body until they are read.
private extern (C) {
	@(ldc.attributes.llvmAttr("wasm-import-module", "bc_http"), ldc.attributes.llvmAttr("wasm-import-name", "start")) int hostStart(const(char)* request, size_t size);
	@(ldc.attributes.llvmAttr("wasm-import-module", "bc_http"), ldc.attributes.llvmAttr("wasm-import-name", "state")) int hostState(int id);
	@(ldc.attributes.llvmAttr("wasm-import-module", "bc_http"), ldc.attributes.llvmAttr("wasm-import-name", "failure")) int hostFailure(int id);
	@(ldc.attributes.llvmAttr("wasm-import-module", "bc_http"), ldc.attributes.llvmAttr("wasm-import-name", "status")) int hostStatus(int id);
	@(ldc.attributes.llvmAttr("wasm-import-module", "bc_http"), ldc.attributes.llvmAttr("wasm-import-name", "headLength")) size_t hostHeadLength(int id);
	@(ldc.attributes.llvmAttr("wasm-import-module", "bc_http"), ldc.attributes.llvmAttr("wasm-import-name", "copyHead")) void hostCopyHead(int id, char* into);
	@(ldc.attributes.llvmAttr("wasm-import-module", "bc_http"), ldc.attributes.llvmAttr("wasm-import-name", "buffered")) size_t hostBuffered(int id);
	@(ldc.attributes.llvmAttr("wasm-import-module", "bc_http"), ldc.attributes.llvmAttr("wasm-import-name", "read")) size_t hostRead(int id, char* into, size_t size);
	@(ldc.attributes.llvmAttr("wasm-import-module", "bc_http"), ldc.attributes.llvmAttr("wasm-import-name", "close")) void hostClose(int id);
	@(ldc.attributes.llvmAttr("wasm-import-module", "bc_http"), ldc.attributes.llvmAttr("wasm-import-name", "generation")) int hostGeneration();
	@(ldc.attributes.llvmAttr("wasm-import-module", "bc_http"), ldc.attributes.llvmAttr("wasm-import-name", "wait")) int hostWait(int generation, int timeoutMilliseconds);
	@(ldc.attributes.llvmAttr("wasm-import-module", "bc_http"), ldc.attributes.llvmAttr("wasm-import-name", "now")) double hostNow();
}

// What `hostState` reports; it matches js/bc-fetch.mjs.
private enum HostState : int { pending, head, done, failed }

// Appends `value` as a little-endian 32-bit size, the way js/bc-fetch.mjs reads a request's parts.
private bool size32(ref fp.dynarray.DynamicArray!char to, size_t value) {
	assert(value <= uint.max, "length fits in 32-bit unsigned integer");

	immutable before = to.size;
	char[4] bytes = [cast(char) value, cast(char) (value >> 8), cast(char) (value >> 16), cast(char) (value >> 24)];
	immutable ok = to.concatenate(bytes[]);

	assert(!ok || to.size == before + 4, "buffer grew by 4 bytes");
	return ok;
}

// Serializes `request` for `hostStart`: method, URL, the redirect mode as one byte, the header lines, then the body, each but the mode after its size.
private bool serialize(ref fp.dynarray.DynamicArray!char to, ref const bc.http.Request request, const(char)[] method) {
	assert(bc.http.message.validName(method), "HTTP method is valid");

	immutable before = to.size;
	size_t fieldsSize = 0;
	foreach (i; 0 .. bc.http.headers.size(request.headers)) fieldsSize += request.headers.at(i).name.length + request.headers.at(i).value.length + 4;
	char[1] mode = [cast(char) request.redirect];
	if (!to.size32(method.length) || !to.concatenate(method) || !to.size32(request.url.length) || !to.concatenate(request.url) || !to.concatenate(mode[]) || !to.size32(fieldsSize)) return false;
	foreach (i; 0 .. bc.http.headers.size(request.headers)) {
		auto field = request.headers.at(i);
		if (!to.concatenate(field.name) || !to.concatenate(": ") || !to.concatenate(field.value) || !to.concatenate("\r\n")) return false;
	}
	immutable ok = to.size32(request.body.length) && to.concatenate(request.body);

	assert(!ok || to.size == before + 17 + method.length + request.url.length + fieldsSize + request.body.length, "serialized request length matches");
	return ok;
}

// Takes the head the host has: the final URL on the first line, then a field per line.
private void readHead(ref bc.http.Fetch fetching) @trusted {
	auto exchange = &fetching.exchange;
	assert(fetching.state == bc.http.State.pending, "fetch is pending before head");
	assert(exchange.id > 0, "exchange is active");

	fp.dynarray.DynamicArray!char text;
	scope(exit) fp.dynarray.free(text);
	immutable headSize = hostHeadLength(exchange.id);
	if (headSize && text.growToSize(headSize) is null) return fetching.fail(bc.http.Failure.outOfMemory);
	if (headSize) hostCopyHead(exchange.id, text.ptr);
	auto rest = text[0 .. headSize];
	bool first = true;
	while (rest.length) {
		size_t end = 0;
		while (end + 1 < rest.length && (rest[end] != '\r' || rest[end + 1] != '\n')) ++end;
		auto line = rest[0 .. end];
		rest = rest[end + 2 > rest.length ? rest.length : end + 2 .. $];
		if (first) {
			first = false;
			fetching.urlText.clear();
			if (!fetching.urlText.concatenate(line)) return fetching.fail(bc.http.Failure.outOfMemory);
			fetching.url = fetching.urlText.slice;
			continue;
		}
		size_t colon = 0;
		while (colon < line.length && line[colon] != ':') ++colon;
		auto value = colon + 2 <= line.length ? line[colon + 2 .. $] : null;
		if (colon < line.length && !fetching.headers.append(line[0 .. colon], value) && bc.http.message.validName(line[0 .. colon]) && bc.http.message.validValue(value)) return fetching.fail(bc.http.Failure.outOfMemory);
	}
	fetching.status = cast(ushort) hostStatus(exchange.id);
	fetching.state = bc.http.State.head;

	assert(fetching.validateInvariants, "readHead leaves the fetch valid");
}
