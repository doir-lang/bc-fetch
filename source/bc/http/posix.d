/// POSIX socket, DNS thread, and OpenSSL 3 TLS backend for `bc.http`.
module bc.http.posix;

version (WASI) {
} else version (Posix):

static import bc.http;
import bc.http : buffered, digest, fail, validateInvariants;
static import bc.http.headers;
static import bc.http.message;
static import bc.spinlock;
import bc.spinlock : isLockedForWriting, lockForWriting, unlockForWriting;
static import core.atomic;
static import core.stdc.config;
static import core.stdc.errno;
static import core.sys.posix.fcntl;
static import core.sys.posix.netdb;
static import core.sys.posix.poll;
static import core.sys.posix.sys.socket;
static import core.sys.posix.unistd;
static import fp.dynarray;
import fp.dynarray : clear, concatenate, grow, removeLast, reserve, size, slice;
static import fp.pointer;
static import fp.string;
debug static import fp.testing;

@nogc nothrow:


// --- backend types -----------------------------------------------------------

/// An open POSIX descriptor: a socket, or an end of a pipe.
package(bc.http) alias Descriptor = int;

/// One connection's TLS: the session, and the memory BIOs it reads records from and writes them to, which it owns.
package(bc.http) struct Tls {
	SSL* ssl; /// The OpenSSL session.
	BIO* read; /// The memory BIO it reads received records from.
	BIO* write; /// The memory BIO it writes records to send into.
}

/// A host name being resolved on a thread of its own, which shares it; whichever side drops the last reference frees it.
package(bc.http) struct Lookup {
	shared int references; /// The sides still holding it: the exchange, and the resolving thread while it runs.
	fp.pointer.Allocator memory; /// The allocator this block came from, not the freeing thread's.
	Descriptor[2] done = -1; /// The thread writes a byte to `done[1]` once `error` and `found` are set.
	int error; /// What resolving returned: 0 on success.
	core.sys.posix.netdb.addrinfo* found; /// The addresses resolved, which the exchange frees.
	char[256] host = 0; /// The host to resolve, NUL-terminated.
	char[6] port = 0; /// The port to resolve, NUL-terminated.
}

/// A native POSIX exchange: its connection, a copy of the request to send again when redirected, and bytes received but not yet handed over.
package(bc.http) struct Exchange {
	Lookup* lookup; /// The host's resolution while it runs, or null.
	core.sys.posix.netdb.addrinfo* next; /// The address to try if connecting fails.
	Tls tls; /// The connection's TLS, unused for plain `http`.
	fp.dynarray.DynamicArray!char method; /// The request's method, kept to send again when redirected.
	bc.http.headers.Headers headers; /// The request's fields, kept to send again when redirected.
	fp.dynarray.DynamicArray!char payload; /// The request's body, kept to send again when redirected.
	fp.string.String out_; /// The request as written, head and body.
	fp.dynarray.DynamicArray!char wire; /// TLS records waiting to be sent.
	size_t sent; /// Bytes of `out_` sent so far.
	fp.dynarray.DynamicArray!char in_; /// Bytes received and not yet parsed or decoded.
	bc.http.message.Body body; /// Where decoding the response body is.
	fp.dynarray.DynamicArray!char ready; /// Decoded body bytes waiting for `readBody`.
	size_t taken; /// Bytes of `ready` already handed over.
	Descriptor descriptor = -1; /// The connection's socket, or -1 when there is none.
	short events; /// What `descriptor` must be ready for before `advance` can go on.
	bc.http.Phase phase; /// Which step of the exchange it is in.
	bool eof; /// The server has closed its side.
	ubyte redirects; /// Redirects followed so far, at most `maxRedirects`.
	bc.http.Redirect redirect; /// What to do when redirected.
}


// --- backend operations ------------------------------------------------------

/// Releases one reference to `lookup`, freeing it when the last holder drops it.
package(bc.http) void drop(Lookup* lookup) @trusted {
	if (lookup is null) return;
	assert(core.atomic.atomicLoad(lookup.references) > 0, "dropping a lookup no one holds");
	assert(lookup.memory !is null, "lookup does not know its allocator");

	if (core.atomic.atomicOp!"-="(lookup.references, 1) != 0) return;
	foreach (descriptor; lookup.done) {
		if (descriptor >= 0) cast(void) core.sys.posix.unistd.close(descriptor);
	}
	if (lookup.found !is null) core.sys.posix.netdb.freeaddrinfo(lookup.found);
	cast(void) lookup.memory(cast(void*) lookup, 0);
}

/// Resolves `lookup.host` and `lookup.port` with `getaddrinfo`, returning its status code.
package(bc.http) int lookUp(ref Lookup lookup, bc.http.LookupMode mode) @trusted {
	assert(lookup.host[0] != 0, "looking up an empty host");
	assert(lookup.host[$ - 1] == 0, "looking up an unterminated host");
	assert(lookup.found is null, "looking up a host already found");

	core.sys.posix.netdb.addrinfo hints;
	hints.ai_socktype = core.sys.posix.sys.socket.SOCK_STREAM;
	hints.ai_flags = mode == bc.http.LookupMode.numeric ? core.sys.posix.netdb.AI_NUMERICHOST : 0;
	return core.sys.posix.netdb.getaddrinfo(lookup.host.ptr, lookup.port.ptr, &hints, &lookup.found);
}

/// Thread entry point that resolves `lookup`, signals completion on its pipe, and drops its reference.
package(bc.http) void resolveOnThread(Lookup* lookup) @trusted {
	assert(lookup !is null, "DNS lookup handle must not be null");
	assert(lookup.done[1] >= 0, "resolving with no pipe to signal through");

	lookup.error = (*lookup).lookUp(bc.http.LookupMode.resolve);
	immutable char one = 1;
	cast(void) core.sys.posix.unistd.write(lookup.done[1], &one, 1);
	drop(lookup);
}

/// Makes the pipe the resolving thread signals through; false if it cannot.
package(bc.http) bool signalable(ref Lookup lookup) @trusted {
	if (core.sys.posix.unistd.pipe(lookup.done) != 0) return false;
	nonblocking(lookup.done[0]);
	nonblocking(lookup.done[1]);
	return true;
}

/// Closes the socket, drops any lookup, and tears down TLS on `exchange`.
package(bc.http) void disconnect(ref Exchange exchange) {
	if (exchange.descriptor >= 0) cast(void) core.sys.posix.unistd.close(exchange.descriptor);
	exchange.descriptor = -1;
	drop(exchange.lookup);
	exchange.lookup = null;
	exchange.next = null;
	if (exchange.tls.ssl !is null) sslFree(exchange.tls.ssl);
	exchange.tls = Tls.init;
	exchange.wire.clear();

	assert(exchange.descriptor == -1, "socket descriptor must be closed before cleanup");
	assert(exchange.lookup is null, "DNS lookup handle was released before closing");
	assert(exchange.tls.ssl is null, "TLS session must be freed before closing exchange");
}

/// Starts connecting to the first address from `address` that takes a socket, remembering the rest; fails `fetching` if none does.
package(bc.http) void dial(ref bc.http.Fetch fetching, core.sys.posix.netdb.addrinfo* address) @trusted {
	auto exchange = &fetching.exchange;
	for (; address !is null; address = address.ai_next) {
		immutable descriptor = core.sys.posix.sys.socket.socket(address.ai_family, address.ai_socktype, address.ai_protocol);
		if (descriptor < 0) continue;
		nonblocking(descriptor);
		static if (__traits(compiles, core.sys.posix.sys.socket.SO_NOSIGPIPE)) {
			int one = 1;
			cast(void) core.sys.posix.sys.socket.setsockopt(descriptor, core.sys.posix.sys.socket.SOL_SOCKET, core.sys.posix.sys.socket.SO_NOSIGPIPE, &one, one.sizeof);
		}
		if (core.sys.posix.sys.socket.connect(descriptor, address.ai_addr, address.ai_addrlen) == 0 || core.stdc.errno.errno == core.stdc.errno.EINPROGRESS) {
			assert(exchange.descriptor == -1, "dialling over a live connection");
			exchange.descriptor = descriptor;
			exchange.next = address.ai_next;
			exchange.phase = bc.http.Phase.connecting;
			exchange.events = core.sys.posix.poll.POLLOUT;
			return;
		}
		cast(void) core.sys.posix.unistd.close(descriptor);
	}
	fetching.fail(bc.http.Failure.network);
}

/// Sets up TLS for `host`, checking the certificate against it as a name or IP address; fails `fetching` if it cannot.
package(bc.http) bool secure(ref bc.http.Fetch fetching, const(char)* host, bc.http.HostKind kind) @trusted {
	assert(host !is null, "hostname pointer must not be null");
	assert(*host != 0, "securing a connection to no host");
	assert(fetching.exchange.tls.ssl is null, "securing a connection twice");

	auto context = tlsContext();
	if (context is null) {
		fetching.fail(bc.http.Failure.unsupported);
		return false;
	}
	auto tls = &fetching.exchange.tls;
	bool failed = false;
	debug failed = fp.testing.acquisitionRefused();
	tls.ssl = failed ? null : sslNew(context);
	auto read = bioNew(bioSMem());
	auto write = bioNew(bioSMem());
	if (tls.ssl is null || read is null || write is null) {
		if (read !is null) cast(void) bioFree(read);
		if (write !is null) cast(void) bioFree(write);
		fetching.fail(bc.http.Failure.outOfMemory);
		return false;
	}
	sslSetBio(tls.ssl, read, write);
	tls.read = read;
	tls.write = write;
	sslSetConnectState(tls.ssl);
	immutable named = kind == bc.http.HostKind.address
		? x509VerifyParamSet1IpAsc(sslGet0Param(tls.ssl), host) == 1
		: sslCtrl(tls.ssl, sslCtrlSetTlsextHostname, 0, cast(void*) host) == 1 && sslSet1Host(tls.ssl, host) == 1;
	if (!named) fetching.fail(bc.http.Failure.outOfMemory);
	return named;
}

/// Drives `fetching`'s non-blocking state machine as far as possible without waiting.
package(bc.http) void advance(ref bc.http.Fetch fetching) @trusted {
	assert(fetching.validateInvariants, "advance needs a valid fetch");

	scope(exit) assert(fetching.validateInvariants, "advance leaves the fetch valid");

	auto exchange = &fetching.exchange;
	while (fetching.state == bc.http.State.pending || fetching.state == bc.http.State.head) {
		final switch (exchange.phase) {
		case bc.http.Phase.resolving:
			if (!fetching.finishResolving()) return;
			break;
		case bc.http.Phase.connecting:
			if (!fetching.finishConnecting()) return;
			break;
		case bc.http.Phase.handshaking:
			if (!fetching.shakeHands()) return;
			break;
		case bc.http.Phase.sending:
			if (!fetching.transmit()) return;
			exchange.phase = bc.http.Phase.receiving;
			exchange.events = core.sys.posix.poll.POLLIN;
			break;
		case bc.http.Phase.receiving:
			if (!fetching.receive()) return;
			break;
		}
	}
}

/// Waits with `poll` until any fetch in `fetches` is ready or `timeoutMilliseconds` elapses.
package(bc.http) bool waitFor(bc.http.Fetch*[] fetches, int timeoutMilliseconds) @trusted {
	assert(fetches.length <= bc.http.maxWaited, "wait batch size does not exceed maxWaited");

	core.sys.posix.poll.pollfd[bc.http.maxWaited] polled;
	foreach (i, fetching; fetches) {
		if ((fetching.state != bc.http.State.pending && fetching.state != bc.http.State.head) || (*fetching).buffered) return true;
		auto exchange = &fetching.exchange;
		polled[i] = exchange.phase == bc.http.Phase.resolving
			? core.sys.posix.poll.pollfd(exchange.lookup.done[0], core.sys.posix.poll.POLLIN)
			: core.sys.posix.poll.pollfd(exchange.descriptor, exchange.events);
	}
	int ready;
	do ready = core.sys.posix.poll.poll(polled.ptr, cast(core.sys.posix.poll.nfds_t) fetches.length, timeoutMilliseconds);
	while (ready < 0 && core.stdc.errno.errno == core.stdc.errno.EINTR);
	return ready != 0;
}


// --- helpers -----------------------------------------------------------------

// The OpenSSL 3 functions https uses; dub.json links libssl and libcrypto.
extern (C) private {
	struct SSL_METHOD;
	struct SSL_CTX;
	struct SSL;
	struct BIO;
	struct BIO_METHOD;
	struct X509_VERIFY_PARAM;
	pragma(mangle, "TLS_client_method") const(SSL_METHOD)* tlsClientMethod();
	pragma(mangle, "SSL_CTX_new") SSL_CTX* sslCtxNew(const(SSL_METHOD)* method);
	pragma(mangle, "SSL_CTX_free") void sslCtxFree(SSL_CTX* context);
	pragma(mangle, "SSL_CTX_set_default_verify_paths") int sslCtxSetDefaultVerifyPaths(SSL_CTX* context);
	pragma(mangle, "SSL_CTX_set_verify") void sslCtxSetVerify(SSL_CTX* context, int mode, void* callback);
	pragma(mangle, "SSL_new") SSL* sslNew(SSL_CTX* context);
	pragma(mangle, "SSL_free") void sslFree(SSL* ssl);
	pragma(mangle, "SSL_set_bio") void sslSetBio(SSL* ssl, BIO* read, BIO* write);
	pragma(mangle, "SSL_set_connect_state") void sslSetConnectState(SSL* ssl);
	pragma(mangle, "SSL_ctrl") core.stdc.config.c_long sslCtrl(SSL* ssl, int command, core.stdc.config.c_long argument, void* pointer);
	pragma(mangle, "SSL_set1_host") int sslSet1Host(SSL* ssl, const(char)* host);
	pragma(mangle, "SSL_get0_param") X509_VERIFY_PARAM* sslGet0Param(SSL* ssl);
	pragma(mangle, "X509_VERIFY_PARAM_set1_ip_asc") int x509VerifyParamSet1IpAsc(X509_VERIFY_PARAM* parameters, const(char)* address);
	pragma(mangle, "SSL_do_handshake") int sslDoHandshake(SSL* ssl);
	pragma(mangle, "SSL_read") int sslRead(SSL* ssl, void* into, int size);
	pragma(mangle, "SSL_write") int sslWrite(SSL* ssl, const(void)* from, int size);
	pragma(mangle, "SSL_get_error") int sslGetError(const(SSL)* ssl, int result);
	pragma(mangle, "BIO_s_mem") const(BIO_METHOD)* bioSMem();
	pragma(mangle, "BIO_new") BIO* bioNew(const(BIO_METHOD)* method);
	pragma(mangle, "BIO_free") int bioFree(BIO* bio);
	pragma(mangle, "BIO_read") int bioRead(BIO* bio, void* into, int size);
	pragma(mangle, "BIO_write") int bioWrite(BIO* bio, const(void)* from, int size);
	pragma(mangle, "BIO_ctrl_pending") size_t bioCtrlPending(BIO* bio);
	pragma(mangle, "ERR_clear_error") void errClearError();
}

private enum int sslVerifyPeer = 1;
private enum int sslCtrlSetTlsextHostname = 55;
private enum int sslErrorWantRead = 2;
private enum int sslErrorWantWrite = 3;
private enum int sslErrorZeroReturn = 6;

static if (__traits(compiles, core.sys.posix.sys.socket.MSG_NOSIGNAL))
	private enum int sendFlags = core.sys.posix.sys.socket.MSG_NOSIGNAL;
else
	private enum int sendFlags = 0;

private __gshared SSL_CTX* tlsShared;
private __gshared bc.spinlock.SpinLock tlsLock;

// The context every https fetch shares, made on first use, trusting the system's certificates; null if OpenSSL could not make it.
private SSL_CTX* tlsContext() {
	tlsLock.lockForWriting();
	scope(exit) tlsLock.unlockForWriting();
	if (tlsShared is null) {
		bool failed = false;
		debug failed = fp.testing.acquisitionRefused();
		auto context = failed ? null : sslCtxNew(tlsClientMethod());
		if (context is null || sslCtxSetDefaultVerifyPaths(context) != 1) {
			if (context !is null) sslCtxFree(context);
			return null;
		}
		sslCtxSetVerify(context, sslVerifyPeer, null);
		tlsShared = context;
	}

	assert(tlsLock.isLockedForWriting, "TLS context read outside its lock");
	return tlsShared;
}

private void nonblocking(Descriptor descriptor) @trusted {
	assert(descriptor >= 0, "making no descriptor nonblocking");

	cast(void) core.sys.posix.fcntl.fcntl(descriptor, core.sys.posix.fcntl.F_SETFD, core.sys.posix.fcntl.FD_CLOEXEC);
	cast(void) core.sys.posix.fcntl.fcntl(descriptor, core.sys.posix.fcntl.F_SETFL, core.sys.posix.fcntl.fcntl(descriptor, core.sys.posix.fcntl.F_GETFL) | core.sys.posix.fcntl.O_NONBLOCK);

	assert((core.sys.posix.fcntl.fcntl(descriptor, core.sys.posix.fcntl.F_GETFL) & core.sys.posix.fcntl.O_NONBLOCK) != 0, "descriptor would still block");
}

private bool wouldBlock() {
	return core.stdc.errno.errno == core.stdc.errno.EAGAIN || core.stdc.errno.errno == core.stdc.errno.EWOULDBLOCK;
}

// Sends what is left of the request, or of TLS's records; false until all is sent, having set `events` or failed `fetching`.
private bool transmit(ref bc.http.Fetch fetching) @trusted {
	auto exchange = &fetching.exchange;
	auto bytes = exchange.tls.ssl !is null ? exchange.wire.slice : fp.string.slice(exchange.out_);
	immutable total = bytes.length;
	while (exchange.sent < total) {
		immutable wrote = core.sys.posix.sys.socket.send(exchange.descriptor, bytes.ptr + exchange.sent, total - exchange.sent, sendFlags);
		if (wrote < 0 && core.stdc.errno.errno == core.stdc.errno.EINTR) continue;
		if (wrote < 0 && wouldBlock()) {
			exchange.events = core.sys.posix.poll.POLLOUT;
			return false;
		}
		if (wrote <= 0) {
			fetching.fail(bc.http.Failure.network);
			return false;
		}
		exchange.sent += wrote;
		assert(exchange.sent <= total, "sent more than the request holds");
	}
	if (exchange.tls.ssl !is null) {
		exchange.wire.clear();
		exchange.sent = 0;
	}

	assert(exchange.tls.ssl !is null || exchange.sent == total, "plain request reported sent with bytes left");
	return true;
}

// Moves the records TLS has written into `wire`, to be sent; false if an allocation was refused.
private bool seal(ref Exchange exchange) @trusted {
	assert(exchange.tls.write !is null, "sealing with no TLS");

	for (size_t pending; (pending = bioCtrlPending(exchange.tls.write)) > 0;) {
		assert(pending <= int.max, "more TLS records pending than one read takes");
		immutable at = exchange.wire.size;
		if (exchange.wire.grow(pending) is null) return false;
		immutable read = bioRead(exchange.tls.write, exchange.wire.ptr + at, cast(int) pending);
		assert(read == pending, "TLS gave fewer record bytes than it had pending");
	}
	return true;
}

// Has TLS seal the whole request into `wire`; false, having failed `fetching`, if it cannot.
private bool encrypt(ref bc.http.Fetch fetching) @trusted {
	auto exchange = &fetching.exchange;
	auto plain = fp.string.slice(exchange.out_);
	immutable total = plain.length;
	for (size_t at = 0; at < total;) {
		immutable piece = total - at < (1 << 14) ? total - at : 1 << 14;
		errClearError();
		bool failed = false;
		debug failed = fp.testing.acquisitionRefused();
		immutable wrote = failed ? -1 : sslWrite(exchange.tls.ssl, plain.ptr + at, cast(int) piece);
		if (wrote <= 0) {
			fetching.fail(bc.http.Failure.network);
			return false;
		}
		assert(wrote <= piece, "TLS took more than it was given");
		at += wrote;
		if (!(*exchange).seal()) {
			fetching.fail(bc.http.Failure.outOfMemory);
			return false;
		}
	}
	return true;
}

// Moves the bytes the socket has into TLS's read BIO; on `Pulled.later` it has set `events`, and on `Pulled.broken` failed `fetching`.
private bc.http.Pulled pull(ref bc.http.Fetch fetching) @trusted {
	auto exchange = &fetching.exchange;
	char[1 << 14] bytes = void;
	ptrdiff_t got;
	do got = core.sys.posix.sys.socket.recv(exchange.descriptor, bytes.ptr, bytes.length, 0);
	while (got < 0 && core.stdc.errno.errno == core.stdc.errno.EINTR);
	if (got < 0 && wouldBlock()) {
		exchange.events = core.sys.posix.poll.POLLIN;
		return bc.http.Pulled.later;
	}
	if (got == 0) return bc.http.Pulled.end;
	if (got < 0) {
		fetching.fail(bc.http.Failure.network);
		return bc.http.Pulled.broken;
	}
	assert(got <= bytes.length, "received more than the buffer holds");
	bool failed = false;
	debug failed = fp.testing.acquisitionRefused();
	if (failed || bioWrite(exchange.tls.read, bytes.ptr, cast(int) got) != got) {
		fetching.fail(bc.http.Failure.outOfMemory);
		return bc.http.Pulled.broken;
	}
	return bc.http.Pulled.some;
}

private bool finishResolving(ref bc.http.Fetch fetching) @trusted {
	auto exchange = &fetching.exchange;
	assert(exchange.phase == bc.http.Phase.resolving, "exchange must be in resolving phase");
	assert(exchange.lookup !is null, "resolving exchange must hold a DNS lookup handle");
	assert(exchange.lookup.done[0] >= 0, "finishing a lookup that is not running");

	char one;
	ptrdiff_t got;
	do got = core.sys.posix.unistd.read(exchange.lookup.done[0], &one, 1);
	while (got < 0 && core.stdc.errno.errno == core.stdc.errno.EINTR);
	if (got <= 0) return false;
	if (exchange.lookup.error != 0) {
		fetching.fail(bc.http.Failure.network);
		return false;
	}
	fetching.dial(exchange.lookup.found);
	return true;
}

private bool finishConnecting(ref bc.http.Fetch fetching) @trusted {
	auto exchange = &fetching.exchange;
	assert(exchange.phase == bc.http.Phase.connecting, "exchange must be in connecting phase");
	assert(exchange.descriptor >= 0, "finishing a connection that is not being made");

	core.sys.posix.poll.pollfd watched = {exchange.descriptor, core.sys.posix.poll.POLLOUT};
	if (core.sys.posix.poll.poll(&watched, 1, 0) <= 0) return false;
	int error = 0;
	core.sys.posix.sys.socket.socklen_t errorSize = error.sizeof;
	if (core.sys.posix.sys.socket.getsockopt(exchange.descriptor, core.sys.posix.sys.socket.SOL_SOCKET, core.sys.posix.sys.socket.SO_ERROR, &error, &errorSize) != 0 || error != 0) {
		cast(void) core.sys.posix.unistd.close(exchange.descriptor);
		exchange.descriptor = -1;
		fetching.dial(exchange.next);
		return true;
	}
	drop(exchange.lookup);
	exchange.lookup = null;
	exchange.next = null;
	exchange.phase = exchange.tls.ssl !is null ? bc.http.Phase.handshaking : bc.http.Phase.sending;

	assert(exchange.sent == 0, "connected with part of the request already sent");
	return true;
}

private bool shakeHands(ref bc.http.Fetch fetching) @trusted {
	auto exchange = &fetching.exchange;
	assert(exchange.phase == bc.http.Phase.handshaking, "exchange must be in TLS handshaking phase");
	assert(exchange.tls.ssl !is null, "handshake with no TLS");

	errClearError();
	immutable result = sslDoHandshake(exchange.tls.ssl);
	if (!(*exchange).seal()) {
		fetching.fail(bc.http.Failure.outOfMemory);
		return false;
	}
	if (!fetching.transmit()) return false;
	if (result == 1) {
		if (!fetching.encrypt()) return false;
		exchange.phase = bc.http.Phase.sending;
		return true;
	}
	immutable error = sslGetError(exchange.tls.ssl, result);
	if (error == sslErrorWantWrite) return true;
	if (error != sslErrorWantRead) {
		fetching.fail(bc.http.Failure.network);
		return false;
	}
	final switch (fetching.pull()) {
	case bc.http.Pulled.some:
		return true;
	case bc.http.Pulled.end:
		fetching.fail(bc.http.Failure.network);
		return false;
	case bc.http.Pulled.later, bc.http.Pulled.broken:
		return false;
	}
}

// Reads up to `chunk` decrypted bytes onto `exchange.in_`.
private bc.http.ReceiveStatus receiveEncrypted(ref bc.http.Fetch fetching, size_t chunk) @trusted {
	auto exchange = &fetching.exchange;
	assert(chunk <= int.max, "TLS read/write chunk size fits in a C int");
	assert(exchange.in_.size >= chunk, "no room made for what TLS reads");

	immutable kept = exchange.in_.size - chunk;
	errClearError();
	immutable result = sslRead(exchange.tls.ssl, exchange.in_.ptr + kept, cast(int) chunk);
	assert(result <= cast(int) chunk, "TLS read more than there was room for");
	cast(void) exchange.in_.removeLast(chunk - (result > 0 ? result : 0));
	// TLS may owe the server records even while reading, such as an answer to a request to renegotiate.
	if (!(*exchange).seal()) {
		fetching.fail(bc.http.Failure.outOfMemory);
		return bc.http.ReceiveStatus.stopped;
	}
	if (exchange.wire.size && !fetching.transmit()) return bc.http.ReceiveStatus.stopped;
	if (result > 0) return bc.http.ReceiveStatus.data;
	immutable error = sslGetError(exchange.tls.ssl, result);
	if (error == sslErrorZeroReturn) {
		exchange.eof = true;
		return bc.http.ReceiveStatus.data;
	}
	if (error == sslErrorWantWrite) return bc.http.ReceiveStatus.stopped;
	if (error != sslErrorWantRead) {
		fetching.fail(bc.http.Failure.network);
		return bc.http.ReceiveStatus.stopped;
	}
	final switch (fetching.pull()) {
	case bc.http.Pulled.some:
		return bc.http.ReceiveStatus.again;
	case bc.http.Pulled.end:
		exchange.eof = true;
		return bc.http.ReceiveStatus.data;
	case bc.http.Pulled.later, bc.http.Pulled.broken:
		return bc.http.ReceiveStatus.stopped;
	}
}

// Reads up to `chunk` bytes off the socket onto `exchange.in_`.
private bc.http.ReceiveStatus receivePlain(ref bc.http.Fetch fetching, size_t chunk) @trusted {
	auto exchange = &fetching.exchange;
	assert(exchange.in_.size >= chunk, "input buffer has enough bytes for chunk");
	assert(exchange.descriptor >= 0, "receiving with no connection");

	immutable kept = exchange.in_.size - chunk;
	ptrdiff_t got;
	do got = core.sys.posix.sys.socket.recv(exchange.descriptor, exchange.in_.ptr + kept, chunk, 0);
	while (got < 0 && core.stdc.errno.errno == core.stdc.errno.EINTR);
	assert(got <= cast(ptrdiff_t) chunk, "received more than there was room for");
	cast(void) exchange.in_.removeLast(chunk - (got > 0 ? got : 0));
	if (got < 0 && wouldBlock()) {
		exchange.events = core.sys.posix.poll.POLLIN;
		return bc.http.ReceiveStatus.stopped;
	}
	if (got < 0) {
		fetching.fail(bc.http.Failure.network);
		return bc.http.ReceiveStatus.stopped;
	}
	if (got == 0) exchange.eof = true;
	return bc.http.ReceiveStatus.data;
}

private bool receive(ref bc.http.Fetch fetching) @trusted {
	auto exchange = &fetching.exchange;
	assert(exchange.phase == bc.http.Phase.receiving, "receiving before the request was sent");

	if (fetching.buffered >= bc.http.maxReady) return false;
	enum size_t chunk = 1 << 14;
	immutable before = exchange.in_.size;
	if (exchange.in_.grow(chunk) is null) {
		fetching.fail(bc.http.Failure.outOfMemory);
		return false;
	}
	immutable status = exchange.tls.ssl !is null ? fetching.receiveEncrypted(chunk) : fetching.receivePlain(chunk);
	if (status == bc.http.ReceiveStatus.stopped) return false;
	assert(exchange.in_.size <= before + chunk, "received more than one chunk");
	if (status == bc.http.ReceiveStatus.data) fetching.digest();
	return true;
}


// --- test server -------------------------------------------------------------

version (unittest) {
	static import core.stdc.signal;
	static import core.sys.posix.netinet.in_;
	static import core.sys.posix.signal;

	/// A one-thread loopback server for the tests: it answers each connection with the next of its responses, then closes it.
	package(bc.http) struct Server {
		Descriptor listener = -1;
		Descriptor client = -1;
		ushort port;
		size_t served;
		fp.dynarray.DynamicArray!char request; // the last request received, whole
		char[64] url = 0;
		SSL_CTX* tls; // for an https server, made by `listenTls`
		SSL* session;
		bool truncate; // hang up without TLS's close_notify, as a connection cut short does
	}

	// What a test https server needs of OpenSSL beyond what the client uses.
	extern (C) private {
		struct X509;
		struct X509_STORE;
		struct EVP_PKEY;
		pragma(mangle, "TLS_server_method") const(SSL_METHOD)* tlsServerMethod();
		pragma(mangle, "BIO_new_mem_buf") BIO* bioNewMemBuf(const(void)* bytes, int size);
		pragma(mangle, "PEM_read_bio_X509") X509* pemReadBioX509(BIO* bio, X509** into, void* password, void* context);
		pragma(mangle, "PEM_read_bio_PrivateKey") EVP_PKEY* pemReadBioPrivateKey(BIO* bio, EVP_PKEY** into, void* password, void* context);
		pragma(mangle, "X509_free") void x509Free(X509* certificate);
		pragma(mangle, "EVP_PKEY_free") void evpPkeyFree(EVP_PKEY* key);
		pragma(mangle, "SSL_CTX_use_certificate") int sslCtxUseCertificate(SSL_CTX* context, X509* certificate);
		pragma(mangle, "SSL_CTX_use_PrivateKey") int sslCtxUsePrivateKey(SSL_CTX* context, EVP_PKEY* key);
		pragma(mangle, "SSL_CTX_get_cert_store") X509_STORE* sslCtxGetCertStore(const(SSL_CTX)* context);
		pragma(mangle, "X509_STORE_add_cert") int x509StoreAddCert(X509_STORE* store, X509* certificate);
		pragma(mangle, "SSL_set_fd") int sslSetFd(SSL* ssl, int descriptor);
		pragma(mangle, "SSL_set_accept_state") void sslSetAcceptState(SSL* ssl);
		pragma(mangle, "SSL_shutdown") int sslShutdown(SSL* ssl);
		pragma(mangle, "SSL_CTX_ctrl") core.stdc.config.c_long sslCtxCtrl(SSL_CTX* context, int command, core.stdc.config.c_long argument, void* pointer);
		pragma(mangle, "SSL_renegotiate") int sslRenegotiate(SSL* ssl);
	}

	/// Holds an https server to TLS 1.2, the last version in which a server may ask the client to renegotiate.
	package(bc.http) void limitToTls12(ref Server server) @trusted {
		assert(server.tls !is null, "limiting the TLS version of a plain server");

		enum int setMaximumVersion = 124;
		enum int tls12 = 0x0303;
		assert(sslCtxCtrl(server.tls, setMaximumVersion, tls12, null) == 1, "the server speaks at most TLS 1.2");
	}

	/// Finishes the server's side of the handshake, then asks the client to renegotiate, which it must answer while reading.
	package(bc.http) void requestRenegotiation(ref Server server) @trusted {
		assert(server.session !is null, "requesting renegotiation with no TLS session");

		bool finished = false;
		foreach (_; 0 .. 10_000) {
			finished = sslDoHandshake(server.session) == 1;
			if (finished) break;
		}
		assert(finished, "the server finished its handshake");
		assert(sslRenegotiate(server.session) == 1, "the server scheduled a renegotiation");
		// It sends its request, then waits on the client's answer, which no one reads.
		cast(void) sslDoHandshake(server.session);
	}

	private X509* certificate(const(char)[] pem) @trusted {
		auto bio = bioNewMemBuf(pem.ptr, cast(int) pem.length);
		scope(exit) cast(void) bioFree(bio);
		auto loaded = pemReadBioX509(bio, null, null, null);

		assert(loaded !is null, "parsed X.509 certificate must not be null");
		return loaded;
	}

	private __gshared bool trusting;

	// Has every https fetch trust `trustedPem` and `otherPem`, as if a CA had issued them.
	private void trustTestCertificates() @trusted {
		if (trusting) return;
		trusting = true;
		foreach (pem; [bc.http.trustedPem, bc.http.otherPem]) {
			auto presented = certificate(pem);
			assert(x509StoreAddCert(sslCtxGetCertStore(tlsContext()), presented) == 1, "test certificate was added to TLS trust store");
			x509Free(presented);
		}
	}

	/// Starts a loopback HTTP server on an ephemeral port.
	package(bc.http) Server listen() @trusted {
		Server server;
		server.listener = core.sys.posix.sys.socket.socket(core.sys.posix.sys.socket.AF_INET, core.sys.posix.sys.socket.SOCK_STREAM, 0);
		assert(server.listener >= 0, "test server listener socket was created");
		core.sys.posix.netinet.in_.sockaddr_in address;
		address.sin_family = core.sys.posix.sys.socket.AF_INET;
		address.sin_addr.s_addr = core.sys.posix.netinet.in_.htonl(core.sys.posix.netinet.in_.INADDR_LOOPBACK);
		assert(core.sys.posix.sys.socket.bind(server.listener, cast(core.sys.posix.sys.socket.sockaddr*) &address, address.sizeof) == 0, "test server bound listener socket");
		assert(core.sys.posix.sys.socket.listen(server.listener, 8) == 0, "test server started listening");
		core.sys.posix.sys.socket.socklen_t addressSize = address.sizeof;
		assert(core.sys.posix.sys.socket.getsockname(server.listener, cast(core.sys.posix.sys.socket.sockaddr*) &address, &addressSize) == 0, "test server queried bound port");
		server.port = core.sys.posix.netinet.in_.ntohs(address.sin_port);
		cast(void) core.sys.posix.fcntl.fcntl(server.listener, core.sys.posix.fcntl.F_SETFL, core.sys.posix.fcntl.O_NONBLOCK);

		// Room up front, so tests failing the client's allocations in turn never fail the server's instead.
		assert(server.request.reserve(1 << 16) !is null, "test server reserved request buffer");
		return server;
	}

	/// Starts a loopback HTTPS server presenting the certificate and key in `pem`.
	package(bc.http) Server listenTls(const(char)[] pem) @trusted {
		// The test server writes through sslSetFd, so a client hanging up mid-handshake must not kill the tests.
		cast(void) core.stdc.signal.signal(core.sys.posix.signal.SIGPIPE, core.stdc.signal.SIG_IGN);
		trustTestCertificates();
		auto server = listen();
		server.tls = sslCtxNew(tlsServerMethod());
		auto presented = certificate(pem);
		scope(exit) x509Free(presented);
		auto bio = bioNewMemBuf(pem.ptr, cast(int) pem.length);
		scope(exit) cast(void) bioFree(bio);
		auto key = pemReadBioPrivateKey(bio, null, null, null);
		scope(exit) evpPkeyFree(key);

		assert(server.tls !is null, "test server created TLS context");
		assert(sslCtxUseCertificate(server.tls, presented) == 1, "test server loaded TLS certificate");
		assert(sslCtxUsePrivateKey(server.tls, key) == 1, "test server loaded TLS private key");
		return server;
	}

	// Ends the connection to the client.
	private void hangUp(ref Server server) {
		if (server.session !is null) {
			if (!server.truncate) cast(void) sslShutdown(server.session);
			sslFree(server.session);
		}
		server.session = null;
		cast(void) core.sys.posix.unistd.close(server.client);
		server.client = -1;
	}

	/// Closes the test server and releases its sockets and TLS context.
	package(bc.http) void close(ref Server server) {
		if (server.client >= 0) server.hangUp();
		cast(void) core.sys.posix.unistd.close(server.listener);
		fp.dynarray.free(server.request);
		if (server.tls !is null) sslCtxFree(server.tls);
	}

	/// Accepts, reads a whole request, and answers it with `responses[server.served]`, as far as it can without waiting.
	package(bc.http) void step(ref Server server, const(char[])[] responses) @trusted {
		if (server.client < 0) {
			if (server.served == responses.length) return;
			server.client = core.sys.posix.sys.socket.accept(server.listener, null, null);
			if (server.client < 0) return;
			cast(void) core.sys.posix.fcntl.fcntl(server.client, core.sys.posix.fcntl.F_SETFL, core.sys.posix.fcntl.O_NONBLOCK);
			server.request.clear();
			if (server.tls !is null) {
				server.session = sslNew(server.tls);
				assert(server.session !is null, "test server created TLS session");
				assert(sslSetFd(server.session, server.client) == 1, "test server attached socket to TLS session");
				sslSetAcceptState(server.session);
			}
		}
		char[4096] buffer;
		ptrdiff_t got;
		if (server.session !is null) {
			got = sslRead(server.session, buffer.ptr, buffer.length);
			immutable error = sslGetError(server.session, cast(int) got);
			if (got <= 0 && error != sslErrorWantRead && error != sslErrorWantWrite) {
				// The client refused the handshake, as the tests of bad certificates expect.
				++server.served;
				return server.hangUp();
			}
		} else got = core.sys.posix.sys.socket.recv(server.client, buffer.ptr, buffer.length, 0);
		if (got > 0) assert(server.request.concatenate(buffer[0 .. got]), "test server appended received request bytes");
		auto text = server.request.slice;
		size_t end = 0;
		while (end + 4 <= text.length && text[end .. end + 4] != "\r\n\r\n") ++end;
		if (end + 4 > text.length) return;
		size_t bodySize = 0;
		static immutable field = "\r\nContent-Length: ";
		immutable named = fp.string.find(text[0 .. end], field);
		if (named != fp.pointer.notFound) {
			for (size_t at = named + field.length; at < end && text[at] >= '0' && text[at] <= '9'; ++at) bodySize = bodySize * 10 + (text[at] - '0');
		}
		if (text.length < end + 4 + bodySize) return;
		const(char)[] response = responses[server.served++];
		// Blocking while it answers, so a full socket buffer makes the server wait rather than fail.
		cast(void) core.sys.posix.fcntl.fcntl(server.client, core.sys.posix.fcntl.F_SETFL, 0);
		while (response.length) {
			immutable wrote = server.session !is null
				? sslWrite(server.session, response.ptr, cast(int) response.length)
				: core.sys.posix.sys.socket.send(server.client, response.ptr, response.length, 0);
			assert(wrote > 0, "test server wrote response bytes to socket");
			response = response[wrote .. $];
		}
		server.hangUp();
	}

	/// Accepts the connection the client has started, waiting for it.
	package(bc.http) void acceptClient(ref Server server) @trusted {
		core.sys.posix.poll.pollfd watched = {server.listener, core.sys.posix.poll.POLLIN};
		assert(core.sys.posix.poll.poll(&watched, 1, 5000) == 1, "test server listener became readable within timeout");
		server.client = core.sys.posix.sys.socket.accept(server.listener, null, null);

		assert(server.client >= 0, "test server accepted client socket");
	}

	/// Hangs up on the client, with a reset or gracefully after draining what it sent.
	package(bc.http) void cutOff(ref Server server, bc.http.CloseMode mode) @trusted {
		if (mode == bc.http.CloseMode.reset) {
			core.sys.posix.sys.socket.linger linger = {l_onoff: 1, l_linger: 0};
			assert(core.sys.posix.sys.socket.setsockopt(server.client, core.sys.posix.sys.socket.SOL_SOCKET, core.sys.posix.sys.socket.SO_LINGER, &linger, linger.sizeof) == 0, "test server set SO_LINGER for reset close");
		} else {
			char[4096] buffer;
			cast(void) core.sys.posix.fcntl.fcntl(server.client, core.sys.posix.fcntl.F_SETFL, core.sys.posix.fcntl.O_NONBLOCK);
			while (core.sys.posix.sys.socket.recv(server.client, buffer.ptr, buffer.length, 0) > 0) {}
		}
		// Cut off, a TLS session says no goodbye, as a dropped connection would not.
		if (server.session !is null) sslFree(server.session);
		server.session = null;
		cast(void) core.sys.posix.unistd.close(server.client);
		server.client = -1;
	}

	/// Drops the context https fetches share, and the tests' trust in it, so the next fetch makes it afresh.
	package(bc.http) void forgetTls() {
		if (tlsShared !is null) sslCtxFree(tlsShared);
		tlsShared = null;
		trusting = false;
	}

	/// Whether `exchange` has sent its TLS client hello and waits on the server's answer.
	package(bc.http) bool helloSent(ref const Exchange exchange) {
		return exchange.phase == bc.http.Phase.handshaking && exchange.events == core.sys.posix.poll.POLLIN;
	}

	/// An address no socket connects to, too short to be one.
	package(bc.http) core.sys.posix.netdb.addrinfo unusableAddress(ref ubyte[16] storage) @trusted {
		core.sys.posix.netdb.addrinfo address = {
			ai_family: core.sys.posix.sys.socket.AF_INET,
			ai_socktype: core.sys.posix.sys.socket.SOCK_STREAM,
			ai_addr: cast(core.sys.posix.sys.socket.sockaddr*) storage.ptr,
			ai_addrlen: 1,
		};
		return address;
	}
}
