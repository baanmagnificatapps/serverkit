import Vapor

struct Message: Content {
    let message: String
}

struct Hello: Content {
    let hello: String
}

// Mirror Vapor DefaultResponder's path splitting and RoutingKit match.
// Parameters are populated during matching, so there is no lazy read phase.
func threadTime() -> Int {
    var t = timespec()
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t)
    return t.tv_sec * 1_000_000_000 + t.tv_nsec
}

func measure(_ pattern: String, _ path: String, _ components: [PathComponent]) {
    let router = TrieRouter<Int>()
    router.register(1, at: components)
    let iterations = 32768
    for round in 0...7 {
        let start = threadTime()
        for _ in 0..<iterations {
            var parameters = Parameters()
            let segments = path.split(separator: "/").map(String.init)
            precondition(router.route(path: ["GET"] + segments, parameters: &parameters) == 1)
            precondition(parameters.get("name") == "bench")
        }
        let elapsed = threadTime() - start
        if round > 0 {
            print("match,\(pattern),\(round),\(Double(elapsed) / Double(iterations))")
        }
    }
}

if CommandLine.arguments.contains("--parameters") {
    measure("/hello/:name", "/hello/bench", ["GET", "hello", ":name"])
    measure("/users/:id/items/:name", "/users/42/items/bench", ["GET", "users", ":id", "items", ":name"])
    exit(0)
}

var environment = try Environment.detect()
try LoggingSystem.bootstrap(from: &environment)
let app = try await Application.make(environment)

let port = Int(ProcessInfo.processInfo.environment["BENCH_PORT"] ?? "") ?? 8080
app.http.server.configuration.hostname = "127.0.0.1"
app.http.server.configuration.port = port

// The default middleware also logs every request; keep only error handling.
app.middleware = Middlewares()
app.middleware.use(ErrorMiddleware.default(environment: app.environment))

app.get { _ -> String in
    "Hello, World!"
}

app.get("json") { _ -> Message in
    Message(message: "Hello, World!")
}

app.get("hello", ":name") { request -> Hello in
    Hello(hello: request.parameters.get("name") ?? "")
}

app.get("fixed", "bench") { _ -> Hello in
    Hello(hello: "bench")
}

do {
    try await app.execute()
} catch {
    try? await app.asyncShutdown()
    throw error
}
try await app.asyncShutdown()
