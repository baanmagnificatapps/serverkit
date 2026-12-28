# how serverkit handles http connections

`ServerKitHTTP` manages sockets for `SKApplication`. it supports http/1.1 and websockets under rfc 6455. it uses `llhttp` in strict mode.

| check | what happens |
|---|---|
| request target | `on_url` passes the original bytes to `SKHTTPRequest` for validation. |
| websocket upgrade | the server waits for the delegate to approve the upgrade before sending `101`. it holds any early client data and keeps it out of the http parser. |
| line endings | the parser rejects a lone line feed, a carriage return without a line feed and folded headers. |
| inherited unix socket | the server checks the peer’s user id with the kernel before it reads any data. |

## selecting the connection event loop

since 0.7.0, the default server uses epoll on linux and libdispatch on macos. rebuild older apps to pick up the new default.

to use libdispatch on linux, start the app with this setting.

```sh
SERVERKIT_HTTP_TRANSPORT=dispatch serverkit run
```

for a compiled app, run `SERVERKIT_HTTP_TRANSPORT=dispatch ./build/app`. you can also set the option in code before `run` or `listenOnPort:`.

```objc
app.configuration.useEpoll = NO;
```

`SKHTTPServerConfiguration` has the same option for code that uses `SKDefaultHTTPServerFactory`. both configuration classes read the environment when you create them. a setting in code takes priority.

- on linux, only the exact value `dispatch` selects libdispatch. to go back to epoll, remove the override in code, unset the variable or set it to `epoll`, then restart. if epoll fails to start, the server stops.
- macos ignores the variable. setting `useEpoll` to `YES` in code prevents startup.
- to check which loop is running, read `transport` in the `http_started` log entry or `epoll` in the server statistics.

both loops use the same parser, request checks, handler executor, response format, upload acknowledgements and websocket code. they share the same timeouts, limits and shutdown rules. apps still link libdispatch. a custom server factory chooses its own transport.

## layout

`ServerKitCore` contains the c code. `ServerKitHTTP` connects it to objective-c objects and the event loop.

| task | source |
|---|---|
| wait for linux socket events, callbacks and deadlines | `ServerKitHTTP/Linux/SKEpoll.c` |
| manage listeners, check peer credentials and limit reads | `transport.c` |
| parse http/1, enforce limits and check targets and upgrades | `http.c` and `llhttp` |
| format responses, write buffers and track partial writes | `response.c` and `output.c` |
| track connection state, deadlines, keep-alive and callbacks | `connection.c` and `transport.c` |
| reserve upload space until the receiver confirms each chunk | `upload.c` |
| read websocket frames, assemble messages and limit queued data | `websocket.c` and `SKWebSocketFrame` |
| find static files, choose a content type and limit reads | `static.c` and `transport.c` |

`SKHTTPTransportServer` owns the dispatch queues and tracks open connections. `SKHTTPTransportConnection` updates the c state for each connection when a socket is ready or the delegate makes a decision.

the output queue keeps each buffer’s owner alive until it sends or discards the last byte. if a write stops partway through a buffer, the next write resumes at that byte. a control frame can go between data frames, never inside one.

## threading model

### connections

one serial control queue handles listeners, new connections, worker handoff, peer checks and shutdown. the server assigns connections to event loops in turn. each connection stays on the same loop.

by default, the server uses one loop per core, up to 16. set `connectionQueueCount` to choose a different count. `SKApplication` divides the cores among workers.

- libdispatch uses a serial queue with read, write and timer sources. it closes the file descriptor after it cancels both socket sources.
- epoll uses a dedicated thread. reads are level-triggered. the loop requests write notifications only when a write blocks. it uses a monotonic clock to calculate how long to wait, even when reads pause.
- an `eventfd` wakes the epoll thread to handle a limited batch of completions. the loop finishes accepted work before it frees the poller. a fallback queue handles later completions so the server can still cancel a late upload receiver.
- epoll removes a descriptor from the loop before closing it. a generation number keeps old events from reaching a new connection that reuses the same descriptor or slot.

a lock protects the shared connection table, counts and resource limits. transport and handler queues drain their autorelease pools after each block.

### handlers and callbacks

delegate and app callbacks normally run on a concurrent queue. each websocket has its own serial queue that sends work to the handler queue. open, message and close callbacks arrive in order.

at startup, the server checks which optional delegate methods are available.

- if `HTTPServerShouldInvokeRequestCallbacksInline:` returns `YES`, the server calls `didReceiveRequestHeaders` and `didReceiveRequest` on the connection queue. return quickly. blocking either method delays every connection on that queue. `SKApplication` uses this option to check and route the request, then hands app code to its executor. this saves two queue changes per request.
- `HTTPServer:shouldAdmitRequestHeaders:` decides whether the server calls `didReceiveRequestHeaders` for each request. if it returns `NO`, the server buffers the body within the configured limits. `SKApplication` returns `YES` only for `POST` and `PUT` when the app has streaming routes.

a completion always runs asynchronously on the connection queue. you can call it from inside the callback. each callback gets a single-use token. changing phase clears outstanding tokens, so late or duplicate completions cannot affect the next request. this applies to responses, upload decisions, chunk acknowledgements, finalization, upgrades and websocket messages.

each connection sets one timer for its earliest deadline. deadlines cover the connection, reads, headers, body, admission, handler, idle and total upload time, finalization, writes, upgrades, messages, the close handshake and lingering close.

## listeners

| method | socket |
|---|---|
| `startOnPort:error:` | creates and binds a tcp listener with the same options as `SKHTTPCreateTCPListeningSocket`. |
| `startWithListeningSocket:allowedPeerUID:error:` | accepts connections on an inherited unix socket only from the specified user id. |
| `startWithInheritedTCPListeningSocket:error:` | takes an ipv4 or ipv6 tcp socket that already has `SO_ACCEPTCONN` set. the server duplicates the descriptor, sets close-on-exec and uses nonblocking mode. the caller owns the original descriptor. |

worker processes accept connections on the tcp socket their supervisor opened. if several workers wake for the same connection, one accepts it. the others get `EAGAIN` and wait again.

## connection lifecycle

1. **headers.** the parser checks the target, request line, header size, header count, names and values as bytes arrive.
2. **admission.** if the delegate uses `HTTPServer:didReceiveRequestHeaders:completion:` for this request, the server pauses reads until the delegate chooses to buffer, stream or reject the body.
3. **body.** before reading a buffered body, the server reserves its declared length against the shared memory limit. for uploads, it sends chunks of at most `maxUploadChunkBytes` and waits for each acknowledgement. both the request limit and the shared upload limit apply.
4. **response.** the server reserves output space before it reads the response body. it writes buffered responses directly from `NSData`. for [streaming responses](../developer_documentation.md#streaming-responses), it requests one chunk after each drain and reserves space for the framed bytes before copying them.
5. **close.** when the connection will close, the server shuts down writes and briefly discards incoming bytes. this reduces the risk of a reset losing the response. these connections have their own limit equal to `maxConcurrentConnections`. they free an active slot immediately. any above the separate limit close at once.

if more bytes arrive while the server handles a complete request, it treats them as http pipelining. it sends the current response with `Connection: close` and closes the socket.

## websockets

an upgrade requires `GET` over http/1.1, no body and the following headers.

- `Upgrade: websocket`
- `Connection: upgrade`
- `Sec-WebSocket-Version: 13` (other versions get `426`)
- `Sec-WebSocket-Key` with a canonical base64 encoding of 16 bytes

the server rejects other upgrade types. it handles upgrades separately from `HTTPServer:didReceiveRequest:completion:`.

after the upgrade, the server checks frames against rfc 6455. it waits for the delegate to finish each message before it reads the next one. outgoing queues hold whole frames and have limits per connection and across the process.

| event | how the socket closes |
|---|---|
| the peer sends a close frame | the server echoes the code, or sends an empty close if there was no code, then closes tcp. |
| the app calls `closeWithCode:reason:` | the server sends queued messages and a close frame. it closes tcp when the peer answers or after two seconds. |
| a message breaks a protocol rule or exceeds a limit | the server drops unsent messages, sends a close frame and closes tcp. |
| the server receives `-stop` | it sends code `1012` and closes tcp by the shutdown deadline. |

`webSocketDidClose` reports the peer’s code if the peer sent a close frame. otherwise it reports the server’s code if the server sent one, or `1006` if neither side sent one.

## testing

after building the tests with cmake, run `ctest --test-dir build -L network --output-on-failure` for the loopback tests. `scripts/test-transport-cores.sh` runs the core tests with the address and undefined behavior sanitizers.

on linux, `ctest --test-dir build -L epoll --output-on-failure` checks the c loop, app, http and websocket behavior. use `-L dispatch` to check libdispatch. the sdk tests replace workers during traffic with each loop.

the optional `scripts/test-websocket-autobahn.sh` test needs docker. it writes results to `build/autobahn/`.
