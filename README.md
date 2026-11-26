# bc-fetch

HTTP, JSON, and JSON-RPC for `-betterC` D on [libfp](https://github.com/doir-lang/libfp), targeting both native platforms and `wasm32-wasi`.

## Mental model and constraints

- **Browser-compatible HTTP:** `bc.http` follows the `fetch` model (`start`/`poll`/`readBody` for non-blocking I/O, or `fetch`/`readAll` to block) and promises only what browser `fetch` supports across targets.
  Natively it speaks HTTP/1.1 over sockets with OpenSSL (Linux/macOS) or SChannel (Windows) and resolves host names on a `bc.thread`; on `wasm32-wasi` it delegates to the host's `fetch` via [js/bc-fetch.mjs](js/bc-fetch.mjs).
- **Indexed, editable JSON:** `bc.json` keeps minified JSON text paired with a value index so lookups allocate nothing and `Value` handles remain valid across in-place edits.
- **Qualified factories, UFCS on handles:** Several modules share names like `free`, so keep types, factories, and `free` qualified (`bc.json.parse`, `bc.http.free`), and use UFCS with selective function imports for operations on handles (`started.get.readAll`, `parsed.document.root["count"].integer`).
  Shares the `bc` root package with [bc-threads](https://github.com/doir-lang/bc-threads).
- **Platform requirements:** LDC only (via `libfp`).
  Native non-Windows builds link OpenSSL 3 (`libssl`, `libcrypto`); Windows builds use Winsock and SChannel with no OpenSSL required.

## Quick start

```d
static import bc.http;
import bc.http : readAll;
static import bc.json;
import bc.json : integer, root;

extern(C) int main() {
	bc.http.Request request = { url: "https://example.com/" };
	auto started = bc.http.fetch(request);
	if (started.isNull) return 1;
	scope(exit) bc.http.free(started.get);

	auto response = started.get.readAll;
	if (response.isNull) return 1;

	auto parsed = bc.json.parse(`{"ok":true,"count":3}`);
	if (parsed.error.kind != bc.json.Status.ok) return 1;
	scope(exit) bc.json.free(parsed.document);
	assert(parsed.document.root["count"].integer.get == 3);
	return 0;
}
```

## File map

Files are listed in recommended reading order: self-contained data formats first, then the HTTP protocol parser, the client transport, and the WASI JavaScript host bridge.

### Library (`source/bc/`) and JS host (`js/`)

| Path | Module | Role |
| --- | --- | --- |
| [source/bc/json/package.d](source/bc/json/package.d) | `bc.json` | Indexed JSON document types, read-only navigation, string decoding, and pretty-printing (`parse`, `decode`, `pretty`). |
| [source/bc/json/parser.d](source/bc/json/parser.d) | `bc.json.parser` | Streaming RFC 8259 JSON parser and minifier building the flat value index. |
| [source/bc/json/edit.d](source/bc/json/edit.d) | `bc.json.edit` | In-place JSON document editing (`set`, `append`, `insert`, `replace`, `remove`) preserving `Value` handles. |
| [source/bc/jsonrpc.d](source/bc/jsonrpc.d) | `bc.jsonrpc` | `Content-Length`-framed JSON-RPC messaging over file descriptors (e.g. LSP over stdin/stdout). |
| [source/bc/http/message.d](source/bc/http/message.d) | `bc.http.message` | I/O-free HTTP/1.1 parser and formatter: URLs, request/response heads, and chunked bodies. |
| [source/bc/http/headers.d](source/bc/http/headers.d) | `bc.http.headers` | Ordered case-insensitive HTTP header multimap (`Headers`, `append`, `set`, `get`, `remove`). |
| [source/bc/http/package.d](source/bc/http/package.d) | `bc.http` | Fetch-style HTTP/HTTPS client (`start`, `poll`, `readBody`, `fetch`, `readAll`) and shared native state machine. |
| [source/bc/http/posix.d](source/bc/http/posix.d) | `bc.http.posix` | POSIX non-blocking sockets, DNS lookup thread, and OpenSSL 3 TLS backend. |
| [source/bc/http/windows.d](source/bc/http/windows.d) | `bc.http.windows` | Windows Winsock, DNS lookup thread, and SChannel TLS backend. |
| [source/bc/http/wasi.d](source/bc/http/wasi.d) | `bc.http.wasi` | `wasm32-wasi` host bridge backend delegating to `js/bc-fetch.mjs`. |
| [js/bc-fetch.mjs](js/bc-fetch.mjs) | — | WASI host bridge exporting `createBcHttp` for browser and Node runtimes. |
| [js/bc-fetch-fetcher.mjs](js/bc-fetch-fetcher.mjs) | — | Helper worker used by `bc-fetch.mjs` when blocking `wait`/`fetch` is allowed. |

### Tests and tools

| Path | Role |
| --- | --- |
| [tests/runner.d](tests/runner.d) | `-betterC` unittest runner (add new modules with unittests here). |
| [tools/lint.py](tools/lint.py) | Enforces the rules in [AGENTS.md](AGENTS.md). |
| [tools/doctest.py](tools/doctest.py) | Compiles and runs every DDoc example and reports missing docs. |
| [tools/coverage.py](tools/coverage.py) | Per-module line coverage for the host's compiled backend. |
| [tools/wasi.py](tools/wasi.py) | Builds and runs WASI tests against local test routes (`--node`, `--browser`, `--serve`). |
| [tests/wasi/](tests/wasi/) | WASI test reactor and browser/Node harnesses. |

## Building and testing

Requires [dub](https://dub.pm), LDC, and OpenSSL 3 on Linux/macOS (`libssl-dev` on Debian/Ubuntu; on macOS with Homebrew, pass `-L/opt/homebrew/opt/openssl/lib` via `LIBRARY_PATH` or `lflags-osx`).

```sh
dub build --config=library --compiler=ldc2   # static library
dub test --compiler=ldc2                     # build and run unittests
python3 tools/doctest.py                     # compile and run all DDoc examples
python3 tools/lint.py                        # check AGENTS.md rules
python3 tools/coverage.py                    # host-backend coverage (-v for uncovered lines)
```

## WebAssembly

```sh
python3 tools/wasi.py --node      # build and run WASI tests under Node
python3 tools/wasi.py --browser   # run in headless Firefox
python3 tools/wasi.py --serve     # serve for any browser
```

On `wasm32-wasi`, export `bc_http_wake` (`--export=bc_http_wake`), place [js/bc-fetch.mjs](js/bc-fetch.mjs) and [js/bc-fetch-fetcher.mjs](js/bc-fetch-fetcher.mjs) beside your host script, and wire them in:

```js
import { createBcHttp } from "./bc-fetch.mjs";
const bcHttp = await createBcHttp();
const instance = await WebAssembly.instantiate(module, {
	wasi_snapshot_preview1: wasi.wasiImport,
	...bcHttp.imports,
});
bcHttp.attach(instance);
```

Blocking calls (`wait`, `fetch`, `readAll`) work under Node and on cross-origin-isolated Web Workers via the helper worker.
On a browser's main thread, drive requests non-blockingly from a `bc.http.setWake` hook instead.
Browser security rules also hide `Redirect.manual` status/headers (status `0`, no fields) and report excessive redirects as `Failure.network`.

## Contributing

Read [AGENTS.md](AGENTS.md) for code style, layering, and testing rules.
