/// Windows Winsock, DNS thread, and SChannel TLS backend for `bc.http`.
module bc.http.windows;

version (Windows):

static import bc.http;
import bc.http : buffered, digest, fail, validateInvariants;
static import bc.http.headers;
static import bc.http.message;
static import bc.spinlock;
import bc.spinlock : lockForWriting, unlockForWriting;
static import core.atomic;
static import core.stdc.string;
static import fp.dynarray;
import fp.dynarray : clear, concatenate, grow, pushBack, removeLast, removeRange, reserve, size, slice;
static import fp.lifecycle;
static import fp.pointer;
static import fp.string;
static import fp.string.utf;
debug static import fp.testing;
static import std.typecons;

@nogc nothrow:


// --- backend types -----------------------------------------------------------

/// A Winsock socket, Winsock's `SOCKET`.
package(bc.http) alias Socket = size_t;

/// Winsock `ADDRINFOA` layout.
package(bc.http) struct AddressInfo {
	int flags; /// `ai_flags`.
	int family; /// `ai_family`.
	int socketType; /// `ai_socktype`.
	int protocol; /// `ai_protocol`.
	size_t addressSize; /// `ai_addrlen`.
	char* canonicalName; /// `ai_canonname`.
	void* address; /// `ai_addr`.
	AddressInfo* next; /// `ai_next`.
}

/// One TLS session run over buffers: records received wait in `records` until read, and what it writes goes where its caller says.
package(bc.http) struct Tls {
	SecHandle context; /// The SChannel security context.
	bool live; /// `context` holds a session, to be deleted.
	bool done; /// The handshake has finished, and not been reopened since.
	StreamSizes sizes; /// The record header, trailer and largest message sizes, once the handshake has finished.
	fp.dynarray.DynamicArray!char records; /// Records received and not yet read.
	fp.dynarray.DynamicArray!wchar name; /// The host the certificate must name; empty for a server, or a connection without TLS.
	bool address; /// `name` is an IP address, which is not sent as the server's name.
}

/// A host name being resolved on a thread of its own, which shares it; whichever side drops the last reference frees it.
package(bc.http) struct Lookup {
	shared int references; /// The sides still holding it: the exchange, and the resolving thread while it runs.
	fp.pointer.Allocator memory; /// The allocator this block came from, not the freeing thread's.
	void* done; /// An event the thread sets once `error` and `found` are.
	int error; /// What resolving returned: 0 on success.
	AddressInfo* found; /// The addresses resolved, which the exchange frees.
	char[256] host = 0; /// The host to resolve, NUL-terminated.
	char[6] port = 0; /// The port to resolve, NUL-terminated.
}

/// A native Windows exchange: its connection and readiness event, a copy of the request to send again when redirected, and bytes not yet handed over.
package(bc.http) struct Exchange {
	Socket descriptor = invalidSocket; /// The connection's socket, or `invalidSocket` when there is none.
	void* event; /// The event Winsock signals when the socket is ready.
	Lookup* lookup; /// The host's resolution while it runs, or null.
	AddressInfo* next; /// The address to try if connecting fails.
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
	if (lookup.done !is null) cast(void) CloseHandle(lookup.done);
	if (lookup.found !is null) freeaddrinfo(lookup.found);
	cast(void) lookup.memory(cast(void*) lookup, 0);
}

/// Resolves `lookup.host` and `lookup.port` with `getaddrinfo`, returning its status code.
package(bc.http) int lookUp(ref Lookup lookup, bc.http.LookupMode mode) @trusted {
	assert(lookup.host[0] != 0, "looking up an empty host");
	assert(lookup.host[$ - 1] == 0, "looking up an unterminated host");
	assert(lookup.found is null, "looking up a host already found");

	if (!startWinsock()) return -1;
	AddressInfo hints;
	hints.socketType = 1;
	hints.flags = mode == bc.http.LookupMode.numeric ? 4 : 0;
	return getaddrinfo(lookup.host.ptr, lookup.port.ptr, &hints, &lookup.found);
}

/// Thread entry point that resolves `lookup`, signals completion on its event, and drops its reference.
package(bc.http) void resolveOnThread(Lookup* lookup) @trusted {
	assert(lookup !is null, "DNS lookup handle must not be null");
	assert(lookup.done !is null, "lookup completion semaphore must be initialized");

	lookup.error = (*lookup).lookUp(bc.http.LookupMode.resolve);
	cast(void) SetEvent(lookup.done);
	drop(lookup);
}

/// Makes the event the resolving thread sets; false if it cannot.
package(bc.http) bool signalable(ref Lookup lookup) @trusted {
	assert(lookup.done is null, "lookup completion semaphore was already released");

	lookup.done = CreateEventW(null, true, false, null);
	return lookup.done !is null;
}

/// Closes the socket, drops any lookup, and tears down TLS on `exchange`.
package(bc.http) void disconnect(ref Exchange exchange) {
	exchange.hangUp();
	drop(exchange.lookup);
	exchange.lookup = null;
	exchange.next = null;
	exchange.tls.end();
	exchange.wire.clear();

	assert(exchange.descriptor == invalidSocket, "socket handle must be closed before cleanup");
	assert(exchange.lookup is null, "DNS lookup handle was released before closing");
	assert(!exchange.tls.live, "TLS session must be closed before cleanup");
}

/// Starts connecting to the first address from `address` that takes a socket, remembering the rest; fails `fetching` if none does.
package(bc.http) void dial(ref bc.http.Fetch fetching, AddressInfo* address) @trusted {
	auto exchange = &fetching.exchange;
	assert(exchange.descriptor == invalidSocket, "dialling over a live connection");

	for (; address !is null; address = address.next) {
		immutable connection = socket(address.family, address.socketType, address.protocol);
		if (connection == invalidSocket) continue;
		// Selecting events also makes the socket nonblocking.
		bool failed = false;
		debug failed = fp.testing.acquisitionRefused();
		auto event = failed ? null : CreateEventW(null, true, false, null);
		if (event is null) {
			cast(void) closesocket(connection);
			return fetching.fail(bc.http.Failure.outOfMemory);
		}
		exchange.descriptor = connection;
		exchange.event = event;
		if (WSAEventSelect(connection, event, fdRead | fdWrite | fdConnect | fdClose) == 0) {
			immutable at = connectSocket(connection, address.address, cast(int) address.addressSize) == 0;
			if (at || WSAGetLastError() == wsaeWouldBlock) {
				exchange.next = address.next;
				exchange.phase = bc.http.Phase.connecting;
				if (at) (*exchange).connected();
				return;
			}
		}
		(*exchange).hangUp();
	}
	fetching.fail(bc.http.Failure.network);
}

/// Sets up TLS for `host`, checking the certificate against it as a name or IP address; fails `fetching` if it cannot.
package(bc.http) bool secure(ref bc.http.Fetch fetching, const(char)* host, bc.http.HostKind kind) @trusted {
	assert(host !is null, "hostname pointer must not be null");
	assert(*host != 0, "hostname must not be empty");
	assert(fetching.exchange.tls.name.isNull, "securing a connection twice");

	if (tlsCredentials() is null) {
		fetching.fail(bc.http.Failure.unsupported);
		return false;
	}
	auto tls = &fetching.exchange.tls;
	std.typecons.Nullable!(fp.dynarray.DynamicArray!wchar) wide;
	wide = fp.string.utf.utf16(host[0 .. core.stdc.string.strlen(host)]);
	if (wide.isNull) {
		fetching.fail(bc.http.Failure.outOfMemory);
		return false;
	}
	tls.name = wide.get;
	tls.address = kind == bc.http.HostKind.address;
	return true;
}

/// Drives `fetching`'s non-blocking state machine as far as possible without waiting.
package(bc.http) void advance(ref bc.http.Fetch fetching) @trusted {
	assert(fetching.validateInvariants, "advance needs a valid fetch");

	scope(exit) assert(fetching.validateInvariants, "advance leaves the fetch valid");

	auto exchange = &fetching.exchange;
	// Reset before trying anything, unless the read buffer is already full and nothing will be read.
	if (exchange.event !is null && !(exchange.phase == bc.http.Phase.receiving && fetching.buffered >= bc.http.maxReady)) cast(void) ResetEvent(exchange.event);
	while (fetching.state == bc.http.State.pending || fetching.state == bc.http.State.head) {
		final switch (exchange.phase) {
		case bc.http.Phase.resolving:
			if (WaitForSingleObject(exchange.lookup.done, 0) != waitObject0) return;
			if (exchange.lookup.error != 0) return fetching.fail(bc.http.Failure.network);
			fetching.dial(exchange.lookup.found);
			break;
		case bc.http.Phase.connecting:
			if (!fetching.finishConnecting()) return;
			break;
		case bc.http.Phase.handshaking:
			if (!fetching.finishHandshaking()) return;
			break;
		case bc.http.Phase.sending:
			if (!fetching.transmit()) return;
			exchange.phase = bc.http.Phase.receiving;
			break;
		case bc.http.Phase.receiving:
			if (fetching.buffered >= bc.http.maxReady) return;
			immutable status = !exchange.tls.name.isNull ? fetching.receiveEncrypted() : fetching.receivePlain();
			if (status == bc.http.ReceiveStatus.stopped) return;
			if (status == bc.http.ReceiveStatus.data) fetching.digest();
			break;
		}
	}
}

/// Waits with `WaitForMultipleObjects` until any fetch in `fetches` is ready or `timeoutMilliseconds` elapses.
package(bc.http) bool waitFor(bc.http.Fetch*[] fetches, int timeoutMilliseconds) @trusted {
	static assert(bc.http.maxWaited <= 64, "WaitForMultipleObjects waits on at most 64 handles");
	assert(fetches.length <= bc.http.maxWaited, "wait batch size does not exceed maxWaited");

	void*[bc.http.maxWaited] handles;
	foreach (i, fetching; fetches) {
		if ((fetching.state != bc.http.State.pending && fetching.state != bc.http.State.head) || (*fetching).buffered) return true;
		handles[i] = fetching.exchange.phase == bc.http.Phase.resolving ? fetching.exchange.lookup.done : fetching.exchange.event;
	}
	immutable limit = timeoutMilliseconds < 0 ? infinite : cast(uint) timeoutMilliseconds;
	if (fetches.length == 0) {
		Sleep(limit);
		return false;
	}
	return WaitForMultipleObjects(cast(uint) fetches.length, handles.ptr, false, limit) != waitTimeout;
}


// --- helpers -----------------------------------------------------------------

private enum TlsRole : ubyte { client, server }
private enum HandshakeMode : ubyte { initial, reopened }

// Winsock's FD_ event flags, each derived from the bit position its error sits at in `NetworkEvents.errors`.
private enum int fdReadBit = 0, fdWriteBit = 1, fdConnectBit = 4, fdCloseBit = 5;
private enum int fdRead = 1 << fdReadBit, fdWrite = 1 << fdWriteBit, fdConnect = 1 << fdConnectBit, fdClose = 1 << fdCloseBit;
private enum int networkEventCount = 10;

// The Winsock, SSPI and CryptoAPI functions the native backend uses; dub.json links ws2_32, secur32 and crypt32.
private extern (Windows) {
	struct NetworkEvents {
		int happened;
		int[networkEventCount] errors;
		static assert(fdCloseBit < networkEventCount, "every FD_ bit indexes errors");
	}

	int WSAStartup(ushort requested, void* data);
	int WSAGetLastError();
	Socket socket(int family, int type, int protocol);
	pragma(mangle, "connect") int connectSocket(Socket handle, const(void)* address, int size);
	int send(Socket handle, const(void)* from, int size, int flags);
	int recv(Socket handle, void* into, int size, int flags);
	int closesocket(Socket handle);
	int getaddrinfo(const(char)* host, const(char)* port, const(AddressInfo)* hints, AddressInfo** found);
	void freeaddrinfo(AddressInfo* found);
	int WSAEventSelect(Socket handle, void* event, int events);
	int WSAEnumNetworkEvents(Socket handle, void* event, NetworkEvents* happened);

	void* CreateEventW(void* attributes, int manualReset, int initialState, const(wchar)* name);
	int SetEvent(void* event);
	int ResetEvent(void* event);
	int CloseHandle(void* handle);
	uint WaitForSingleObject(void* handle, uint milliseconds);
	uint WaitForMultipleObjects(uint count, const(void*)* handles, int all, uint milliseconds);
	void Sleep(uint milliseconds);

	struct SecHandle {
		size_t lower, upper;
	}

	struct SecBuffer {
		uint size;
		uint type;
		void* bytes;
	}

	struct SecBufferDesc {
		uint version_;
		uint count;
		SecBuffer* buffers;
	}

	struct StreamSizes {
		uint header, trailer, maximumMessage, buffers, blockSize;
	}

	struct CertContext {
		uint encoding;
		ubyte* encoded;
		uint encodedSize;
		void* certificateInfo;
		void* store;
	}

	// SCH_CREDENTIALS, which unlike SCHANNEL_CRED allows TLS 1.3.
	struct SchCredentials {
		uint version_ = 5;
		uint format;
		uint certificateCount;
		const(CertContext*)* certificates;
		void* rootStore;
		uint mapperCount;
		void** mappers;
		uint sessionLifespan;
		uint flags;
		uint tlsParameterCount;
		void* tlsParameters;
	}

	int AcquireCredentialsHandleW(const(wchar)* principal, const(wchar)* package_, uint use, void* logonId, void* authData, void* getKey, void* getKeyArgument, SecHandle* credentials, long* expiry);
	int FreeCredentialsHandle(SecHandle* credentials);
	int InitializeSecurityContextW(SecHandle* credentials, SecHandle* context, const(wchar)* target, uint requirements, uint reserved1, uint representation, SecBufferDesc* input, uint reserved2, SecHandle* newContext, SecBufferDesc* output, uint* attributes, long* expiry);
	int AcceptSecurityContext(SecHandle* credentials, SecHandle* context, SecBufferDesc* input, uint requirements, uint representation, SecHandle* newContext, SecBufferDesc* output, uint* attributes, long* expiry);
	int DeleteSecurityContext(SecHandle* context);
	int FreeContextBuffer(void* buffer);
	int QueryContextAttributesW(SecHandle* context, uint attribute, void* into);
	int EncryptMessage(SecHandle* context, uint quality, SecBufferDesc* message, uint sequence);
	int DecryptMessage(SecHandle* context, SecBufferDesc* message, uint sequence, uint* quality);

	struct KeyUsage {
		uint count;
		const(char*)* identifiers;
	}

	struct UsageMatch {
		uint type;
		KeyUsage usage;
	}

	struct ChainPara {
		uint size = ChainPara.sizeof;
		UsageMatch usage;
	}

	struct SslPolicy {
		uint size = SslPolicy.sizeof;
		uint authType;
		uint checks;
		const(wchar)* serverName;
	}

	struct PolicyPara {
		uint size = PolicyPara.sizeof;
		uint flags;
		void* extra;
	}

	struct PolicyStatus {
		uint size = PolicyStatus.sizeof;
		uint error;
		int chainIndex;
		int elementIndex;
		void* extra;
	}

	int CertGetCertificateChain(void* engine, const(CertContext)* certificate, void* time, const(void)* store, const(ChainPara)* para, uint flags, void* reserved, const(void)** chain);
	void CertFreeCertificateChain(const(void)* chain);
	int CertVerifyCertificateChainPolicy(const(char)* policy, const(void)* chain, PolicyPara* para, PolicyStatus* status);
	int CertFreeCertificateContext(const(CertContext)* certificate);
}

private enum Socket invalidSocket = ~cast(Socket) 0;
private enum int wsaeWouldBlock = 10_035;
private enum uint waitObject0 = 0, waitTimeout = 0x102, infinite = uint.max;
private enum int secOk = 0, secContinue = 0x00090312, secExpired = 0x00090317, secRenegotiate = 0x00090321, secIncomplete = cast(int) 0x80090318;
private enum uint secbufferEmpty = 0, secbufferData = 1, secbufferToken = 2, secbufferExtra = 5, secbufferTrailer = 6, secbufferHeader = 7;
private enum uint credOutbound = 2, attrStreamSizes = 4, attrRemoteCertificate = 0x53, authtypeServer = 2;
private enum uint schManualValidation = 0x8, schNoDefaultCredentials = 0x10;
// Replay and sequence detection, confidentiality, memory SSPI allocates, and a stream.
private enum uint iscRequirements = 0x4 | 0x8 | 0x10 | 0x100 | 0x8000, ascRequirements = 0x4 | 0x8 | 0x10 | 0x100 | 0x10000;
private static immutable wchar[] unisp = "Microsoft Unified Security Protocol Provider\0"w;

private shared bool winsockStarted;

// Starts Winsock, once for the process; false if it cannot be.
private bool startWinsock() @trusted {
	if (core.atomic.atomicLoad(winsockStarted)) return true;
	ubyte[512] data = void;
	if (WSAStartup(0x0202, data.ptr) != 0) return false;
	core.atomic.atomicStore(winsockStarted, true);
	return true;
}

private void end(ref Tls tls) {
	if (tls.live) cast(void) DeleteSecurityContext(&tls.context);
	fp.dynarray.free(tls.records);
	fp.dynarray.free(tls.name);
	tls = Tls.init;

	assert(!tls.live, "TLS state must not already be live");
	assert(tls.records.isNull, "TLS record buffer must be empty before handshake");
}

private enum Shake : ubyte { done, more, failed, outOfMemory }

// Takes the handshake as far as `tls.records` allows, appending output to `wire`; `HandshakeMode.reopened` calls SSPI even with nothing received.
private Shake handshake(ref Tls tls, SecHandle* credentials, TlsRole role, ref fp.dynarray.DynamicArray!char wire, HandshakeMode mode = HandshakeMode.initial) @trusted {
	assert(credentials !is null, "Schannel credentials handle must be initialized");

	bool reopened = mode == HandshakeMode.reopened;
	if (reopened) tls.done = false;
	for (;;) {
		immutable held = tls.records.size;
		if (held == 0 && (role == TlsRole.server || tls.live) && !reopened) return Shake.more;
		reopened = false;
		SecBuffer[2] input = [SecBuffer(cast(uint) held, secbufferToken, tls.records.ptr), SecBuffer(0, secbufferEmpty, null)];
		SecBufferDesc inputs = {0, 2, input.ptr};
		SecBuffer output = {0, secbufferToken, null};
		SecBufferDesc outputs = {0, 1, &output};
		uint attributes;
		auto context = tls.live ? &tls.context : null;
		auto peerName = tls.address ? null : tls.name.ptr;
		auto received = tls.live ? &inputs : null;
		immutable status = role == TlsRole.server
			? AcceptSecurityContext(credentials, context, &inputs, ascRequirements, 0, &tls.context, &outputs, &attributes, null)
			: InitializeSecurityContextW(credentials, context, peerName, iscRequirements, 0, 0, received, 0, &tls.context, &outputs, &attributes, null);
		immutable kept = output.bytes is null || wire.concatenate((cast(char*) output.bytes)[0 .. output.size]);
		if (output.bytes !is null) cast(void) FreeContextBuffer(output.bytes);
		if (status == secIncomplete) return Shake.more;
		if (status != secOk && status != secContinue) return Shake.failed;
		tls.live = true;
		if (!kept) return Shake.outOfMemory;
		if (input[1].type == secbufferExtra) cast(void) tls.records.removeRange(0, held - input[1].size);
		else tls.records.clear();
		if (status == secOk) {
			tls.done = QueryContextAttributesW(&tls.context, attrStreamSizes, &tls.sizes) == secOk;
			return tls.done ? Shake.done : Shake.failed;
		}
	}
}

private enum Sealed : ubyte { ok, failed, outOfMemory }

// Encrypts `plain` into records appended to `wire`; on failure `wire` is as it was.
private Sealed seal(ref Tls tls, const(char)[] plain, ref fp.dynarray.DynamicArray!char wire) @trusted {
	assert(tls.sizes.maximumMessage > 0, "Schannel stream sizes must report positive maximum message size");

	immutable start = wire.size;
	while (plain.length) {
		immutable piece = plain.length < tls.sizes.maximumMessage ? plain.length : tls.sizes.maximumMessage;
		immutable at = wire.size;
		immutable recordSize = tls.sizes.header + piece + tls.sizes.trailer;
		if (wire.grow(recordSize) is null) {
			cast(void) wire.removeLast(at - start);
			return Sealed.outOfMemory;
		}
		auto record = wire.ptr + at;
		fp.lifecycle.copy(wire[at + tls.sizes.header .. at + tls.sizes.header + piece], plain[0 .. piece]);
		SecBuffer[4] parts = [
			SecBuffer(tls.sizes.header, secbufferHeader, record),
			SecBuffer(cast(uint) piece, secbufferData, record + tls.sizes.header),
			SecBuffer(tls.sizes.trailer, secbufferTrailer, record + tls.sizes.header + piece),
			SecBuffer(0, secbufferEmpty, null),
		];
		SecBufferDesc message = {0, 4, parts.ptr};
		if (EncryptMessage(&tls.context, 0, &message, 0) != secOk) {
			cast(void) wire.removeLast(at + recordSize - start);
			return Sealed.failed;
		}
		cast(void) wire.removeLast(tls.sizes.trailer - parts[2].size);
		plain = plain[piece .. $];
	}

	assert(wire.size >= start, "wire buffer length did not shrink below start offset");
	return Sealed.ok;
}

private enum Opened : ubyte { some, more, closed, reopened, failed, outOfMemory }

// Decrypts the first record `tls.records` holds, appending what it carried to `plain`.
private Opened unseal(ref Tls tls, ref fp.dynarray.DynamicArray!char plain) @trusted {
	assert(tls.done, "TLS handshake must be complete before sealing");

	immutable held = tls.records.size;
	if (held == 0) return Opened.more;
	SecBuffer[4] parts = [SecBuffer(cast(uint) held, secbufferData, tls.records.ptr), SecBuffer.init, SecBuffer.init, SecBuffer.init];
	SecBufferDesc message = {0, 4, parts.ptr};
	immutable status = DecryptMessage(&tls.context, &message, 0, null);
	if (status == secIncomplete) return Opened.more;
	if (status != secOk && status != secExpired && status != secRenegotiate) return Opened.failed;
	size_t extra = 0;
	foreach (ref part; parts) {
		// Only a record SSPI decrypted carries data; on close_notify it leaves the input marked as data.
		if (status == secOk && part.type == secbufferData && !plain.concatenate((cast(char*) part.bytes)[0 .. part.size])) return Opened.outOfMemory;
		if (part.type == secbufferExtra) extra = part.size;
	}
	assert(extra <= held, "trailing decrypted bytes do not exceed held record bytes");
	cast(void) tls.records.removeRange(0, held - extra);
	if (status == secExpired) return Opened.closed;
	if (status == secRenegotiate) return Opened.reopened;
	return Opened.some;
}

private __gshared SecHandle tlsShared;
private __gshared bool tlsMade;
private __gshared bc.spinlock.SpinLock tlsLock;
private __gshared void* chainEngine; // null for the system's roots; the tests set one trusting only their own

// The credentials every https fetch shares, made on first use; null if SChannel could not make them.
private SecHandle* tlsCredentials() @trusted {
	tlsLock.lockForWriting();
	scope(exit) tlsLock.unlockForWriting();
	if (!tlsMade) {
		bool failed = false;
		debug failed = fp.testing.acquisitionRefused();
		SchCredentials settings = {flags: schManualValidation | schNoDefaultCredentials};
		if (failed || AcquireCredentialsHandleW(null, unisp.ptr, credOutbound, null, &settings, null, null, &tlsShared, null) != secOk) return null;
		tlsMade = true;
	}
	return &tlsShared;
}

// Whether the certificate the server presented chains to a trusted root and names `tls.name`; SChannel leaves this to its caller, as the credentials ask.
private bool trusted(ref Tls tls) @trusted {
	assert(tls.live, "TLS session must be live");
	assert(!tls.name.isNull, "TLS target host name must be set");

	const(CertContext)* certificate;
	if (QueryContextAttributesW(&tls.context, attrRemoteCertificate, &certificate) != secOk || certificate is null) return false;
	scope(exit) cast(void) CertFreeCertificateContext(certificate);
	const(char)* serverAuth = "1.3.6.1.5.5.7.3.1";
	ChainPara para = {usage: UsageMatch(0, KeyUsage(1, &serverAuth))};
	const(void)* chain;
	if (!CertGetCertificateChain(chainEngine, certificate, null, certificate.store, &para, 0, null, &chain)) return false;
	scope(exit) CertFreeCertificateChain(chain);
	SslPolicy ssl = {authType: authtypeServer, serverName: tls.name.ptr};
	PolicyPara policy = {extra: &ssl};
	PolicyStatus status;
	enum sslPolicy = cast(const(char)*) 4;
	return CertVerifyCertificateChainPolicy(sslPolicy, chain, &policy, &status) && status.error == 0;
}

// Closes the exchange's socket and the event that tells of it.
private void hangUp(ref Exchange exchange) @trusted {
	if (exchange.descriptor != invalidSocket) cast(void) closesocket(exchange.descriptor);
	exchange.descriptor = invalidSocket;
	if (exchange.event !is null) cast(void) CloseHandle(exchange.event);
	exchange.event = null;

	assert(exchange.descriptor == invalidSocket, "socket handle must be closed before cleanup");
	assert(exchange.event is null, "WSA event handle must be released before rebinding");
}

// Moves a connected exchange on to its handshake or its request, done with the addresses it was trying.
private void connected(ref Exchange exchange) {
	assert(exchange.descriptor != invalidSocket, "socket handle must be open");
	assert(exchange.sent == 0, "sent byte count starts at zero for a new connection");

	drop(exchange.lookup);
	exchange.lookup = null;
	exchange.next = null;
	exchange.phase = !exchange.tls.name.isNull ? bc.http.Phase.handshaking : bc.http.Phase.sending;
}

// Sends what is left of the request, or of TLS's records; false until all is sent, having failed `fetching` if it cannot be.
private bool transmit(ref bc.http.Fetch fetching) @trusted {
	auto exchange = &fetching.exchange;
	assert(exchange.descriptor != invalidSocket, "socket handle must be open");

	auto bytes = !exchange.tls.name.isNull ? exchange.wire.slice : fp.string.slice(exchange.out_);
	immutable total = bytes.length;
	// Winsock takes a whole send, however large, while its buffer has any room, so sending in pieces keeps it from holding the whole request.
	enum size_t piece = 1 << 16;
	while (exchange.sent < total) {
		immutable left = total - exchange.sent;
		immutable wrote = send(exchange.descriptor, bytes.ptr + exchange.sent, cast(int) (left < piece ? left : piece), 0);
		if (wrote < 0 && WSAGetLastError() == wsaeWouldBlock) return false;
		if (wrote <= 0) {
			fetching.fail(bc.http.Failure.network);
			return false;
		}
		exchange.sent += wrote;
		assert(exchange.sent <= total, "sent more than the request holds");
	}
	if (!exchange.tls.name.isNull) {
		exchange.wire.clear();
		exchange.sent = 0;
	}

	assert(!exchange.tls.name.isNull || exchange.sent == total, "plain request reported sent with bytes left");
	return true;
}

// Has TLS seal the whole request into `wire`; false, having failed `fetching`, if it cannot.
private bool encrypt(ref bc.http.Fetch fetching) @trusted {
	auto exchange = &fetching.exchange;
	assert(exchange.tls.done, "TLS handshake must be complete");

	bool failed = false;
	debug failed = fp.testing.acquisitionRefused();
	immutable sealed = failed ? Sealed.failed : exchange.tls.seal(fp.string.slice(exchange.out_), exchange.wire);
	if (sealed == Sealed.ok) return true;
	fetching.fail(sealed == Sealed.outOfMemory ? bc.http.Failure.outOfMemory : bc.http.Failure.network);
	return false;
}

// Moves the bytes the socket has into TLS's records; on `Pulled.broken` it has failed `fetching`.
private bc.http.Pulled pull(ref bc.http.Fetch fetching) @trusted {
	auto exchange = &fetching.exchange;
	assert(exchange.descriptor != invalidSocket, "socket handle must be open");

	char[1 << 14] bytes = void;
	immutable got = recv(exchange.descriptor, bytes.ptr, bytes.length, 0);
	if (got < 0 && WSAGetLastError() == wsaeWouldBlock) return bc.http.Pulled.later;
	if (got == 0) return bc.http.Pulled.end;
	if (got < 0) {
		fetching.fail(bc.http.Failure.network);
		return bc.http.Pulled.broken;
	}
	assert(got <= bytes.length, "received more than the buffer holds");
	if (!exchange.tls.records.concatenate(bytes[0 .. got])) {
		fetching.fail(bc.http.Failure.outOfMemory);
		return bc.http.Pulled.broken;
	}
	return bc.http.Pulled.some;
}

// Runs the handshake further, sending what it writes; false, having failed `fetching` or waiting to send, unless it can go on.
private bool shake(ref bc.http.Fetch fetching, ref Shake result, HandshakeMode mode = HandshakeMode.initial) {
	auto exchange = &fetching.exchange;
	assert(!exchange.tls.name.isNull, "TLS target host name must be set");

	result = exchange.tls.handshake(&tlsShared, TlsRole.client, exchange.wire, mode);
	if (result == Shake.outOfMemory || result == Shake.failed) {
		fetching.fail(result == Shake.failed ? bc.http.Failure.network : bc.http.Failure.outOfMemory);
		return false;
	}
	return fetching.transmit();
}

private bool finishConnecting(ref bc.http.Fetch fetching) @trusted {
	auto exchange = &fetching.exchange;
	assert(exchange.phase == bc.http.Phase.connecting, "exchange must be in connecting phase");
	assert(exchange.descriptor != invalidSocket, "socket handle must be open");

	NetworkEvents happened;
	if (WSAEnumNetworkEvents(exchange.descriptor, null, &happened) != 0) {
		fetching.fail(bc.http.Failure.network);
		return false;
	}
	if (!(happened.happened & fdConnect)) return false;
	if (happened.errors[fdConnectBit] != 0) {
		(*exchange).hangUp();
		fetching.dial(exchange.next);
		return true;
	}
	(*exchange).connected();
	return true;
}

private bool finishHandshaking(ref bc.http.Fetch fetching) @trusted {
	auto exchange = &fetching.exchange;
	assert(exchange.phase == bc.http.Phase.handshaking, "exchange must be in TLS handshaking phase");
	assert(!exchange.tls.name.isNull, "TLS target host name must be set");

	Shake result = Shake.done;
	if (!(exchange.tls.done ? fetching.transmit() : fetching.shake(result))) return false;
	if (result == Shake.done) {
		if (!exchange.tls.trusted()) {
			fetching.fail(bc.http.Failure.network);
			return false;
		}
		if (!fetching.encrypt()) return false;
		exchange.phase = bc.http.Phase.sending;
		return true;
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

// Decrypts what has arrived onto `exchange.in_`.
private bc.http.ReceiveStatus receiveEncrypted(ref bc.http.Fetch fetching) @trusted {
	auto exchange = &fetching.exchange;
	assert(exchange.phase == bc.http.Phase.receiving, "exchange must be in receiving phase");
	assert(!exchange.tls.name.isNull, "TLS target host name must be set");

	// A post-handshake message, such as a TLS 1.3 session ticket, reopens the handshake until SSPI has taken it.
	auto opened = exchange.tls.done ? exchange.tls.unseal(exchange.in_) : Opened.more;
	if (!exchange.tls.done || opened == Opened.reopened) {
		Shake result;
		if (!fetching.shake(result, opened == Opened.reopened ? HandshakeMode.reopened : HandshakeMode.initial)) return bc.http.ReceiveStatus.stopped;
		if (result == Shake.done) return bc.http.ReceiveStatus.again;
		opened = Opened.more;
	}
	final switch (opened) {
	case Opened.some:
		return bc.http.ReceiveStatus.data;
	case Opened.closed:
		exchange.eof = true;
		return bc.http.ReceiveStatus.data;
	case Opened.more:
		final switch (fetching.pull()) {
		case bc.http.Pulled.some:
			return bc.http.ReceiveStatus.again;
		case bc.http.Pulled.end:
			exchange.eof = true;
			return bc.http.ReceiveStatus.data;
		case bc.http.Pulled.later, bc.http.Pulled.broken:
			return bc.http.ReceiveStatus.stopped;
		}
	case Opened.reopened:
		assert(0, "unreachable");
	case Opened.failed:
		fetching.fail(bc.http.Failure.network);
		return bc.http.ReceiveStatus.stopped;
	case Opened.outOfMemory:
		fetching.fail(bc.http.Failure.outOfMemory);
		return bc.http.ReceiveStatus.stopped;
	}
}

// Reads what the socket has onto `exchange.in_`.
private bc.http.ReceiveStatus receivePlain(ref bc.http.Fetch fetching) @trusted {
	auto exchange = &fetching.exchange;
	assert(exchange.phase == bc.http.Phase.receiving, "exchange must be in receiving phase");
	assert(exchange.descriptor != invalidSocket, "socket handle must be open");

	enum size_t chunk = 1 << 14;
	immutable kept = exchange.in_.size;
	if (exchange.in_.grow(chunk) is null) {
		fetching.fail(bc.http.Failure.outOfMemory);
		return bc.http.ReceiveStatus.stopped;
	}
	immutable got = recv(exchange.descriptor, exchange.in_.ptr + kept, cast(int) chunk, 0);
	assert(got <= cast(int) chunk, "received more than there was room for");
	cast(void) exchange.in_.removeLast(chunk - (got > 0 ? got : 0));
	if (got < 0 && WSAGetLastError() == wsaeWouldBlock) return bc.http.ReceiveStatus.stopped;
	if (got < 0) {
		fetching.fail(bc.http.Failure.network);
		return bc.http.ReceiveStatus.stopped;
	}
	if (got == 0) exchange.eof = true;
	return bc.http.ReceiveStatus.data;
}


// --- test server -------------------------------------------------------------

version (unittest) {
	pragma(lib, "ncrypt");

	// What the tests' loopback server needs beyond what the client uses.
	private extern (Windows) {
		struct PollFd {
			Socket descriptor;
			short events;
			short revents;
		}

		struct Linger {
			ushort onoff;
			ushort linger;
		}

		struct NCryptBuffer {
			uint size;
			uint type;
			void* bytes;
		}

		struct NCryptBufferDesc {
			uint version_;
			uint count;
			NCryptBuffer* buffers;
		}

		struct KeyProviderInfo {
			const(wchar)* container;
			const(wchar)* provider;
			uint providerType;
			uint flags;
			uint parameterCount;
			void* parameters;
			uint keySpec;
		}

		// CERT_CHAIN_ENGINE_CONFIG as of Windows 8, which added the exclusive root store.
		struct EngineConfig {
			uint size = EngineConfig.sizeof;
			void* restrictedRoot, restrictedTrust, restrictedOther;
			uint additionalStoreCount;
			void** additionalStores;
			uint flags, urlRetrievalTimeout, maximumCachedCertificates, cycleDetectionModulus;
			void* exclusiveRoot, exclusiveTrustedPeople;
			uint exclusiveFlags;
		}

		int bind(Socket handle, const(void)* address, int size);
		pragma(mangle, "listen") int listenOn(Socket handle, int backlog);
		Socket accept(Socket handle, void* address, int* size);
		int getsockname(Socket handle, void* address, int* size);
		int ioctlsocket(Socket handle, int command, uint* argument);
		int setsockopt(Socket handle, int level, int option, const(void)* value, int size);
		int WSAPoll(PollFd* fds, uint count, int timeout);
		int ApplyControlToken(SecHandle* context, SecBufferDesc* input);

		const(CertContext)* CertCreateCertificateContext(uint encoding, const(ubyte)* encoded, uint size);
		int CertSetCertificateContextProperty(const(CertContext)* certificate, uint property, uint flags, const(void)* data);
		void* CertOpenStore(const(char)* provider, uint encoding, size_t cryptProvider, uint flags, const(void)* parameter);
		int CertCloseStore(void* store, uint flags);
		int CertAddCertificateContextToStore(void* store, const(CertContext)* certificate, uint disposition, const(CertContext)** added);
		int CertCreateCertificateChainEngine(EngineConfig* config, void** engine);
		void CertFreeCertificateChainEngine(void* engine);

		int NCryptOpenStorageProvider(size_t* provider, const(wchar)* name, uint flags);
		int NCryptImportKey(size_t provider, size_t importKey, const(wchar)* blobType, NCryptBufferDesc* parameters, size_t* key, const(ubyte)* data, uint size, uint flags);
		int NCryptFinalizeKey(size_t key, uint flags);
		int NCryptDeleteKey(size_t key, uint flags);
		int NCryptFreeObject(size_t handle);
	}

	private static immutable wchar[] keyStorage = "Microsoft Software Key Storage Provider\0"w;

	// The https side of a test server; its key is stored under `name` because SChannel will not use one held only in memory.
	private struct ServerTls {
		SecHandle credentials;
		const(CertContext)* certificate;
		size_t provider, key;
		wchar[32] name = 0;
	}

	/// A one-thread loopback server for the tests: it answers each connection with the next of its responses, then closes it.
	package(bc.http) struct Server {
		Socket listener = invalidSocket;
		Socket listener6 = invalidSocket; // the same port on ::1, as `localhost` may try that first, and a refused connection takes Windows seconds
		Socket client = invalidSocket;
		ushort port;
		size_t served;
		fp.dynarray.DynamicArray!char request; // the last request received, whole
		char[64] url = 0;
		ServerTls* tls; // for an https server, made by `listenTls`
		Tls session;
		fp.dynarray.DynamicArray!char wire; // records to send the client
		bool truncate; // hang up without TLS's close_notify, as a connection cut short does
		bool corrupt; // spoil the response's last record, so the client cannot decrypt it
	}

	// The DER bytes of the PEM block `label` names in `pem`.
	private fp.dynarray.DynamicArray!char der(const(char)[] pem, const(char)[] label) @trusted {
		char[64] header = 0, footer = 0;
		size_t headerLength = 0, footerLength = 0;
		foreach (character; "-----BEGIN ") header[headerLength++] = character;
		foreach (character; "-----END ") footer[footerLength++] = character;
		foreach (character; label) {
			header[headerLength++] = character;
			footer[footerLength++] = character;
		}
		foreach (character; "-----") {
			header[headerLength++] = character;
			footer[footerLength++] = character;
		}
		immutable from = fp.string.find(pem, header[0 .. headerLength], 0);
		immutable to = fp.string.find(pem, footer[0 .. footerLength], 0);
		assert(from != fp.pointer.notFound, "PEM header marker was found");
		assert(to != fp.pointer.notFound, "PEM footer marker was found");
		fp.dynarray.DynamicArray!char bytes;
		uint bits = 0, count = 0;
		foreach (character; pem[from + headerLength .. to]) {
			int sextet = -1;
			if (character >= 'A' && character <= 'Z') sextet = character - 'A';
			else if (character >= 'a' && character <= 'z') sextet = character - 'a' + 26;
			else if (character >= '0' && character <= '9') sextet = character - '0' + 52;
			else if (character == '+') sextet = 62;
			else if (character == '/') sextet = 63;
			if (sextet < 0) continue;
			bits = bits << 6 | sextet;
			count += 6;
			if (count >= 8) {
				count -= 8;
				assert(bytes.pushBack(cast(char) (bits >> count)), "base64 decoded byte appended to buffer");
			}
		}
		return bytes;
	}

	private const(CertContext)* certificate(const(char)[] pem) @trusted {
		auto bytes = der(pem, "CERTIFICATE");
		scope(exit) fp.dynarray.free(bytes);
		auto loaded = CertCreateCertificateContext(0x10001, cast(const(ubyte)*) bytes.ptr, cast(uint) bytes.size);

		assert(loaded !is null, "parsed X.509 certificate must not be null");
		return loaded;
	}

	private __gshared void* trustedRoots; // kept open as long as the engine trusting it

	// Has every https fetch trust `trustedPem` and `otherPem`, and no other roots, as if a CA had issued them.
	private void trustTestCertificates() @trusted {
		if (chainEngine !is null) return;
		enum memoryStore = cast(const(char)*) 2;
		auto store = trustedRoots = CertOpenStore(memoryStore, 0, 0, 0, null);
		assert(store !is null, "in-memory certificate store was created");
		foreach (pem; [bc.http.trustedPem, bc.http.otherPem]) {
			auto presented = certificate(pem);
			assert(CertAddCertificateContextToStore(store, presented, 4, null), "test certificate was added to memory store");
			cast(void) CertFreeCertificateContext(presented);
		}
		EngineConfig config = {exclusiveRoot: store};

		assert(CertCreateCertificateChainEngine(&config, &chainEngine), "certificate chain engine was created");
	}

	/// Drops the credentials https fetches share, and the tests' trust, so the next fetch makes them afresh.
	package(bc.http) void forgetTls() {
		if (tlsMade) cast(void) FreeCredentialsHandle(&tlsShared);
		tlsMade = false;
		if (chainEngine !is null) CertFreeCertificateChainEngine(chainEngine);
		chainEngine = null;
		if (trustedRoots !is null) cast(void) CertCloseStore(trustedRoots, 0);
		trustedRoots = null;
	}

	private void nonblocking(Socket handle) @trusted {
		uint one = 1;
		enum int fionbio = cast(int) 0x8004667E;

		assert(ioctlsocket(handle, fionbio, &one) == 0, "socket switched to non-blocking mode");
	}

	/// A loopback http server, on port `first` if both 127.0.0.1 and ::1 have it free, else on one the system picks.
	package(bc.http) Server listen(ushort first = 0) @trusted {
		assert(startWinsock(), "Winsock initialized successfully");

		Server server;
		foreach (attempt; 0 .. 16) {
			server.listener = socket(2, 1, 0);
			assert(server.listener != invalidSocket, "test server listener socket was created");
			ubyte[16] ipv4 = 0;
			ipv4[0] = 2;
			if (attempt == 0) {
				ipv4[2] = cast(ubyte) (first >> 8);
				ipv4[3] = cast(ubyte) first;
			}
			ipv4[4] = 127;
			ipv4[7] = 1;
			int addressSize = ipv4.length;
			assert(bind(server.listener, ipv4.ptr, ipv4.length) == 0, "test server bound listener socket");
			assert(listenOn(server.listener, 8) == 0, "test server started listening");
			assert(getsockname(server.listener, ipv4.ptr, &addressSize) == 0, "test server queried bound port");
			server.port = cast(ushort) (ipv4[2] << 8 | ipv4[3]);
			server.listener6 = socket(23, 1, 0);
			if (server.listener6 == invalidSocket) break;
			ubyte[28] ipv6 = 0;
			ipv6[0] = 23;
			ipv6[2 .. 4] = ipv4[2 .. 4];
			ipv6[23] = 1;
			if (bind(server.listener6, ipv6.ptr, ipv6.length) == 0 && listenOn(server.listener6, 8) == 0) break;
			// Something else holds the port on ::1, so try another.
			cast(void) closesocket(server.listener);
			cast(void) closesocket(server.listener6);
			server.listener = server.listener6 = invalidSocket;
		}
		assert(server.listener != invalidSocket, "test server listener socket was created");
		nonblocking(server.listener);
		if (server.listener6 != invalidSocket) nonblocking(server.listener6);

		// Room up front, so tests failing the client's allocations in turn never fail the server's instead.
		assert(server.request.reserve(1 << 16) !is null, "test server reserved request buffer");
		assert(server.session.records.reserve(1 << 16) !is null, "test server reserved TLS record buffer");
		assert(server.wire.reserve(1 << 16) !is null, "test server reserved TLS wire buffer");
		return server;
	}

	private __gshared uint keysMade;

	/// A loopback https server presenting the certificate and key in `pem`.
	package(bc.http) Server listenTls(const(char)[] pem) @trusted {
		trustTestCertificates();
		auto server = listen();
		server.tls = cast(ServerTls*) fp.pointer.allocator(null, ServerTls.sizeof);
		assert(server.tls !is null, "test server created TLS context");
		*server.tls = ServerTls.init;
		auto tls = server.tls;
		tls.certificate = certificate(pem);
		size_t length = 0;
		foreach (character; "bc-http-test-") tls.name[length++] = character;
		for (uint remaining = keysMade++; ; remaining /= 10) {
			tls.name[length++] = cast(wchar) ('0' + remaining % 10);
			if (remaining < 10) break;
		}
		auto key = der(pem, "PRIVATE KEY");
		scope(exit) fp.dynarray.free(key);
		NCryptBuffer named = {cast(uint) ((length + 1) * wchar.sizeof), 45, tls.name.ptr};
		NCryptBufferDesc parameters = {0, 1, &named};
		enum uint overwrite = 0x80, doNotFinalize = 0x400;
		assert(NCryptOpenStorageProvider(&tls.provider, keyStorage.ptr, 0) == 0, "CNG key storage provider opened");
		assert(NCryptImportKey(tls.provider, 0, "PKCS8_PRIVATEKEY"w.ptr, &parameters, &tls.key, cast(const(ubyte)*) key.ptr, cast(uint) key.size, overwrite | doNotFinalize) == 0, "imported the test server's private key");
		assert(NCryptFinalizeKey(tls.key, 0) == 0, "CNG private key finalized");
		KeyProviderInfo providerInfo = {container: tls.name.ptr, provider: keyStorage.ptr};
		enum uint keyProviderInfo = 2;
		assert(CertSetCertificateContextProperty(tls.certificate, keyProviderInfo, 0, &providerInfo), "certificate bound to CNG private key");
		SchCredentials character = {certificateCount: 1, certificates: &tls.certificate};
		enum uint credInbound = 1;

		assert(AcquireCredentialsHandleW(null, unisp.ptr, credInbound, null, &character, null, null, &tls.credentials, null) == secOk, "Schannel server credentials acquired");
		return server;
	}

	// Sends all of `bytes` to the client, waiting for room as it must; false if the client has gone.
	private bool sendAll(ref Server server, const(char)[] bytes) @trusted {
		while (bytes.length) {
			immutable wrote = send(server.client, bytes.ptr, cast(int) bytes.length, 0);
			if (wrote < 0 && WSAGetLastError() == wsaeWouldBlock) continue;
			if (wrote <= 0) return false;
			bytes = bytes[wrote .. $];
		}
		return true;
	}

	// Ends the connection to the client.
	private void hangUp(ref Server server) @trusted {
		if (server.tls !is null && server.session.done && !server.truncate) {
			uint shutdown = 1;
			SecBuffer token = {shutdown.sizeof, secbufferToken, &shutdown};
			SecBufferDesc tokens = {0, 1, &token};
			SecBuffer output = {0, secbufferToken, null};
			SecBufferDesc outputs = {0, 1, &output};
			uint attributes;
			if (ApplyControlToken(&server.session.context, &tokens) == secOk) cast(void) AcceptSecurityContext(&server.tls.credentials, &server.session.context, null, ascRequirements, 0, &server.session.context, &outputs, &attributes, null);
			if (output.bytes !is null) {
				cast(void) server.sendAll((cast(char*) output.bytes)[0 .. output.size]);
				cast(void) FreeContextBuffer(output.bytes);
			}
		}
		if (server.session.live) cast(void) DeleteSecurityContext(&server.session.context);
		auto records = server.session.records;
		records.clear();
		server.session = Tls.init;
		server.session.records = records;
		server.wire.clear();
		cast(void) closesocket(server.client);
		server.client = invalidSocket;
	}

	/// Closes the test server and releases its sockets and TLS credentials.
	package(bc.http) void close(ref Server server) @trusted {
		if (server.client != invalidSocket) server.hangUp();
		cast(void) closesocket(server.listener);
		if (server.listener6 != invalidSocket) cast(void) closesocket(server.listener6);
		fp.dynarray.free(server.request);
		fp.dynarray.free(server.wire);
		server.session.end();
		if (server.tls !is null) {
			cast(void) FreeCredentialsHandle(&server.tls.credentials);
			cast(void) CertFreeCertificateContext(server.tls.certificate);
			cast(void) NCryptDeleteKey(server.tls.key, 0);
			cast(void) NCryptFreeObject(server.tls.provider);
			cast(void) fp.pointer.allocator(server.tls, 0);
		}
	}

	private size_t acceptEither(ref Server server) @trusted {
		auto client = accept(server.listener, null, null);
		if (client == invalidSocket && server.listener6 != invalidSocket) client = accept(server.listener6, null, null);
		return client;
	}

	/// Accepts, reads a whole request, and answers it with `responses[server.served]`, as far as it can without waiting.
	package(bc.http) void step(ref Server server, const(char[])[] responses) @trusted {
		if (server.client == invalidSocket) {
			if (server.served == responses.length) return;
			server.client = server.acceptEither();
			if (server.client == invalidSocket) return;
			server.request.clear();
		}
		char[4096] buffer;
		immutable got = recv(server.client, buffer.ptr, buffer.length, 0);
		if (server.tls !is null) {
			if (got > 0) assert(server.session.records.concatenate(buffer[0 .. got]), "test server buffered incoming TLS record bytes");
			// The client hanging up, or refusing the handshake, as the tests of bad certificates expect.
			bool gone = got == 0 || (got < 0 && WSAGetLastError() != wsaeWouldBlock);
			if (!server.session.done) {
				immutable shake = server.session.handshake(&server.tls.credentials, TlsRole.server, server.wire);
				// A client refusing the certificate may hang up before the server's last handshake message, such as a session ticket.
				gone = !server.sendAll(server.wire.slice) || gone || shake == Shake.failed;
				server.wire.clear();
			}
			for (Opened opened; !gone && server.session.done && (opened = server.session.unseal(server.request)) != Opened.more;) gone = opened != Opened.some;
			if (gone) {
				++server.served;
				return server.hangUp();
			}
		} else if (got > 0) assert(server.request.concatenate(buffer[0 .. got]), "test server appended received request bytes");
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
		if (server.tls !is null) {
			assert(server.session.seal(response, server.wire) == Sealed.ok, "test server encrypted TLS response");
			if (server.corrupt) server.wire[server.wire.size - 1] ^= 1;
			response = server.wire.slice;
		}
		assert(server.sendAll(response), "test server sent full response");
		server.hangUp();
	}

	/// Accepts the connection the client has started, waiting for it.
	package(bc.http) void acceptClient(ref Server server) @trusted {
		enum short pollRead = 0x100;
		PollFd[2] watched = [PollFd(server.listener, pollRead), PollFd(server.listener6, pollRead)];
		assert(WSAPoll(watched.ptr, server.listener6 == invalidSocket ? 1 : 2, 5000) >= 1, "test server listener became readable within timeout");
		server.client = server.acceptEither();

		assert(server.client != invalidSocket, "test server accepted client socket");
	}

	/// Hangs up on the client, with a reset or gracefully after draining what it sent.
	package(bc.http) void cutOff(ref Server server, bc.http.CloseMode mode) @trusted {
		if (mode == bc.http.CloseMode.reset) {
			Linger linger = {onoff: 1, linger: 0};
			enum int solSocket = 0xFFFF, soLinger = 0x80;
			assert(setsockopt(server.client, solSocket, soLinger, &linger, linger.sizeof) == 0, "test server set SO_LINGER for reset close");
		} else {
			char[4096] buffer;
			while (recv(server.client, buffer.ptr, buffer.length, 0) > 0) {}
		}
		cast(void) closesocket(server.client);
		server.client = invalidSocket;
	}

	/// Whether `exchange` has sent its TLS client hello and waits on the server's answer.
	package(bc.http) bool helloSent(ref const Exchange exchange) {
		return exchange.phase == bc.http.Phase.handshaking && exchange.wire.size == 0;
	}

	/// An address no socket connects to, too short to be one.
	package(bc.http) AddressInfo unusableAddress(ref ubyte[16] storage) @trusted {
		return AddressInfo(0, 2, 1, 0, 1, null, storage.ptr, null);
	}
}


// --- tests -------------------------------------------------------------------

@system unittest {
	Tls tls;
	tls.sizes.header = 5;
	tls.sizes.trailer = 16;
	tls.sizes.maximumMessage = 16;
	fp.dynarray.DynamicArray!char wire;
	scope(exit) fp.dynarray.free(wire);
	assert(wire.concatenate("kept"), "wire starts with marker bytes");
	assert(tls.seal("plain", wire) == Sealed.failed, "sealing without a session fails");
	assert(wire.slice == "kept", "a failed seal leaves the wire unchanged");

	auto server = listenTls(bc.http.trustedPem);
	scope(exit) server.close();
	static immutable responses = ["HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"];
	server.corrupt = true;
	bc.http.Request request = {url: bc.http.address(server, "/")};
	auto fetching = bc.http.start(request);
	scope(exit) bc.http.free(fetching.get);
	assert(bc.http.drive(server, fetching.get, responses) == bc.http.State.failed, "a corrupted response fails the fetch");
	assert(fetching.get.failure == bc.http.Failure.network, "fetch reported network failure");

	server.corrupt = false;
	server.served = 0;
	auto renegotiating = bc.http.start(request);
	scope(exit) bc.http.free(renegotiating.get);
	auto exchange = &renegotiating.get.exchange;
	bc.http.Fetch*[1] waiting = [&renegotiating.get()];
	while (exchange.phase != bc.http.Phase.receiving) {
		server.step(responses);
		assert(bc.http.poll(renegotiating.get) == bc.http.State.pending, "fetch remains pending during renegotiation");
		cast(void) bc.http.wait(waiting[], 1);
	}
	// The server sends its session ticket only with the response, so the handshake reopened here has nothing to go on.
	assert(exchange.tls.done, "TLS handshake must be complete");
	assert(exchange.tls.records.size == 0, "TLS record buffer is empty before renegotiation");
	exchange.tls.done = false;
	assert(bc.http.poll(renegotiating.get) == bc.http.State.pending, "fetch remains pending during renegotiation");
	assert(!exchange.tls.done, "TLS handshake restarted on renegotiation");
	exchange.tls.done = true;
	assert(bc.http.drive(server, renegotiating.get, responses) == bc.http.State.done, "fetch completed after TLS renegotiation");
	assert(bc.http.readAll(renegotiating.get).get.content == "ok", "the renegotiated fetch delivers its body");

	auto held = socket(23, 1, 0);
	if (held == invalidSocket) return;
	scope(exit) cast(void) closesocket(held);
	ubyte[28] ipv6 = 0;
	ipv6[0] = 23;
	ipv6[23] = 1;
	int addrSize = ipv6.length;
	assert(bind(held, ipv6.ptr, ipv6.length) == 0, "probe socket bound to hold port");
	assert(getsockname(held, ipv6.ptr, &addrSize) == 0, "probe socket queried bound port");
	immutable taken = cast(ushort) (ipv6[2] << 8 | ipv6[3]);
	auto moved = listen(taken);
	scope(exit) moved.close();
	assert(moved.port != taken, "server chose a different port when requested port was busy");
	assert(moved.listener6 != invalidSocket, "dual-stack server opened IPv6 listener");
}
