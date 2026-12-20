"""Exercise a relocated SDK using only generated apps in the packaging test directory."""
import json
import os
from pathlib import Path
import subprocess
import sys

cli, version = sys.argv[1:]
env = dict(os.environ, SERVERKIT_ENV="development")
for key in ("SERVERKIT_DATABASE_URL", "SERVERKIT_DATABASE_SCHEMA", "SERVERKIT_MIGRATIONS_PATH"):
    env.pop(key, None)


def run(*args, status=0, stdin="", **overrides):
    proc = subprocess.run([cli, *args], text=True, input=stdin, capture_output=True,
                          env={**env, **overrides}, timeout=180)
    assert proc.returncode == status, (args, proc.returncode, proc.stderr)
    return proc.stdout


def request(method, **params):
    return {"jsonrpc": "2.0", "method": method, "params": params}


def tool(tool_name, **arguments):
    return request("tools/call", name=tool_name, arguments=arguments)


def mcp(options, calls, **settings):
    messages = [dict(request("initialize", protocolVersion="2025-06-18", capabilities={},
                             clientInfo={"name": "test", "version": "1"}), id=0),
                request("notifications/initialized")]
    messages.extend(dict(call, id=n) for n, call in enumerate(calls, 1))
    lines = run("mcp", *options, stdin="".join(json.dumps(m) + "\n" for m in messages), **settings)
    replies = [json.loads(line) for line in lines.splitlines()]
    assert [r["id"] for r in replies] == list(range(len(calls)+1)), replies
    assert replies[0]["result"]["serverInfo"]["version"] == version
    return replies[1:]


def data(reply):
    assert not reply["result"]["isError"], reply
    return reply["result"]["structuredContent"]


topics = json.loads(run("docs", "--json"))["topics"]
assert {"tools", "routing", "testing", "mcp", "postgres", "sql"} <= set(topics)
assert "SKRouteCompletion" in run("docs", "routing")
assert json.loads(run("docs", "sql", "--json"))["version"] == version
run("docs", "../../main.m", status=64)
run("db:schema", "--json", status=1)
run("db:schema", status=64, SERVERKIT_ENV="production")

run("new", "Inspect", "--modules", "postgres,mcp")
os.chdir("Inspect")
guide = Path("AGENTS.md").read_text()
assert "Inspect" in guide and "postgres,mcp" in guide and version in guide
assert "serverkit context --json" in guide and "SKMockDatabase" in guide
run("mcp", "--invalid", status=64)
run("mcp", "--allow-tests", status=64, SERVERKIT_ENV="production")
run("context", "--json", status=64, SERVERKIT_ENV="production")
run("routes", "--unknown", status=64)
for name in ["002_more.sql", "001_initial.sql", "notes.txt", ".ignored.sql"]:
    Path("Database/Migrations", name).write_text("never-read-this")
migrations = ["001_initial.sql", "002_more.sql"]
listed, docs, names, denied, invalid = mcp([], [
    request("tools/list"), tool("lookup_documentation", topic="sql"), tool("list_migrations"),
    tool("run_tests"), tool("lookup_documentation", command="ls")])
assert {t["name"] for t in listed["result"]["tools"]} == {"lookup_documentation", "list_migrations"}
assert data(docs)["markdown"].startswith("## Running SQL")
assert data(names)["migrations"] == migrations
assert "error" in denied and "error" in invalid
assert not Path("build").exists()
bad = run("mcp", stdin="bad\n" + "x" * (1024*1024+1) + '\n{"jsonrpc":"2.0","id":1,"method":"ping"}\n')
errors = [json.loads(line) for line in bad.splitlines()]
assert [r["error"]["code"] for r in errors[:2]] == [-32700, -32700]
assert errors[2]["result"] == {}

# Registration after adapter installation must appear, without invoking the handler.
main = Path("main.m")
fixture = '''
        MCPServer *server = [[MCPServer alloc] initWithName:@"fixture" version:@"1"];
        [app registerRoutesFromBuilder:[[SKMCPHTTPAdapter alloc] initWithServer:server]];
        MCPTool *lookup = [[MCPTool alloc] initWithName:@"lookup_post" description:@"Find a post"
            inputSchema:@{@"type": @"object"} handler:^(NSDictionary *args, MCPRequestContext *ctx,
                                                       MCPToolCompletion finish) { abort(); }];
        if (![server registerTool:lookup error:NULL]) return 1;
        return [app run];'''
main.write_text('#import <ServerKitMCP/ServerKitMCP.h>\n' +
                main.read_text().replace("return [app run];", fixture))
routes = json.loads(run("routes", "--json", SERVERKIT_PORT="invalid"))
assert {"method": "GET", "path": "/hello/:name", "body": "buffered",
        "middleware": [], "handler": "block"} in routes["routes"]
assert routes["tools"] == [{"endpoint": "/mcp", "name": "lookup_post",
                            "description": "Find a post", "inputSchema": {"type": "object"}}]
context = json.loads(run("context", "--json", SERVERKIT_DATABASE_URL="not-a-connection"))
assert context["modules"] == ["postgres", "mcp"] and context["version"] == version
assert context["migrations"] == migrations and "database" not in context
assert context["routes"] == routes["routes"] and context["tools"] == routes["tools"]
run("context", "--with-db", status=1)
info, paths, detail, refused = mcp(["--allow-project"], [
    tool("project_context"), tool("list_routes"), tool("describe_tool", name="lookup_post"),
    tool("describe_schema")])
assert data(info) == context and data(paths)["routes"] == routes["routes"]
assert data(detail)["tools"] == routes["tools"] and "error" in refused
tested, refused = mcp(["--allow-tests"], [tool("run_tests"), tool("list_routes")])
assert data(tested)["passed"] and "error" in refused
missing, = mcp(["--allow-db"], [tool("describe_schema")])
assert missing["result"]["isError"]

# Optional disposable database fixture for SERVERKIT_SCHEMA_TEST_URL:
# CREATE TABLE articles(id uuid PRIMARY KEY, title text, secret varchar(24) DEFAULT 'invisible');
# INSERT INTO articles(id,title) VALUES(gen_random_uuid(), 'never-return-me');
if os.environ.get("SERVERKIT_SCHEMA_TEST_URL"):
    settings = {"SERVERKIT_DATABASE_URL": os.environ["SERVERKIT_SCHEMA_TEST_URL"]}
    db = json.loads(run("db:schema", "--json", **settings))
    assert "invisible" not in json.dumps(db) and "never-return-me" not in json.dumps(db)
    assert json.loads(run("db:schema", "--json", SERVERKIT_DATABASE_SCHEMA="absent", **settings)) == {
        "schema": "absent", "tables": {}}
    assert db["tables"]["articles"] == [
        {"name": "id", "type": "uuid", "nullable": False, "primaryKey": True},
        {"name": "title", "type": "text", "nullable": True, "primaryKey": False},
        {"name": "secret", "type": "character varying(24)", "nullable": True, "primaryKey": False}]
    assert json.loads(run("context", "--with-db", "--json", **settings))["database"] == db
    schema, = mcp(["--allow-db"], [tool("describe_schema")], **settings)
    assert data(schema) == db
print("Developer CLI and stdio MCP checks passed")
