/// Cross-platform HTTP client modeled on the browser Fetch API for both native targets and `wasm32-wasi`.
/// Build a plain `Request`, call `start` to begin a non-blocking `Fetch`, advance it with `poll`, and stream response bytes with `readBody` (or use `fetch` and `readAll` for blocking requests).
///
/// It promises only what a browser's fetch can do, so code behaves the same on every target: no setting `Host` or other connection fields, and no reading cookies.
/// Natively it speaks HTTP/1.1 over a socket per request, through `bc.http.message`, with OpenSSL for `https`, checking certificates against the system's trusted ones, and resolves host names on a thread so nothing blocks.
/// On `wasm32-wasi` it calls the host's fetch through the `bc_http` imports that `js/bc-fetch.mjs` provides, and the module must export `bc_http_wake`.
///
/// Examples:
/// ---
/// Request request = { url: "https://www.craigslist.org/" };
/// auto started = fetch(request);
/// assert(!started.isNull);
/// scope(exit) free(started.get);
/// ref f = started.get;
/// assert(f.state != State.failed);
/// assert(f.status == 200);
/// auto body = f.readAll;
/// assert(!body.isNull);
/// assert(body.get.content.length > 0);
/// ---
module bc.http;

static import std.typecons;

static import fp.dynarray;
import fp.dynarray : clear, concatenate, grow, removeLast, removeRange, reserve, size, slice;
static import fp.lifecycle;
static import fp.string;
static import fp.string.ascii;
import fp.string.ascii : equalIgnoringCase;
static import fp.string.numbers;

public import bc.http.headers;
static import bc.http.message;

version (WASI) {
	static import bc.http.wasi;
	import bc.http.wasi : advance, begin, buffered, Exchange, fail, release, take, waitFor;
} else version (Posix) {
	static import core.atomic;

	static import fp.pointer;

	static import bc.thread;
	static import bc.http.posix;
	import bc.http.posix : advance, dial, disconnect, Exchange, Lookup, lookUp, resolveOnThread, secure, signalable, waitFor;
} else static assert(0, "bc.http: no backend for this target");

@nogc nothrow:


// --- requests and fetches ----------------------------------------------------

/// What a `Request` does when the response redirects it elsewhere.
///
/// Examples:
/// ---
/// Request r = { url: "https://example.com/", redirect: Redirect.manual };
/// assert(r.redirect == Redirect.manual);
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
/// Request r = { url: "https://example.com/", method: "POST", body: "hi" };
/// assert(r.method == "POST");
/// assert(r.body == "hi");
/// ---
struct Request {
	const(char)[] url; /// An absolute `http` URL; a browser also takes `https` and URLs relative to the page.
	const(char)[] method = "GET"; /// A token; `get`, `post` and the other standard methods are made upper case, as fetch does.
	/// Fields to send.
	/// Natively, ones the connection manages, such as `Host`, `Content-Length` and `Connection`, are dropped; a browser drops more, such as `Cookie`.
	Headers headers;
	const(char)[] body; /// What to send after the head; a `GET` or `HEAD` request must have none.
	Redirect redirect = Redirect.follow; /// What to do when redirected.
	uint timeoutMs = 0; /// How long the whole exchange, body included, may take before failing with `Failure.timeout`; 0 for no limit.
}

/// Where a `Fetch` is.
///
/// Examples:
/// ---
/// Request r = { url: "not a url" };
/// auto f = start(r);
/// scope(exit) free(f.get);
/// assert(f.get.state == State.failed);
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
/// Request r = { url: "ftp://example.com/" };
/// auto f = start(r);
/// scope(exit) free(f.get);
/// assert(f.get.failure == Failure.unsupported);
/// ---
enum Failure : ubyte {
	none, /// It has not.
	invalidRequest, /// The method is not a token or is one fetch forbids, such as `CONNECT`, or a `GET` or `HEAD` request has a body.
	invalidUrl, /// The URL could not be parsed.
	unsupported, /// The URL's scheme is not one this target can fetch, such as `ftp`, or OpenSSL could not set up `https`.
	network, /// The host could not be found or reached, its certificate was not trusted for its name, the connection broke, or the response was not HTTP.
	timeout, /// `Request.timeoutMs` passed.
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
/// Request r = { url: "not a url" };
/// auto f = start(r);
/// scope(exit) free(f.get);
/// assert(f.get.validateInvariants);
/// ---
struct Fetch {
	State state; /// Where it is.
	Failure failure; /// Why it failed, once `state` is `State.failed`.
	ushort status; /// The response's status, from `State.head` on.
	Headers headers; /// The response's fields, from `State.head` on.
	const(char)[] url; /// The URL fetched, the last one if it was redirected.
	fp.dynarray.DynamicArray!char urlText;
	ulong deadline;
	fp.dynarray.DynamicArray!char whole;
	Exchange exchange;
}

/// The most fetches one `wait` call watches.
enum size_t maxWaited = 64;

/// A byte count returned by `readBody`, wrapped in a struct so `Nullable!ReadCount` is an aggregate.
///
/// Examples:
/// ---
/// ReadCount c = ReadCount(4);
/// assert(c == 4);
/// ---
struct ReadCount {
	size_t value; /// Bytes copied into the caller's buffer.
	alias value this;
}

/// A whole response body, as `readAll` returns it.
///
/// Examples:
/// ---
/// Body b = Body("ok");
/// assert(b.content == "ok");
/// ---
struct Body {
	const(char)[] content; /// The body's bytes, belonging to the `Fetch` they were read from.
}

/// Whether `f` keeps what its state promises: a failure exactly when failed, a status only from the head on, valid headers, and no native connection once stopped.
///
/// Examples:
/// ---
/// Fetch f;
/// assert(f.validateInvariants);
/// ---
bool validateInvariants(ref const Fetch f) {
	if ((f.state == State.failed) != (f.failure != Failure.none)) return false;
	if (f.state == State.pending ? f.status != 0 : f.status > 999) return false;
	if (!bc.http.headers.validateInvariants(f.headers)) return false;
	version (WASI) {
		return true;
	} else {
		auto e = &f.exchange;
		if (e.taken > e.ready.size) return false;
		return !(f.state == State.done || f.state == State.failed) || e.fd == Exchange.init.fd;
	}
}


// --- fetching ----------------------------------------------------------------

/// Releases everything `f` holds, stopping it first if it is still going, and leaves it empty.
///
/// Examples:
/// ---
/// Request r = { url: "not a url" };
/// auto f = start(r);
/// free(f.get);
/// assert(f.get.url.length == 0);
/// ---
alias free = bc.http.headers.free;
/// ditto
void free(ref Fetch f) {
	f.exchange.release();
	bc.http.headers.free(f.headers);
	fp.dynarray.free(f.urlText);
	fp.dynarray.free(f.whole);
	f = Fetch.init;

	assert(f.state == State.pending);
	assert(f.urlText.isNull);
	assert(f.validateInvariants);
}

/// Begins fetching `r` without waiting for anything: natively it starts resolving the host on a thread of its own, or connecting at once to an IP address.
/// A request it can tell is wrong at once, such as one with an invalid method or URL, comes back already in `State.failed`, with `failure` saying why.
///
/// Returns an empty `Nullable` only if an allocation was refused.
///
/// Examples:
/// ---
/// Request r = { url: "ftp://example.com/" };
/// auto f = start(r);
/// scope(exit) free(f.get);
/// assert(f.get.state == State.failed);
/// assert(f.get.failure == Failure.unsupported);
/// ---
std.typecons.Nullable!Fetch start(ref const Request r) {
	static immutable standard = ["DELETE", "GET", "HEAD", "OPTIONS", "POST", "PUT"];
	static immutable forbidden = ["CONNECT", "TRACE", "TRACK"];
	Fetch f;
	if (r.timeoutMs) f.deadline = milliseconds() + r.timeoutMs;
	const(char)[] method = r.method;
	foreach (m; standard) if (method.equalIgnoringCase(m)) method = m;
	bool refused = !bc.http.message.validName(method) || ((method == "GET" || method == "HEAD") && r.body.length);
	foreach (m; forbidden) if (method.equalIgnoringCase(m)) refused = true;
	if (refused) {
		f.state = State.failed;
		f.failure = Failure.invalidRequest;
		return typeof(return)(f);
	}
	if (!f.begin(r, method)) {
		free(f);
		return typeof(return).init;
	}

	assert(f.state != State.done, "fetch done before it was polled");
	assert(f.state == State.failed || f.url.length > 0, "fetch going to no URL");
	assert(f.validateInvariants);
	return typeof(return)(f);
}

/// Advances `f` as far as it can without waiting, and returns its state.
///
/// Examples:
/// ---
/// Request r = { url: "http://[" };
/// auto f = start(r);
/// scope(exit) free(f.get);
/// assert(f.get.poll == State.failed);
/// ---
State poll(ref Fetch f) {
	assert(f.validateInvariants);

	immutable before = f.state;
	if (f.going) f.advance();
	f.expire(milliseconds());

	assert(f.state >= before, "fetch went back a state");
	assert(f.validateInvariants);
	return f.state;
}

/// Stops `f` if it is still going, failing it with `Failure.aborted`.
///
/// Examples:
/// ---
/// Request r = { url: "not a url" };
/// auto f = start(r);
/// scope(exit) free(f.get);
/// f.get.abort();
/// assert(f.get.failure == Failure.invalidUrl);
/// ---
void abort(ref Fetch f) {
	assert(f.validateInvariants);

	if (f.going) f.fail(Failure.aborted);

	assert(!f.going, "fetch still going after it was aborted");
	assert(f.validateInvariants);
}

/// Waits until one of `fs` can make progress, has body bytes to read, or has finished, or until `timeoutMs` passes; a negative `timeoutMs` waits as long as it takes.
/// Then `poll` the ones of interest.
/// It wakes for a fetch whose `Request.timeoutMs` passes, too.
/// In a browser it cannot wait on the main thread; use `setWake` there instead.
///
/// Returns false if `timeoutMs` passed first.
///
/// Examples:
/// ---
/// Request r = { url: "not a url" };
/// auto f = start(r);
/// scope(exit) free(f.get);
/// Fetch*[1] fs = [&f.get()];
/// assert(wait(fs[], 0));
/// ---
bool wait(Fetch*[] fs, int timeoutMs) {
	assert(fs.length <= maxWaited, "too many fetches");

	immutable now = milliseconds();
	foreach (f; fs) {
		if (!(*f).going || (f.deadline && now >= f.deadline)) return true;
		if (f.deadline) {
			immutable left = f.deadline - now;
			immutable capped = left > int.max ? int.max : cast(int) left;
			if (timeoutMs < 0 || capped < timeoutMs) timeoutMs = capped;
		}
	}
	if (waitFor(fs, timeoutMs)) return true;
	immutable later = milliseconds();
	assert(later >= now, "monotonic clock went backwards");
	foreach (f; fs) if (f.deadline && later >= f.deadline) return true;
	return false;
}

/// Has `hook` called with `context` whenever a fetch may have progressed on its own, so `poll` is worth calling; null stops it.
/// Only a host that runs fetches beside the caller calls it: a browser's main thread, which cannot `wait`.
/// Natively a fetch progresses only inside `poll`, so it is never called.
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

/// Copies up to `into.length` bytes of `f`'s body that have arrived into `into`, polling `f` first if none are waiting, and returns how many: 0 if none have arrived yet, so `wait` and try again.
///
/// Returns an empty `Nullable` once the whole body has been read, or if `f` failed, even with bytes still unread; `f.failure` tells the two apart.
///
/// Examples:
/// ---
/// Request r = { url: "not a url" };
/// auto f = start(r);
/// scope(exit) free(f.get);
/// char[16] buffer;
/// assert(f.get.readBody(buffer[]).isNull);
/// ---
std.typecons.Nullable!ReadCount readBody(ref Fetch f, char[] into) {
	assert(f.validateInvariants);

	if (f.state != State.failed && f.buffered == 0 && f.state != State.done) cast(void) f.poll();
	if (f.state == State.failed || (f.state == State.done && f.buffered == 0)) return typeof(return).init;
	immutable taken = f.take(into);
	assert(taken <= into.length, "took more than there was room for");
	return typeof(return)(ReadCount(taken));
}

/// Starts fetching `r` and waits until its response's head has arrived or it has failed; then `f.status` and `f.headers` are set.
/// Read the body with `readAll` or `readBody`.
///
/// Returns an empty `Nullable` only if an allocation was refused; otherwise check the fetch's `state`.
///
/// Examples:
/// ---
/// Request r = { url: "http://example.com/", body: "x" };
/// auto f = fetch(r);
/// scope(exit) free(f.get);
/// assert(f.get.failure == Failure.invalidRequest);
/// ---
std.typecons.Nullable!Fetch fetch(ref const Request r) {
	auto f = start(r);
	if (f.isNull) return f;
	Fetch*[1] fs = [&f.get()];
	while (f.get.poll == State.pending) cast(void) wait(fs[], -1);

	assert(f.get.state != State.pending, "returned before the head or a failure");
	return f;
}

/// Waits for the rest of `f`'s body and returns all of it that `readBody` had not taken.
/// It belongs to `f`, valid until `free(f)`, and calling this again returns it again.
///
/// Returns an empty `Nullable` if `f` failed; if an allocation was refused, it fails `f` with `Failure.outOfMemory` first.
///
/// Examples:
/// ---
/// Request r = { url: "not a url" };
/// auto f = start(r);
/// scope(exit) free(f.get);
/// assert(f.get.readAll.isNull);
/// ---
std.typecons.Nullable!Body readAll(ref Fetch f) @trusted {
	assert(f.validateInvariants);

	enum size_t chunk = 1 << 14;
	if (f.state == State.failed) return typeof(return).init;
	Fetch*[1] fs = [&f];
	for (;;) {
		immutable kept = f.whole.size;
		if (f.whole.grow(chunk) is null) {
			f.fail(Failure.outOfMemory);
			return typeof(return).init;
		}
		auto got = f.readBody(f.whole[kept .. kept + chunk]);
		assert(got.isNull || got.get <= chunk, "read more than one chunk");
		cast(void) f.whole.removeLast(got.isNull ? chunk : chunk - got.get);
		assert(f.whole.size >= kept, "lost body bytes already read");
		if (got.isNull) return f.state == State.done ? typeof(return)(Body(f.whole.slice)) : typeof(return).init;
		if (got.get == 0) cast(void) wait(fs[], -1);
	}
}


/// Releases everything `f` holds, stopping it first if it is still going, and leaves it empty.
///
/// Params:
///   f = Fetch handle to release.
///
/// Examples:
/// ---
/// Request r = { url: "not a url" };
/// auto f = start(r);
/// free(f.get);
/// assert(f.get.url.length == 0);
/// ---
alias free = bc.http.headers.free;
/// ditto
void free(ref Fetch f) {
	assert(f.validateInvariants, "fetch invariants hold before free");

	f.exchange.release();
	bc.http.headers.free(f.headers);
	fp.dynarray.free(f.urlText);
	fp.dynarray.free(f.whole);
	f = Fetch.init;

	assert(f.state == State.pending, "freed fetch resets to pending");
	assert(f.urlText.isNull, "freed fetch urlText is null");
	assert(f.validateInvariants, "freed fetch invariants hold");
}

/// Whether `f` keeps what its state promises: a failure exactly when failed, a status only from the head on, valid headers, and no native connection once stopped.
///
/// Params:
///   f = Fetch handle to validate.
///
/// Returns: True if all structural invariants hold.
///
/// Examples:
/// ---
/// Fetch f;
/// assert(f.validateInvariants);
/// ---
bool validateInvariants(ref const Fetch f) {
	if ((f.state == State.failed) != (f.failure != Failure.none)) return false;
	if (f.state == State.pending ? f.status != 0 : f.status > 999) return false;
	if (!bc.http.headers.validateInvariants(f.headers)) return false;
	if (!fp.dynarray.validateInvariants(f.urlText) || !fp.dynarray.validateInvariants(f.whole)) return false;
	version (WASI) {
		return true;
	} else {
		auto e = &f.exchange;
		if (!fp.dynarray.validateInvariants(e.ready) || !bc.http.message.validateInvariants(e.body)) return false;
		if (e.taken > e.ready.size) return false;
		return !(f.state == State.done || f.state == State.failed) || e.fd == backend.Exchange.init.fd;
	}
}


// --- helpers -----------------------------------------------------------------

private __gshared void function(void* context) @nogc nothrow wakeHook;
private __gshared void* wakeContext;

// Which clock a deadline is measured in: the host's on WASI, where the fetch runs there, and bc-threads' monotonic one elsewhere.
private ulong milliseconds() {
	version (WASI) return bc.http.wasi.nowMilliseconds();
	else return bc.thread.monotonicNanoseconds() / 1_000_000;
}

private bool going(ref const Fetch f) {
	return f.state == State.pending || f.state == State.head;
}

// Fails `f` with `Failure.timeout` if its deadline has passed.
private void expire(ref Fetch f, ulong now) {
	if (f.going && f.deadline && now >= f.deadline) f.fail(Failure.timeout);
	assert(!f.going || !f.deadline || now < f.deadline, "fetch still going past its deadline");
}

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

	/// Marks `f` as failed and tears down its connection.
	package(bc.http) void fail(ref Fetch f, Failure why) {
		assert(why != Failure.none, "failing for no reason");

		f.state = State.failed;
		f.failure = why;
		f.exchange.disconnect();

		assert(f.validateInvariants);
	}

	/// Number of decoded body bytes buffered and waiting for `readBody`.
	package(bc.http) size_t buffered(ref const Fetch f) {
		assert(f.exchange.taken <= f.exchange.ready.size, "reader cursor past what is ready");
		return f.exchange.ready.size - f.exchange.taken;
	}

	/// Reads what `f.exchange.in_` holds: the head, which may redirect, then body bytes into `ready`, finishing `f` where the body ends.
	package(bc.http) void digest(ref Fetch f) @trusted {
		auto e = &f.exchange;
		if (f.state == State.pending) {
			bc.http.message.Head h;
			enum size_t maxInterims = 16;
			size_t interims = 0;
			for (;;) {
				h = bc.http.message.parseHead(e.in_.slice, e.method.slice);
				if (h.progress == bc.http.message.Progress.needMore) {
					if (e.eof) f.fail(Failure.network);
					return;
				}
				if (h.progress == bc.http.message.Progress.malformed) return f.fail(Failure.network);
				if (h.status >= 200 || h.status < 100 || h.status == 101) break;
				if (++interims > maxInterims) return f.fail(Failure.network);
				assert(h.size > 0);
				assert(h.size <= e.in_.size);
				cast(void) e.in_.removeRange(0, h.size);
			}
			if (e.redirect != Redirect.manual && (h.status == 301 || h.status == 302 || h.status == 303 || h.status == 307 || h.status == 308)) {
				foreach (field; bc.http.message.fieldsOf(h))
					if (field.name.equalIgnoringCase("location")) return f.redirect(h.status, field.value);
			}
			foreach (field; bc.http.message.fieldsOf(h))
				if (!f.headers.append(field.name, field.value)) return f.fail(Failure.outOfMemory);
			f.status = h.status;
			f.state = State.head;
			e.body = bc.http.message.bodyOf(h);
			cast(void) e.in_.removeRange(0, h.size);
		}
		auto d = bc.http.message.decode(e.body, e.in_.slice);
		if (d.malformed) return f.fail(Failure.network);
		assert(d.produced <= d.used);
		assert(d.used <= e.in_.size);
		if (!e.ready.concatenate(e.in_[0 .. d.produced])) return f.fail(Failure.outOfMemory);
		cast(void) e.in_.removeRange(0, d.used);
		if (bc.http.message.ended(e.body) || (e.eof && e.body.framing == bc.http.message.Framing.close)) {
			f.state = State.done;
			(*e).disconnect();
		} else if (e.eof) f.fail(Failure.network);
	}

	private void release(ref Exchange e) {
		assert(e.taken <= e.ready.size, "reader cursor past what is ready");

		e.disconnect();
		assert(e.fd == Exchange.init.fd, "exchange still connected after disconnecting");
		fp.dynarray.free(e.method);
		bc.http.headers.free(e.headers);
		fp.dynarray.free(e.payload);
		fp.string.free(e.out_);
		fp.dynarray.free(e.wire);
		fp.dynarray.free(e.in_);
		fp.dynarray.free(e.ready);
		e = Exchange.init;
	}

	// Writes request `e` for `url` into `e.out_`, replacing what was there; false if an allocation was refused.
	private bool compose(ref Exchange e, ref const bc.http.message.Url url) {
		static immutable managed = ["host", "content-length", "connection", "transfer-encoding", "keep-alive", "upgrade", "te", "trailer", "expect"];
		fp.string.free(e.out_);
		e.sent = 0;
		auto method = e.method.slice;
		if (!bc.http.message.writeRequestLine(e.out_, method, url.target) || !bc.http.message.writeField(e.out_, "Host", url.authority)) return false;
		fields: foreach (i; 0 .. bc.http.headers.size(e.headers)) {
			auto f = e.headers.at(i);
			foreach (m; managed) if (f.name.equalIgnoringCase(m)) continue fields;
			if (!bc.http.message.writeField(e.out_, f.name, f.value)) return false;
		}
		immutable bodySize = e.payload.size;
		if (bodySize || method == "POST" || method == "PUT" || method == "PATCH") {
			char[fp.string.numbers.maxDecimalSize] digits;
			if (!bc.http.message.writeField(e.out_, "Content-Length", fp.string.numbers.formatUnsigned(bodySize, digits))) return false;
		}
		immutable composed = bc.http.message.writeField(e.out_, "Connection", "close")
			&& bc.http.message.endHead(e.out_)
			&& fp.string.concatenate(e.out_, e.payload.slice);
		assert(!composed || fp.string.size(e.out_) >= bodySize + "Host: \r\n\r\n".length, "request shorter than its body and head");
		assert(e.sent == 0, "request composed partway through sending");
		return composed;
	}

	// Starts fetching `f.url` afresh: writes the request, sets up TLS for https, and resolves the host, on a thread unless it is an address.
	private void connect(ref Fetch f) @trusted {
		auto e = &f.exchange;
		auto parsed = bc.http.message.parseUrl(f.url);
		if (parsed.isNull) return f.fail(Failure.invalidUrl);
		auto url = parsed.get;
		immutable https = url.scheme.equalIgnoringCase("https");
		if (!https && !url.scheme.equalIgnoringCase("http")) return f.fail(Failure.unsupported);
		if (url.host.length >= Lookup.host.length) return f.fail(Failure.invalidUrl);
		if (!(*e).compose(url)) return f.fail(Failure.outOfMemory);

		// Whichever thread drops the last reference frees the block, so the allocator that made it travels with it.
		auto allocate = fp.pointer.allocator;
		assert(e.lookup is null);
		assert(e.fd == Exchange.init.fd, "connecting an exchange that is still connected");
		auto l = cast(Lookup*) allocate(null, Lookup.sizeof);
		if (l is null) return f.fail(Failure.outOfMemory);
		*l = Lookup.init;
		l.memory = allocate;
		l.references = 1;
		e.lookup = l;
		fp.lifecycle.copy(l.host[0 .. url.host.length], url.host);
		char[fp.string.numbers.maxDecimalSize] buffer;
		const digits = fp.string.numbers.formatUnsigned(url.port, buffer);
		assert(digits.length < l.port.length, "port with more digits than a ushort has");
		fp.lifecycle.copy(l.port[0 .. digits.length], digits);

		immutable isAddress = (*l).lookUp(LookupMode.numeric) == 0;
		if (https && !f.secure(l.host.ptr, isAddress ? HostKind.address : HostKind.name)) return;
		if (isAddress) return f.dial(l.found);
		if ((*l).signalable()) {
			core.atomic.atomicStore(l.references, 2);
			std.typecons.Nullable!(bc.thread.Thread) thread;
			bool failed = false;
			version (unittest) failed = simulatedFailure();
			if (!failed) thread = bc.thread.create(&resolveOnThread, l);
			if (!thread.isNull) {
				bc.thread.detach(thread.get);
				e.phase = Phase.resolving;
				return;
			}
			core.atomic.atomicStore(l.references, 1);
		}
		// Without a thread, resolving blocks here, as it would have before.
		if ((*l).lookUp(LookupMode.resolve) != 0) return f.fail(Failure.network);
		f.dial(l.found);
	}

	// The URL `location` names, read against `base`, as a new dynarray; null if an allocation was refused.
	private std.typecons.Nullable!(fp.dynarray.DynamicArray!char) resolve(const(char)[] base, const(char)[] location) {
		assert(!bc.http.message.parseUrl(base).isNull, "resolving against a URL that does not parse");

		auto b = bc.http.message.parseUrl(base).get;
		size_t i = 0;
		while (i < location.length && ((location[i] >= 'a' && location[i] <= 'z') || (location[i] >= 'A' && location[i] <= 'Z') || (i > 0 && ((location[i] >= '0' && location[i] <= '9') || location[i] == '+' || location[i] == '-' || location[i] == '.')))) ++i;
		const(char)[][4] pieces;
		if (i > 0 && i < location.length && location[i] == ':') pieces[0] = location;
		else if (location.length >= 2 && location[0 .. 2] == "//") {
			pieces[0] = b.scheme;
			pieces[1] = ":";
			pieces[2] = location;
		} else {
			pieces[0] = base[0 .. b.scheme.length + 3 + b.authority.length];
			auto path = b.target;
			foreach (k, c; path) if (c == '?') {
				path = path[0 .. k];
				break;
			}
			if (location.length && location[0] == '/') pieces[1] = location;
			else if (location.length == 0 || location[0] == '?' || location[0] == '#') {
				pieces[1] = path.length ? path : "/";
				pieces[2] = location.length && location[0] == '?' ? location : b.target[path.length .. $];
			} else {
				size_t slash = path.length;
				while (slash > 0 && path[slash - 1] != '/') --slash;
				pieces[1] = slash ? path[0 .. slash] : "/";
				pieces[2] = location;
			}
		}
		fp.dynarray.DynamicArray!char joined;
		foreach (p; pieces) if (!joined.concatenate(p)) {
			fp.dynarray.free(joined);
			return typeof(return).init;
		}
		assert(joined.size >= location.length, "resolved URL shorter than its location");
		return typeof(return)(joined);
	}

	// Follows the redirect to `location` that response `status` gave, or fails `f` as its request asks.
	private void redirect(ref Fetch f, ushort status, const(char)[] location) {
		auto e = &f.exchange;
		if (e.redirect == Redirect.error) return f.fail(Failure.redirectRefused);
		if (e.redirects == maxRedirects) return f.fail(Failure.tooManyRedirects);
		assert(e.redirects < maxRedirects, "redirected past maxRedirects");
		++e.redirects;
		auto next = resolve(f.url, location);
		if (next.isNull) return f.fail(Failure.outOfMemory);
		auto from = bc.http.message.parseUrl(f.url).get;
		auto to = bc.http.message.parseUrl(next.get.slice);
		if (to.isNull) {
			fp.dynarray.free(next.get);
			return f.fail(Failure.invalidUrl);
		}
		if (!from.scheme.equalIgnoringCase(to.get.scheme) || !from.host.equalIgnoringCase(to.get.host) || from.port != to.get.port) e.headers.remove("authorization");
		auto method = e.method.slice;
		if ((status == 303 && method != "HEAD") || ((status == 301 || status == 302) && method == "POST")) {
			e.method.clear();
			// `begin` reserved room for it, so this allocates nothing.
			cast(void) e.method.concatenate("GET");
			e.payload.clear();
			foreach (name; ["content-type", "content-encoding", "content-language", "content-location"]) e.headers.remove(name);
		}
		(*e).disconnect();
		fp.dynarray.free(f.urlText);
		f.urlText = next.get;
		f.url = f.urlText.slice;
		e.in_.clear();
		e.eof = false;
		f.connect();
	}

	private bool begin(ref Fetch f, ref const Request r, const(char)[] method) {
		auto e = &f.exchange;
		assert(f.state == State.pending);
		assert(f.urlText.isNull);
		assert(bc.http.message.validName(method), "beginning with a method that is not a token");

		e.redirect = r.redirect;
		if (!f.urlText.concatenate(r.url) || e.method.reserve("GET".length) is null || !e.method.concatenate(method) || !bc.http.headers.appendAll(e.headers, r.headers) || !e.payload.concatenate(r.body)) return false;
		f.url = f.urlText.slice;
		f.connect();
		return true;
	}

	private size_t take(ref Fetch f, char[] into) @trusted {
		auto e = &f.exchange;
		assert(into.ptr !is null || into.length == 0, "taking body bytes into nowhere");

		immutable available = f.buffered;
		immutable n = available < into.length ? available : into.length;
		if (n) fp.lifecycle.copy(into[0 .. n], e.ready[e.taken .. e.taken + n]);
		e.taken += n;
		assert(e.taken <= e.ready.size, "took past what is ready");
		if (e.taken == e.ready.size) {
			e.ready.clear();
			e.taken = 0;
		}
		return n;
	}

	version (unittest) {
		/// How the test server closes a client connection.
		package(bc.http) enum CloseMode : ubyte { graceful, reset }

		// Thread-local, like `fp.pointer.allocator`, so a resolving thread never uses up a failure armed for the tests.
		private bool failureArmed;
		private size_t acquisitionsLeft;
		private fp.pointer.Allocator originalAllocator;

		/// Whether the acquisition about to be made, an allocation, an OpenSSL object or a thread, should fail as `failAfter` arranged.
		package(bc.http) bool simulatedFailure() {
			if (!failureArmed || acquisitionsLeft-- > 0) return false;
			failureArmed = false;
			fp.pointer.allocator = originalAllocator;
			return true;
		}

		private void* refusingAllocator(void* p, size_t size) {
			// A size of 0 is a free, which must neither fail nor count.
			if (size != 0 && simulatedFailure()) return null;
			return originalAllocator(p, size);
		}

		// Lets the next `count` acquisitions on this thread succeed and fails the one after.
		private void failAfter(size_t count) {
			if (!failureArmed) originalAllocator = fp.pointer.allocator;
			acquisitionsLeft = count;
			failureArmed = true;
			fp.pointer.allocator = &refusingAllocator;
		}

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

		version (Posix) import bc.http.posix : acceptClient, close, cutOff, forgetTls, helloSent, listen, listenTls, Server, step, unusableAddress;

		/// `http://` or `https://`, then `host`, the port, and `path`, in `s.url`.
		package(bc.http) const(char)[] address(ref Server s, const(char)[] path, const(char)[] host = "127.0.0.1") @trusted {
			size_t n = 0;
			foreach (c; s.tls !is null ? "https://" : "http://") s.url[n++] = c;
			foreach (c; host) s.url[n++] = c;
			s.url[n++] = ':';
			char[fp.string.numbers.maxDecimalSize] digits;
			foreach (c; fp.string.numbers.formatUnsigned(s.port, digits)) s.url[n++] = c;
			foreach (c; path) s.url[n++] = c;
			return s.url[0 .. n];
		}

		/// Steps the server and polls `f` in turn until `f` reaches `until` or stops.
		package(bc.http) State drive(ref Server s, ref Fetch f, const(char[])[] responses, State until = State.done) {
			Fetch*[1] fs = [&f];
			foreach (_; 0 .. 10_000) {
				s.step(responses);
				immutable state = f.poll();
				if (state >= until) return state;
				cast(void) wait(fs[], 1);
			}
			assert(0, "drive: the fetch never got there");
		}
	}
}


// --- tests -------------------------------------------------------------------

unittest { // requests refused before any I/O: invalid and forbidden methods, a body on GET, bad URLs and unsupported schemes
	static immutable Request[5] bad = [Request("http://h/", "CONNECT"), Request("http://h/", "track"), Request("http://h/", ""), Request("http://h/", "A B"), Request("http://h/", "get", Headers.init, "x")];
	foreach (ref b; bad) {
		auto f = start(b);
		scope(exit) free(f.get);
		assert(f.get.state == State.failed);
		assert(f.get.failure == Failure.invalidRequest);
		assert(f.get.readBody(null).isNull);
		assert(f.get.readAll.isNull);
	}
	// A browser reads an empty URL as relative to the page, so only elsewhere is it invalid.
	version (WASI) static immutable urls = ["http://", "http://u@h/", "ftp://h/"];
	else static immutable urls = ["", "http://", "http://u@h/", "ftp://h/"];
	foreach (url; urls) {
		Request r = {url: url};
		auto f = start(r);
		scope(exit) free(f.get);
		assert(f.get.poll == State.failed);
		assert(f.get.failure == (url == "ftp://h/" ? Failure.unsupported : Failure.invalidUrl));
	}

	static import fp.testing;
	Request r = {url: "http://127.0.0.1:1/", method: "post"};
	auto previous = fp.testing.limitAllocations(0);
	assert(start(r).isNull);
	fp.testing.restoreAllocator(previous);
	// `readAll` on a fetch already failed keeps its failure, allocating nothing.
	Request invalid = {url: "http://"};
	auto f = start(invalid);
	scope(exit) free(f.get);
	assert(f.get.poll == State.failed);
	previous = fp.testing.limitAllocations(0);
	assert(f.get.readAll.isNull);
	fp.testing.restoreAllocator(previous);
	assert(f.get.failure == Failure.invalidUrl);
}

unittest { // a wake hook can be set, is called with its context, and can be cleared
	static void woken(void* context) { ++*cast(int*) context; }
	int count = 0;
	setWake(&woken, &count);
	assert(wakeHook is &woken);
	assert(wakeContext is &count);
	wakeHook(wakeContext);
	assert(count == 1);
	setWake(null, null);
	assert(wakeHook is null);
}

version (WASI) {
	version (unittest) {
		static import core.stdc.stdlib;

		// The test server's URL that tools/wasi.py passes, followed by `path`, in `buffer`.
		private const(char)[] address(ref char[128] buffer, const(char)[] path) @trusted {
			auto base = core.stdc.stdlib.getenv("BC_HTTP_TEST_URL");
			assert(base !is null, "BC_HTTP_TEST_URL is not set");
			size_t n = 0;
			for (; base[n]; ++n) buffer[n] = base[n];
			foreach (c; path) buffer[n++] = c;
			return buffer[0 .. n];
		}
	}

	unittest { // through the host's fetch: a GET, a POST echoed back, and a body read a little at a time as it arrives
		char[128] url;
		Request r = {url: address(url, "/hello")};
		auto f = fetch(r);
		scope(exit) free(f.get);
		assert(f.get.state >= State.head);
		assert(f.get.status == 200);
		assert(f.get.headers.get("Content-Type").get.value == "text/plain");
		assert(f.get.readAll.get.content == "hello");
		assert(fp.string.endsWith(f.get.url, "/hello"));

		Request p = {url: address(url, "/echo"), method: "post", body: "data"};
		assert(p.headers.append("Accept", "text/x-test"));
		scope(exit) free(p.headers);
		auto g = fetch(p);
		scope(exit) free(g.get);
		assert(g.get.readAll.get.content == "POST data");
		assert(g.get.headers.get("x-accept").get.value == "text/x-test");

		Request c = {url: address(url, "/chunks")};
		auto h = start(c);
		scope(exit) free(h.get);
		char[64] body;
		size_t n = 0;
		char[2] small;
		Fetch*[1] fs = [&h.get()];
		for (;;) {
			auto got = h.get.readBody(small[]);
			if (got.isNull) break;
			foreach (i; 0 .. got.get) body[n + i] = small[i];
			n += got.get;
			if (got.get == 0) cast(void) wait(fs[], -1);
		}
		assert(h.get.state == State.done);
		assert(body[0 .. n] == "abcdefg");
	}

	unittest { // a body bigger than the host holds at once arrives whole, and redirects are followed, refused, or handed over
		char[128] url;
		Request r = {url: address(url, "/big")};
		auto f = fetch(r);
		scope(exit) free(f.get);
		auto text = f.get.readAll.get.content;
		assert(text.length == 3 << 20);
		foreach (i, c; text) assert(c == cast(char) ('a' + i % 26));

		Request follow = {url: address(url, "/redirect")};
		auto g = fetch(follow);
		scope(exit) free(g.get);
		assert(g.get.status == 200);
		assert(fp.string.endsWith(g.get.url, "/hello"));
		assert(g.get.readAll.get.content == "hello");

		Request refuse = {url: address(url, "/redirect"), redirect: Redirect.error};
		auto h = fetch(refuse);
		scope(exit) free(h.get);
		assert(h.get.state == State.failed);
		assert(h.get.failure == Failure.redirectRefused);

		Request manual = {url: address(url, "/redirect"), redirect: Redirect.manual};
		auto m = fetch(manual);
		scope(exit) free(m.get);
		// Node hands over the redirect itself; a browser hides it, as `Redirect.manual` says.
		assert(m.get.status == 302 ? m.get.headers.get("location").get.value == "/hello" : m.get.status == 0 && bc.http.headers.size(m.get.headers) == 0);
	}

	unittest { // a timeout fails a fetch the server never answers, an abort stops one, and a refused connection fails
		char[128] url;
		Request r = {url: address(url, "/never"), timeoutMs: 50};
		auto f = fetch(r);
		scope(exit) free(f.get);
		assert(f.get.state == State.failed);
		assert(f.get.failure == Failure.timeout);

		Request a = {url: address(url, "/never")};
		auto g = start(a);
		scope(exit) free(g.get);
		g.get.abort();
		assert(g.get.poll == State.failed);
		assert(g.get.failure == Failure.aborted);

		Request refused = {url: "http://127.0.0.1:1/"};
		auto h = fetch(refused);
		scope(exit) free(h.get);
		assert(h.get.state == State.failed);
		assert(h.get.failure == Failure.network);
	}
} else {
	unittest { // a GET and its response by size: the request sent, the status, fields and body, and the URL
		auto s = listen();
		scope(exit) s.close();
		static immutable responses = ["HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\nhello"];
		Request r = {url: s.address("/path?q=1")};
		assert(r.headers.append("Accept", "text/plain"));
		assert(r.headers.append("Host", "ignored"));
		assert(r.headers.append("connection", "keep-alive"));
		scope(exit) free(r.headers);
		auto f = start(r);
		scope(exit) free(f.get);
		assert(s.drive(f.get, responses) == State.done);
		auto sent = s.request.slice;
		assert(sent[0 .. 25] == "GET /path?q=1 HTTP/1.1\r\nH");
		assert(fp.string.contains(sent, "\r\nAccept: text/plain\r\n", 0));
		assert(fp.string.contains(sent, "\r\nConnection: close\r\n\r\n", 0));
		assert(!fp.string.contains(sent, "ignored", 0));
		assert(!fp.string.contains(sent, "keep-alive", 0));
		assert(!fp.string.contains(sent, "Content-Length", 0));
		assert(f.get.status == 200);
		assert(f.get.headers.get("content-type").get.value == "text/plain");
		assert(f.get.url == r.url);
		assert(f.get.readAll.get.content == "hello");
		assert(f.get.readAll.get.content == "hello");

		static import fp.testing;
		s.served = 0;
		auto g = start(r);
		scope(exit) free(g.get);
		assert(s.drive(g.get, responses, State.head) >= State.head);
		auto previous = fp.testing.limitAllocations(0);
		assert(g.get.readAll.isNull);
		fp.testing.restoreAllocator(previous);
		assert(g.get.failure == Failure.outOfMemory);
	}

	unittest { // a POST's body and size are sent, a chunked body read a little at a time, and an interim response skipped
		auto s = listen();
		scope(exit) s.close();
		static immutable responses = ["HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 201 Created\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n4\r\ndefg\r\n0\r\n\r\n"];
		Request r = {url: s.address(""), method: "post", body: "{\"a\":1}"};
		auto f = start(r);
		scope(exit) free(f.get);
		assert(s.drive(f.get, responses, State.head) >= State.head);
		assert(f.get.status == 201);
		assert(fp.string.startsWith(s.request.slice, "POST / HTTP/1.1\r\n", 0));
		assert(fp.string.endsWith(s.request.slice, "\r\nContent-Length: 7\r\nConnection: close\r\n\r\n{\"a\":1}"));
		char[64] body;
		size_t n = 0;
		char[2] small;
		Fetch*[1] fs = [&f.get()];
		for (;;) {
			auto got = f.get.readBody(small[]);
			if (got.isNull) break;
			foreach (i; 0 .. got.get) body[n + i] = small[i];
			n += got.get;
			if (got.get == 0) cast(void) wait(fs[], 10);
		}
		assert(f.get.state == State.done);
		assert(body[0 .. n] == "abcdefg");
	}

	unittest { // a body ended by the connection closing; HEAD and 204 responses with no body; and a response cut short failing
		auto s = listen();
		scope(exit) s.close();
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
			Request r = {url: s.address("/"), method: method};
			auto f = start(r);
			scope(exit) free(f.get);
			immutable state = s.drive(f.get, responses);
			if (i < bodies.length) {
				assert(state == State.done);
				assert(f.get.readAll.get.content == bodies[i]);
			} else {
				assert(state == State.failed);
				assert(f.get.failure == Failure.network);
				assert(f.get.readAll.isNull);
			}
		}
	}

	unittest { // redirects: relative and absolute locations, POST turned to GET on 303, refused, manual, and too many
		auto s = listen();
		scope(exit) s.close();
		Request r = {url: s.address("/a/b?x"), method: "POST", body: "data"};
		assert(r.headers.append("Content-Type", "text/plain"));
		assert(r.headers.append("Authorization", "secret"));
		scope(exit) free(r.headers);
		static immutable chain = ["HTTP/1.1 307 Temporary\r\nLocation: c\r\n\r\n", "HTTP/1.1 303 See Other\r\nLocation: /d?y\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"];
		auto f = start(r);
		scope(exit) free(f.get);
		assert(s.drive(f.get, chain) == State.done);
		assert(f.get.readAll.get.content == "ok");
		assert(fp.string.endsWith(f.get.url, "/d?y"));
		auto last = s.request.slice;
		assert(fp.string.startsWith(last, "GET /d?y HTTP/1.1\r\n", 0));
		assert(!fp.string.contains(last, "Content-Type", 0));
		assert(fp.string.contains(last, "Authorization: secret", 0));

		static immutable once = ["HTTP/1.1 302 Found\r\nLocation: /\r\nContent-Length: 0\r\n\r\n"];
		foreach (mode; [Redirect.error, Redirect.manual]) {
			s.served = 0;
			Request m = {url: s.address("/"), redirect: mode};
			auto g = start(m);
			scope(exit) free(g.get);
			immutable state = s.drive(g.get, once);
			if (mode == Redirect.error) {
				assert(state == State.failed);
				assert(g.get.failure == Failure.redirectRefused);
			} else {
				assert(state == State.done);
				assert(g.get.status == 302);
				assert(g.get.headers.get("location").get.value == "/");
			}
		}

		s.served = 0;
		static immutable invalid = ["HTTP/1.1 302 Found\r\nLocation: http://\r\n\r\n"];
		Request v = {url: s.address("/")};
		auto bad = start(v);
		scope(exit) free(bad.get);
		assert(s.drive(bad.get, invalid) == State.failed);
		assert(bad.get.failure == Failure.invalidUrl);

		s.served = 0;
		const(char)[][maxRedirects + 1] loop = "HTTP/1.1 301 Moved\r\nLocation: /\r\n\r\n";
		Request l = {url: s.address("/")};
		auto g = start(l);
		scope(exit) free(g.get);
		assert(s.drive(g.get, loop[]) == State.failed);
		assert(g.get.failure == Failure.tooManyRedirects);
		assert(s.served == maxRedirects + 1);
	}

	unittest { // resolving locations against a URL
		static immutable cases = [
			["http://h:1/a/b?q", "c", "http://h:1/a/c"], ["http://h/a/b", "/x", "http://h/x"], ["http://h/a", "//g/p", "http://g/p"],
			["http://h/a?q", "?r", "http://h/a?r"], ["http://h", "x", "http://h/x"], ["http://h/a?q", "", "http://h/a?q"],
			["http://h/a", "https://o/", "https://o/"], ["http://h", "?r", "http://h/?r"],
		];
		foreach (c; cases) {
			auto got = resolve(c[0], c[1]);
			assert(!got.isNull);
			scope(exit) fp.dynarray.free(got.get);
			assert(got.get.slice == c[2]);
		}

		static import fp.testing;
		auto previous = fp.testing.limitAllocations(0);
		assert(resolve("http://h/a", "b").isNull);
		fp.testing.restoreAllocator(previous);
	}

	unittest { // a timeout fails a fetch the server never answers, an abort stops one, and a refused connection fails
		auto s = listen();
		scope(exit) s.close();
		Request r = {url: s.address("/"), timeoutMs: 20};
		auto f = start(r);
		scope(exit) free(f.get);
		Fetch*[1] fs = [&f.get()];
		while (f.get.poll == State.pending) cast(void) wait(fs[], -1);
		assert(f.get.failure == Failure.timeout);

		Request a = {url: s.address("/")};
		auto g = start(a);
		scope(exit) free(g.get);
		g.get.abort();
		assert(g.get.poll == State.failed);
		assert(g.get.failure == Failure.aborted);

		Request refused = {url: "http://127.0.0.1:1/"};
		auto h = fetch(refused);
		scope(exit) free(h.get);
		assert(h.get.state == State.failed);
		assert(h.get.failure == Failure.network);

		// Waiting on no fetches waits out the time.
		assert(!wait(null, 1));

		// An address no socket can connect to at all is passed over at once.
		ubyte[16] nowhere;
		auto unusable = unusableAddress(nowhere);
		Fetch d;
		scope(exit) free(d);
		d.dial(&unusable);
		assert(d.state == State.failed);
		assert(d.failure == Failure.network);
	}

	unittest { // a request too big to send at once waits for room, and fails when the server resets the connection
		auto s = listen();
		scope(exit) s.close();
		enum size_t bodySize = 1 << 26;
		fp.dynarray.DynamicArray!char body;
		scope(exit) fp.dynarray.free(body);
		assert(fp.dynarray.growToSize(body, bodySize) !is null);
		fp.lifecycle.fill(body.slice, 'x');
		Request r = {url: s.address("/"), method: "PUT", body: body.slice};
		auto f = start(r);
		scope(exit) free(f.get);
		auto e = &f.get.exchange;
		Fetch*[1] fs = [&f.get()];
		while (e.sent == 0) {
			assert(f.get.poll == State.pending);
			cast(void) wait(fs[], 10);
		}
		assert(e.phase == Phase.sending);
		assert(e.sent < fp.string.size(e.out_));
		version (Posix) {
			static import core.sys.posix.poll;
			assert(e.events == core.sys.posix.poll.POLLOUT);
		}
		s.acceptClient();
		s.cutOff(CloseMode.reset);
		while (f.get.poll == State.pending) cast(void) wait(fs[], 10);
		assert(f.get.failure == Failure.network);
	}

	unittest { // a host name resolved on a thread, trying each of its addresses; freeing a fetch mid-lookup; and a name that does not resolve
		auto s = listen();
		scope(exit) s.close();
		static immutable responses = ["HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"];
		Request gone = {url: s.address("/", "localhost")};
		auto g = start(gone);
		assert(g.get.exchange.phase == Phase.resolving);
		free(g.get);

		Request r = {url: s.address("/", "localhost")};
		auto f = start(r);
		scope(exit) free(f.get);
		assert(s.drive(f.get, responses) == State.done);
		assert(f.get.readAll.get.content == "ok");

		Request nowhere = {url: "http://nowhere.invalid/"};
		auto n = fetch(nowhere);
		scope(exit) free(n.get);
		assert(n.get.state == State.failed);
		assert(n.get.failure == Failure.network);
	}

	unittest { // https: bodies by size and chunked, by address and by name, a redirect to plain http, and certificates refused for trust or name
		auto s = listenTls(trustedPem);
		scope(exit) s.close();
		auto plain = listen();
		scope(exit) plain.close();
		static immutable responses = ["HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nsecret", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhi\r\n0\r\n\r\n"];
		foreach (i, host; ["127.0.0.1", "localhost"]) {
			s.served = i;
			Request r = {url: s.address("/", host)};
			auto f = start(r);
			scope(exit) free(f.get);
			assert(s.drive(f.get, responses[0 .. i + 1]) == State.done);
			assert(f.get.readAll.get.content == (i ? "hi" : "secret"));
		}

		char[96] location = 0;
		size_t n = 0;
		foreach (c; "HTTP/1.1 302 Found\r\nLocation: ") location[n++] = c;
		foreach (c; plain.address("/x")) location[n++] = c;
		foreach (c; "\r\n\r\n") location[n++] = c;
		s.served = 0;
		Request r = {url: s.address("/")};
		auto f = start(r);
		scope(exit) free(f.get);
		const(char[])[1] redirecting = [location[0 .. n]];
		static immutable landed = ["HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nhere"];
		Fetch*[1] fs = [&f.get()];
		while (f.get.poll == State.pending) {
			s.step(redirecting[]);
			plain.step(landed);
			cast(void) wait(fs[], 1);
		}
		assert(f.get.readAll.get.content == "here");
		assert(f.get.url == plain.address("/x"));

		foreach (pem; [untrustedPem, otherPem]) {
			auto bad = listenTls(pem);
			scope(exit) bad.close();
			Request b = {url: bad.address("/")};
			auto g = start(b);
			scope(exit) free(g.get);
			assert(bad.drive(g.get, responses[0 .. 1]) == State.failed);
			assert(g.get.failure == Failure.network);
			foreach (_; 0 .. 10_000) if (bad.served == 0) bad.step(responses[0 .. 1]);
			assert(bad.served == 1);
		}
	}

	unittest { // an https fetch fails, rather than going on, when an allocation is refused mid-handshake
		static import fp.testing;
		auto s = listenTls(trustedPem);
		scope(exit) s.close();
		Request r = {url: s.address("/")};
		auto f = start(r);
		scope(exit) free(f.get);
		static immutable responses = ["HTTP/1.1 200 OK\r\n\r\n"];
		auto previous = fp.testing.limitAllocations(0);
		immutable state = s.drive(f.get, responses);
		fp.testing.restoreAllocator(previous);
		assert(state == State.failed);
		assert(f.get.failure == Failure.outOfMemory);
	}

	unittest { // an https server hanging up mid-handshake, by reset or end of stream, fails the fetch; a body ends with the stream, close_notify or not
		foreach (mode; [CloseMode.graceful, CloseMode.reset]) {
			auto s = listenTls(trustedPem);
			scope(exit) s.close();
			Request r = {url: s.address("/")};
			auto f = start(r);
			scope(exit) free(f.get);
			auto e = &f.get.exchange;
			Fetch*[1] fs = [&f.get()];
			while (!(*e).helloSent) {
				assert(f.get.poll == State.pending);
				cast(void) wait(fs[], 10);
			}
			s.acceptClient();
			s.cutOff(mode);
			while (f.get.poll == State.pending) cast(void) wait(fs[], 10);
			assert(f.get.failure == Failure.network);
		}

		auto s = listenTls(trustedPem);
		scope(exit) s.close();
		static immutable responses = ["HTTP/1.1 200 OK\r\n\r\nto the end", "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nshort"];
		// Ended by close_notify or not, a body read until the end is whole, and one shorter than its size is not.
		foreach (truncate; [true, false]) {
			s.truncate = truncate;
			s.served = 0;
			foreach (i; 0 .. responses.length) {
				Request r = {url: s.address("/")};
				auto f = start(r);
				scope(exit) free(f.get);
				immutable state = s.drive(f.get, responses);
				if (i == 0) {
					assert(state == State.done);
					assert(f.get.readAll.get.content == "to the end");
				} else {
					assert(state == State.failed);
					assert(f.get.failure == Failure.network);
				}
			}
		}
	}

	unittest { // every acquisition a fetch makes, failed in turn, fails it with `Failure.outOfMemory` or `Failure.unsupported`, or is worked around, as a thread to resolve on is
		static immutable responses = ["HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"];
		// Bigger than one TLS record, so sealing the request needs more room than the handshake did.
		static immutable char[20_000] payload = 'x';
		foreach (isSecure; [false, true]) {
			for (size_t i = 0;; ++i) {
				auto s = isSecure ? listenTls(trustedPem) : listen();
				scope(exit) s.close();
				Request r = {url: s.address("/", "localhost"), method: "POST", body: payload[]};
				auto allocator = fp.pointer.allocator;
				failAfter(i);
				auto f = start(r);
				if (f.isNull) continue;
				scope(exit) free(f.get);
				immutable state = s.drive(f.get, responses);
				// The failure restores the allocator; if it never came, the fetch made fewer than `i` acquisitions, so each has been failed.
				immutable failed = fp.pointer.allocator is allocator;
				if (!failed) while (!simulatedFailure()) {}
				// OpenSSL does not say why a write failed, so that one fails as `Failure.network`.
				if (state == State.failed) {
					assert(failed);
					assert(f.get.failure == Failure.outOfMemory || (isSecure && f.get.failure == Failure.network));
				} else {
					assert(f.get.readAll.get.content == "ok");
				}
				if (!failed) break;
			}
		}

		// The context https fetches share is made on first use, so only then can making it fail.
		for (size_t i = 0;; ++i) {
			forgetTls();
			failAfter(i);
			Request r = {url: "https://127.0.0.1:1/"};
			auto f = start(r);
			if (f.isNull) continue;
			scope(exit) free(f.get);
			if (f.get.failure == Failure.unsupported) break;
			assert(f.get.failure == Failure.outOfMemory);
		}
		forgetTls();
	}
}
