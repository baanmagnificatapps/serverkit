# Working in __APP_NAME__

This is an Objective-C application for macOS and Ubuntu. It was generated with
ServerKit @PROJECT_VERSION@ and the initial optional module selection `__MODULES__`.
The exact SDK pin lives in `CMakeLists.txt`. Check
`serverkit --version` before changing the pin or build configuration.

## Get oriented

- Read `main.m`, `modules.cmake`, the relevant files in `Sources/` and their tests.
  Follow existing patterns and keep changes focused. The SDK discovers `.m` files
  recursively under `Sources/` and `Tests/`. Leave generated `build/` files alone.
- Run `serverkit modules` for the current selection. Use `serverkit add postgres viewkit`
  or `serverkit remove viewkit` to change dependencies. Commit `modules.cmake`
  with the corresponding source changes. See `serverkit docs modules`.
- Run `serverkit docs` for the offline topic index. Use `serverkit docs routing`,
  `serverkit docs testing` or `serverkit docs sql` to check exact APIs and examples.
  Add `--json` for machine-readable results. Prefer the installed SDK to guesses.
- From a trusted project root, `serverkit context --json` shows configured modules,
  routes, application MCP tools and migration filenames. `serverkit routes` shows
  a table. `serverkit routes --json` includes ordered middleware and tool contracts.
  These commands build the app and execute registration code without listening.
  Keep setup free of side effects and send startup logs to stderr.
- Use `serverkit build` to compile, `serverkit test` to run the suite and
  `serverkit run` to serve locally (port 3000 unless overridden by `SERVERKIT_PORT`).
  The CLI inherits environment variables. It does not source `.env`.

## Implement a request

Register routes and middleware before `return [app run];` in `main.m`. Start
with a block for a small endpoint. Group related actions in an `SKController`
and inject dependencies through its initializer when that helps share logic.
Use `onWorkerStart:` for per-worker connections and other live resources.

```objc
[app get:@"/posts/:id" asyncHandler:^(SKRequest *request, SKRouteCompletion finish) {
    NSString *postID = request.params[@"id"];
    finish([SKResponse json:@{@"id": postID}]);
}];
```

- Call `finish` exactly once on every path. Return after early errors. Pass
  `request.deadline` to downstream work and respect cancellation.
- Validate path and query values (`request.params`, `request.query`). Path values
  retain their encoded spelling. Use `[request headerValueForName:]` for
  case-insensitive headers. `request.json` may be nil. For structured inputs use
  `SKContent` with an explicit field allowlist. See `serverkit docs routing`.
- Authenticate and authorize each operation for the current user and tenant.
  Literal paths can win over parameter routes without inheriting their middleware.
  Check overlapping paths and test unauthorized requests. WebSocket upgrades
  have separate checks.
- Preserve ARC and portability to GNUstep on Linux. Check SDK support before
  introducing Apple-specific APIs. Keep optional dependencies explicit.

## Work with SQLite

Use `serverkit docs sqlite` for the connection and transaction APIs.
The sqlite module uses `Database/app.sqlite3` or `SERVERKIT_SQLITE_PATH`.
Keep the database and its sidecar files outside git and public directories.
Bind values with `?` and keep writes short. Use the supplied transaction
handle inside each block. Tests use a fresh in-memory database by default.

Check the target before running `serverkit db:migrate`. Add numbered SQL
files under `Database/Migrations` and leave transaction control to the
migrator. The whole pending batch commits together. Use `serverkit db:schema`
for read-only inspection. The MCP schema tool requires `--allow-db`.

## Work with PostgreSQL

For projects with the `postgres` module, use parameterized SQL directly. Bind
values separately with `$1`, `$2` and so on. Allowlist dynamic identifiers.
Use rows directly or map them with DatabaseKit. See `serverkit docs postgres`,
`serverkit docs sql`, `serverkit docs transactions` and `serverkit docs migrations`.

- Check the intended development database before connecting. With a dedicated
  `SERVERKIT_DATABASE_URL`, `serverkit db:schema --json` lists visible columns,
  types, nullability and primary keys. `serverkit context --with-db --json`
  includes the same metadata. Only share schema details when appropriate.
- Add a new numerically prefixed SQL file in `Database/Migrations/` for a schema
  change. Leave applied migrations intact. The migrator owns the transaction.
  `serverkit db:migrate` changes the configured database. Verify the target
  and scope before running it. Never point tests at production.

## Verify the change

Add or update XCTest cases in `Tests/`. Use `[SKApplication testApplication]`
to exercise the real router and middleware in process with test dependencies.
Use `SKMockDatabase` for deterministic SQL and parameter checks. For example,
inside a test method in the starter app you can check the greeting route.

```objc
SKApplication *app = [SKApplication testApplication];
SKTestResponse *response = [app GET:@"/hello/Sam"];
XCTAssertEqual(response.statusCode, 200);
XCTAssertEqualObjects(response.JSONBody, (@{@"hello": @"Sam"}));
```

Cover successful and invalid inputs, authorization and relevant failure paths.
Run `serverkit test` and `serverkit build`. Report failures and anything untested.
Tests set `SERVERKIT_ENV=test` but still execute setup and inherit credentials.

## Use MCP deliberately

- The local development server runs over stdio with `serverkit mcp`. It lists
  migration filenames and reads SDK docs by default. In a trusted workspace,
  `--allow-project` enables registration inspection, `--allow-tests` enables
  test execution and `--allow-db` enables schema inspection. Only enable the
  capabilities the developer intends. See `serverkit docs tools`.
- Application MCP is separate. With the `mcp` module, expose selected operations
  using `MCPKit` and `SKMCPHTTPAdapter`. MCPKit comes from objcpm, so commit
  `objcpm.json` and `objcpm.lock`. Validate arguments and enforce
  authorization in the operation. Treat client metadata as untrusted.
  See `serverkit docs mcp`.
- Keep credentials, cookies, bearer tokens and private data out of source,
  logs, tool descriptions, examples and agent responses.
