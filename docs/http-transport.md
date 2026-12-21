# ServerKitHTTP transport architecture

ServerKitHTTP implements HTTP/1.1 and RFC 6455 WebSockets for
`SKApplication`. It owns the sockets and uses llhttp in strict mode.

| Requirement | How the new transport meets it |
| --- | --- |
| Exact request target | llhttp's `on_url` delivers the raw bytes; `SKHTTPRequest` validates them unchanged. |
| Authorization before 101 | The transport simply does not write the 101 until the delegate decides. Early client bytes are held, never parsed as HTTP. |
| Strict line endings | llhttp's default (non-lenient) mode rejects bare LF, CR without LF, and obsolete folding. |
| Inherited Unix listener | The transport accepts connections itself and checks the kernel peer UID before reading a byte. |

## Selecting the connection event loop

Starting in 0.7.0, the default HTTP server uses native epoll for accepted
sockets on Linux. macOS continues to use libdispatch. Rebuild an existing app
with the new SDK to change its default. An explicit setting in the app
takes precedence over the environment.

To switch a Linux app to libdispatch, set the environment variable before
starting it.

```sh
SERVERKIT_HTTP_TRANSPORT=dispatch serverkit run
```

For a compiled app, use `SERVERKIT_HTTP_TRANSPORT=dispatch ./build/app`.
To choose libdispatch in code, set the option before calling `run` or
`listenOnPort:`.

```objc
app.configuration.useEpoll = NO;
```

The same property is available on `SKHTTPServerConfiguration` for callers of
`SKDefaultHTTPServerFactory`. Both configuration classes read the environment
when created. On Linux, only the exact value `dispatch` selects libdispatch.
Unset the variable or set it to `epoll` and restart to restore the default
when the app has no explicit override.

macOS ignores the environment setting and rejects an explicit `YES` at
startup. If epoll initialization fails on Linux, startup fails. Check the
`transport` field of `http_started` or the `epoll` boolean in server statistics.

Both engines use the same parser, admission rules, handler executor, response
serializer, upload acknowledgements, WebSocket codec, timeouts, resource
limits, and shutdown policy. The control queue still handles TCP and Unix
listeners, worker handoff and peer checks. Applications still link libdispatch.
A custom server factory controls its own transport.

## Layout

ServerKitCore provides the C implementation. The files in ServerKitHTTP
adapt its events and buffers to Objective-C objects and the selected event loop.

| Responsibility | Implementation |
| --- | --- |
| Linux readiness, callback queue and deadline scheduling | `ServerKitHTTP/Linux/SKEpoll.c` |
| Listeners, peer credentials, bounded reads and resource accounting | `transport.c` |
| HTTP/1 parsing, request limits, target validation and upgrade checks | `http.c` with llhttp |
| Response framing, partial writes, gather writes and queue ownership | `response.c` and `output.c` |
| Phase changes, deadlines, keep-alive and callback validity | `connection.c` and `transport.c` |
| Upload chunks and byte reservations through acknowledgement | `upload.c` |
| WebSocket frames, reassembly, close and backpressure | `websocket.c` with SKWebSocketFrame |
| Static file resolution, content type and bounded file reads | `static.c` and `transport.c` |

`SKHTTPTransportServer` owns the dispatch queues and live connection registry.
`SKHTTPTransportConnection` maps readiness events and delegate decisions into
the C state for each connection. A phase change clears outstanding callback
tokens. The output queue retains each buffer owner until the last byte is
written or the segment is discarded. A partial write keeps its position in
the first segment. Pending control frames cannot split a data frame.

## Threading model

- Each server has a serial control queue for the listener, accepting, and
  shutdown, and several serial connection queues (one per core, at most 16,
  or `connectionQueueCount`; `SKApplication` divides the cores between its
  worker processes).
  Each accepted connection stays on one serial owner, assigned round-robin.
  With libdispatch the owner is a queue with read, write and timer sources.
  With epoll each owner is a dedicated thread. The loop uses level-triggered
  reads, enables write notifications only after a blocked write, and computes
  the wait from monotonic deadlines even while reads are paused. An eventfd
  wakes the thread for bounded batches of queued completions. Shutdown drains
  accepted work before freeing the poller. Later completions run on a fallback
  queue after the loop has stopped, so a late upload receiver can be cancelled.
- The connection table, connection counts, and aggregate budgets are shared
  across connection queues and guarded by a lock in the server.
- Transport and handler queues drain their autorelease pools after every block.
- Delegate and application callbacks run on a concurrent handler queue.
  Per-WebSocket open, message, and close callbacks go through a serial queue
  that targets the handler queue, so they arrive in order.
- A delegate that implements `HTTPServerShouldInvokeRequestCallbacksInline:`
  and returns YES receives `didReceiveRequestHeaders` and `didReceiveRequest`
  directly on the connection's queue instead. Those callbacks must then return
  quickly and never block: they hold up every connection on that queue.
  `SKApplication` opts in, because its callbacks only validate, route, and hand
  application code to its executor. This removes two queue hops per request.
  Completions always re-enter the connection queue asynchronously, so calling
  a completion from inside the callback is safe.
- A delegate that implements `HTTPServer:shouldAdmitRequestHeaders:` decides
  per request whether the admission step runs at all. NO buffers the body
  within the configured limits without calling `didReceiveRequestHeaders`.
  `SKApplication` returns YES only for POST and PUT requests when the app has
  streaming routes. Both capabilities are read once, when the server starts.
- Every asynchronous callback (response, upload admission, chunk
  acknowledgement, finalization, upgrade decision, message consumption) carries
  a single-use token. A late or duplicate completion is ignored and can never
  act on a later request on a keep-alive connection.
- Each connection arms one timer to the earliest of its active deadlines
  (connection, read, header, body, admission, handler, upload idle and total,
  finalization, write, upgrade, message, close handshake, linger).
- Libdispatch closes a descriptor after both sources are cancelled. The
  epoll loop unregisters it before close. Each registration has a generation
  number so an old event cannot reach a new connection using the same slot
  or descriptor.

## Listeners

- `startOnPort:error:` creates and binds a TCP listener (see
  `SKHTTPCreateTCPListeningSocket`, which applies the same socket options).
- `startWithListeningSocket:allowedPeerUID:error:` serves an inherited Unix
  listener and accepts only peers with the given UID.
- `startWithInheritedTCPListeningSocket:error:` serves an inherited, already
  listening TCP socket (IPv4 or IPv6, `SO_ACCEPTCONN` set). The descriptor is
  duplicated with close-on-exec and set non-blocking; the caller keeps
  ownership of its copy. `SKApplication` uses this in worker processes, which
  all accept from one socket that their supervisor opened. Several processes
  waking for one connection is harmless: the losers get `EAGAIN` and wait for
  the next one.

## Connection lifecycle

1. **Head.** Bytes go to the parser, which enforces target, request-line,
   header-byte, header-count, name, and value limits as it parses.
2. **Admission.** If the delegate implements
   `HTTPServer:didReceiveRequestHeaders:completion:` (and, when it implements
   `HTTPServer:shouldAdmitRequestHeaders:`, that returns YES), reading pauses
   until it chooses buffer, stream, or reject.
3. **Body.** Buffered bodies reserve their declared length against the
   aggregate budget before reading. Streaming bodies are delivered in chunks of
   at most `maxUploadChunkBytes`; the transport reads only as much as the
   per-request and aggregate upload budgets allow and waits for each
   acknowledgement before delivering the next chunk.
4. **Handler, then response.** Response capacity is reserved before any body
   byte is touched. Bodies are written straight from the response's `NSData`
   without an extra copy.
5. **Close.** After a non-keep-alive response, the transport shuts down its
   write side and briefly discards input (a lingering close) so unread client
   bytes cannot turn the close into a reset that destroys the response. A
   lingering connection no longer counts toward `maxConcurrentConnections`, so
   a client that reconnects immediately is not refused; lingering connections
   are capped separately at the same number and close at once beyond that.

Bytes that arrive after a complete request while it is being handled are
treated as pipelining: the current response is sent with `Connection: close`
and the connection then closes.

## WebSockets

An upgrade must be `GET` over HTTP/1.1 with `Upgrade: websocket`,
`Connection: upgrade`, `Sec-WebSocket-Version: 13` (otherwise 426), a canonical
16-byte `Sec-WebSocket-Key`, and no body. Other `Upgrade` values are rejected.
Upgrades are never passed to `HTTPServer:didReceiveRequest:completion:`.

After acceptance the codec enforces the RFC 6455 rules listed in `SECURITY.md`.
One message is outstanding at a time: reading pauses until the delegate calls
the message completion. Outbound messages are queued as whole frames, bounded
per connection and process-wide, and control frames are only inserted between
frames. Close handling:

| Situation | Behavior |
| --- | --- |
| Peer sends close | Echo the code (or an empty close for no status), then close TCP. |
| Application calls `closeWithCode:` | Queued messages are sent, then the close frame; TCP closes when the peer answers or after 2 seconds. |
| Protocol or limit violation | Unsent messages are dropped, the close frame is sent, then TCP closes. |
| `-stop` | Close code 1012, then TCP closes within the shutdown deadline. |

`webSocketDidClose` reports the peer's code when the peer sent a close frame,
the server's code when only the server did, and 1006 otherwise.

## Testing

CMake builds the transport fixtures. Run `ctest --test-dir build -L network
--output-on-failure` to exercise them on loopback. The transport core checks
in `scripts/test-transport-cores.sh` run with AddressSanitizer and UBSan.
On Linux, `ctest --test-dir build -L epoll --output-on-failure` runs the C
loop tests, application and HTTP suites, and WebSocket transport and wire
tests with epoll selected. Use `-L dispatch` to check the libdispatch fallback.
The SDK test exercises rolling worker replacement with the Linux default
and the explicit libdispatch fallback.
The optional `scripts/test-websocket-autobahn.sh` uses Docker and writes
its report to `build/autobahn/`.
