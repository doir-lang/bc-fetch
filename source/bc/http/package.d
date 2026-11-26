/// Cross-platform HTTP client modeled on the browser Fetch API for both native targets and `wasm32-wasi`.
/// Build a plain `Request`, call `start` to begin a non-blocking `Fetch`, advance it with `poll`, and stream response bytes with `readBody` (or use `fetch` and `readAll` for blocking requests).
///
/// The API intentionally sticks to what browser `fetch` supports so code behaves identically across targets (for example, connection headers like `Host` and cookies cannot be manually controlled).
/// Native builds speak HTTP/1.1 over sockets with OpenSSL (POSIX) or SChannel (Windows) for TLS and async DNS resolution; `wasm32-wasi` delegates to the host's `fetch` via `js/bc-fetch.mjs` (requiring the module to export `bc_http_wake`).
///
/// Examples:
/// ---
/// Request request = { url: "https://www.craigslist.org/" };
/// auto started = fetch(request);
/// assert(!started.isNull);
/// scope(exit) free(started.get);
/// ref fetching = started.get;
/// assert(fetching.state != State.failed);
/// assert(fetching.status == 200);
/// auto body = fetching.readAll;
/// assert(!body.isNull);
/// assert(body.get.content.length > 0);
/// ---
module bc.http;

public import bc.http.headers;
static import bc.http.message;
static import fp.dynarray;
import fp.dynarray : clear, concatenate, grow, removeLast, removeRange, reserve, size, slice;
static import fp.lifecycle;
static import fp.pointer;
static import fp.string;
static import fp.string.ascii;
import fp.string.ascii : equalIgnoringCase;
static import fp.string.numbers;
static import std.typecons;

version (WASI) {
	import backend = bc.http.wasi;
	import bc.http.wasi : advance, begin, buffered, fail, release, take;
} else version (Posix) {
	import backend = bc.http.posix;
	import bc.http.posix : advance, dial, disconnect, lookUp, secure, signalable;
	static import bc.thread;
	static import core.atomic;
	debug static import fp.testing;
} else version (Windows) {
	import backend = bc.http.windows;
	import bc.http.windows : advance, dial, disconnect, lookUp, secure, signalable;
	static import bc.thread;
	static import core.atomic;
	debug static import fp.testing;
} else static assert(0, "no bc.http backend for this target");

@nogc nothrow:


// --- requests and fetches ----------------------------------------------------

/// What a `Request` does when the response redirects it elsewhere.
///
/// Examples:
/// ---
/// Request request = { url: "https://example.com/", redirect: Redirect.manual };
/// assert(request.redirect == Redirect.manual);
/// ---
enum Redirect : ubyte {
	follow, /// Follows the redirect, up to `maxRedirects` of them.
	error, /// Fails with `Failure.redirectRefused`.
	/// Hands over the redirecting response.
	/// A browser hides it: its status is then 0 and it has no fields.
	manual,
}

/// The most redirects one `Fetch` follows before failing with `Failure.tooManyRedirects`, as fetch allows.
enum ubyte maxRedirects = 20;

/// Parameters for an HTTP request.
/// `start` copies all fields it needs, so the `Request` can be modified or discarded as soon as `start` returns.
///
/// Examples:
/// ---
/// Request request = { url: "https://example.com/", method: "POST", body: "hi" };
/// assert(request.method == "POST");
/// assert(request.body == "hi");
/// ---
struct Request {
	const(char)[] url; /// An absolute `http` URL; a browser also takes `https` and URLs relative to the page.
	const(char)[] method = "GET"; /// A token; `get`, `post` and the other standard methods are made upper case, as fetch does.
	/// Fields to send.
	/// Natively, ones the connection manages, such as `Host`, `Content-Length` and `Connection`, are dropped; a browser drops more, such as `Cookie`.
	Headers headers;
	const(char)[] body; /// What to send after the head; a `GET` or `HEAD` request must have none.
	Redirect redirect = Redirect.follow; /// What to do when redirected.
	uint timeoutMilliseconds = 0; /// How long the whole exchange, body included, may take before failing with `Failure.timeout`; 0 for no limit.
}

/// Where a `Fetch` is.
///
/// Examples:
/// ---
/// Request request = { url: "not a url" };
/// auto fetching = start(request);
/// scope(exit) free(fetching.get);
/// assert(fetching.get.state == State.failed);
/// ---
enum State : ubyte {
	pending, /// Waiting for the response's head.
	head, /// The status and fields are in; the body may still be arriving.
	done, /// The whole body has arrived, though `readBody` may not have taken all of it.
	failed, /// It stopped; `Fetch.failure` says why.
}

/// Why a `Fetch` failed.
///
/// Examples:
/// ---
/// Request request = { url: "ftp://example.com/" };
/// auto fetching = start(request);
/// scope(exit) free(fetching.get);
/// assert(fetching.get.failure == Failure.unsupported);
/// ---
enum Failure : ubyte {
	none, /// It has not.
	invalidRequest, /// The method is not a token or is one fetch forbids, such as `CONNECT`, or a `GET` or `HEAD` request has a body.
	invalidUrl, /// The URL could not be parsed.
	unsupported, /// The URL's scheme is not one this target can fetch, such as `ftp`, or OpenSSL or SChannel could not set up `https`.
	network, /// The host could not be found or reached, its certificate was not trusted for its name, the connection broke, or the response was not HTTP.
	timeout, /// `Request.timeoutMilliseconds` passed.
	/// It was redirected more than `maxRedirects` times.
	/// A browser does not say so, and reports `network` instead.
	tooManyRedirects,
	redirectRefused, /// It was redirected under `Redirect.error`.
	aborted, /// `abort` stopped it.
	outOfMemory, /// An allocation was refused.
}

/// Handle for an in-flight or completed HTTP request created by `start` or `fetch`.
/// Treat its fields as read-only and always release it with `free` (which also aborts the request if still running).
///
/// Examples:
/// ---
/// Request request = { url: "not a url" };
/// auto fetching = start(request);
/// scope(exit) free(fetching.get);
/// assert(fetching.get.validateInvariants);
/// ---
struct Fetch {
	Headers headers; /// The response's fields, from `State.head` on.
	const(char)[] url; /// The URL fetched, the last one if it was redirected.
	/// Backing buffer owning the characters of `url`.
	fp.dynarray.DynamicArray!char urlText;
	/// Monotonic deadline in milliseconds, or 0 for no timeout.
	ulong deadline;
	/// Buffer accumulating the full response body in `readAll`.
	fp.dynarray.DynamicArray!char whole;
	/// Platform backend state for this exchange.
	backend.Exchange exchange;
	ushort status; /// The response's status, from `State.head` on.
	State state; /// Where it is.
	Failure failure; /// Why it failed, once `state` is `State.failed`.
}

/// The most fetches one `wait` call watches.
enum size_t maxWaited = 64;

/// A byte count returned by `readBody`, wrapped in a struct so `Nullable!ReadCount` is an aggregate.
///
/// Examples:
/// ---
/// ReadCount counted = ReadCount(4);
/// assert(counted == 4);
/// ---
struct ReadCount {
	size_t value; /// Bytes copied into the caller's buffer.
	alias value this;
}

/// A whole response body, as `readAll` returns it.
///
/// Examples:
/// ---
/// Body whole = Body("ok");
/// assert(whole.content == "ok");
/// ---
struct Body {
	const(char)[] content; /// The body's bytes, belonging to the `Fetch` they were read from.
}


// --- fetching ----------------------------------------------------------------

/// Begins fetching `request` without waiting for anything: natively it starts resolving the host on a thread of its own, or connecting at once to an IP address.
/// A request it can tell is wrong at once, such as one with an invalid method or URL, comes back already in `State.failed`, with `failure` saying why.
///
/// Params:
///   request = Request parameters to fetch.
///
/// Returns: Started `Fetch`, or an empty `Nullable` only if an allocation was refused.
///
/// Examples:
/// ---
/// Request request = { url: "ftp://example.com/" };
/// auto fetching = start(request);
/// scope(exit) free(fetching.get);
/// assert(fetching.get.state == State.failed);
/// assert(fetching.get.failure == Failure.unsupported);
/// ---
std.typecons.Nullable!Fetch start(ref const Request request) {
	static immutable standard = ["DELETE", "GET", "HEAD", "OPTIONS", "POST", "PUT"];
	static immutable forbidden = ["CONNECT", "TRACE", "TRACK"];
	Fetch fetching;
	if (request.timeoutMilliseconds) fetching.deadline = milliseconds() + request.timeoutMilliseconds;
	const(char)[] method = request.method;
	foreach (known; standard) {
		if (method.equalIgnoringCase(known)) method = known;
	}
	bool refused = !bc.http.message.validName(method) || ((method == "GET" || method == "HEAD") && request.body.length);
	foreach (known; forbidden) {
		if (method.equalIgnoringCase(known)) refused = true;
	}
	if (refused) {
		fetching.state = State.failed;
		fetching.failure = Failure.invalidRequest;
		return typeof(return)(fetching);
	}
	if (!fetching.begin(request, method)) {
		free(fetching);
		return typeof(return).init;
	}

	assert(fetching.state != State.done, "fetch done before it was polled");
	assert(fetching.state == State.failed || fetching.url.length > 0, "fetch going to no URL");
	assert(fetching.validateInvariants, "start leaves the fetch valid");
	return typeof(return)(fetching);
}

/// Advances `fetching` as far as it can without waiting, and returns its state.
///
/// Params:
///   fetching = Fetch handle to advance.
///
/// Returns: Current `State` of `fetching`.
///
/// Examples:
/// ---
/// Request request = { url: "http://[" };
/// auto fetching = start(request);
/// scope(exit) free(fetching.get);
/// assert(fetching.get.poll == State.failed);
/// ---
State poll(ref Fetch fetching) {
	assert(fetching.validateInvariants, "poll needs a valid fetch");

	immutable before = fetching.state;
	if (fetching.going) fetching.advance();
	fetching.expire(milliseconds());

	assert(fetching.state >= before, "fetch went back a state");
	assert(fetching.validateInvariants, "poll leaves the fetch valid");
	return fetching.state;
}

/// Stops `fetching` if it is still going, failing it with `Failure.aborted`.
///
/// Params:
///   fetching = Fetch handle to abort.
///
/// Examples:
/// ---
/// Request request = { url: "not a url" };
/// auto fetching = start(request);
/// scope(exit) free(fetching.get);
/// fetching.get.abort();
/// assert(fetching.get.failure == Failure.invalidUrl);
/// ---
void abort(ref Fetch fetching) {
	assert(fetching.validateInvariants, "abort needs a valid fetch");

	if (fetching.going) fetching.fail(Failure.aborted);

	assert(!fetching.going, "fetch still going after it was aborted");
	assert(fetching.validateInvariants, "abort leaves the fetch valid");
}

/// Waits until one of `fetches` can make progress, has body bytes to read, or has finished, or until `timeoutMilliseconds` passes; a negative `timeoutMilliseconds` waits as long as it takes.
/// Then `poll` the ones of interest.
/// It wakes for a fetch whose `Request.timeoutMilliseconds` passes, too.
/// In a browser it cannot wait on the main thread; use `setWake` there instead.
///
/// Params:
///   fetches = Slice of fetch pointers to wait on, at most `maxWaited`.
///   timeoutMilliseconds = Maximum wait in milliseconds, or negative to wait indefinitely.
///
/// Returns: True if a fetch can progress or timed out, false if `timeoutMilliseconds` passed first.
///
/// Examples:
/// ---
/// Request request = { url: "not a url" };
/// auto fetching = start(request);
/// scope(exit) free(fetching.get);
/// Fetch*[1] fetches = [&fetching.get()];
/// assert(wait(fetches[], 0));
/// ---
bool wait(Fetch*[] fetches, int timeoutMilliseconds) {
	assert(fetches.length <= maxWaited, "too many fetches");

	immutable now = milliseconds();
	foreach (fetching; fetches) {
		if (!(*fetching).going || (fetching.deadline && now >= fetching.deadline)) return true;
		if (fetching.deadline) {
			immutable left = fetching.deadline - now;
			immutable capped = left > int.max ? int.max : cast(int) left;
			if (timeoutMilliseconds < 0 || capped < timeoutMilliseconds) timeoutMilliseconds = capped;
		}
	}
	if (backend.waitFor(fetches, timeoutMilliseconds)) return true;
	immutable later = milliseconds();
	assert(later >= now, "monotonic clock went backwards");
	foreach (fetching; fetches) {
		if (fetching.deadline && later >= fetching.deadline) return true;
	}
	return false;
}

/// Has `hook` called with `context` whenever a fetch may have progressed on its own, so `poll` is worth calling; null stops it.
/// Only a host that runs fetches beside the caller calls it: a browser's main thread, which cannot `wait`.
/// Natively a fetch progresses only inside `poll`, so it is never called.
///
/// Params:
///   hook = Callback invoked on host progress, or null to clear.
///   context = Untyped pointer forwarded to `hook`.
///
/// Examples:
/// ---
/// static void woken(void* context) @nogc nothrow { ++*cast(int*) context; }
/// int count = 0;
/// setWake(&woken, &count);
/// setWake(null, null);
/// ---
void setWake(void function(void* context) @nogc nothrow hook, void* context) {
	wakeHook = hook;
	wakeContext = context;
}

version (WASI) {
	/// Called by js/bc-fetch.mjs when a fetch has progressed while no `wait` was blocked on it; it calls the `setWake` hook.
	/// The module must export it.
	///
	/// Examples:
	/// ---
	/// version (WASI) bc_http_wake();
	/// ---
	export extern (C) void bc_http_wake() {
		if (wakeHook !is null) wakeHook(wakeContext);
	}
}

/// Copies up to `into.length` bytes of `fetching`'s body that have arrived into `into`, polling `fetching` first if none are waiting, and returns how many: 0 if none have arrived yet, so `wait` and try again.
///
/// Params:
///   fetching = Fetch handle to read from.
///   into = Destination buffer for decoded body bytes.
///
/// Returns: Byte count copied, or an empty `Nullable` once the whole body has been read or `fetching` failed.
///
/// Examples:
/// ---
/// Request request = { url: "not a url" };
/// auto fetching = start(request);
/// scope(exit) free(fetching.get);
/// char[16] buffer;
/// assert(fetching.get.readBody(buffer[]).isNull);
/// ---
std.typecons.Nullable!ReadCount readBody(ref Fetch fetching, char[] into) {
	assert(fetching.validateInvariants, "readBody needs a valid fetch");

	if (fetching.state != State.failed && fetching.buffered == 0 && fetching.state != State.done) cast(void) fetching.poll();
	if (fetching.state == State.failed || (fetching.state == State.done && fetching.buffered == 0)) return typeof(return).init;
	immutable taken = fetching.take(into);

	assert(taken <= into.length, "took more than there was room for");
	return typeof(return)(ReadCount(taken));
}

/// Starts fetching `request` and waits until its response's head has arrived or it has failed; then `fetching.status` and `fetching.headers` are set.
/// Read the body with `readAll` or `readBody`.
///
/// Params:
///   request = Request parameters to fetch.
///
/// Returns: Completed-head or failed `Fetch`, or an empty `Nullable` only if an allocation was refused.
///
/// Examples:
/// ---
/// Request request = { url: "http://example.com/", body: "x" };
/// auto started = fetch(request);
/// scope(exit) free(started.get);
/// assert(started.get.failure == Failure.invalidRequest);
/// ---
std.typecons.Nullable!Fetch fetch(ref const Request request) {
	auto started = start(request);
	if (started.isNull) return started;
	Fetch*[1] fetches = [&started.get()];
	while (started.get.poll == State.pending) cast(void) wait(fetches[], -1);

	assert(started.get.state != State.pending, "returned before the head or a failure");
	return started;
}

/// Waits for the rest of `fetching`'s body and returns all of it that `readBody` had not taken.
/// It belongs to `fetching`, valid until `free(fetching)`, and calling this again returns it again.
///
/// Params:
///   fetching = Fetch handle whose remaining body to read.
///
/// Returns: Full remaining `Body`, or an empty `Nullable` if `fetching` failed or allocation was refused.
///
/// Examples:
/// ---
/// Request request = { url: "not a url" };
/// auto fetching = start(request);
/// scope(exit) free(fetching.get);
/// assert(fetching.get.readAll.isNull);
/// ---
std.typecons.Nullable!Body readAll(ref Fetch fetching) @trusted {
	assert(fetching.validateInvariants, "readAll needs a valid fetch");

	enum size_t chunk = 1 << 14;
	if (fetching.state == State.failed) return typeof(return).init;
	Fetch*[1] fetches = [&fetching];
	for (;;) {
		immutable kept = fetching.whole.size;
		if (fetching.whole.grow(chunk) is null) {
			fetching.fail(Failure.outOfMemory);
			return typeof(return).init;
		}
		auto got = fetching.readBody(fetching.whole[kept .. kept + chunk]);
		assert(got.isNull || got.get <= chunk, "read more than one chunk");
		cast(void) fetching.whole.removeLast(got.isNull ? chunk : chunk - got.get);
		assert(fetching.whole.size >= kept, "lost body bytes already read");
		if (got.isNull) return fetching.state == State.done ? typeof(return)(Body(fetching.whole.slice)) : typeof(return).init;
		if (got.get == 0) cast(void) wait(fetches[], -1);
	}
}


/// Releases everything `fetching` holds, stopping it first if it is still going, and leaves it empty.
///
/// Params:
///   fetching = Fetch handle to release.
///
/// Examples:
/// ---
/// Request request = { url: "not a url" };
/// auto fetching = start(request);
/// free(fetching.get);
/// assert(fetching.get.url.length == 0);
/// ---
alias free = bc.http.headers.free;
/// ditto
void free(ref Fetch fetching) {
	assert(fetching.validateInvariants, "free needs a valid fetch");

	fetching.exchange.release();
	bc.http.headers.free(fetching.headers);
	fp.dynarray.free(fetching.urlText);
	fp.dynarray.free(fetching.whole);
	fetching = Fetch.init;

	assert(fetching.state == State.pending, "freed fetch resets to pending");
	assert(fetching.urlText.isNull, "freed fetch urlText is null");
	assert(fetching.validateInvariants, "free leaves the fetch valid");
}

/// Whether `fetching` keeps what its state promises: a failure exactly when failed, a status only from the head on, valid headers, and no native connection once stopped.
///
/// Params:
///   fetching = Fetch handle to validate.
///
/// Returns: True if all structural invariants hold.
///
/// Examples:
/// ---
/// Fetch fetching;
/// assert(fetching.validateInvariants);
/// ---
bool validateInvariants(ref const Fetch fetching) {
	if ((fetching.state == State.failed) != (fetching.failure != Failure.none)) return false;
	if (fetching.state == State.pending ? fetching.status != 0 : fetching.status > 999) return false;
	if (!bc.http.headers.validateInvariants(fetching.headers)) return false;
	if (!fp.dynarray.validateInvariants(fetching.urlText) || !fp.dynarray.validateInvariants(fetching.whole)) return false;
	version (WASI) {
		return true;
	} else {
		auto exchange = &fetching.exchange;
		if (!fp.dynarray.validateInvariants(exchange.ready) || !bc.http.message.validateInvariants(exchange.body)) return false;
		if (exchange.taken > exchange.ready.size) return false;
		return !(fetching.state == State.done || fetching.state == State.failed) || exchange.descriptor == backend.Exchange.init.descriptor;
	}
}


// --- package helpers ---------------------------------------------------------

version (WASI) {
} else {
	/// Native exchange connection phase.
	package(bc.http) enum Phase : ubyte { resolving, connecting, handshaking, sending, receiving }

	/// Result of pulling TLS ciphertext off the socket.
	package(bc.http) enum Pulled : ubyte { some, later, end, broken }

	/// Whether `lookUp` resolves DNS or parses a numeric IP address only.
	package(bc.http) enum LookupMode : ubyte { resolve, numeric }

	/// Whether the TLS target host is a DNS name or a numeric IP address.
	package(bc.http) enum HostKind : ubyte { name, address }

	/// Outcome of one receive attempt: data ready to digest, try again immediately, or wait/failed.
	package(bc.http) enum ReceiveStatus : ubyte { data, again, stopped }

	/// Body bytes held for `readBody` past which reading stops until it takes some.
	package(bc.http) enum size_t maxReady = 1 << 20;

	/// Marks `fetching` as failed and tears down its connection.
	package(bc.http) void fail(ref Fetch fetching, Failure why) {
		assert(why != Failure.none, "failing for no reason");

		fetching.state = State.failed;
		fetching.failure = why;
		fetching.exchange.disconnect();

		assert(fetching.validateInvariants, "fail leaves the fetch valid");
	}

	/// Number of decoded body bytes buffered and waiting for `readBody`.
	package(bc.http) size_t buffered(ref const Fetch fetching) {
		assert(fetching.exchange.taken <= fetching.exchange.ready.size, "reader cursor past what is ready");

		return fetching.exchange.ready.size - fetching.exchange.taken;
	}

	/// Reads what `fetching.exchange.in_` holds: the head, which may redirect, then body bytes into `ready`, finishing `fetching` where the body ends.
	package(bc.http) void digest(ref Fetch fetching) @trusted {
		auto exchange = &fetching.exchange;
		if (fetching.state == State.pending) {
			bc.http.message.Head head;
			enum size_t maxInterims = 16;
			size_t interims = 0;
			for (;;) {
				head = bc.http.message.parseHead(exchange.in_.slice, exchange.method.slice);
				if (head.progress == bc.http.message.Progress.needMore) {
					if (exchange.eof) fetching.fail(Failure.network);
					return;
				}
				if (head.progress == bc.http.message.Progress.malformed) return fetching.fail(Failure.network);
				if (head.status >= 200 || head.status < 100 || head.status == 101) break;
				if (++interims > maxInterims) return fetching.fail(Failure.network);
				assert(head.size > 0, "parsed response head is non-empty");
				assert(head.size <= exchange.in_.size, "parsed head size does not exceed buffered bytes");
				cast(void) exchange.in_.removeRange(0, head.size);
			}
			if (exchange.redirect != Redirect.manual && (head.status == 301 || head.status == 302 || head.status == 303 || head.status == 307 || head.status == 308)) {
				foreach (field; bc.http.message.fieldsOf(head))
					if (field.name.equalIgnoringCase("location")) return fetching.redirect(head.status, field.value);
			}
			foreach (field; bc.http.message.fieldsOf(head))
				if (!fetching.headers.append(field.name, field.value)) return fetching.fail(Failure.outOfMemory);
			fetching.status = head.status;
			fetching.state = State.head;
			exchange.body = bc.http.message.bodyOf(head);
			cast(void) exchange.in_.removeRange(0, head.size);
		}
		auto decoded = bc.http.message.decode(exchange.body, exchange.in_.slice);
		if (decoded.malformed) return fetching.fail(Failure.network);
		assert(decoded.produced <= decoded.used, "decoded body bytes do not exceed consumed wire bytes");
		assert(decoded.used <= exchange.in_.size, "consumed wire bytes do not exceed buffered bytes");
		if (!exchange.ready.concatenate(exchange.in_[0 .. decoded.produced])) return fetching.fail(Failure.outOfMemory);
		cast(void) exchange.in_.removeRange(0, decoded.used);
		if (bc.http.message.ended(exchange.body) || (exchange.eof && exchange.body.framing == bc.http.message.Framing.close)) {
			fetching.state = State.done;
			(*exchange).disconnect();
		} else if (exchange.eof) fetching.fail(Failure.network);
	}
}


// --- helpers -----------------------------------------------------------------

private __gshared void function(void* context) @nogc nothrow wakeHook;
private __gshared void* wakeContext;

// Which clock a deadline is measured in: the host's on WASI, where the fetch runs there, and bc-threads' monotonic one elsewhere.
private ulong milliseconds() {
	version (WASI) return backend.nowMilliseconds();
	else return bc.thread.monotonicNanoseconds() / 1_000_000;
}

private bool going(ref const Fetch fetching) {
	return fetching.state == State.pending || fetching.state == State.head;
}

// Fails `fetching` with `Failure.timeout` if its deadline has passed.
private void expire(ref Fetch fetching, ulong now) {
	if (fetching.going && fetching.deadline && now >= fetching.deadline) fetching.fail(Failure.timeout);

	assert(!fetching.going || !fetching.deadline || now < fetching.deadline, "fetch still going past its deadline");
}

version (WASI) {
} else {
	private void release(ref backend.Exchange exchange) {
		assert(exchange.taken <= exchange.ready.size, "reader cursor past what is ready");

		exchange.disconnect();
		assert(exchange.descriptor == backend.Exchange.init.descriptor, "exchange still connected after disconnecting");
		fp.dynarray.free(exchange.method);
		bc.http.headers.free(exchange.headers);
		fp.dynarray.free(exchange.payload);
		fp.string.free(exchange.out_);
		fp.dynarray.free(exchange.wire);
		fp.dynarray.free(exchange.in_);
		fp.dynarray.free(exchange.ready);
		exchange = backend.Exchange.init;
	}

	// Writes request `exchange` for `url` into `exchange.out_`, replacing what was there; false if an allocation was refused.
	private bool compose(ref backend.Exchange exchange, ref const bc.http.message.Url url) {
		static immutable managed = ["host", "content-length", "connection", "transfer-encoding", "keep-alive", "upgrade", "te", "trailer", "expect"];
		fp.string.free(exchange.out_);
		exchange.sent = 0;
		auto method = exchange.method.slice;
		if (!bc.http.message.writeRequestLine(exchange.out_, method, url.target) || !bc.http.message.writeField(exchange.out_, "Host", url.authority)) return false;
		fields: foreach (i; 0 .. bc.http.headers.size(exchange.headers)) {
			auto field = exchange.headers.at(i);
			foreach (name; managed) {
				if (field.name.equalIgnoringCase(name)) continue fields;
			}
			if (!bc.http.message.writeField(exchange.out_, field.name, field.value)) return false;
		}
		immutable bodySize = exchange.payload.size;
		if (bodySize || method == "POST" || method == "PUT" || method == "PATCH") {
			char[fp.string.numbers.maxDecimalSize] digits;
			if (!bc.http.message.writeField(exchange.out_, "Content-Length", fp.string.numbers.formatUnsigned(bodySize, digits))) return false;
		}
		immutable composed = bc.http.message.writeField(exchange.out_, "Connection", "close")
			&& bc.http.message.endHead(exchange.out_)
			&& fp.string.concatenate(exchange.out_, exchange.payload.slice);

		assert(!composed || fp.string.size(exchange.out_) >= bodySize + "Host: \r\n\r\n".length, "request shorter than its body and head");
		assert(exchange.sent == 0, "request composed partway through sending");
		return composed;
	}

	// Starts fetching `fetching.url` afresh: writes the request, sets up TLS for https, and resolves the host, on a thread unless it is an address.
	private void connect(ref Fetch fetching) @trusted {
		auto exchange = &fetching.exchange;
		const parsed = bc.http.message.parseUrl(fetching.url);
		if (parsed.isNull) return fetching.fail(Failure.invalidUrl);
		auto url = parsed.get;
		immutable https = url.scheme.equalIgnoringCase("https");
		if (!https && !url.scheme.equalIgnoringCase("http")) return fetching.fail(Failure.unsupported);
		if (url.host.length >= backend.Lookup.host.length) return fetching.fail(Failure.invalidUrl);
		if (!(*exchange).compose(url)) return fetching.fail(Failure.outOfMemory);

		// Whichever thread drops the last reference frees the block, so the allocator that made it travels with it.
		auto allocate = fp.pointer.allocator;
		assert(exchange.lookup is null, "DNS lookup handle was released before closing");
		assert(exchange.descriptor == backend.Exchange.init.descriptor, "connecting an exchange that is still connected");
		auto lookup = cast(backend.Lookup*) allocate(null, backend.Lookup.sizeof);
		if (lookup is null) return fetching.fail(Failure.outOfMemory);
		*lookup = backend.Lookup.init;
		lookup.memory = allocate;
		lookup.references = 1;
		exchange.lookup = lookup;
		fp.lifecycle.copy(lookup.host[0 .. url.host.length], url.host);
		char[fp.string.numbers.maxDecimalSize] buffer;
		const digits = fp.string.numbers.formatUnsigned(url.port, buffer);
		assert(digits.length < lookup.port.length, "port with more digits than a ushort has");
		fp.lifecycle.copy(lookup.port[0 .. digits.length], digits);

		immutable isAddress = (*lookup).lookUp(LookupMode.numeric) == 0;
		immutable hostKind = isAddress ? HostKind.address : HostKind.name;
		if (https && !fetching.secure(lookup.host.ptr, hostKind)) return;
		if (isAddress) return fetching.dial(lookup.found);
		if ((*lookup).signalable()) {
			core.atomic.atomicStore(lookup.references, 2);
			std.typecons.Nullable!(bc.thread.Thread) thread;
			bool failed = false;
			debug failed = fp.testing.acquisitionRefused();
			if (!failed) thread = bc.thread.create(&backend.resolveOnThread, lookup);
			if (!thread.isNull) {
				bc.thread.detach(thread.get);
				exchange.phase = Phase.resolving;
				return;
			}
			core.atomic.atomicStore(lookup.references, 1);
		}
		// Without a thread, resolving blocks here, as it would have before.
		if ((*lookup).lookUp(LookupMode.resolve) != 0) return fetching.fail(Failure.network);
		fetching.dial(lookup.found);
	}

	// The URL `location` names, read against `base`, as a new dynarray; null if an allocation was refused.
	private std.typecons.Nullable!(fp.dynarray.DynamicArray!char) resolve(const(char)[] base, const(char)[] location) {
		assert(!bc.http.message.parseUrl(base).isNull, "resolving against a URL that does not parse");

		auto baseUrl = bc.http.message.parseUrl(base).get;
		size_t i = 0;
		while (i < location.length && ((location[i] >= 'a' && location[i] <= 'z') || (location[i] >= 'A' && location[i] <= 'Z') || (i > 0 && ((location[i] >= '0' && location[i] <= '9') || location[i] == '+' || location[i] == '-' || location[i] == '.')))) ++i;
		const(char)[][4] pieces;
		if (i > 0 && i < location.length && location[i] == ':') pieces[0] = location;
		else if (location.length >= 2 && location[0 .. 2] == "//") {
			pieces[0] = baseUrl.scheme;
			pieces[1] = ":";
			pieces[2] = location;
		} else {
			pieces[0] = base[0 .. baseUrl.scheme.length + 3 + baseUrl.authority.length];
			auto path = baseUrl.target;
			immutable query = fp.string.find(path, '?');
			if (query != fp.pointer.notFound) path = path[0 .. query];
			if (location.length && location[0] == '/') pieces[1] = location;
			else if (location.length == 0 || location[0] == '?' || location[0] == '#') {
				pieces[1] = path.length ? path : "/";
				immutable hasQuery = location.length && location[0] == '?';
				pieces[2] = hasQuery ? location : baseUrl.target[path.length .. $];
			} else {
				size_t slash = path.length;
				while (slash > 0 && path[slash - 1] != '/') --slash;
				pieces[1] = slash ? path[0 .. slash] : "/";
				pieces[2] = location;
			}
		}
		fp.dynarray.DynamicArray!char joined;
		foreach (piece; pieces) {
			if (joined.concatenate(piece)) continue;
			fp.dynarray.free(joined);
			return typeof(return).init;
		}

		assert(joined.size >= location.length, "resolved URL shorter than its location");
		return typeof(return)(joined);
	}

	// Follows the redirect to `location` that response `status` gave, or fails `fetching` as its request asks.
	private void redirect(ref Fetch fetching, ushort status, const(char)[] location) {
		auto exchange = &fetching.exchange;
		if (exchange.redirect == Redirect.error) return fetching.fail(Failure.redirectRefused);
		if (exchange.redirects == maxRedirects) return fetching.fail(Failure.tooManyRedirects);
		assert(exchange.redirects < maxRedirects, "redirected past maxRedirects");
		++exchange.redirects;
		auto next = resolve(fetching.url, location);
		if (next.isNull) return fetching.fail(Failure.outOfMemory);
		auto from = bc.http.message.parseUrl(fetching.url).get;
		auto to = bc.http.message.parseUrl(next.get.slice);
		if (to.isNull) {
			fp.dynarray.free(next.get);
			return fetching.fail(Failure.invalidUrl);
		}
		if (!from.scheme.equalIgnoringCase(to.get.scheme) || !from.host.equalIgnoringCase(to.get.host) || from.port != to.get.port) exchange.headers.remove("authorization");
		auto method = exchange.method.slice;
		if ((status == 303 && method != "HEAD") || ((status == 301 || status == 302) && method == "POST")) {
			exchange.method.clear();
			// `begin` reserved room for it, so this allocates nothing.
			cast(void) exchange.method.concatenate("GET");
			exchange.payload.clear();
			foreach (name; ["content-type", "content-encoding", "content-language", "content-location"]) exchange.headers.remove(name);
		}
		(*exchange).disconnect();
		fp.dynarray.free(fetching.urlText);
		fetching.urlText = next.get;
		fetching.url = fetching.urlText.slice;
		exchange.in_.clear();
		exchange.eof = false;
		fetching.connect();
	}

	private bool begin(ref Fetch fetching, ref const Request request, const(char)[] method) {
		auto exchange = &fetching.exchange;
		assert(fetching.state == State.pending, "new fetch starts in pending state");
		assert(fetching.urlText.isNull, "initial fetch has no resolved redirect URL yet");
		assert(bc.http.message.validName(method), "beginning with a method that is not a token");

		exchange.redirect = request.redirect;
		if (!fetching.urlText.concatenate(request.url) || exchange.method.reserve("GET".length) is null || !exchange.method.concatenate(method) || !bc.http.headers.appendAll(exchange.headers, request.headers) || !exchange.payload.concatenate(request.body)) return false;
		fetching.url = fetching.urlText.slice;
		fetching.connect();
		return true;
	}

	private size_t take(ref Fetch fetching, char[] into) @trusted {
		auto exchange = &fetching.exchange;
		assert(into.ptr !is null || into.length == 0, "taking body bytes into nowhere");

		immutable available = fetching.buffered;
		immutable copied = available < into.length ? available : into.length;
		if (copied) fp.lifecycle.copy(into[0 .. copied], exchange.ready[exchange.taken .. exchange.taken + copied]);
		exchange.taken += copied;
		assert(exchange.taken <= exchange.ready.size, "took past what is ready");
		if (exchange.taken == exchange.ready.size) {
			exchange.ready.clear();
			exchange.taken = 0;
		}
		return copied;
	}

	version (unittest) {
		/// How the test server closes a client connection.
		package(bc.http) enum CloseMode : ubyte { graceful, reset }

		// More acquisitions than any one fetch makes, so a loop raising the budget always ends.
		private enum size_t budgetLimit = 256;

		/// Self-signed certificates and their keys, valid until 2126; the tests trust `trustedPem` and `otherPem` but never `untrustedPem`.
		package(bc.http) static immutable trustedPem = `-----BEGIN CERTIFICATE-----
MIIBsDCCAVegAwIBAgIUXqarJNeDvR2AWY0ogQOJUhWMHG0wCgYIKoZIzj0EAwIw
HzEdMBsGA1UEAwwUYmMtaHR0cCB0ZXN0IHRydXN0ZWQwIBcNMjYxMDMwMjI0NDA5
WhgPMjEyNjEwMDYyMjQ0MDlaMB8xHTAbBgNVBAMMFGJjLWh0dHAgdGVzdCB0cnVz
dGVkMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAENUOXjhwjz/+7mX3E0vMNARET
3uFy+pYCFiT91r+MoXBLhUNN/SPwV0QDBquenqSfLxrphMZ/TAhysdBVqVisqKNv
MG0wHQYDVR0OBBYEFA3bcd2K6jsBln7FuWXBcdPxDHjnMB8GA1UdIwQYMBaAFA3b
cd2K6jsBln7FuWXBcdPxDHjnMBoGA1UdEQQTMBGHBH8AAAGCCWxvY2FsaG9zdDAP
BgNVHRMBAf8EBTADAQH/MAoGCCqGSM49BAMCA0cAMEQCICHx7R5OY9FML3RshofP
M0xgEtS6jlI4j+m5wEwIk9rvAiBhnuVoXdcUry9wjx/jxnY7ukZ5lykaOQx75xS8
Q7qdyg==
-----END CERTIFICATE-----
-----BEGIN PRIVATE KEY-----
MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgKTR6AW73lmrfWRUw
3fPv9TcWyS6yDMiFQTpk5pTFNqahRANCAAQ1Q5eOHCPP/7uZfcTS8w0BERPe4XL6
lgIWJP3Wv4yhcEuFQ039I/BXRAMGq56epJ8vGumExn9MCHKx0FWpWKyo
-----END PRIVATE KEY-----
`;
		package(bc.http) static immutable untrustedPem = `-----BEGIN CERTIFICATE-----
MIIBtTCCAVugAwIBAgIUAK6iK3X4oyO1R3D5Hh0zdi5TqNcwCgYIKoZIzj0EAwIw
ITEfMB0GA1UEAwwWYmMtaHR0cCB0ZXN0IHVudHJ1c3RlZDAgFw0yNjEwMzAyMjQ0
MDlaGA8yMTI2MTAwNjIyNDQwOVowITEfMB0GA1UEAwwWYmMtaHR0cCB0ZXN0IHVu
dHJ1c3RlZDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABBeM/kpCog8xgCEmWc/K
BE7T1ZdWIt7Gd9gQzmvq1BG2SR/yoMtQTCfwV0SecBqvgSDfhpUBzFBuJqJPCNBN
soOjbzBtMB0GA1UdDgQWBBSDQ+Hn8C6XtXU17LY57/FU5m/lbDAfBgNVHSMEGDAW
gBSDQ+Hn8C6XtXU17LY57/FU5m/lbDAaBgNVHREEEzARhwR/AAABgglsb2NhbGhv
c3QwDwYDVR0TAQH/BAUwAwEB/zAKBggqhkjOPQQDAgNIADBFAiA1gsNf7MGRDBH9
qT9fjUhjqPFJjafvw3Tix3j30myO/QIhAJfXqle21XybN+ru2VPnn76COBvh7hYj
K7SnAL4jbrho
-----END CERTIFICATE-----
-----BEGIN PRIVATE KEY-----
MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgbUN8CRMZjwsf3c02
qKrGyOzfgimMquiYsGk2ULpuKFGhRANCAAQXjP5KQqIPMYAhJlnPygRO09WXViLe
xnfYEM5r6tQRtkkf8qDLUEwn8FdEnnAar4Eg34aVAcxQbiaiTwjQTbKD
-----END PRIVATE KEY-----
`;
		package(bc.http) static immutable otherPem = `-----BEGIN CERTIFICATE-----
MIIBqDCCAU6gAwIBAgIUM04Q1Ai/wfY4MHRC8UDtg/ayXpQwCgYIKoZIzj0EAwIw
HTEbMBkGA1UEAwwSYmMtaHR0cCB0ZXN0IG90aGVyMCAXDTI2MTAzMDIyNDQwOVoY
DzIxMjYxMDA2MjI0NDA5WjAdMRswGQYDVQQDDBJiYy1odHRwIHRlc3Qgb3RoZXIw
WTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAAQ6T+Pk1SWfBndZX7rjSq1bdUi8BUdd
UP+9cS5i1BreZ2RpGl/v9TimKp7olca0PrqZMNVoPAO2koyM5/TRKC5Po2owaDAd
BgNVHQ4EFgQUVwv7vGJsm3K6P4ny83jpvnjnsIYwHwYDVR0jBBgwFoAUVwv7vGJs
m3K6P4ny83jpvnjnsIYwFQYDVR0RBA4wDIIKb3RoZXIudGVzdDAPBgNVHRMBAf8E
BTADAQH/MAoGCCqGSM49BAMCA0gAMEUCIBIdcKdHd9xuAJPDg6SolwYLiV6jeVoj
z7K03+cgTepdAiEAvex/f7BcFD8rcEddShNjmSUesFIuVY1fdPDy4RkO9aU=
-----END CERTIFICATE-----
-----BEGIN PRIVATE KEY-----
MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgrGZRMuFtqxgqeo6U
v9P3aXc10vF/TGGje9Rm7rKiYFmhRANCAAQ6T+Pk1SWfBndZX7rjSq1bdUi8BUdd
UP+9cS5i1BreZ2RpGl/v9TimKp7olca0PrqZMNVoPAO2koyM5/TRKC5P
-----END PRIVATE KEY-----
`; // for other.test only

		version (Posix) import bc.http.posix : acceptClient, close, cutOff, helloSent, limitToTls12, requestRenegotiation, step;
		else version (Windows) import bc.http.windows : acceptClient, close, cutOff, helloSent, step;

		/// `http://` or `https://`, then `host`, the port, and `path`, in `server.url`.
		package(bc.http) const(char)[] address(ref backend.Server server, const(char)[] path, const(char)[] host = "127.0.0.1") @trusted {
			size_t length = 0;
			foreach (character; server.tls !is null ? "https://" : "http://") server.url[length++] = character;
			foreach (character; host) server.url[length++] = character;
			server.url[length++] = ':';
			char[fp.string.numbers.maxDecimalSize] digits;
			foreach (character; fp.string.numbers.formatUnsigned(server.port, digits)) server.url[length++] = character;
			foreach (character; path) server.url[length++] = character;
			return server.url[0 .. length];
		}

		/// Steps the server and polls `fetching` in turn until `fetching` reaches `until` or stops.
		package(bc.http) State drive(ref backend.Server server, ref Fetch fetching, const(char[])[] responses, State until = State.done) {
			Fetch*[1] fetches = [&fetching];
			foreach (_; 0 .. 10_000) {
				server.step(responses);
				immutable state = fetching.poll();
				if (state >= until) return state;
				cast(void) wait(fetches[], 1);
			}

			assert(0, "the fetch never reached the state the test drives it to");
		}
	}
}


// --- tests -------------------------------------------------------------------

@system unittest {
	static immutable Request[5] bad = [Request("http://h/", "CONNECT"), Request("http://h/", "track"), Request("http://h/", ""), Request("http://h/", "A B"), Request("http://h/", "get", Headers.init, "x")];
	foreach (ref invalid; bad) {
		auto fetching = start(invalid);
		scope(exit) free(fetching.get);
		assert(fetching.get.state == State.failed, "fetch transitioned to failed state");
		assert(fetching.get.failure == Failure.invalidRequest, "fetch failed with invalidRequest");
		assert(fetching.get.readBody(null).isNull, "failed fetch yields no body chunk");
		assert(fetching.get.readAll.isNull, "failed fetch yields no complete body");
	}
	// A browser reads an empty URL as relative to the page, so only elsewhere is it invalid.
	version (WASI) static immutable urls = ["http://", "http://u@h/", "ftp://h/"];
	else static immutable urls = ["", "http://", "http://u@h/", "ftp://h/"];
	foreach (url; urls) {
		Request request = {url: url};
		auto fetching = start(request);
		scope(exit) free(fetching.get);
		assert(fetching.get.poll == State.failed, "polling failed fetch stays in failed state");
		assert(fetching.get.failure == (url == "ftp://h/" ? Failure.unsupported : Failure.invalidUrl), "ftp is unsupported and other bad URLs invalid");
	}

	static import fp.testing;
	Request request = {url: "http://127.0.0.1:1/", method: "post"};
	auto previous = fp.testing.limitAllocations(0);
	assert(start(request).isNull, "start returns empty when allocation is refused");
	fp.testing.restoreAllocator(previous);
	// `readAll` on a fetch already failed keeps its failure, allocating nothing.
	Request invalid = {url: "http://"};
	auto fetching = start(invalid);
	scope(exit) free(fetching.get);
	assert(fetching.get.poll == State.failed, "polling failed fetch stays in failed state");
	previous = fp.testing.limitAllocations(0);
	assert(fetching.get.readAll.isNull, "failed fetch yields no complete body");
	fp.testing.restoreAllocator(previous);
	assert(fetching.get.failure == Failure.invalidUrl, "fetch failed with invalidUrl");
}

@system unittest {
	static void woken(void* context) { ++*cast(int*) context; }
	int count = 0;
	setWake(&woken, &count);
	assert(wakeHook is &woken, "wake hook callback was registered");
	assert(wakeContext is &count, "wake hook context pointer was registered");
	wakeHook(wakeContext);
	assert(count == 1, "wake hook was invoked once");
	setWake(null, null);
	assert(wakeHook is null, "wake hook was cleared");
}

version (WASI) {
	version (unittest) {
		static import core.stdc.stdlib;

		// The test server's URL that tools/wasi.py passes, followed by `path`, in `buffer`.
		private const(char)[] address(ref char[128] buffer, const(char)[] path) @trusted {
			auto base = core.stdc.stdlib.getenv("BC_HTTP_TEST_URL");
			assert(base !is null, "BC_HTTP_TEST_URL is not set");
			size_t length = 0;
			for (; base[length]; ++length) buffer[length] = base[length];
			foreach (character; path) buffer[length++] = character;
			return buffer[0 .. length];
		}
	}

	@system unittest {
		char[128] url;
		Request request = {url: address(url, "/hello")};
		auto fetching = fetch(request);
		scope(exit) free(fetching.get);
		assert(fetching.get.state >= State.head, "fetch received response head");
		assert(fetching.get.status == 200, "response status is 200 OK");
		assert(fetching.get.headers.get("Content-Type").get.value == "text/plain", "content type reads back case-insensitively");
		assert(fetching.get.readAll.get.content == "hello", "the body is the server's text");
		assert(fp.string.endsWith(fetching.get.url, "/hello"), "final URL ends with the requested path");

		Request echo = {url: address(url, "/echo"), method: "post", body: "data"};
		assert(echo.headers.append("Accept", "text/x-test"), "appended an Accept field");
		scope(exit) free(echo.headers);
		auto echoed = fetch(echo);
		scope(exit) free(echoed.get);
		assert(echoed.get.readAll.get.content == "POST data", "the server echoes the posted body");
		assert(echoed.get.headers.get("x-accept").get.value == "text/x-test", "the echo server saw the Accept field");

		Request chunks = {url: address(url, "/chunks")};
		auto chunked = start(chunks);
		scope(exit) free(chunked.get);
		char[64] body;
		size_t length = 0;
		char[2] small;
		Fetch*[1] fetches = [&chunked.get()];
		for (;;) {
			const got = chunked.get.readBody(small[]);
			if (got.isNull) break;
			foreach (i; 0 .. got.get) body[length + i] = small[i];
			length += got.get;
			if (got.get == 0) cast(void) wait(fetches[], -1);
		}
		assert(chunked.get.state == State.done, "fetch completed successfully");
		assert(body[0 .. length] == "abcdefg", "chunked body arrives whole in small reads");
	}

	@system unittest {
		char[128] url;
		Request request = {url: address(url, "/big")};
		auto fetching = fetch(request);
		scope(exit) free(fetching.get);
		auto text = fetching.get.readAll.get.content;
		assert(text.length == 3 << 20, "the whole 3 MiB body arrives");
		foreach (i, character; text) assert(character == cast(char) ('a' + i % 26), "each body byte is the server's pattern");

		Request follow = {url: address(url, "/redirect")};
		auto followed = fetch(follow);
		scope(exit) free(followed.get);
		assert(followed.get.status == 200, "response status is 200 OK");
		assert(fp.string.endsWith(followed.get.url, "/hello"), "redirect landed on /hello");
		assert(followed.get.readAll.get.content == "hello", "the redirect target's body arrives");

		Request refuse = {url: address(url, "/redirect"), redirect: Redirect.error};
		auto refusedFetch = fetch(refuse);
		scope(exit) free(refusedFetch.get);
		assert(refusedFetch.get.state == State.failed, "Redirect.error fails a redirect");
		assert(refusedFetch.get.failure == Failure.redirectRefused, "redirect was refused by policy");

		Request manual = {url: address(url, "/redirect"), redirect: Redirect.manual};
		auto manualFetch = fetch(manual);
		scope(exit) free(manualFetch.get);
		// Node hands over the redirect itself; a browser hides it, as `Redirect.manual` says.
		if (manualFetch.get.status == 302) {
			assert(manualFetch.get.headers.get("location").get.value == "/hello", "the unfollowed redirect names its location");
		} else {
			assert(manualFetch.get.status == 0, "a hidden redirect has status 0");
			assert(bc.http.headers.size(manualFetch.get.headers) == 0, "a hidden redirect has no fields");
		}
	}

	@system unittest {
		char[128] url;
		Request request = {url: address(url, "/never"), timeoutMilliseconds: 50};
		auto fetching = fetch(request);
		scope(exit) free(fetching.get);
		assert(fetching.get.state == State.failed, "fetch transitioned to failed state");
		assert(fetching.get.failure == Failure.timeout, "fetch failed with timeout");

		Request abortable = {url: address(url, "/never")};
		auto aborted = start(abortable);
		scope(exit) free(aborted.get);
		aborted.get.abort();
		assert(aborted.get.poll == State.failed, "aborted fetch polls as failed");
		assert(aborted.get.failure == Failure.aborted, "fetch failed with aborted status");

		Request refused = {url: "http://127.0.0.1:1/"};
		auto unreachable = fetch(refused);
		scope(exit) free(unreachable.get);
		assert(unreachable.get.state == State.failed, "a closed port fails the fetch");
		assert(unreachable.get.failure == Failure.network, "fetch failed with network error");
	}
} else {
	@system unittest {
		auto server = backend.listen();
		scope(exit) server.close();
		static immutable responses = ["HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\nhello"];
		Request request = {url: server.address("/path?q=1")};
		assert(request.headers.append("Accept", "text/plain"), "appended an Accept field");
		assert(request.headers.append("Host", "ignored"), "appended a Host field");
		assert(request.headers.append("connection", "keep-alive"), "appended a Connection field");
		scope(exit) free(request.headers);
		auto fetching = start(request);
		scope(exit) free(fetching.get);
		assert(server.drive(fetching.get, responses) == State.done, "fetch completed against test server");
		auto sent = server.request.slice;
		assert(sent[0 .. 25] == "GET /path?q=1 HTTP/1.1\r\nH", "request line and Host come first");
		assert(fp.string.contains(sent, "\r\nAccept: text/plain\r\n", 0), "caller's Accept field is sent");
		assert(fp.string.contains(sent, "\r\nConnection: close\r\n\r\n", 0), "the head ends with Connection: close");
		assert(!fp.string.contains(sent, "ignored", 0), "caller's Host field is replaced");
		assert(!fp.string.contains(sent, "keep-alive", 0), "caller's Connection field is replaced");
		assert(!fp.string.contains(sent, "Content-Length", 0), "a GET without a body sends no Content-Length");
		assert(fetching.get.status == 200, "response status is 200 OK");
		assert(fetching.get.headers.get("content-type").get.value == "text/plain", "content type reads back case-insensitively");
		assert(fetching.get.url == request.url, "final URL matches requested URL");
		assert(fetching.get.readAll.get.content == "hello", "the body is the server's text");
		assert(fetching.get.readAll.get.content == "hello", "a second readAll returns the same body");

		static import fp.testing;
		server.served = 0;
		auto refusing = start(request);
		scope(exit) free(refusing.get);
		assert(server.drive(refusing.get, responses, State.head) >= State.head, "fetch reached at least head state");
		auto previous = fp.testing.limitAllocations(0);
		assert(refusing.get.readAll.isNull, "readAll returns empty on allocation refusal");
		fp.testing.restoreAllocator(previous);
		assert(refusing.get.failure == Failure.outOfMemory, "fetch failed with outOfMemory");
	}

	@system unittest {
		auto server = backend.listen();
		scope(exit) server.close();
		static immutable responses = ["HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 201 Created\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n4\r\ndefg\r\n0\r\n\r\n"];
		Request request = {url: server.address(""), method: "post", body: "{\"a\":1}"};
		auto fetching = start(request);
		scope(exit) free(fetching.get);
		assert(server.drive(fetching.get, responses, State.head) >= State.head, "fetch received response head");
		assert(fetching.get.status == 201, "response status is 201 Created");
		assert(fp.string.startsWith(server.request.slice, "POST / HTTP/1.1\r\n", 0), "POST request line is sent");
		assert(fp.string.endsWith(server.request.slice, "\r\nContent-Length: 7\r\nConnection: close\r\n\r\n{\"a\":1}"), "body follows its Content-Length");
		char[64] body;
		size_t length = 0;
		char[2] small;
		Fetch*[1] fetches = [&fetching.get()];
		for (;;) {
			const got = fetching.get.readBody(small[]);
			if (got.isNull) break;
			foreach (i; 0 .. got.get) body[length + i] = small[i];
			length += got.get;
			if (got.get == 0) cast(void) wait(fetches[], 10);
		}
		assert(fetching.get.state == State.done, "fetch completed successfully");
		assert(body[0 .. length] == "abcdefg", "chunked body arrives whole in small reads");
	}

	@system unittest {
		auto server = backend.listen();
		scope(exit) server.close();
		static immutable responses = [
			"HTTP/1.1 200 OK\r\n\r\nto the end",
			"HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n",
			"HTTP/1.1 204 No Content\r\n\r\n",
			"HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nshort",
			"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n",
			"garbage\r\n\r\n",
			"",
		];
		static immutable methods = ["GET", "HEAD", "GET", "GET", "GET", "GET", "GET"];
		static immutable bodies = ["to the end", "", ""];
		foreach (i, method; methods) {
			Request request = {url: server.address("/"), method: method};
			auto fetching = start(request);
			scope(exit) free(fetching.get);
			immutable state = server.drive(fetching.get, responses);
			if (i < bodies.length) {
				assert(state == State.done, "fetch completed successfully");
				assert(fetching.get.readAll.get.content == bodies[i], "response body matches server payload");
			} else {
				assert(state == State.failed, "a malformed response fails the fetch");
				assert(fetching.get.failure == Failure.network, "fetch failed with network error");
				assert(fetching.get.readAll.isNull, "failed fetch yields no complete body");
			}
		}
	}

	@system unittest {
		auto server = backend.listen();
		scope(exit) server.close();
		Request request = {url: server.address("/a/b?x"), method: "POST", body: "data"};
		assert(request.headers.append("Content-Type", "text/plain"), "appended a Content-Type field");
		assert(request.headers.append("Authorization", "secret"), "appended an Authorization field");
		scope(exit) free(request.headers);
		static immutable chain = ["HTTP/1.1 307 Temporary\r\nLocation: c\r\n\r\n", "HTTP/1.1 303 See Other\r\nLocation: /d?y\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"];
		auto fetching = start(request);
		scope(exit) free(fetching.get);
		assert(server.drive(fetching.get, chain) == State.done, "redirect chain completed successfully");
		assert(fetching.get.readAll.get.content == "ok", "the last hop's body arrives");
		assert(fp.string.endsWith(fetching.get.url, "/d?y"), "the redirect was followed to /d?y");
		auto last = server.request.slice;
		assert(fp.string.startsWith(last, "GET /d?y HTTP/1.1\r\n", 0), "a 303 turns the POST into a GET");
		assert(!fp.string.contains(last, "Content-Type", 0), "a GET carries no Content-Type");
		assert(fp.string.contains(last, "Authorization: secret", 0), "Authorization survives a same-origin redirect");

		static immutable once = ["HTTP/1.1 302 Found\r\nLocation: /\r\nContent-Length: 0\r\n\r\n"];
		foreach (mode; [Redirect.error, Redirect.manual]) {
			server.served = 0;
			Request modeRequest = {url: server.address("/"), redirect: mode};
			auto redirected = start(modeRequest);
			scope(exit) free(redirected.get);
			immutable state = server.drive(redirected.get, once);
			if (mode == Redirect.error) {
				assert(state == State.failed, "Redirect.error fails a redirect");
				assert(redirected.get.failure == Failure.redirectRefused, "redirect was refused");
			} else {
				assert(state == State.done, "fetch completed successfully");
				assert(redirected.get.status == 302, "unfollowed redirect returned status 302");
				assert(redirected.get.headers.get("location").get.value == "/", "unfollowed redirect keeps its Location");
			}
		}

		server.served = 0;
		static immutable invalid = ["HTTP/1.1 302 Found\r\nLocation: http://\r\n\r\n"];
		Request invalidRequest = {url: server.address("/")};
		auto bad = start(invalidRequest);
		scope(exit) free(bad.get);
		assert(server.drive(bad.get, invalid) == State.failed, "invalid redirect location failed the fetch");
		assert(bad.get.failure == Failure.invalidUrl, "invalid redirect location reported invalidUrl");

		server.served = 0;
		const(char)[][maxRedirects + 1] loop = "HTTP/1.1 301 Moved\r\nLocation: /\r\n\r\n";
		Request looping = {url: server.address("/")};
		auto looped = start(looping);
		scope(exit) free(looped.get);
		assert(server.drive(looped.get, loop[]) == State.failed, "redirect loop failed the fetch");
		assert(looped.get.failure == Failure.tooManyRedirects, "redirect loop reported tooManyRedirects");
		assert(server.served == maxRedirects + 1, "server received initial request plus maxRedirects hops");
	}

	@system unittest {
		static immutable cases = [
			["http://h:1/a/b?q", "c", "http://h:1/a/c"], ["http://h/a/b", "/x", "http://h/x"], ["http://h/a", "//g/p", "http://g/p"],
			["http://h/a?q", "?r", "http://h/a?r"], ["http://h", "x", "http://h/x"], ["http://h/a?q", "", "http://h/a?q"],
			["http://h/a", "https://o/", "https://o/"], ["http://h", "?r", "http://h/?r"],
		];
		foreach (testCase; cases) {
			auto got = resolve(testCase[0], testCase[1]);
			assert(!got.isNull, "relative redirect URL resolved successfully");
			scope(exit) fp.dynarray.free(got.get);
			assert(got.get.slice == testCase[2], "the relative location resolves against the base URL");
		}

		static import fp.testing;
		auto previous = fp.testing.limitAllocations(0);
		assert(resolve("http://h/a", "b").isNull, "resolving fails when its allocation is refused");
		fp.testing.restoreAllocator(previous);
	}

	@system unittest {
		auto server = backend.listen();
		scope(exit) server.close();
		Request request = {url: server.address("/"), timeoutMilliseconds: 20};
		auto fetching = start(request);
		scope(exit) free(fetching.get);
		Fetch*[1] fetches = [&fetching.get()];
		while (fetching.get.poll == State.pending) cast(void) wait(fetches[], -1);
		assert(fetching.get.failure == Failure.timeout, "fetch failed with timeout");

		Request abortable = {url: server.address("/")};
		auto aborted = start(abortable);
		scope(exit) free(aborted.get);
		aborted.get.abort();
		assert(aborted.get.poll == State.failed, "aborted fetch polls as failed");
		assert(aborted.get.failure == Failure.aborted, "fetch failed with aborted status");

		Request refused = {url: "http://127.0.0.1:1/"};
		auto unreachable = fetch(refused);
		scope(exit) free(unreachable.get);
		assert(unreachable.get.state == State.failed, "a closed port fails the fetch");
		assert(unreachable.get.failure == Failure.network, "fetch failed with network error");

		// Waiting on no fetches waits out the time.
		assert(!wait(null, 1), "waiting on an empty fetch list returns false");

		// An address no socket can connect to at all is passed over at once.
		ubyte[16] nowhere;
		auto unusable = backend.unusableAddress(nowhere);
		Fetch dialed;
		scope(exit) free(dialed);
		dialed.dial(&unusable);
		assert(dialed.state == State.failed, "fetch failed after connection drop");
		assert(dialed.failure == Failure.network, "connection drop reported network failure");
	}

	@system unittest {
		auto server = backend.listen();
		scope(exit) server.close();
		enum size_t bodySize = 1 << 26;
		fp.dynarray.DynamicArray!char body;
		scope(exit) fp.dynarray.free(body);
		assert(fp.dynarray.growToSize(body, bodySize) !is null, "buffer allocation succeeded");
		fp.lifecycle.fill(body.slice, 'x');
		Request request = {url: server.address("/"), method: "PUT", body: body.slice};
		auto fetching = start(request);
		scope(exit) free(fetching.get);
		auto exchange = &fetching.get.exchange;
		Fetch*[1] fetches = [&fetching.get()];
		while (exchange.sent == 0) {
			assert(fetching.get.poll == State.pending, "fetch remains pending during send");
			cast(void) wait(fetches[], 10);
		}
		assert(exchange.phase == Phase.sending, "exchange is in sending phase");
		assert(exchange.sent < fp.string.size(exchange.out_), "request bytes remain to be sent");
		version (Posix) {
			static import core.sys.posix.poll;
			assert(exchange.events == core.sys.posix.poll.POLLOUT, "sending exchange waits for writability");
		}
		server.acceptClient();
		server.cutOff(CloseMode.reset);
		while (fetching.get.poll == State.pending) cast(void) wait(fetches[], 10);
		assert(fetching.get.failure == Failure.network, "fetch failed with network error");
	}

	@system unittest {
		// A connection reset while the response is awaited fails the fetch too.
		auto server = backend.listen();
		scope(exit) server.close();
		Request request = {url: server.address("/")};
		auto fetching = start(request);
		scope(exit) free(fetching.get);
		Fetch*[1] fetches = [&fetching.get()];
		while (fetching.get.exchange.phase != Phase.receiving) {
			assert(fetching.get.poll == State.pending, "fetch stays pending until it awaits the response");
			cast(void) wait(fetches[], 10);
		}
		server.acceptClient();
		server.cutOff(CloseMode.reset);
		while (fetching.get.poll == State.pending) cast(void) wait(fetches[], 10);
		assert(fetching.get.failure == Failure.network, "a reset while receiving fails as a network error");
	}

	version (Posix) @system unittest {
		// Over TLS, a record that does not decrypt, arriving while the response is awaited, fails the fetch as a network error.
		static import core.sys.posix.sys.socket;
		auto server = backend.listenTls(trustedPem);
		scope(exit) server.close();
		static immutable responses = ["HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"];
		Request request = {url: server.address("/")};
		auto fetching = start(request);
		scope(exit) free(fetching.get);
		Fetch*[1] fetches = [&fetching.get()];
		foreach (_; 0 .. 10_000) {
			if (fetching.get.exchange.phase == Phase.receiving) break;
			server.step(responses);
			assert(fetching.get.poll == State.pending, "fetch stays pending through the handshake");
			cast(void) wait(fetches[], 1);
		}
		assert(fetching.get.exchange.phase == Phase.receiving, "the fetch awaits the response");
		static immutable ubyte[10] forged = [0x17, 0x03, 0x03, 0x00, 0x05, 'h', 'e', 'l', 'l', 'o'];
		immutable sent = core.sys.posix.sys.socket.send(server.client, forged.ptr, forged.length, 0);
		assert(sent == forged.length, "the forged record was sent whole");
		while (fetching.get.poll == State.pending) cast(void) wait(fetches[], 10);
		assert(fetching.get.failure == Failure.network, "a record that does not decrypt fails as a network error");
	}

	version (Posix) @system unittest {
		// TLS 1.2 answers a renegotiation request while reading; refused room for that answer, the fetch fails as out of memory.
		static import fp.testing;
		auto server = backend.listenTls(trustedPem);
		scope(exit) server.close();
		server.limitToTls12();
		static immutable responses = ["HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"];
		Request request = {url: server.address("/")};
		auto fetching = start(request);
		scope(exit) free(fetching.get);
		Fetch*[1] fetches = [&fetching.get()];
		foreach (_; 0 .. 10_000) {
			if (fetching.get.exchange.phase == Phase.receiving) break;
			server.step(responses);
			assert(fetching.get.poll == State.pending, "fetch stays pending through the handshake");
			cast(void) wait(fetches[], 1);
		}
		assert(fetching.get.exchange.phase == Phase.receiving, "the fetch awaits the response");
		server.requestRenegotiation();
		// Room to read in, but none kept for outgoing records: pulling the request off the socket takes the one acquisition allowed.
		assert(fetching.get.exchange.in_.reserve(1 << 17) !is null, "reserved room to read records into");
		fp.dynarray.free(fetching.get.exchange.wire);
		assert(wait(fetches[], 5000), "the renegotiation request arrived");
		const refusing = fp.testing.limitAllocations(1);
		immutable state = fetching.get.poll;
		fp.testing.restoreAllocator(refusing);
		assert(state == State.failed, "the fetch failed");
		assert(fetching.get.failure == Failure.outOfMemory, "a refused renegotiation answer fails as out of memory");
	}

	@system unittest {
		auto server = backend.listen();
		scope(exit) server.close();
		static immutable responses = ["HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"];
		Request gone = {url: server.address("/", "localhost")};
		auto resolving = start(gone);
		assert(resolving.get.exchange.phase == Phase.resolving, "exchange is in DNS resolving phase");
		free(resolving.get);

		Request request = {url: server.address("/", "localhost")};
		auto fetching = start(request);
		scope(exit) free(fetching.get);
		assert(server.drive(fetching.get, responses) == State.done, "fetch completed against test server");
		assert(fetching.get.readAll.get.content == "ok", "the TLS body is the server's text");

		Request nowhere = {url: "http://nowhere.invalid/"};
		auto unresolved = fetch(nowhere);
		scope(exit) free(unresolved.get);
		assert(unresolved.get.state == State.failed, "unresolvable host failed the fetch");
		assert(unresolved.get.failure == Failure.network, "unresolvable host reported network failure");
	}

	@system unittest {
		auto server = backend.listenTls(trustedPem);
		scope(exit) server.close();
		auto plain = backend.listen();
		scope(exit) plain.close();
		static immutable responses = ["HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nsecret", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhi\r\n0\r\n\r\n"];
		foreach (i, host; ["127.0.0.1", "localhost"]) {
			server.served = i;
			Request request = {url: server.address("/", host)};
			auto fetching = start(request);
			scope(exit) free(fetching.get);
			assert(server.drive(fetching.get, responses[0 .. i + 1]) == State.done, "TLS fetch completed successfully");
			assert(fetching.get.readAll.get.content == (i ? "hi" : "secret"), "each host gets its own TLS response");
		}

		char[96] location = 0;
		size_t length = 0;
		foreach (character; "HTTP/1.1 302 Found\r\nLocation: ") location[length++] = character;
		foreach (character; plain.address("/x")) location[length++] = character;
		foreach (character; "\r\n\r\n") location[length++] = character;
		server.served = 0;
		Request request = {url: server.address("/")};
		auto fetching = start(request);
		scope(exit) free(fetching.get);
		const(char[])[1] redirecting = [location[0 .. length]];
		static immutable landed = ["HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nhere"];
		Fetch*[1] fetches = [&fetching.get()];
		while (fetching.get.poll == State.pending) {
			server.step(redirecting[]);
			plain.step(landed);
			cast(void) wait(fetches[], 1);
		}
		assert(fetching.get.readAll.get.content == "here", "the cross-origin redirect's body arrives");
		assert(fetching.get.url == plain.address("/x"), "the cross-scheme redirect was followed");

		foreach (pem; [untrustedPem, otherPem]) {
			auto bad = backend.listenTls(pem);
			scope(exit) bad.close();
			Request untrusted = {url: bad.address("/")};
			auto rejected = start(untrusted);
			scope(exit) free(rejected.get);
			assert(bad.drive(rejected.get, responses[0 .. 1]) == State.failed, "untrusted TLS certificate failed the fetch");
			assert(rejected.get.failure == Failure.network, "untrusted TLS certificate reported network failure");
			foreach (_; 0 .. 10_000) {
				if (bad.served == 0) bad.step(responses[0 .. 1]);
			}
			assert(bad.served == 1, "TLS test server handled one connection");
		}
	}

	@system unittest {
		static import fp.testing;
		auto server = backend.listenTls(trustedPem);
		scope(exit) server.close();
		Request request = {url: server.address("/")};
		auto fetching = start(request);
		scope(exit) free(fetching.get);
		static immutable responses = ["HTTP/1.1 200 OK\r\n\r\n"];
		auto previous = fp.testing.limitAllocations(0);
		immutable state = server.drive(fetching.get, responses);
		fp.testing.restoreAllocator(previous);
		assert(state == State.failed, "no allocations fails the fetch");
		assert(fetching.get.failure == Failure.outOfMemory, "refused TLS allocation reported outOfMemory");
	}

	@system unittest {
		foreach (mode; [CloseMode.graceful, CloseMode.reset]) {
			auto server = backend.listenTls(trustedPem);
			scope(exit) server.close();
			Request request = {url: server.address("/")};
			auto fetching = start(request);
			scope(exit) free(fetching.get);
			auto exchange = &fetching.get.exchange;
			Fetch*[1] fetches = [&fetching.get()];
			while (!(*exchange).helloSent) {
				assert(fetching.get.poll == State.pending, "fetch remains pending during send");
				cast(void) wait(fetches[], 10);
			}
			server.acceptClient();
			server.cutOff(mode);
			while (fetching.get.poll == State.pending) cast(void) wait(fetches[], 10);
			assert(fetching.get.failure == Failure.network, "fetch failed with network error");
		}

		auto server = backend.listenTls(trustedPem);
		scope(exit) server.close();
		static immutable responses = ["HTTP/1.1 200 OK\r\n\r\nto the end", "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nshort"];
		// Ended by close_notify or not, a body read until the end is whole, and one shorter than its size is not.
		foreach (truncate; [true, false]) {
			server.truncate = truncate;
			server.served = 0;
			foreach (i; 0 .. responses.length) {
				Request request = {url: server.address("/")};
				auto fetching = start(request);
				scope(exit) free(fetching.get);
				immutable state = server.drive(fetching.get, responses);
				if (i == 0) {
					assert(state == State.done, "fetch completed successfully");
					assert(fetching.get.readAll.get.content == "to the end", "a close-delimited TLS body runs to the end");
				} else {
					assert(state == State.failed, "a body shorter than its Content-Length fails the fetch");
					assert(fetching.get.failure == Failure.network, "fetch failed with network error");
				}
			}
		}
	}

	@system unittest {
		static immutable responses = ["HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"];
		// Bigger than one TLS record, so sealing the request needs more room than the handshake did.
		static immutable char[20_000] payload = 'x';
		foreach (isSecure; [false, true]) {
			for (size_t budget = 0;; ++budget) {
				assert(budget < budgetLimit, "some budget lets the fetch through");
				auto server = isSecure ? backend.listenTls(trustedPem) : backend.listen();
				scope(exit) server.close();
				Request request = {url: server.address("/", "localhost"), method: "POST", body: payload[]};
				const previous = fp.testing.limitAllocations(budget);
				auto fetching = start(request);
				if (fetching.isNull) {
					fp.testing.restoreAllocator(previous);
					continue;
				}
				scope(exit) free(fetching.get);
				immutable state = server.drive(fetching.get, responses);
				// A budget left over means the fetch made fewer acquisitions than it allowed, so every one has been refused in turn.
				immutable spent = fp.testing.acquisitionRefused();
				fp.testing.restoreAllocator(previous);
				// OpenSSL does not say why a write failed, so that one fails as `Failure.network`.
				if (state == State.failed) {
					assert(spent, "a failed fetch spent its budget");
					immutable reported = fetching.get.failure == Failure.outOfMemory || (isSecure && fetching.get.failure == Failure.network);
					assert(reported, "refused allocation reported outOfMemory (or OpenSSL network error)");
				} else {
					assert(fetching.get.readAll.get.content == "ok", "a fetch with enough budget reads its body");
				}
				if (!spent) break;
			}
		}

		// The context https fetches share is made on first use, so only then can making it fail.
		for (size_t budget = 0;; ++budget) {
			assert(budget < budgetLimit, "some budget lets the TLS context be made");
			backend.forgetTls();
			Request request = {url: "https://127.0.0.1:1/"};
			const previous = fp.testing.limitAllocations(budget);
			auto fetching = start(request);
			fp.testing.restoreAllocator(previous);
			if (fetching.isNull) continue;
			scope(exit) free(fetching.get);
			if (fetching.get.failure == Failure.unsupported) break;
			assert(fetching.get.failure == Failure.outOfMemory, "refused TLS allocation reported outOfMemory");
		}
		backend.forgetTls();
	}
}
