import Foundation
import JavaScriptCore
import MatineeKit
import os
import Python

/// The yt-dlp worker inside this process: iOS apps can't start processes, so the bundled CPython runs
/// `ios_worker.serve` on a thread of its own for each worker, speaking the Mac worker's JSON lines over two pipes.
/// Python starts once per launch; a stopped worker's thread ends once its last request does.
nonisolated enum EmbeddedWorker {
    private static let log = Logger(subsystem: "local.kirakirag.matinee", category: "worker")

    /// A worker client like the Mac's `WorkerClient.bundled`.
    static func client(parallel: Int = 1, timeout: Duration = .seconds(30)) -> WorkerClient {
        WorkerClient(connect: { try connect() }, timeout: timeout, parallel: parallel, pause: .shared)
    }

    static func connect() throws -> WorkerConnection {
        try startPython()
        var toWorker: [Int32] = [0, 0], fromWorker: [Int32] = [0, 0]
        guard pipe(&toWorker) == 0 else { throw WorkerError.failed("cannot start worker: no pipe") }
        guard pipe(&fromWorker) == 0 else {
            close(toWorker[0]); close(toWorker[1])
            throw WorkerError.failed("cannot start worker: no pipe")
        }
        // Close the thread's ends even if Python can't import the worker. That gives the client
        // an immediate EOF instead of a timeout and two leaked descriptors on every retry.
        let workerIn = toWorker[0], workerOut = fromWorker[1]
        let thread = Thread {
            defer { close(workerIn); close(workerOut) }
            let gil = PyGILState_Ensure()
            defer { PyGILState_Release(gil) }
            call("ios_worker", "serve", [PyLong_FromLong(Int(workerIn)), PyLong_FromLong(Int(workerOut)),
                                         PyLong_FromVoidPtr(unsafeBitCast(runJS, to: UnsafeMutableRawPointer.self)),
                                         PyLong_FromVoidPtr(unsafeBitCast(freeJS, to: UnsafeMutableRawPointer.self))])
        }
        thread.name = "yt-dlp worker"
        thread.stackSize = 8 << 20   // yt-dlp's extractors recurse deeply; the default 512 KB isn't enough
        thread.start()
        let input = FileHandle(fileDescriptor: toWorker[1], closeOnDealloc: true)
        // Closing stdin ends the worker's request loop; requests still running finish, and their replies are dropped.
        return WorkerConnection(input: input, output: FileHandle(fileDescriptor: fromWorker[0], closeOnDealloc: true),
                                errors: nil) { try? input.close() }
    }

    // MARK: Python

    private static let started = OSAllocatedUnfairLock<Result<Void, WorkerError>?>(initialState: nil)
    /// The read end of the workers' stderr, kept for the life of the process. Set once, under `started`'s lock.
    nonisolated(unsafe) private static var errorReader: FileHandle?

    private static func startPython() throws {
        try started.withLock { state in
            if state == nil { state = initialize() }
            return try state!.get()
        }
    }

    private static func initialize() -> Result<Void, WorkerError> {
        signal(SIGPIPE, SIG_IGN)   // a write to a replaced worker's pipe must fail, not end the app
        let caches = URL.cachesDirectory.appending(path: "Worker")
        try? FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        setenv("XDG_CACHE_HOME", caches.path, 1)   // yt-dlp's cache (player JS, challenge solutions)
        if ProcessInfo.processInfo.environment["MATINEE_WORKER_DEBUG"] == "1" { setenv("MATINEE_WORKER_DEBUG", "1", 1) }

        let app = Bundle.main.bundleURL
        let lib = app.appending(path: "python/lib/python3.13")
        var config = PyConfig()
        PyConfig_InitIsolatedConfig(&config)
        defer { PyConfig_Clear(&config) }
        config.install_signal_handlers = 0
        config.write_bytecode = 0   // the bundle is read-only; its bytecode was compiled when the runtime was fetched
        config.module_search_paths_set = 1
        var status = setString(&config, \.home, app.appending(path: "python").path)
        for path in [lib, lib.appending(path: "lib-dynload"), lib.appending(path: "site-packages"),
                     app.appending(path: "worker")] where PyStatus_Exception(status) == 0 {
            status = path.path.withCString(encodedAs: UTF32.self) { p in
                p.withMemoryRebound(to: wchar_t.self, capacity: path.path.unicodeScalars.count + 1) {
                    PyWideStringList_Append(&config.module_search_paths, $0)
                }
            }
        }
        if PyStatus_Exception(status) == 0 { status = Py_InitializeFromConfig(&config) }
        guard PyStatus_Exception(status) == 0 else {
            let message = status.err_msg.map { String(cString: $0) } ?? "unknown"
            log.error("Python didn't start: \(message, privacy: .private)")
            return .failure(.failed("cannot start worker: \(message)"))
        }
        // The worker's warnings go to stderr; send them to the log.
        var errors: [Int32] = [0, 0]
        if pipe(&errors) == 0 {
            guard call("ios_worker", "log_to", [PyLong_FromLong(Int(errors[1]))]) else {
                close(errors[0])
                close(errors[1])
                _ = PyEval_SaveThread()
                return .failure(.failed("Cannot load the embedded worker."))
            }
            let reader = FileHandle(fileDescriptor: errors[0], closeOnDealloc: true)
            errorReader = reader
            reader.readabilityHandler = { h in
                let data = h.availableData
                guard !data.isEmpty else { h.readabilityHandler = nil; return }
                for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                    log.debug("\(line, privacy: .private)")
                    if ProcessInfo.processInfo.environment["MATINEE_WORKER_DEBUG"] == "1" {
                        FileHandle.standardError.write(Data("worker: \(line)\n".utf8))
                    }
                }
            }
        }
        _ = PyEval_SaveThread()   // let the worker threads take the GIL
        return .success(())
    }

    private static func setString(_ config: inout PyConfig, _ field: WritableKeyPath<PyConfig, UnsafeMutablePointer<wchar_t>?>,
                                  _ value: String) -> PyStatus {
        value.withCString(encodedAs: UTF32.self) { p in
            p.withMemoryRebound(to: wchar_t.self, capacity: value.unicodeScalars.count + 1) { w in
                var target = config[keyPath: field]
                let status = PyConfig_SetString(&config, &target, w)
                config[keyPath: field] = target
                return status
            }
        }
    }

    /// Calls `module.function(*args)`, taking the references in `args`. Needs the GIL. Errors go to the log.
    @discardableResult
    private static func call(_ module: String, _ function: String, _ args: [UnsafeMutablePointer<PyObject>?]) -> Bool {
        guard !args.contains(where: { $0 == nil }), let tuple = PyTuple_New(args.count) else {
            for case let arg? in args { Py_DecRef(arg) }
            logPythonError("\(module).\(function)")
            return false
        }
        for (i, arg) in args.enumerated() { PyTuple_SetItem(tuple, i, arg) }
        defer { Py_DecRef(tuple) }
        guard let m = PyImport_ImportModule(module) else {
            logPythonError(module)
            return false
        }
        defer { Py_DecRef(m) }
        guard let f = PyObject_GetAttrString(m, function) else {
            logPythonError("\(module).\(function)")
            return false
        }
        defer { Py_DecRef(f) }
        guard let result = PyObject_CallObject(f, tuple) else {
            logPythonError("\(module).\(function)")
            return false
        }
        Py_DecRef(result)
        return true
    }

    private static func logPythonError(_ what: String) {
        var type: UnsafeMutablePointer<PyObject>?, value: UnsafeMutablePointer<PyObject>?, trace: UnsafeMutablePointer<PyObject>?
        PyErr_Fetch(&type, &value, &trace)
        let text = value.flatMap { PyObject_Str($0) }.flatMap { s -> String? in
            defer { Py_DecRef(s) }
            return PyUnicode_AsUTF8(s).map { String(cString: $0) }
        } ?? "unknown error"
        log.error("\(what, privacy: .public) failed: \(text, privacy: .private)")
        Py_DecRef(type); Py_DecRef(value); Py_DecRef(trace)
    }

    // MARK: JavaScriptCore

    /// `char *run_js(const char *script, char **error)` for ios_worker: runs a yt-dlp challenge script in a new,
    /// empty context with only console.log, and returns what it logged (NULL and `*error` on an exception).
    private static let runJS: @convention(c) (UnsafePointer<CChar>?, UnsafeMutablePointer<UnsafeMutableRawPointer?>?)
        -> UnsafeMutableRawPointer? = { script, error in
        guard let script, let context = JSContext() else {
            error?.pointee = UnsafeMutableRawPointer(strdup("no JavaScript context"))
            return nil
        }
        let output = JSOutput()
        let consoleLog: @convention(block) () -> Void = {
            let line = (JSContext.currentArguments() as? [JSValue] ?? []).map { $0.toString() ?? "" }.joined(separator: " ")
            output.lines.append(line)
        }
        let console = JSValue(newObjectIn: context)
        console?.setObject(consoleLog, forKeyedSubscript: "log")
        context.setObject(console, forKeyedSubscript: "console" as NSString)
        var exception: String?
        context.exceptionHandler = { _, value in exception = value?.toString() ?? "exception" }
        context.evaluateScript(String(cString: script))
        if let exception {
            error?.pointee = UnsafeMutableRawPointer(strdup(exception))
            return nil
        }
        return UnsafeMutableRawPointer(strdup(output.lines.joined(separator: "\n")))
    }

    private static let freeJS: @convention(c) (UnsafeMutableRawPointer?) -> Void = { free($0) }

    /// What a script logged; only touched on the thread that runs it.
    private final class JSOutput { var lines: [String] = [] }
}
