# MCP servers with ServerKit

Use `serverkit new Tools --modules mcp` to link both MCP libraries.

- `MCPKit` is a transport-independent Objective-C MCP server core. It has no
  dependency on ServerKit.
- `ServerKitMCP` adapts an `MCPServer` to ServerKit's HTTP routing API.

This split keeps protocol and tool code reusable while leaving HTTP lifecycle,
middleware, deadlines, and deployment with ServerKit.

## Local tools for coding agents

Run `serverkit mcp` from a generated project to serve SDK documentation and
migration filenames over stdio. See [developer tools](../developer_documentation.md#developer-tools)
for opt-in project, test and database access. This SDK process runs separately
from the HTTP adapter and works with every module selection.

## Application server support matrix

This release intentionally implements a small, interoperable server surface:

| Capability | Support |
| --- | --- |
| MCP protocol versions | `2025-06-18`, `2025-03-26` |
| Server features | Initialize, ping, tools/list, tools/call, resources/list, resources/read |
| Remote transport | Stateless Streamable HTTP at `/mcp` |
| HTTP responses | JSON responses; notifications receive `202` |
| Server-sent events | Not advertised; GET returns `405` |
| Local stdio transport | Available only for SDK development tools |
| Resources | Static UTF-8 text resources; 5 MiB default limit |
| ChatGPT Apps UI resources | Supported through MCP Apps metadata and `ui://` resources |
| Resource templates, subscriptions, binary resources, prompts | Not included |
| Authentication/OAuth | Application or trusted proxy responsibility |

The same endpoint supports ordinary remote tools and optional interactive UI.
Clients that do not implement MCP Apps can still call the underlying tools and
consume their text or structured results.

## Define tools

```objc
#import <MCPKit/MCPKit.h>

MCPServer *mcp = [[MCPServer alloc]
    initWithName:@"acme-tools"
         version:@"1.0.0"];
mcp.title = @"Acme Tools";
mcp.instructions = @"Use these tools only for the authenticated workspace.";
mcp.toolCallTimeout = 15.0;

MCPTool *lookup = [[MCPTool alloc]
    initWithName:@"lookup_order"
           title:@"Look up order"
     description:@"Returns one order visible to the authenticated user."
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
         handler:^(NSDictionary *arguments,
                   MCPRequestContext *context,
                   MCPToolCompletion completion) {
             NSString *principal = context.userInfo[@"principal"];
             if (principal.length == 0) {
                 completion([MCPToolResult errorText:@"Authentication required."], nil);
                 return;
             }

             // Query only records authorized for principal and honor
             // context.deadline in downstream database or HTTP calls.
             completion([MCPToolResult structuredContent:@{
                 @"order_id": arguments[@"order_id"],
                 @"status": @"processing",
             }], nil);
         }];

NSError *registrationError = nil;
if (![mcp registerTool:lookup error:&registrationError]) {
    NSLog(@"Could not register MCP tool: %@", registrationError.localizedDescription);
    return 1;
}
```

Tools are listed in deterministic name order. Duplicate names are rejected.
Input and structured output are checked against a fail-closed JSON Schema
dialect: `type`, `enum`, `const`, `required`, `properties`,
`additionalProperties`, `items`, string/array/object bounds, `pattern`, numeric
bounds, `allOf`, `anyOf`, `oneOf`, and `not`. Common annotation keywords are
accepted. Unsupported validation keywords and malformed schemas are rejected
when the tool is constructed instead of being silently ignored. Tool handlers
must still enforce authorization and application-specific business rules.

Client-supplied operation `_meta`, such as locale or coarse location hints, is
available as `context.requestMetadata`. Treat every value as untrusted and
optional. It must never select an authenticated principal, tenant, permission,
or authorization outcome.

## Add a ChatGPT Apps component

Register the built component HTML as a versioned MCP resource. Link only the
rendering tools to that URI through standard MCP Apps metadata:

```objc
static NSString * const OrdersUI = @"ui://orders/v1.html";

MCPResource *ordersResource = [[MCPResource alloc]
    initWithName:@"orders-ui"
           title:@"Orders"
             URI:OrdersUI
     description:@"Interactive order results."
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
     @"openai/widgetDescription": @"Displays the selected orders.",
 }];
[mcp registerResource:ordersResource error:NULL];

MCPTool *renderOrders = [[MCPTool alloc]
    initWithName:@"render_orders"
           title:@"Render orders"
     description:@"Displays authorized orders."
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
            // Optional ChatGPT compatibility alias.
            @"openai/outputTemplate": OrdersUI,
            @"openai/widgetAccessible": @YES,
        }
         handler:^(NSDictionary *arguments, MCPRequestContext *context,
                   MCPToolCompletion completion) {
             MCPToolResult *result = [[MCPToolResult alloc]
                 initWithContent:@[@{
                     @"type": @"text", @"text": @"Displaying one order."
                 }]
                 structuredContent:@{ @"order_ids": @[@"order-1"] }
                 metadata:@{ @"private_by_id": authorizedComponentData }
                 isError:NO];
             completion(result, nil);
         }];
[mcp registerTool:renderOrders error:NULL];
```

`tools/list` advertises the component URI, `resources/read` returns the HTML as
`text/html;profile=mcp-app`, and `tools/call` supplies data. Result `_meta` is
hidden from the model by supporting hosts but delivered to the component; it is
not secret from the user or from JavaScript running in that component.

Build the component as a self-contained HTML asset that uses the MCP Apps
`ui/*` postMessage bridge. ChatGPT compatibility APIs such as `window.openai`
may be feature-detected for capabilities not covered by the shared bridge.
Version the `ui://` URI whenever HTML, JavaScript, or CSS changes incompatibly.

Component HTML is executable code. Register only trusted build artifacts; do
not interpolate tool arguments, database values, access tokens, or per-user
data into it. Put dynamic data in `structuredContent` or result `_meta` after
authorization. Declare exact CSP origins in resource content metadata and keep
`connectDomains`, `resourceDomains`, and `frameDomains` as narrow as possible.
The metadata declares policy to the host; ServerKit does not sanitize the HTML
or enforce the iframe CSP itself.

## Expose the HTTP endpoint

```objc
#import <ServerKit/ServerKit.h>
#import <ServerKitMCP/ServerKitMCP.h>

SKMCPHTTPAdapter *adapter = [[SKMCPHTTPAdapter alloc]
    initWithServer:mcp
     endpointPath:@"/mcp"];

adapter.contextProvider = ^NSDictionary *(SKRequest *request) {
    // Read identity from the authenticated request-scoped session. An OAuth
    // deployment can instead verify request.bearerToken with an app-owned
    // verifier. Return identifiers, never the token or raw headers.
    NSString *principal = [request.session objectForKey:@"principal"];
    NSString *tenant = [request.session objectForKey:@"tenant"];
    return @{
        @"principal": principal ?: @"",
        @"tenant": tenant ?: @"",
    };
};

[app registerRoutesFromBuilder:adapter];
```

The adapter is stateless and does not issue `Mcp-Session-Id`. A POST must use
`Content-Type: application/json`, and its `Accept` header must include both
`application/json` and `text/event-stream`, as required by the Streamable HTTP
transport. Protocol headers are validated. Responses disable caching and MIME
sniffing.

`Origin` is fail-closed when present. Browser clients are rejected by default;
allow only exact origins that the application genuinely needs:

```objc
adapter.allowedOrigins = [NSSet setWithArray:@[
    @"https://example.com",
    @"https://admin.example.com:8443",
]];
```

Do not add speculative ChatGPT or Claude domains. Normal remote MCP service
connections commonly omit `Origin` and remain accepted. Configure an origin
only after observing a documented client requirement.

## Authentication and authorization

Put global authentication middleware in front of `/mcp`, or authenticate at a
trusted reverse proxy and pass a verified identity to ServerKit. The adapter does not
turn bearer tokens into application identity and deliberately does not copy
authorization headers into `MCPRequestContext`.

Every tool must authorize the concrete object and action again. A successful
connection to `/mcp` is not authorization to read every tenant or perform every
mutation. Use opaque principal and tenant identifiers in `userInfo`, enforce
least-privileged database/API credentials, and apply request deadlines to all
downstream work.

For tools with side effects:

- Describe the effect precisely; do not disguise mutations as reads.
- Set accurate `readOnlyHint`, `destructiveHint`, and `idempotentHint`
  annotations. Treat annotations as client hints, not enforcement.
- Require an application-level confirmation or idempotency key for costly,
  destructive, financial, or externally visible actions.
- Bind confirmation state to the authenticated principal, tenant, exact action,
  and short expiration. Never trust model-generated confirmation text alone.
- Keep tool output free of credentials, internal exception details, and data
  the caller is not authorized to see.

## Production checklist

- Terminate HTTPS at a maintained reverse proxy; never publish plain HTTP.
- Keep ServerKit on loopback or a protected Unix socket.
- Set ServerKit `allowedHosts` to the public MCP hostname.
- Enforce authentication, per-principal authorization, rate limits, request
  body limits, and concurrency limits before expensive tool work.
- Keep `allowedOrigins` empty unless a browser origin is explicitly required.
- Use strict schemas with bounded strings/arrays and
  `additionalProperties: @NO`.
- Keep tool handlers bounded, asynchronous when waiting on I/O, and respectful
  of `context.deadline`.
- Register only trusted, versioned component builds and declare exact component
  CSP domains. Never construct executable HTML from untrusted values.
- Do not log authorization headers, cookies, tool secrets, or sensitive
  arguments/results.
- Run tools under least-privileged database and service accounts.
- Audit tool name, principal, tenant, outcome, latency, and a safe request ID;
  exclude secret payloads.
- Test prompt-injection and cross-tenant cases as authorization attacks, not
  only as model-quality issues.

## Test with MCP Inspector

After starting the app locally, point MCP Inspector at:

```text
http://127.0.0.1:8080/mcp
```

Use Streamable HTTP and provide any authentication your middleware requires.
The endpoint deliberately returns `405` for GET because this release does not
offer an SSE stream.

## Connect clients

For ChatGPT, expose the endpoint through HTTPS, enable developer mode, create a
connector/app that points to `https://your-host.example/mcp`, and verify each
tool in preview before publishing it. Follow the current official instructions:

- [OpenAI MCP server and UI quickstart](https://developers.openai.com/plugins/build/app-quickstart)
- [OpenAI UI guide](https://developers.openai.com/plugins/build/chatgpt-ui)
- [OpenAI plugin reference](https://developers.openai.com/plugins/reference)

For Claude, add the same HTTPS Streamable HTTP URL as a remote MCP server and
configure the matching authentication policy. Follow Anthropic's current
[MCP connector documentation](https://platform.claude.com/docs/en/agents-and-tools/mcp-connector).

The MCP transport specification and security guidance are maintained at
[modelcontextprotocol.io](https://modelcontextprotocol.io/specification/2025-06-18/basic/transports).
Re-qualify supported clients before changing protocol versions or transport
behavior; do not assume a newer specification is wire-compatible.
