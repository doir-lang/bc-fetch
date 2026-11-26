/// A reactor module for tests/wasi/run.mjs's main-thread check: it fetches a URL without ever blocking, reading the body only when the `setWake` hook says the fetch progressed.
module reactor;

static import bc.http;
static import std.typecons;

@nogc nothrow:

private __gshared char[256] url;
private __gshared bc.http.Fetch fetch;
private __gshared char[16] body;
private __gshared size_t got;
private __gshared int woken;

private void count(void* context) {
	++woken;
}

// wrapper: the host finds this hook by name and writes the URL through it
/// Where the host writes the URL before calling `begin`.
///
/// Returns: Pointer to the URL buffer.
extern (C) export char* urlBuffer() {
	return url.ptr;
}

/// Starts fetching the `size` bytes of URL in `urlBuffer`.
///
/// Params:
///   size = Bytes of URL the host wrote into `urlBuffer`.
///
/// Returns: 1 once the fetch started, 0 if it could not.
extern (C) export int begin(size_t size) {
	bc.http.setWake(&count, null);
	bc.http.Request request = {url: url[0 .. size]};
	std.typecons.Nullable!(bc.http.Fetch) started;
	started = bc.http.start(request);
	if (started.isNull) return 0;
	fetch = started.get;
	return 1;
}

/// Reads what has arrived.
///
/// Returns: 0 while more is to come, 1 once the body is whole and is `hello`, -1 otherwise.
extern (C) export int step() {
	for (;;) {
		const read = bc.http.readBody(fetch, body[got .. $]);
		if (read.isNull) {
			immutable greeted = fetch.state == bc.http.State.done && body[0 .. got] == "hello";
			return greeted ? 1 : -1;
		}
		if (read.get == 0) return 0;
		got += read.get;
	}
}

// wrapper: the host reads this hook by name to check the wake fired
/// How many times the `setWake` hook was called.
///
/// Returns: The number of wakes so far.
extern (C) export int wakes() {
	return woken;
}
