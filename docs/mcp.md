# mcp servers with serverkit

install [objcpm](https://github.com/baanmagnificatapps/objcpm), then run `serverkit new Tools --modules mcp` to create an app with both libraries.

- `MCPKit` defines tools and resources and handles mcp messages. it can run without serverkit.
- `ServerKitMCP` connects an `MCPServer` to the app’s http routes. serverkit handles middleware, request deadlines and connections.

## standalone command-line servers

[the MCPKit package](https://github.com/baanmagnificatapps/mcpkit/tree/v0.5.1) includes a stdio transport for your own tools.
since 0.7.7, the serverkit sdk does not include this package. each app gets it from objcpm.
register your tools, then call `[MCPStdioTransport runWithServer:server]` from main.
the client can request progress updates and cancel active tool calls over this connection.
the stateless http adapter does not stream notifications.

## add mcp to an existing app

run this from the app directory. it also works for an app that used the mcp module with an older sdk.

```sh
serverkit add mcp
```

the command turns on the `mcp` module, adds MCPKit 0.5.1 to `objcpm.json` and `objcpm.lock`, and ignores `.objcpm/`. commit `modules.cmake` and both objcpm files. after a fresh checkout, `serverkit build` and `serverkit test` install the locked package. if you call cmake yourself, run `objcpm install --locked` first.

the `mcp` module loads `.objcpm/Packages.cmake` and links `ServerKit::ServerKitMCP`, which brings in `ObjCPM::MCPKit`. to link your app’s other objcpm packages, add `target_link_libraries(app PRIVATE ObjCPM::Dependencies)` after the `ServerKitApp.cmake` line. include `.objcpm/Packages.cmake` yourself only before that line.

`ServerKitMCP` is tested with MCPKit 0.5.1. keep that version unless the serverkit release notes name another.

in xcode, add the package from `.objcpm/Package.swift` next to `ServerKitMCP.xcframework`.

## local tools for coding agents

run `serverkit mcp` in a generated project to give an editor access to the sdk docs and migration filenames over standard input and output. this works with any set of modules and runs separately from the app’s http server.

[developer tools](../developer_documentation.md#developer-tools) explains how to allow project access, tests and database queries.

## application server support matrix

| feature | support |
|---|---|
| protocol versions | `2025-06-18` and `2025-03-26` |
| methods | `initialize`, `ping`, `tools/list`, `tools/call`, `resources/list` and `resources/read` |
| remote connections | stateless streamable http at `/mcp` |
| responses | json for requests, `202` for notifications |
| server-sent events | unavailable. `GET` returns `405`. |
| standard input and output | MCPStdioTransport and local sdk tools |
| resources | static utf-8 text with a default limit of 5 MiB |
| chatgpt app components | mcp apps metadata and `ui://` resources |
| templates, subscriptions, binary resources and prompts | unavailable |
| authentication and oauth | handled by the app or a trusted proxy |

clients that cannot display a component can still call the tool and read its text or structured result.

## define tools

to reuse a registered route’s request and response schemas, see
[api contracts](../developer_documentation.md#api-contracts). the tool needs
an explicit handler and registration.

this example looks up an order by id. it checks for a signed-in user and returns a sample status. replace the sample result with a query that checks the user’s access to the order.

```objc
#import <MCPKit/MCPKit.h>

MCPServer *mcp = [[MCPServer alloc]
    initWithName:@"acme-tools"
         version:@"1.0.0"];
mcp.title = @"acme tools";
mcp.instructions = @"use these tools only for the authenticated workspace.";
mcp.toolCallTimeout = 15.0;

MCPTool *lookup = [[MCPTool alloc]
    initWithName:@"lookup_order"
           title:@"look up order"
     description:@"returns one order visible to the authenticated user."
     inputSchema:@{
         @"type": @"object",
         @"properties": @{
             @"order_id": @{
                 @"type": @"string",
                 @"minLength": @1,
                 @"maxLength": @64,
             },
         },
         @"required": @[@"order_id"],
         @"additionalProperties": @NO,
     }
    outputSchema:@{
        @"type": @"object",
        @"properties": @{
            @"order_id": @{ @"type": @"string" },
            @"status": @{ @"type": @"string" },
        },
        @"required": @[@"order_id", @"status"],
        @"additionalProperties": @NO,
    }
     annotations:@{
         @"readOnlyHint": @YES,
         @"destructiveHint": @NO,
     }
         handler:^(NSDictionary *arguments, MCPRequestContext *context, MCPToolCompletion completion) {
             NSString *principal = context.userInfo[@"principal"];
             if (principal.length == 0) {
                 completion([MCPToolResult errorText:@"authentication required."], nil);
                 return;
             }

             // check access to this order. pass context.deadline to the query.
             completion([MCPToolResult structuredContent:@{
                 @"order_id": arguments[@"order_id"],
                 @"status": @"processing",
             }], nil);
         }];

NSError *registrationError = nil;
if (![mcp registerTool:lookup error:&registrationError]) {
    NSLog(@"could not register mcp tool: %@", registrationError.localizedDescription);
    return 1;
}
```

the server lists tools in name order and rejects duplicate names. it checks input and structured output against the tool’s json schema. the schema can use the following rules.

- `type`, `enum`, `const` and `required`
- `properties`, `additionalProperties` and `items`
- size limits for strings, arrays and objects, numeric limits, `pattern` and `format: date-time`
- `allOf`, `anyOf`, `oneOf` and `not`

common annotations are allowed. the server rejects a malformed schema or an unsupported validation rule when it creates the tool. the handler still has to check permissions and apply the app’s rules.

`context.requestMetadata` contains the client’s `_meta` values, such as language or approximate location. any value can be missing or false. never use this data to choose a user, tenant or permission.

## add a chatgpt apps component

register the component’s html under a versioned `ui://` address. link it only to the tools that display the component.

```objc
static NSString * const OrdersUI = @"ui://orders/v1.html";

MCPResource *ordersResource = [[MCPResource alloc]
    initWithName:@"orders-ui"
           title:@"orders"
             URI:OrdersUI
     description:@"interactive order results."
        MIMEType:MCPAppResourceMIMEType
            text:componentHTML
     annotations:nil
        metadata:@{ @"ui": @{} }
 contentMetadata:@{
     @"ui": @{
         @"prefersBorder": @YES,
         @"domain": @"https://orders.example.com",
         @"csp": @{
             @"connectDomains": @[@"https://api.orders.example.com"],
             @"resourceDomains": @[],
         },
     },
     @"openai/widgetDescription": @"displays the selected orders.",
 }];
[mcp registerResource:ordersResource error:NULL];

MCPTool *renderOrders = [[MCPTool alloc]
    initWithName:@"render_orders"
           title:@"render orders"
     description:@"displays authorized orders."
     inputSchema:@{ @"type": @"object", @"additionalProperties": @NO }
    outputSchema:@{
        @"type": @"object",
        @"properties": @{ @"order_ids": @{
            @"type": @"array", @"items": @{ @"type": @"string" }
        } },
        @"required": @[@"order_ids"],
        @"additionalProperties": @NO,
    }
     annotations:@{ @"readOnlyHint": @YES, @"openWorldHint": @NO }
 securitySchemes:@[@{ @"type": @"noauth" }]
        metadata:@{
            @"ui": @{
                @"resourceUri": OrdersUI,
                @"visibility": @[@"model", @"app"],
            },
            // optional aliases for chatgpt.
            @"openai/outputTemplate": OrdersUI,
            @"openai/widgetAccessible": @YES,
        }
         handler:^(NSDictionary *arguments, MCPRequestContext *context, MCPToolCompletion completion) {
             MCPToolResult *result = [[MCPToolResult alloc]
                 initWithContent:@[@{
                     @"type": @"text", @"text": @"displaying one order."
                 }]
                 structuredContent:@{ @"order_ids": @[@"order-1"] }
                 metadata:@{ @"private_by_id": authorizedComponentData }
                 isError:NO];
             completion(result, nil);
         }];
[mcp registerTool:renderOrders error:NULL];
```

`tools/list` gives the component address. `resources/read` returns the html as `text/html;profile=mcp-app`. `tools/call` returns the data.

hosts that support mcp apps hide result `_meta` from the model. the user and the component’s javascript can still read it. keep secrets out of it.

- build a self-contained html file and use the mcp apps `ui/*` bridge with `postMessage`. check that `window.openai` exists before you use chatgpt-specific features.
- change the `ui://` version if an html, javascript or css change breaks older clients.
- register only trusted builds. keep tool arguments, database values, tokens and user data out of executable html. check access before putting data in `structuredContent` or result `_meta`.
- list only the origins the component needs in `connectDomains`, `resourceDomains` and `frameDomains`. the host enforces the iframe’s content security policy. serverkit passes on the settings without filtering the html.

## expose the http endpoint

the adapter below reads a user id and a tenant id from the session. install authentication middleware before you register the route.

```objc
#import <ServerKit/ServerKit.h>
#import <ServerKitMCP/ServerKitMCP.h>

SKMCPHTTPAdapter *adapter = [[SKMCPHTTPAdapter alloc]
    initWithServer:mcp
     endpointPath:@"/mcp"];

adapter.contextProvider = ^NSDictionary *(SKRequest *request) {
    // read the ids from a verified session. for oauth, verify request.bearerToken first.
    // return only ids. keep the token and headers out of the context.
    NSString *principal = [request.session objectForKey:@"principal"];
    NSString *tenant = [request.session objectForKey:@"tenant"];
    return @{
        @"principal": principal ?: @"",
        @"tenant": tenant ?: @"",
    };
};

[app registerRoutesFromBuilder:adapter];
```

the adapter keeps no session state and does not send `Mcp-Session-Id`. a `POST` request needs `Content-Type: application/json`. its `Accept` header must include both `application/json` and `text/event-stream`. the adapter checks the protocol headers and disables response caching and mime sniffing.

by default, the adapter rejects requests that include `Origin`. to allow a browser client, list its exact origins, including any nonstandard ports.

```objc
adapter.allowedOrigins = [NSSet setWithArray:@[
    @"https://example.com",
    @"https://admin.example.com:8443",
]];
```

requests without `Origin` can still connect. many remote clients omit it. add a domain only when a client requires it.

## authentication and authorization

authenticate requests to `/mcp` in global middleware or at a trusted reverse proxy. if you use a proxy, pass the verified user id to the app. the adapter neither verifies bearer tokens nor copies authorization headers into `MCPRequestContext`.

use opaque user and tenant ids in `userInfo`. each tool must check that the user can perform the requested action on the specific record. give database and service accounts only the permissions they need. pass the request deadline to database and http calls.

for tools that change data or affect other systems, follow these rules.

- describe what the tool changes. set `readOnlyHint`, `destructiveHint` and `idempotentHint` accurately. clients may use these hints, but the app must enforce the rules.
- require confirmation in the app or an idempotency key for actions that cost money, delete data, move funds or affect other users.
- tie each confirmation to the signed-in user, tenant and exact action. set a short expiry. never accept text from the model alone as proof of consent.
- keep credentials, internal errors and records the user cannot access out of tool results.

## production checklist

- serve https through a maintained reverse proxy. keep serverkit on loopback or a protected unix socket.
- set `allowedHosts` to the public mcp hostname. leave `allowedOrigins` empty unless a browser needs access.
- check the user’s identity and permissions before starting work. limit request size, request rate and concurrent calls.
- limit string and array sizes in schemas. use `additionalProperties: @NO` to reject unknown fields.
- use asynchronous calls for i/o and stop work at `context.deadline`.
- use trusted, versioned components with exact allowed origins. keep untrusted values out of executable html.
- restrict database and service accounts to the access each tool needs.
- log the tool name, user id, tenant, outcome, elapsed time and a safe request id. omit authorization headers, cookies, secrets and sensitive arguments or results.
- test whether a prompt can cause an unauthorized action or expose another tenant’s data. check what the server allows even when the model accepts the prompt.

## test with mcp inspector

if the app listens on port `8080`, use this address in mcp inspector.

```text
http://127.0.0.1:8080/mcp
```

select streamable http and supply the credentials your middleware requires. a `GET` returns `405` because the server has no event stream.

## connect clients

for chatgpt, enable developer mode and create an app that points to `https://your-host.example/mcp`. test each tool in preview before you publish. see the [quick start](https://developers.openai.com/plugins/build/app-quickstart), [component guide](https://developers.openai.com/plugins/build/chatgpt-ui) and [reference](https://developers.openai.com/plugins/reference).

for claude, add the same https address as a remote mcp server. set up authentication as described in the [connector guide](https://platform.claude.com/docs/en/agents-and-tools/mcp-connector).

check the [mcp transport specification](https://modelcontextprotocol.io/specification/2025-06-18/basic/transports) and retest supported clients before changing protocol versions or how messages travel.
