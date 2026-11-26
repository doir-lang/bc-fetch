/// `Content-Length`-framed JSON-RPC transport over file descriptors (the wire framing used by Language Server Protocol clients and servers over stdin/stdout).
///
/// Examples:
/// ---
/// static import fp.io;
/// static import fp.testing;
/// auto scratch = fp.testing.openScratchFile().get;
/// scope(exit) fp.testing.free(scratch);
/// immutable descriptor = scratch.descriptor;
/// assert(send(descriptor, `{"a":1}`));
/// assert(fp.io.rewind(descriptor));
/// Reader reader = Reader(descriptor);
/// scope(exit) free(reader);
/// assert(reader.next == `{"a":1}`);
/// assert(reader.next is null);
/// assert(reader.closed);
/// ---
module bc.jsonrpc;

static import fp.dynarray;
import fp.dynarray : growToSize, removeLast, removeRange, size;
static import fp.io;
static import fp.pointer;
static import fp.string;
import fp.string : find, trim;
static import fp.string.ascii;
import fp.string.ascii : startsWithIgnoringCase;
static import fp.string.numbers;
static import std.typecons;

@nogc nothrow:


// --- reading -----------------------------------------------------------------

/// Maximum message body size accepted by `next`; a larger or malformed `Content-Length` closes the reader instead of attempting a huge allocation.
enum size_t maxBodyBytes = size_t(1) << 30;

/// Maximum header block size buffered by `next` before closing the reader.
enum size_t maxHeadSize = 1 << 16;

/// Buffered reader for `Content-Length`-framed messages from `descriptor`.
/// Call `free` when done to release its internal buffer (`descriptor` itself is not closed).
/// On Windows, reading puts `descriptor` into binary mode so line endings are not altered by the C runtime.
///
/// Examples:
/// ---
/// Reader reader;
/// scope(exit) free(reader);
/// assert(reader.validateInvariants);
/// assert(!reader.buffered);
/// ---
struct Reader {
	fp.io.Descriptor descriptor; /// Where messages come from.
	bool closed; /// Set once `descriptor` has ended or failed, or an allocation was refused.
	/// Bytes read from `descriptor` but not yet handed out, starting at `start`.
	fp.dynarray.DynamicArray!char buffer;
	/// Offset of the next unread byte in `buffer`.
	size_t start;
}

/// The next message's body, read from `reader.descriptor` as needed; it stays valid until the next call.
///
/// Params:
///   reader = Reader to read from.
///
/// Returns: Slice of the next message body, or null (setting `reader.closed`) once `descriptor` ends, fails, or an allocation is refused.
///
/// Examples:
/// ---
/// Reader reader;
/// assert(reader.next is null);
/// assert(reader.closed);
/// ---
const(char)[] next(ref Reader reader) @trusted {
	assert(reader.validateInvariants, "next needs a valid reader");

	for (;;) {
		std.typecons.Nullable!Frame frame;
		if (!reader.buffer.isNull) {
			frame = reader.framed;
			if (reader.arrived(frame)) {
				reader.start = frame.get.bodyStart + frame.get.bodySize;

				assert(reader.validateInvariants, "next leaves the reader valid");
				return reader.buffer[frame.get.bodyStart .. reader.start];
			}
			if (!frame.isNull && frame.get.oversized) reader.closed = true;
		}
		if (reader.closed) return null;
		// What was handed out goes before more is read, so the buffer holds one message at most plus what follows it.
		immutable shifted = reader.start;
		immutable kept = reader.buffer.size - shifted;
		if (shifted) {
			cast(void) reader.buffer.removeRange(0, shifted);
			reader.start = 0;
		}
		// Once the header gives the length, room for the body is made once: growing per read copied a large document quadratically.
		enum size_t chunk = 1 << 16;
		size_t room = chunk;
		if (!frame.isNull) {
			immutable needed = (frame.get.bodyStart - shifted) + frame.get.bodySize - kept;
			if (needed > chunk) room = needed;
		}
		assert(room <= maxBodyBytes + chunk, "read room within limit");
		if (reader.buffer.growToSize(kept + room) is null) {
			reader.closed = true;
			assert(reader.validateInvariants, "next leaves the reader valid");
			return null;
		}
		immutable got = fp.io.readSome(reader.descriptor, reader.buffer[kept .. kept + room]);
		immutable received = got > 0 ? cast(size_t) got : 0;
		cast(void) reader.buffer.removeLast(room - received);
		if (got <= 0) reader.closed = true;
		assert(reader.buffer.size == kept + received, "buffer trimmed to received bytes");
		assert(reader.validateInvariants, "next leaves the reader valid");
	}
}


/// Returns `true` if a complete message is already sitting in `reader`'s buffer so `next` can return immediately without blocking on I/O.
///
/// Params:
///   reader = Reader to inspect.
///
/// Returns: True if a complete framed message is already buffered.
///
/// Examples:
/// ---
/// Reader reader;
/// assert(!reader.buffered);
/// ---
bool buffered(ref const Reader reader) {
	assert(reader.validateInvariants, "buffered needs a valid reader");

	return !reader.buffer.isNull && reader.arrived(reader.framed);
}

/// Whether every structural invariant of `reader` holds: `buffer` is valid and `start` is within it.
///
/// Params:
///   reader = Reader to validate.
///
/// Returns: True if all structural invariants hold.
///
/// Examples:
/// ---
/// Reader reader;
/// assert(reader.validateInvariants);
/// ---
bool validateInvariants(ref const Reader reader) @trusted {
	if (!fp.dynarray.validateInvariants(reader.buffer)) return false;
	return reader.start <= reader.buffer.size;
}

/// Releases `reader`'s buffer.
///
/// Params:
///   reader = Reader to free.
///
/// Examples:
/// ---
/// Reader reader;
/// free(reader);
/// ---
void free(ref Reader reader) {
	assert(reader.validateInvariants, "free needs a valid reader");

	fp.dynarray.free(reader.buffer);
	reader.start = 0;

	assert(reader.validateInvariants, "free leaves the reader valid");
	assert(reader.buffer.isNull, "freed reader buffer is null");
}


// --- writing -----------------------------------------------------------------

/// Writes `body` to `descriptor` as one message, its `Content-Length` header first.
/// A body longer than `maxBodyBytes`, which no `Reader` would accept, is refused without writing anything.
/// On Windows it puts `descriptor` in binary mode first, as reading does.
///
/// Params:
///   descriptor = File descriptor to write to.
///   body = Message payload bytes to send.
///
/// Returns: True if the full framed message was written, false if `body` is too long or `descriptor` fails.
///
/// Examples:
/// ---
/// static import fp.io;
/// assert(!send(fp.io.Descriptor.init, "{}"));
/// ---
bool send(fp.io.Descriptor descriptor, const(char)[] body) {
	if (body.length > maxBodyBytes) return false;
	char[48] header = "Content-Length: ";
	size_t at = 16;
	char[fp.string.numbers.maxDecimalSize] digits;
	foreach (character; fp.string.numbers.formatUnsigned(body.length, digits)) header[at++] = character;
	foreach (character; "\r\n\r\n") header[at++] = character;

	assert(at <= header.length, "formatted header fits in stack buffer");
	return fp.io.writeAll(descriptor, header[0 .. at]) && fp.io.writeAll(descriptor, body);
}


// --- helpers -----------------------------------------------------------------

// Where a message's body starts in its reader's buffer, and how long it is.
private struct Frame {
	size_t bodyStart;
	size_t bodySize;
	bool oversized; // its length was malformed or passed `maxBodyBytes`, so its body is never read
}

// The frame of the message at `reader.start`, whose body may not be buffered yet; null until its header is.
private std.typecons.Nullable!Frame framed(ref const Reader reader) @trusted {
	assert(reader.validateInvariants, "framed needs a valid reader");

	auto bytes = reader.buffer[reader.start .. reader.buffer.size];
	immutable end = bytes.find("\r\n\r\n");
	if (end == fp.pointer.notFound) {
		if (bytes.length > maxHeadSize) return typeof(return)(Frame(0, 0, true));
		return typeof(return).init;
	}
	if (end + 4 > maxHeadSize) return typeof(return)(Frame(0, 0, true));
	size_t bodySize = 0;
	bool seenLength = false;
	static immutable field = "content-length:";
	for (size_t line = 0; line < end;) {
		size_t stop = line;
		while (stop < end && bytes[stop] != '\r') ++stop;
		auto header = bytes[line .. stop];
		if (header.startsWithIgnoringCase(field)) {
			// Duplicate or malformed lengths are rejected so the reader closes rather than misframe.
			immutable parsed = fp.string.numbers.parseUnsigned(header[field.length .. $].trim(" \t"));
			if (seenLength || parsed.isNull || parsed.get.value > maxBodyBytes) bodySize = maxBodyBytes + 1;
			else bodySize = cast(size_t) parsed.get.value;
			seenLength = true;
		}
		assert(stop <= end, "header line end within head");
		line = stop + 2;
	}

	assert(reader.start + end + 4 <= reader.buffer.size, "body start within buffer");
	return typeof(return)(Frame(reader.start + end + 4, bodySize, bodySize > maxBodyBytes));
}

// Whether the whole of the message `frame` describes is in `reader.buffer`.
private bool arrived(ref const Reader reader, std.typecons.Nullable!Frame frame) {
	assert(reader.validateInvariants, "arrived needs a valid reader");
	assert(frame.isNull || frame.get.oversized || frame.get.bodySize <= maxBodyBytes, "valid frame bodySize within limit");

	return !frame.isNull && !frame.get.oversized && frame.get.bodyStart + frame.get.bodySize <= reader.buffer.size;
}


// --- tests -------------------------------------------------------------------

version (unittest) version (Windows) private extern (C) int _setmode(int descriptor, int mode);

@system unittest {
	static import fp.testing;
	auto scratch = fp.testing.openScratchFile().get;
	scope(exit) fp.testing.free(scratch);
	immutable descriptor = scratch.descriptor;
	static immutable stream = "Content-Length: 7\r\nContent-Type: x\r\n\r\n{\"a\":1}content-length:2\r\n\r\n[]X-Other: 1\r\n\r\nContent-Length: 0\r\n\r\n";
	foreach (i; 0 .. stream.length) assert(fp.io.writeSome(descriptor, stream[i .. i + 1]) == 1, "wrote one stream byte");
	assert(fp.io.rewind(descriptor), "rewound scratch descriptor");
	Reader reader = Reader(descriptor);
	scope(exit) free(reader);
	assert(reader.next == `{"a":1}`, "first message decoded");
	assert(reader.buffered, "second message already buffered");
	assert(reader.next == "[]", "second message decoded");
	assert(reader.next.length == 0, "header without Content-Length yields empty body");
	assert(!reader.closed, "reader still open after empty body");
	assert(reader.next.length == 0, "zero Content-Length yields empty body");
	assert(!reader.closed, "reader still open before EOF");
	assert(reader.next is null, "EOF returns null");
	assert(reader.closed, "reader closed at EOF");

	// A message many reads long arrives whole, read into room made once its header is in.
	auto bigScratch = fp.testing.openScratchFile().get;
	scope(exit) fp.testing.free(bigScratch);
	immutable big = bigScratch.descriptor;
	enum size_t bigSize = 3 << 20;
	fp.dynarray.DynamicArray!char body;
	scope(exit) fp.dynarray.free(body);
	assert(body.growToSize(bigSize) !is null, "allocated large message buffer");
	foreach (i; 0 .. bigSize) body[i] = cast(char) ('a' + i % 26);
	assert(send(big, body[0 .. bigSize]), "sent large message");
	assert(fp.io.rewind(big), "rewound large message descriptor");
	Reader large = Reader(big);
	scope(exit) free(large);
	assert(large.next == body[0 .. bigSize], "large message round-trips");
	assert(fp.dynarray.capacity(large.buffer) < bigSize + (1 << 17), "buffer did not over-allocate");

	// A descriptor in text mode is switched to binary, so line ends in a body are neither added to nor taken away.
	version (Windows) {
		auto textScratch = fp.testing.openScratchFile().get;
		scope(exit) fp.testing.free(textScratch);
		immutable text = textScratch.descriptor;
		enum int textMode = 0x4000;
		cast(void) _setmode(text.raw, textMode);
		assert(send(text, "a\r\nb\nc"), "sent message on text-mode descriptor");
		assert(fp.io.rewind(text), "rewound text-mode descriptor");
		cast(void) _setmode(text.raw, textMode);
		Reader translated = Reader(text);
		scope(exit) free(translated);
		assert(translated.next == "a\r\nb\nc", "line endings preserved in binary mode");
	}

	// A length past the limit closes the reader, however many digits it has, without reading its body.
	auto hugeScratch = fp.testing.openScratchFile().get;
	scope(exit) fp.testing.free(hugeScratch);
	immutable huge = hugeScratch.descriptor;
	static immutable oversized = "Content-Length: 99999999999999999999999999\r\n\r\n{}";
	assert(fp.io.writeAll(huge, oversized), "wrote oversized length message");
	assert(fp.io.rewind(huge), "rewound oversized descriptor");
	Reader refused = Reader(huge);
	scope(exit) free(refused);
	assert(refused.next is null, "oversized Content-Length rejected");
	assert(refused.closed, "reader closed on oversized Content-Length");
	assert(fp.dynarray.capacity(refused.buffer) < (1 << 17), "no room allocated for oversized body");
	auto pastScratch = fp.testing.openScratchFile().get;
	scope(exit) fp.testing.free(pastScratch);
	immutable past = pastScratch.descriptor;
	assert(fp.io.writeAll(past, "Content-Length: 17179869184\r\n\r\n{}"), "wrote past-limit length message");
	assert(fp.io.rewind(past), "rewound past-limit descriptor");
	Reader tooLong = Reader(past);
	scope(exit) free(tooLong);
	assert(tooLong.next is null, "Content-Length past maxBodyBytes rejected");
	// A body too long to read is refused before anything is written, so a slice that only claims that length shows it.
	auto refusedScratch = fp.testing.openScratchFile().get;
	scope(exit) fp.testing.free(refusedScratch);
	static immutable char[1] brace = ['{'];
	assert(!send(refusedScratch.descriptor, brace.ptr[0 .. maxBodyBytes + 1]), "a body past maxBodyBytes is refused");
	assert(fp.io.rewind(refusedScratch.descriptor), "rewound the refused message's descriptor");
	Reader untouched = Reader(refusedScratch.descriptor);
	scope(exit) free(untouched);
	assert(untouched.next is null, "nothing was written for the refused body");
	assert(tooLong.closed, "reader closed on past-limit length");
	assert(fp.dynarray.capacity(tooLong.buffer) < (1 << 17), "no room allocated for past-limit body");

	// A length that is not a decimal number closes the reader too, rather than frame the stream at a guess.
	static immutable string[3] malformedLengths = ["Content-Length: 1x\r\n\r\n{}", "Content-Length:\r\n\r\n{}", "Content-Length: -2\r\n\r\n{}"];
	foreach (malformed; malformedLengths) {
		auto malformedScratch = fp.testing.openScratchFile().get;
		scope(exit) fp.testing.free(malformedScratch);
		assert(fp.io.writeAll(malformedScratch.descriptor, malformed), "wrote malformed length message");
		assert(fp.io.rewind(malformedScratch.descriptor), "rewound malformed descriptor");
		Reader unframed = Reader(malformedScratch.descriptor);
		scope(exit) free(unframed);
		assert(unframed.next is null, "malformed Content-Length rejected");
		assert(unframed.closed, "reader closed on malformed Content-Length");
	}
	auto spacedScratch = fp.testing.openScratchFile().get;
	scope(exit) fp.testing.free(spacedScratch);
	assert(fp.io.writeAll(spacedScratch.descriptor, "Content-Length: \t2 \r\n\r\n{}"), "wrote spaced length message");
	assert(fp.io.rewind(spacedScratch.descriptor), "rewound spaced descriptor");
	Reader spaced = Reader(spacedScratch.descriptor);
	scope(exit) free(spaced);
	assert(spaced.next == "{}", "whitespace around Content-Length trimmed");

	// No room to read into closes the reader.
	Reader starved = Reader(big);
	scope(exit) free(starved);
	auto previous = fp.testing.limitAllocations(0);
	assert(starved.next is null, "allocation failure returns null");
	assert(starved.closed, "allocation failure closes reader");
	fp.testing.restoreAllocator(previous);
}
