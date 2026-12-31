// Build helper for pack-live-ctc.py. Export the same CPU graph as the bundled runtime.
import Foundation
import onnxruntime

enum ExportError: Error { case incompatibleRuntime, exportFailed }

guard CommandLine.arguments.count == 2, setenv("ORT_DISABLE_TELEMETRY", "1", 1) == 0,
    let base = OrtGetApiBase(), let version = base.pointee.GetVersionString(),
    String(cString: version) == "1.32.0", let api = base.pointee.GetApi(UInt32(ORT_API_VERSION))
else { throw ExportError.incompatibleRuntime }
func check(_ status: OpaquePointer?) throws {
    guard let status else { return }
    api.pointee.ReleaseStatus(status)
    throw ExportError.exportFailed
}

var env: OpaquePointer?
try check(api.pointee.CreateEnv(ORT_LOGGING_LEVEL_FATAL, "recalld-export", &env))
defer { api.pointee.ReleaseEnv(env) }
try check(api.pointee.DisableTelemetryEvents(env))
var options: OpaquePointer?
try check(api.pointee.CreateSessionOptions(&options))
defer { api.pointee.ReleaseSessionOptions(options) }
try check(api.pointee.SetIntraOpNumThreads(options, 1))
try check(api.pointee.SetInterOpNumThreads(options, 1))
try check(api.pointee.SetOptimizedModelFilePath(options, "ctc.opt.onnx"))
try check(api.pointee.SetSessionGraphOptimizationLevel(options, ORT_ENABLE_ALL))
var session: OpaquePointer?
try check(api.pointee.CreateSession(env, CommandLine.arguments[1], options, &session))
api.pointee.ReleaseSession(session)
