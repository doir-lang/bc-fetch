/// Sans-I/O HTTP/1.1 protocol utilities: URL parsing, request-head serialization, and incremental response-head and body decoding over caller-provided byte buffers.
/// Because nothing here touches sockets, it can be driven from any event loop or transport.
///
/// Examples:
/// ---
/// static import fp.string;
/// fp.string.String request;
/// scope(exit) fp.string.free(request);
/// auto url = parseUrl("http://example.com/a?b").get;
/// assert(request.writeRequestLine("GET", url.target));
/// assert(request.writeField("Host", url.authority));
/// assert(request.endHead());
/// assert(fp.string.slice(request) == "GET /a?b HTTP/1.1\r\nHost: example.com\r\n\r\n");
///
/// char[42] bytes = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi";
/// auto head = parseHead(bytes[], "GET");
/// assert(head.progress == Progress.ok);
/// assert(head.status == 200);
/// auto body = head.bodyOf;
/// auto decoded = body.decode(bytes[head.size .. $]);
/// assert(bytes[head.size .. head.size + decoded.produced] == "hi");
/// assert(body.ended);
/// ---
module bc.http.message;

static import core.stdc.string;
static import fp.dynarray;
static import fp.lifecycle;
static import fp.pointer;
static import fp.string;
import fp.string : append, concatenate, contains, endsWith, find, findLast, startsWith, trim, trimStart;
static import fp.string.ascii;
import fp.string.ascii : equalIgnoringCase, isAlphanumeric, isHexDigit;
static import fp.string.numbers;
static import std.typecons;

@nogc nothrow:


// --- names -------------------------------------------------------------------

/// One header field, as views into the text it was read from or will be written to.
///
/// Examples:
/// ---
/// Header header = Header("Accept", "*/*");
/// assert(header.name == "Accept");
/// assert(header.value == "*/*");
/// ---
struct Header {
	const(char)[] name; /// As given; compare it with `fp.string.ascii.equalIgnoringCase`.
	const(char)[] value; /// Without surrounding spaces.
}

/// Whether `name` can be a header field's name: one or more token characters.
///
/// Params:
///   name = Candidate HTTP header field name.
///
/// Returns: True if `name` is non-empty and consists only of HTTP token characters.
///
/// Examples:
/// ---
/// assert(validName("X-Request-Id"));
/// assert(!validName(""));
/// assert(!validName("Bad Name"));
/// ---
bool validName(const(char)[] name) {
	foreach (character; name) {
		if (!character.isAlphanumeric && !"!#$%&'*+-.^_`|~".contains(character)) return false;
	}
	return name.length > 0;
}

/// Whether `value` can be a header field's value: no line breaks or other control characters but tab, so it cannot end the field early.
///
/// Params:
///   value = Candidate HTTP header field value.
///
/// Returns: True if `value` contains no disallowed control characters.
///
/// Examples:
/// ---
/// assert(validValue("text/html; charset=utf-8"));
/// assert(!validValue("a\r\nInjected: 1"));
/// ---
bool validValue(const(char)[] value) {
	foreach (character; value) {
		if ((character < ' ' && character != '\t') || character == 0x7f) return false;
	}
	return true;
}


// --- URLs --------------------------------------------------------------------

/// The parts of an absolute URL that a request needs, as views into the URL's text.
///
/// Examples:
/// ---
/// Url url = parseUrl("https://example.com/a").get;
/// assert(url.scheme == "https");
/// assert(url.host == "example.com");
/// assert(url.port == 443);
/// ---
struct Url {
	const(char)[] scheme; /// As written, such as `http`.
	const(char)[] host; /// The host name or address, an IPv6 address without its brackets.
	const(char)[] authority; /// The host and any port as written, for the `Host` field.
	ushort port; /// The port given, or the scheme's default: 80 for `http`, 443 for `https`, otherwise 0.
	const(char)[] target; /// The path and query without the fragment; it may be empty or start with `?`, which `writeRequestLine` mends.
}

/// Splits `text`, an absolute URL such as `http://host:8080/path?query`, into its parts.
///
/// A `file` URL may leave out its host, as `file:///tmp/a` does, if it has a path; its port is 0, and its target is the path still percent-encoded, for `percentDecoded`.
///
/// Params:
///   text = Absolute URL text to parse.
///
/// Returns: Parsed `Url`, or an empty `Nullable` if `text` has no scheme, no host outside a `file` URL with a path, a malformed port, credentials, or whitespace/control characters.
///
/// Examples:
/// ---
/// auto url = parseUrl("http://[::1]:8080/p?q#f").get;
/// assert(url.host == "::1");
/// assert(url.authority == "[::1]:8080");
/// assert(url.port == 8080);
/// assert(url.target == "/p?q");
/// assert(parseUrl("https://example.com").get.port == 443);
/// assert(parseUrl("file:///tmp/a%20b").get.target == "/tmp/a%20b");
/// assert(parseUrl("example.com/p").isNull);
/// assert(parseUrl("http://user@example.com").isNull);
/// ---
std.typecons.Nullable!Url parseUrl(const(char)[] text) {
	foreach (character; text) {
		if (character <= ' ' || character == 0x7f) return typeof(return).init;
	}
	size_t i = 0;
	while (i < text.length && isSchemeCharacter(text[i], i > 0)) ++i;
	if (i == 0 || text.length - i < 3 || text[i .. i + 3] != "://") return typeof(return).init;
	Url url;
	url.scheme = text[0 .. i];
	immutable start = i + 3;
	size_t end = start;
	while (end < text.length && text[end] != '/' && text[end] != '?' && text[end] != '#') ++end;
	url.authority = text[start .. end];
	url.target = text[end .. $];
	immutable fragment = url.target.find('#');
	if (fragment != fp.pointer.notFound) url.target = url.target[0 .. fragment];
	if (!parseAuthority(url)) return typeof(return).init;

	assert(url.host.length > 0 || url.scheme.equalIgnoringCase("file"), "non-file URL has a host");
	assert(url.host.length <= url.authority.length, "host fits within authority");
	assert(url.target.length == 0 || url.target[0] == '/' || url.target[0] == '?', "target starts with / or ?");
	return typeof(return)(url);
}

/// Decodes percent-encoded `%XX` byte escapes in `text` (as found in URLs and `file://` URIs) into a newly allocated `fp.string.String`.
/// Any `%` not followed by two hexadecimal digits is copied verbatim, and an empty input returns an empty string.
///
/// Params:
///   text = Percent-encoded text to decode.
///
/// Returns: Decoded `fp.string.String`, or an empty `Nullable` if an allocation was refused.
///
/// Examples:
/// ---
/// static import fp.string;
/// auto decoded = percentDecoded("/a%20b%2Fc%2g").get;
/// scope(exit) fp.string.free(decoded);
/// assert(fp.string.slice(decoded) == "/a b/c%2g");
/// ---
std.typecons.Nullable!(fp.string.String) percentDecoded(const(char)[] text) {
	assert(text.ptr !is null || text.length == 0, "non-empty text has non-null pointer");

	if (text.length == 0) return typeof(return)(fp.string.String.init);
	fp.string.String out_;
	for (size_t i = 0; i < text.length;) {
		size_t run = i;
		while (run < text.length && text[run] != '%') ++run;
		if (run > i && !out_.concatenate(text[i .. run])) {
			fp.string.free(out_);
			return typeof(return).init;
		}
		i = run;
		if (i == text.length) break;
		char character = text[i];
		size_t step = 1;
		if (i + 2 < text.length && text[i + 1].isHexDigit && text[i + 2].isHexDigit) {
			character = cast(char) (fp.string.numbers.hexDigitValue(text[i + 1]) * 16 + fp.string.numbers.hexDigitValue(text[i + 2]));
			step = 3;
		}
		if (!out_.append(character)) {
			fp.string.free(out_);
			return typeof(return).init;
		}
		i += step;
	}

	assert(fp.string.size(out_) <= text.length, "decoded text is no longer than input");
	assert(fp.string.size(out_) * 3 >= text.length, "decoded text shrinks by at most 3x");
	return typeof(return)(out_);
}


// --- writing requests --------------------------------------------------------

/// Appends the request line `method target HTTP/1.1` to `out_`, writing `target` as `/` when it is empty and putting `/` before it when it starts with `?`.
/// It does not check `method` or `target`; `parseUrl` already refuses a target that would break the line.
///
/// Params:
///   out_ = Buffer to append the request line to.
///   method = Valid HTTP method token.
///   target = Request target path and optional query.
///
/// Returns: True if appended, false (leaving `out_` unchanged) if it could not grow.
///
/// Examples:
/// ---
/// static import fp.string;
/// fp.string.String out_;
/// scope(exit) fp.string.free(out_);
/// assert(out_.writeRequestLine("POST", "?q"));
/// assert(fp.string.slice(out_) == "POST /?q HTTP/1.1\r\n");
/// ---
bool writeRequestLine(ref fp.string.String out_, const(char)[] method, const(char)[] target) {
	assert(method.validName, "HTTP method is valid");
	assert(target.validValue, "request target is valid");

	immutable needsSlash = target.length == 0 || target[0] == '?';
	return out_.append(method, " ", needsSlash ? "/" : "", target, " HTTP/1.1\r\n");
}

// wrapper: names an HTTP head's format
/// Appends the field `name: value` to `out_`.
/// It does not check them; see `validName` and `validValue`.
///
/// Params:
///   out_ = Buffer to append the header line to.
///   name = Valid HTTP header field name.
///   value = Valid HTTP header field value.
///
/// Returns: True if appended, false (leaving `out_` unchanged) if it could not grow.
///
/// Examples:
/// ---
/// static import fp.string;
/// fp.string.String out_;
/// scope(exit) fp.string.free(out_);
/// assert(out_.writeField("Accept", "*/*"));
/// assert(fp.string.slice(out_) == "Accept: */*\r\n");
/// ---
bool writeField(ref fp.string.String out_, const(char)[] name, const(char)[] value) {
	assert(name.validName, "header name is valid");
	assert(value.validValue, "header value is valid");

	return out_.append(name, ": ", value, "\r\n");
}

// wrapper: names an HTTP head's format
/// Appends the blank line that ends a head to `out_`; the body, if any, follows it.
///
/// Params:
///   out_ = Buffer to append the terminating CRLF to.
///
/// Returns: True if appended, false (leaving `out_` unchanged) if it could not grow.
///
/// Examples:
/// ---
/// static import fp.string;
/// fp.string.String out_;
/// scope(exit) fp.string.free(out_);
/// assert(out_.endHead());
/// assert(fp.string.slice(out_) == "\r\n");
/// ---
bool endHead(ref fp.string.String out_) {
	assert(out_.isNull || out_.endsWith("\r\n"), "ending a head whose last line is unfinished");

	return out_.append("\r\n");
}


// --- reading responses -------------------------------------------------------

/// How far reading got.
///
/// Examples:
/// ---
/// assert(parseHead("HTTP/1.1 200 OK\r\n\r\n", "GET").progress == Progress.ok);
/// assert(parseHead("HTTP/1.1 200", "GET").progress == Progress.needMore);
/// ---
enum Progress : ubyte {
	needMore, /// The bytes stop before what is being read does; call again with more.
	ok, /// It was read.
	malformed, /// The bytes are not HTTP/1.1.
}

/// How a response's body ends.
///
/// Examples:
/// ---
/// assert(parseHead("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n", "GET").framing == Framing.contentLength);
/// assert(parseHead("HTTP/1.1 204 No Content\r\n\r\n", "GET").framing == Framing.none);
/// ---
enum Framing : ubyte {
	none, /// It has no body, as with a `HEAD` request or a 1xx, 204 or 304 status.
	contentLength, /// After `Content-Length` bytes.
	chunked, /// After the last chunk of a `chunked` transfer coding, and any trailer fields.
	close, /// When the server closes the connection.
}

/// The longest response head `parseHead` waits for before calling it malformed, so a server cannot make a client buffer without end.
enum size_t maxHeadSize = 1 << 16;

/// A response's status line and fields, and how its body is framed.
///
/// Examples:
/// ---
/// Head head = parseHead("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nhi", "GET");
/// assert(head.status == 200);
/// assert(head.framing == Framing.contentLength);
/// assert(head.contentLength == 2);
/// ---
struct Head {
	const(char)[] reason; /// The reason phrase, such as `OK`; it may be empty.
	const(char)[] fields; /// The field lines, each ending in CRLF; walk them with `fieldsOf`.
	size_t size; /// The head's bytes, its blank line included, which the body follows.
	ulong contentLength; /// The body's length when `framing` is `Framing.contentLength`.
	ushort status; /// Such as 200.
	Progress progress; /// Whether the rest was read.
	Framing framing; /// How the body ends.
}

/// Reads a response head from the start of `bytes`, the response to a `method` request, and works out how its body is framed.
/// A 1xx status other than 101 is an interim response: skip its `size` bytes and read the next head.
///
/// Its `progress` is `Progress.needMore` until `bytes` holds the whole head, and `Progress.malformed` if the head is not HTTP/1.1, is longer than `maxHeadSize`, or gives a `Content-Length` that is not one number; only with `Progress.ok` are the other members set.
///
/// Params:
///   bytes = Received response bytes starting at the status line.
///   method = Request method (which tells a bodyless `HEAD` response apart).
///
/// Returns: Parsed `Head` with `progress`, status, fields, and body framing.
///
/// Examples:
/// ---
/// static immutable text = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n";
/// assert(parseHead(text[0 .. 20], "GET").progress == Progress.needMore);
/// auto head = parseHead(text, "GET");
/// assert(head.progress == Progress.ok);
/// assert(head.reason == "OK");
/// assert(head.framing == Framing.chunked);
/// assert(head.size == text.length);
/// assert(parseHead(text, "HEAD").framing == Framing.none);
/// assert(parseHead("HTTP/2 200\r\n\r\n", "GET").progress == Progress.malformed);
/// ---
Head parseHead(const(char)[] bytes, const(char)[] method) {
	Head head;
	immutable end = bytes.find("\r\n\r\n");
	if (end == fp.pointer.notFound) {
		head.progress = bytes.length > maxHeadSize ? Progress.malformed : Progress.needMore;
		return head;
	}
	head.progress = Progress.malformed;
	if (end + 4 > maxHeadSize) return head;
	size_t lineEnd = 0;
	while (bytes[lineEnd] != '\r') ++lineEnd;
	if (bytes[lineEnd + 1] != '\n') return head;
	auto line = bytes[0 .. lineEnd];
	if (line.length < 12 || line[0 .. 7] != "HTTP/1." || line[7] < '0' || line[7] > '9' || line[8] != ' ' || (line.length > 12 && line[12] != ' ')) return head;
	const parsedStatus = fp.string.numbers.parseUnsigned(line[9 .. 12]);
	if (parsedStatus.isNull) return head;
	assert(parsedStatus.get.value <= 999, "three-digit status code fits in 0..999");
	immutable status = cast(ushort) parsedStatus.get.value;
	head.status = status;
	head.reason = line.length > 12 ? line[13 .. $] : null;
	head.fields = lineEnd == end ? null : bytes[lineEnd + 2 .. end + 2];
	head.size = end + 4;

	bool chunked = false;
	bool coded = false;
	bool hasLength = false;
	ulong contentLength = 0;
	for (auto rest = head.fields; rest.length;) {
		size_t stop = 0;
		while (rest[stop] != '\r') ++stop;
		if (rest[stop + 1] != '\n') return head;
		auto text = rest[0 .. stop];
		rest = rest[stop + 2 .. $];
		size_t colon = 0;
		while (colon < text.length && text[colon] != ':') ++colon;
		if (colon == text.length || !text[0 .. colon].validName || !text[colon + 1 .. $].validValue) return head;
		auto parsedField = field(text);
		if (parsedField.name.equalIgnoringCase("transfer-encoding")) {
			coded = true;
			// The last coding applied decides whether the body is chunked.
			immutable comma = parsedField.value.findLast(',');
			const last = comma == fp.pointer.notFound ? parsedField.value : parsedField.value[comma + 1 .. $];
			chunked = last.trimStart(" \t").equalIgnoringCase("chunked");
		} else if (parsedField.name.equalIgnoringCase("content-length")) {
			const length = fp.string.numbers.parseUnsigned(parsedField.value);
			if (length.isNull || (hasLength && length.get.value != contentLength)) return head;
			hasLength = true;
			contentLength = length.get.value;
		}
	}

	if (method.equalIgnoringCase("HEAD") || (status >= 100 && status < 200) || status == 204 || status == 304) head.framing = Framing.none;
	else if (coded) head.framing = chunked ? Framing.chunked : Framing.close;
	else if (hasLength) {
		head.framing = Framing.contentLength;
		head.contentLength = contentLength;
	} else head.framing = Framing.close;
	head.progress = Progress.ok;

	assert(head.size <= bytes.length, "head size within input bytes");
	assert(head.size <= maxHeadSize, "head size within maxHeadSize");
	assert(head.status <= 999, "status code within 0..999");
	return head;
}

/// The field lines of a head, as a range of `Header`s in the order they arrived.
///
/// Examples:
/// ---
/// Fields fields = parseHead("HTTP/1.1 200 OK\r\nA: 1\r\n\r\n", "GET").fieldsOf;
/// assert(!fields.empty);
/// assert(fields.front == Header("A", "1"));
/// ---
struct Fields {
	/// Remaining unparsed CRLF-terminated header lines.
	const(char)[] rest;

	/// Whether every field has been visited.
	///
	/// Returns: True when no header lines remain.
	///
	/// Examples:
	/// ---
	/// assert(parseHead("HTTP/1.1 200 OK\r\n\r\n", "GET").fieldsOf.empty);
	/// ---
	bool empty() const @nogc nothrow {
		return rest.length == 0;
	}

	/// The field this range is on.
	///
	/// Returns: Current `Header` field.
	///
	/// Examples:
	/// ---
	/// assert(parseHead("HTTP/1.1 200 OK\r\nA: 1\r\n\r\n", "GET").fieldsOf.front == Header("A", "1"));
	/// ---
	Header front() const @nogc nothrow {
		assert(!empty, "fields range is non-empty");
		assert(rest.contains("\r\n"), "header line is CRLF-terminated");

		size_t end = 0;
		while (rest[end] != '\r') ++end;
		return field(rest[0 .. end]);
	}

	/// Moves to the next field.
	///
	/// Examples:
	/// ---
	/// auto fields = parseHead("HTTP/1.1 200 OK\r\nA: 1\r\nB: 2\r\n\r\n", "GET").fieldsOf;
	/// fields.popFront();
	/// assert(fields.front.name == "B");
	/// ---
	void popFront() @nogc nothrow {
		assert(!empty, "fields range is non-empty");

		immutable before = rest.length;
		size_t end = 0;
		while (rest[end] != '\r') ++end;
		rest = rest[end + 2 .. $];

		assert(rest.length < before, "popFront advances past current line");
	}
}

// wrapper: names an HTTP head's fields range
/// The fields of `head`, as a range of `Header`s.
///
/// Params:
///   head = Parsed response head with `Progress.ok`.
///
/// Returns: Range of `Header` fields from `head`.
///
/// Examples:
/// ---
/// auto head = parseHead("HTTP/1.1 204 No Content\r\nA: 1\r\nB:  2 \r\n\r\n", "GET");
/// auto fields = head.fieldsOf;
/// assert(fields.front == Header("A", "1"));
/// fields.popFront();
/// assert(fields.front == Header("B", "2"));
/// fields.popFront();
/// assert(fields.empty);
/// ---
Fields fieldsOf(const Head head) {
	assert(head.progress == Progress.ok, "head parsed successfully");
	assert(head.fields.length == 0 || head.fields.endsWith("\r\n"), "fields slice is empty or CRLF-terminated");

	return Fields(head.fields);
}

/// The longest chunk-size or trailer line `decode` waits for before calling the body malformed.
enum size_t maxLineSize = 1 << 12;

/// The most chunked trailer lines `decode` accepts before calling the body malformed.
enum size_t maxTrailers = 1024;

/// Where `decode` is in a response's body.
/// Plain data; make it with `bodyOf`.
///
/// Examples:
/// ---
/// Body body = parseHead("HTTP/1.1 204 No Content\r\n\r\n", "GET").bodyOf;
/// assert(body.validateInvariants);
/// assert(body.ended);
/// ---
struct Body {
	ulong remaining; /// Body bytes left: of the whole body for `Framing.contentLength`, or of the current chunk for `Framing.chunked`.
	/// Number of chunked trailer lines seen so far.
	size_t trailers;
	Framing framing; /// How the body ends.
	/// Current chunked-decoding state machine step.
	Step step;
}

/// Where the body that follows head `head` ends, ready to `decode`.
///
/// Params:
///   head = Parsed response head with `Progress.ok`.
///
/// Returns: Initialized `Body` decoder for `head`.
///
/// Examples:
/// ---
/// auto body = parseHead("HTTP/1.1 204 No Content\r\n\r\n", "GET").bodyOf;
/// assert(body.ended);
/// ---
Body bodyOf(const Head head) {
	assert(head.progress == Progress.ok, "head parsed successfully");
	assert(head.framing == Framing.contentLength || head.contentLength == 0, "contentLength only set for contentLength framing");

	Body body = Body(framing: head.framing, remaining: head.contentLength);
	if (head.framing == Framing.none || (head.framing == Framing.contentLength && head.contentLength == 0)) body.step = Step.done;

	assert(body.step == Step.size || body.step == Step.done, "body starts at size or done");
	assert(body.validateInvariants, "bodyOf leaves the body valid");
	return body;
}

/// Whether all of `body`'s body has been decoded.
/// A body framed by `Framing.close` never ends here: it ends when the connection does.
///
/// Params:
///   body = Body decoder state to query.
///
/// Returns: True if decoding has reached the end of the body.
///
/// Examples:
/// ---
/// Body body = Body(framing: Framing.contentLength, remaining: 1);
/// char[1] single = 'x';
/// assert(!body.ended);
/// assert(body.decode(single[]).produced == 1);
/// assert(body.ended);
/// ---
bool ended(ref const Body body) {
	assert(body.validateInvariants, "ended needs a valid body");

	return body.step == Step.done;
}

/// Whether `body`'s framing, step, remaining byte count, and trailer count are mutually consistent.
///
/// Params:
///   body = Body decoder state to validate.
///
/// Returns: True if all structural invariants hold.
///
/// Examples:
/// ---
/// auto body = parseHead("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n", "GET").bodyOf;
/// assert(body.validateInvariants);
/// ---
bool validateInvariants(ref const Body body) {
	if (body.trailers > maxTrailers) return false;
	if (body.framing == Framing.contentLength && body.step == Step.done && body.remaining != 0) return false;
	if (body.framing == Framing.close && body.step == Step.done) return false;
	return true;
}

/// What `decode` did.
///
/// Examples:
/// ---
/// char[3] bytes = "abc";
/// Body body = Body(framing: Framing.contentLength, remaining: 3);
/// Decoded decoded = body.decode(bytes[]);
/// assert(decoded.produced == 3);
/// assert(decoded.used == 3);
/// assert(!decoded.malformed);
/// ---
struct Decoded {
	size_t used; /// Bytes of the input consumed; keep the rest, and add more to it, for the next call.
	size_t produced; /// Body bytes now at the start of the input.
	bool malformed; /// The chunked framing was not HTTP/1.1; nothing more can be read.
}

/// Decodes `bytes`, the next received bytes of `body`'s body, in place: the body bytes among them are moved to their start, so chunk framing is removed without a second buffer.
/// It stops where the body ends, leaving any bytes after it unused, and before a partial chunk-size line, which needs more bytes.
///
/// Its `malformed` is set if the chunk framing is broken or a chunk-size or trailer line is longer than `maxLineSize`; `body` is then left where it was.
///
/// Params:
///   body = Body decoder state to advance.
///   bytes = Mutable buffer of received body bytes decoded in place.
///
/// Returns: `Decoded` counts of consumed and produced bytes, or `malformed` on framing error.
///
/// Examples:
/// ---
/// char[17] bytes = "3\r\nabc\r\n0\r\n\r\nnext";
/// Body body = Body(framing: Framing.chunked);
/// auto decoded = body.decode(bytes[]);
/// assert(bytes[0 .. decoded.produced] == "abc");
/// assert(decoded.used == 13);
/// assert(body.ended);
/// ---
Decoded decode(ref Body body, char[] bytes) @trusted {
	assert(body.validateInvariants, "decode needs a valid body");

	Decoded decoded;
	final switch (body.framing) {
	case Framing.none:
		break;
	case Framing.close:
		decoded.used = decoded.produced = bytes.length;
		break;
	case Framing.contentLength:
		immutable taken = body.remaining < bytes.length ? cast(size_t) body.remaining : bytes.length;
		body.remaining -= taken;
		if (body.remaining == 0) body.step = Step.done;
		decoded.used = decoded.produced = taken;
		break;
	case Framing.chunked:
		decoded = body.decodeChunked(bytes);
		break;
	}

	assert(body.validateInvariants, "decode leaves the body valid");
	assert(decoded.produced <= decoded.used, "produced bytes do not exceed consumed bytes");
	assert(decoded.used <= bytes.length, "consumed bytes within input length");
	return decoded;
}


// --- helpers -----------------------------------------------------------------

private enum Step : ubyte { size, data, dataEnd, trailer, done }

private bool isSchemeCharacter(char character, bool afterFirst) {
	if ((character >= 'a' && character <= 'z') || (character >= 'A' && character <= 'Z')) return true;
	return afterFirst && ((character >= '0' && character <= '9') || character == '+' || character == '-' || character == '.');
}

// Splits `url.authority` into `url.host` and `url.port`, rejecting credentials or malformed ports.
private bool parseAuthority(ref Url url) {
	if (url.authority.contains('@')) return false;
	const(char)[] port;
	if (url.authority.length && url.authority[0] == '[') {
		size_t close = 1;
		while (close < url.authority.length && url.authority[close] != ']') ++close;
		if (close == url.authority.length) return false;
		url.host = url.authority[1 .. close];
		auto after = url.authority[close + 1 .. $];
		if (after.length && after[0] != ':') return false;
		if (after.length) port = after[1 .. $];
	} else {
		size_t colon = 0;
		while (colon < url.authority.length && url.authority[colon] != ':') ++colon;
		url.host = url.authority[0 .. colon];
		if (colon < url.authority.length) port = url.authority[colon + 1 .. $];
	}
	immutable file = url.scheme.equalIgnoringCase("file");
	if (url.host.length == 0 && !(file && url.target.startsWith('/'))) return false;
	if (port.length) {
		const parsedPort = fp.string.numbers.parseUnsigned(port);
		if (parsedPort.isNull || parsedPort.get.value > ushort.max) return false;
		url.port = cast(ushort) parsedPort.get.value;
	} else if (url.scheme.equalIgnoringCase("http")) {
		url.port = 80;
	} else if (url.scheme.equalIgnoringCase("https")) {
		url.port = 443;
	} else {
		url.port = 0;
	}
	return true;
}

// The name and value of the field line `line`, which must hold a colon.
private Header field(const(char)[] line) {
	assert(line.contains(':'), "header line contains a colon");

	size_t colon = 0;
	while (line[colon] != ':') ++colon;
	auto parsed = Header(line[0 .. colon], line[colon + 1 .. $].trim(" \t"));

	assert(parsed.name.length + 1 + parsed.value.length <= line.length, "parsed header fits within line");
	return parsed;
}

// `decode` for a chunked body: moves each chunk's data down over the framing before it, as far as whole size lines and chunk ends reach.
private Decoded decodeChunked(ref Body body, char[] bytes) @trusted {
	assert(body.framing == Framing.chunked, "body uses chunked framing");

	Decoded decoded;
	immutable saved = body;
	size_t i = 0;
	size_t produced = 0;
	for (;;) {
		final switch (body.step) {
		case Step.done:
			decoded.used = i;
			decoded.produced = produced;
			return decoded;
		case Step.size, Step.trailer:
			size_t lineEnd = i;
			while (lineEnd < bytes.length && bytes[lineEnd] != '\n') ++lineEnd;
			if (lineEnd - i > maxLineSize) goto broken;
			if (lineEnd == bytes.length) {
				decoded.used = i;
				decoded.produced = produced;
				return decoded;
			}
			auto line = bytes[i .. lineEnd];
			if (line.length && line[$ - 1] == '\r') line = line[0 .. $ - 1];
			assert(line.length <= maxLineSize, "chunk line within maxLineSize");
			i = lineEnd + 1;
			if (body.step == Step.trailer) {
				if (line.length == 0) body.step = Step.done;
				else if (++body.trailers > maxTrailers) goto broken;
				break;
			}
			size_t digits = 0;
			while (digits < line.length && line[digits].isHexDigit) ++digits;
			const chunkSize = fp.string.numbers.parseUnsigned(line[0 .. digits], 16);
			if (chunkSize.isNull || (digits < line.length && line[digits] != ';' && line[digits] != ' ' && line[digits] != '\t')) goto broken;
			body.remaining = chunkSize.get.value;
			body.step = body.remaining ? Step.data : Step.trailer;
			break;
		case Step.data:
			immutable taken = body.remaining < bytes.length - i ? cast(size_t) body.remaining : bytes.length - i;
			// The output trails the input, so the move is forward; slice copies refuse overlap.
			assert(produced <= i, "output cursor does not pass input cursor");
			assert(i + taken <= bytes.length, "chunk copy stays within input");
			if (taken != 0 && produced != i) fp.lifecycle.copy(bytes[produced .. produced + taken], bytes[i .. i + taken]);
			i += taken;
			produced += taken;
			body.remaining -= taken;
			if (body.remaining) {
				decoded.used = i;
				decoded.produced = produced;
				return decoded;
			}
			body.step = Step.dataEnd;
			break;
		case Step.dataEnd:
			if (bytes.length - i < 2) {
				decoded.used = i;
				decoded.produced = produced;
				return decoded;
			}
			if (bytes[i .. i + 2] != "\r\n") goto broken;
			i += 2;
			assert(body.remaining == 0, "chunk bytes fully consumed before CRLF");
			body.step = Step.size;
			break;
		}
	}
broken:
	body = saved;
	return Decoded(0, 0, true);
}


// --- tests -------------------------------------------------------------------

version (unittest) {
	private struct Trickled {
		size_t produced;
		bool malformed;
		bool ended;
	}

	// Feeds `text` to a fresh body one byte at a time, as a slow connection would, collecting what it produces into `out_`.
	private Trickled trickle(Framing framing, ulong contentLength, const(char)[] text, ref char[64] out_) {
		Trickled trickled;
		Body body = Body(framing: framing, remaining: contentLength);
		char[64] pending;
		size_t held = 0;
		foreach (character; text) {
			pending[held++] = character;
			auto decoded = body.decode(pending[0 .. held]);
			if (decoded.malformed) {
				trickled.malformed = true;
				return trickled;
			}
			if (decoded.produced) fp.lifecycle.copy(out_[trickled.produced .. trickled.produced + decoded.produced], pending[0 .. decoded.produced]);
			trickled.produced += decoded.produced;
			foreach (index; decoded.used .. held) pending[index - decoded.used] = pending[index];
			held -= decoded.used;
			if (body.ended) break;
		}
		trickled.ended = body.ended;
		return trickled;
	}
}

@system unittest {
	assert("".equalIgnoringCase(""), "case-insensitive comparison matches");
	assert(!"a".equalIgnoringCase("b"), "case-insensitive comparison returns false for different strings");
	assert("ETAG".equalIgnoringCase("etag"), "case-insensitive comparison matches");
	assert("a".validName, "valid HTTP header/method name is accepted");
	assert(!"a:b".validName, "invalid HTTP header/method name is rejected");
	assert(!"é".validName, "invalid HTTP header/method name is rejected");
	assert("".validValue, "valid HTTP header value is accepted");
	assert("a\tb".validValue, "valid HTTP header value is accepted");
	assert(!"a\nb".validValue, "invalid HTTP header value is rejected");
	assert(!"\x7f".validValue, "invalid HTTP header value is rejected");

	auto url = parseUrl("HTTP://Example.com:81").get;
	assert(url.scheme == "HTTP", "the scheme keeps its case");
	assert(url.host == "Example.com", "the host keeps its case");
	assert(url.port == 81, "explicit port 81 was parsed");
	assert(url.target == "", "a URL with no path has an empty target");
	url = parseUrl("http://h?x#y").get;
	assert(url.authority == "h", "the fragment is not part of the authority");
	assert(url.port == 80, "default HTTP port 80 was selected");
	assert(url.target == "?x", "the target keeps the query and drops the fragment");
	assert(parseUrl("ws://h/").get.port == 0, "a scheme with no default port gets port 0");
	assert(parseUrl("https://h/").get.port == 443, "default HTTPS port 443 was selected");
	assert(parseUrl("http://h:/").get.port == 80, "an empty port means the scheme's default");
	assert(parseUrl("http://[::1]").get.host == "::1", "the brackets are not part of an IPv6 host");
	assert(parseUrl("http://").isNull, "malformed URL is rejected by parseUrl");
	assert(parseUrl("http://:80/").isNull, "malformed URL is rejected by parseUrl");
	assert(parseUrl("http://h:65536").isNull, "malformed URL is rejected by parseUrl");
	assert(parseUrl("http://h:8x").isNull, "malformed URL is rejected by parseUrl");
	assert(parseUrl("http://[::1/").isNull, "malformed URL is rejected by parseUrl");
	assert(parseUrl("http://[::1]x").isNull, "malformed URL is rejected by parseUrl");
	url = parseUrl("FILE:///C:/a%20b?q#f").get;
	assert(url.host == "", "a file URL with three slashes has no host");
	assert(url.authority == "", "a file URL with three slashes has no authority");
	assert(url.port == 0, "absent port defaults to zero");
	assert(url.target == "/C:/a%20b?q", "the target stays percent-encoded and drops the fragment");
	assert(parseUrl("file://server/share").get.host == "server", "a file URL can name a server host");
	assert(parseUrl("file://").isNull, "malformed URL is rejected by parseUrl");
	assert(parseUrl("file://?q").isNull, "malformed URL is rejected by parseUrl");
	assert(parseUrl("ftp:///p").isNull, "malformed URL is rejected by parseUrl");
	assert(parseUrl("http://h/a b").isNull, "malformed URL is rejected by parseUrl");
	assert(parseUrl("http://h/\r\n").isNull, "malformed URL is rejected by parseUrl");
	assert(parseUrl("1http://h").isNull, "malformed URL is rejected by parseUrl");
	assert(parseUrl("").isNull, "malformed URL is rejected by parseUrl");

	static import fp.testing;
	static immutable string[2][4] encoded = [["/odd%2g%2", "/odd%2g%2"], ["%41%62%", "Ab%"], ["%e2%82%AC", "€"], ["plain", "plain"]];
	foreach (pair; encoded) {
		auto decoded = percentDecoded(pair[0]).get;
		scope(exit) fp.string.free(decoded);
		assert(fp.string.slice(decoded) == pair[1], "each escape decodes to its byte");
	}
	assert(!percentDecoded("").isNull, "percent-decoding succeeded");
	assert(percentDecoded("").get.isNull, "percent-decoding empty string produces empty String");
	auto previous = fp.testing.limitAllocations(0);
	const refused = percentDecoded("x");
	fp.testing.restoreAllocator(previous);
	assert(refused.isNull, "percent-decoding returns empty on allocation refusal");
	// One allocation holds the plain run; for some run length it is full, so appending the decoded byte is refused too.
	char[67] escaped = 'a';
	size_t refusedAppends = 0;
	foreach (run; 1 .. 64) {
		escaped[run] = '%';
		escaped[run + 1] = '4';
		escaped[run + 2] = '1';
		const rationed = fp.testing.limitAllocations(1);
		auto partial = percentDecoded(escaped[0 .. run + 3]);
		fp.testing.restoreAllocator(rationed);
		escaped[run] = 'a';
		if (partial.isNull) {
			++refusedAppends;
			continue;
		}
		assert(fp.string.slice(partial.get)[run] == 'A', "a granted budget decodes the escape");
		fp.string.free(partial.get);
	}
	assert(refusedAppends > 0, "some run fills its allocation, so the decoded byte needs another");
}

@system unittest {
	static import fp.testing;
	fp.string.String out_;
	scope(exit) fp.string.free(out_);
	assert(out_.writeRequestLine("GET", ""), "request line written to buffer");
	assert(out_.writeField("Host", "h"), "header field written to buffer");
	assert(out_.endHead(), "request head terminator was written");
	assert(fp.string.slice(out_) == "GET / HTTP/1.1\r\nHost: h\r\n\r\n", "a bodiless GET is a request line, a Host field and a blank line");
	immutable before = fp.string.size(out_);
	auto previous = fp.testing.limitAllocations(0);
	assert(!out_.writeField("Long", "value that cannot fit in what the array has left"), "a field that cannot grow the buffer is refused");
	fp.testing.restoreAllocator(previous);
	assert(fp.string.size(out_) == before, "buffer size is unchanged after refused write");
}

@system unittest {
	auto head = parseHead("HTTP/1.0 404\r\n\r\n", "GET");
	assert(head.progress == Progress.ok, "response head parsed successfully");
	assert(head.status == 404, "parsed status code is 404");
	assert(head.reason.length == 0, "empty reason phrase has length zero");
	assert(head.fields.length == 0, "response head has no header fields");
	assert(head.framing == Framing.close, "framing defaults to connection close");
	head = parseHead("HTTP/1.1 200 OK\r\nContent-Length: 5\r\ncontent-length: 5\r\n\r\nhello", "GET");
	assert(head.framing == Framing.contentLength, "framing uses Content-Length");
	assert(head.contentLength == 5, "parsed Content-Length is 5");
	assert(head.size == 57, "parsed head consumed 57 bytes");
	head = parseHead("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nTransfer-Encoding: gzip, Chunked\r\n\r\n", "GET");
	assert(head.framing == Framing.chunked, "framing uses chunked transfer encoding");
	assert(parseHead("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked, gzip\r\n\r\n", "GET").framing == Framing.close, "an unknown coding after chunked frames by close");
	assert(parseHead("HTTP/1.1 304 Not Modified\r\nContent-Length: 9\r\n\r\n", "GET").framing == Framing.none, "a 304 response has no body");
	assert(parseHead("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n", "head").framing == Framing.none, "a HEAD response has no body");
	head = parseHead("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\n\r\n", "GET");
	assert(head.status == 100, "parsed interim status code is 100");
	assert(head.framing == Framing.none, "interim 100 response has no body framing");
	assert(head.size == 25, "interim response head consumed 25 bytes");

	assert(parseHead("", "GET").progress == Progress.needMore, "an empty head needs more bytes");
	assert(parseHead("HTTP/1.1 200 OK\r\n\r", "GET").progress == Progress.needMore, "a head missing its final newline needs more bytes");
	foreach (bad; ["HTTP/1.1 20 OK\r\n\r\n", "HTTP/1.1 2x0 OK\r\n\r\n", "HTTP/1.1 200OK\r\n\r\n", "HTTP/1.1  200\r\n\r\n",
			"HTTP/1.1 200 OK\r\nNoColon\r\n\r\n", "HTTP/1.1 200 OK\r\n Folded: x\r\n\r\n", "HTTP/1.1 200 OK\r\nA: \x01\r\n\r\n", "HTTP/1.1 200 OK\r\nA: x\ry\r\n\r\n", "HTTP/1.1 200 OK\rX\r\n\r\n",
			"HTTP/1.1 200 OK\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: -1\r\n\r\n",
			"HTTP/1.1 200 OK\r\nContent-Length:\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: 99999999999999999999\r\n\r\n"])
		assert(parseHead(bad, "GET").progress == Progress.malformed, "a malformed head is rejected");

	// A head that never ends stops being waited for once it passes the limit.
	fp.dynarray.DynamicArray!char big;
	scope(exit) fp.dynarray.free(big);
	assert(fp.dynarray.growToSize(big, maxHeadSize + 1) !is null, "buffer allocation succeeded");
	fp.lifecycle.fill(big[0 .. maxHeadSize + 1], 'a');
	assert(parseHead(big[0 .. maxHeadSize], "GET").progress == Progress.needMore, "a head at maxHeadSize may still complete");
	assert(parseHead(big[0 .. maxHeadSize + 1], "GET").progress == Progress.malformed, "a head past maxHeadSize is rejected");
}

@system unittest {
	char[64] out_;
	auto trickled = trickle(Framing.contentLength, 3, "abcdef", out_);
	assert(trickled.ended, "content-length body ended at its length");
	assert(out_[0 .. trickled.produced] == "abc", "content-length body stops at its length");
	trickled = trickle(Framing.close, 0, "abc", out_);
	assert(!trickled.ended, "body has not ended yet");
	assert(out_[0 .. trickled.produced] == "abc", "close-framed body passes through as it arrives");
	trickled = trickle(Framing.chunked, 0, "4;x=y\r\nWiki\r\nA \r\npedia in\r\n\r\n0\r\nT: 1\r\n\r\nafter", out_);
	assert(trickled.ended, "chunked body reached its terminator");
	assert(out_[0 .. trickled.produced] == "Wikipedia in\r\n", "chunked body decodes, skipping extensions and trailers");
	trickled = trickle(Framing.chunked, 0, "1\n!\r\n0\n\n", out_);
	assert(trickled.ended, "chunked body reached its terminator");
	assert(out_[0 .. trickled.produced] == "!", "chunk lines ending in a bare LF decode");
	trickled = trickle(Framing.chunked, 0, "2\r\nab", out_);
	assert(!trickled.ended, "body has not ended yet");
	assert(!trickled.malformed, "body decoding reported no framing error");
	assert(out_[0 .. trickled.produced] == "ab", "a partial chunk yields what has arrived");
	foreach (bad; ["x\r\n", "\r\n", "3\r\nabcXY", "1x\r\n"]) assert(trickle(Framing.chunked, 0, bad, out_).malformed, "malformed chunked input was rejected");

	// A broken chunk leaves the body where the call found it.
	char[11] bytes = "2\r\nab\r\nzz\r\n";
	Body body = Body(framing: Framing.chunked);
	const decoded = body.decode(bytes[0 .. 7]);
	assert(decoded.produced == 2, "chunk decoder produced 2 payload bytes");
	assert(decoded.used == 7, "chunk decoder consumed 7 wire bytes");
	immutable before = body;
	assert(body.decode(bytes[7 .. 11]).malformed, "invalid chunk framing was rejected");
	assert(body == before, "decoder state is unchanged after framing error");

	// A chunk size too big to count is broken, as is a size line longer than the limit.
	char[19] huge = "10000000000000000\r\n";
	body = Body(framing: Framing.chunked);
	assert(body.decode(huge[]).malformed, "overflowing chunk size was rejected");
	char[maxLineSize + 2] longLine = '0';
	body = Body(framing: Framing.chunked);
	assert(body.decode(longLine[]).malformed, "overlong chunk-size line was rejected");
}

@system unittest {
	static import fp.algorithms;
	enum size_t most = 1 << 13;
	static char[most] original, wire, whole, pending, split;
	auto random = fp.algorithms.createRandom(1971);

	// Decodes `wire[0 .. wireSize]` fed in pieces of up to `piece` bytes into `split`, as a connection's reads arrive.
	static Decoded feed(ref fp.algorithms.Random random, size_t wireSize, size_t piece, ref bool ended) {
		Body body = Body(framing: Framing.chunked);
		size_t fed = 0;
		size_t held = 0;
		size_t produced = 0;
		while (fed < wireSize && !body.ended) {
			immutable more = 1 + fp.algorithms.randomBelow(random, piece);
			immutable taken = more < wireSize - fed ? more : wireSize - fed;
			fp.lifecycle.copy(pending[held .. held + taken], wire[fed .. fed + taken]);
			fed += taken;
			held += taken;
			auto decoded = body.decode(pending[0 .. held]);
			if (decoded.malformed) return decoded;
			if (decoded.produced) fp.lifecycle.copy(split[produced .. produced + decoded.produced], pending[0 .. decoded.produced]);
			produced += decoded.produced;
			if (held > decoded.used) fp.lifecycle.copy(pending[0 .. held - decoded.used], pending[decoded.used .. held]);
			held -= decoded.used;
		}
		ended = body.ended;
		return Decoded(fed - held, produced, false);
	}

	size_t damaged = 0;
	size_t malformed = 0;
	foreach (round; 0 .. 400) {
		size_t wireSize = 0;
		size_t written = 0;
		foreach (chunk; 0 .. fp.algorithms.randomBelow(random, 6)) {
			immutable chunkSize = 1 + fp.algorithms.randomBelow(random, round % 9 == 0 ? 700 : 40);
			const formatted = fp.string.format("%zx%s\r\n", chunkSize, fp.algorithms.randomChance(random, 1, 4) ? ";name=value".ptr : "".ptr);
			assert(!formatted.isNull, "request formatting succeeded");
			auto line = formatted.get;
			scope(exit) fp.string.free(line);
			immutable lineSize = fp.string.size(line);
			fp.lifecycle.copy(wire[wireSize .. wireSize + lineSize], fp.string.slice(line));
			wireSize += lineSize;
			foreach (i; 0 .. chunkSize) original[written + i] = wire[wireSize + i] = cast(char) ('a' + fp.algorithms.randomBelow(random, 26));
			written += chunkSize;
			wireSize += chunkSize;
			fp.lifecycle.copy(wire[wireSize .. wireSize + 2], "\r\n");
			wireSize += 2;
		}
		const(char)[] tail = fp.algorithms.randomChance(random, 1, 3) ? "0\r\nTrailer: yes\r\n\r\n" : "0\r\n\r\n";
		fp.lifecycle.copy(wire[wireSize .. wireSize + tail.length], tail);
		wireSize += tail.length;
		immutable intact = !fp.algorithms.randomChance(random, 1, 3);
		if (!intact) {
			++damaged;
			wire[fp.algorithms.randomBelow(random, wireSize)] = "\r\n;0gz "[fp.algorithms.randomBelow(random, 7)];
		}

		fp.lifecycle.copy(whole[0 .. wireSize], wire[0 .. wireSize]);
		Body body = Body(framing: Framing.chunked);
		immutable once = body.decode(whole[0 .. wireSize]);
		if (intact) {
			assert(!once.malformed, "single-pass chunk decode succeeded");
			assert(body.ended, "body decoder reached end of stream");
			assert(once.used == wireSize, "single-pass decode consumed entire wire buffer");
			assert(whole[0 .. once.produced] == original[0 .. written], "decoded payload matches original body");
		}
		malformed += once.malformed;
		static immutable size_t[3] pieces = [1, 7, 300];
		foreach (piece; pieces) {
			bool ended;
			ended = false;
			immutable pieced = feed(random, wireSize, piece, ended);
			assert(pieced.malformed == once.malformed, "incremental decode matches single-pass validity");
			if (once.malformed) continue;
			assert(ended == body.ended, "incremental decode matches single-pass end state");
			assert(pieced.used == once.used, "incremental decode consumed same byte count");
			assert(split[0 .. pieced.produced] == whole[0 .. once.produced], "incremental decode produced identical bytes");
		}
	}
	assert(damaged > 50, "fuzz loop exercised enough damaged inputs");
	assert(malformed > 10, "fuzz loop caught malformed chunk streams");
	assert(malformed < damaged, "some mutations remained valid chunk streams");
}
