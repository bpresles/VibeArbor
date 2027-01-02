import Compression
import Foundation
import JavaScriptCore
import zlib

extension NodeBuiltins {
    static let defaultZlibMaxOutputBytes = 64 * 1024 * 1024
    static let hardZlibMaxOutputBytes = 128 * 1024 * 1024

    enum ZlibOperation: String {
        case gzip
        case gunzip
        case deflate
        case inflate
        case deflateRaw
        case inflateRaw
        case unzip
        case brotliCompress
        case brotliDecompress
    }

    static func installZlibBindings(on context: JSContext, session: JSSession) {
        let zlibProcessSync: @convention(block) (String, JSValue, JSValue) -> JSValue = {
            [weak session, weak context] opName, dataVal, maxOutputVal in
            guard let ctx = context else { return JSValue() }
            guard let op = ZlibOperation(rawValue: opName) else {
                session?.throwJS("Error: Unsupported zlib operation '\(opName)'")
                return JSValue(undefinedIn: ctx)
            }
            guard let input = extractZlibInputData(from: dataVal, in: ctx, wasmBridge: session?.wasmBridge) else {
                session?.throwJS("TypeError: The \"chunk\" argument must be of type string or an instance of Buffer, TypedArray, or ArrayBuffer.")
                return JSValue(undefinedIn: ctx)
            }
            let maxOut = resolveZlibMaxOutput(maxOutputVal)
            do {
                let output = try performZlibOperation(op, input: input, maxOutputBytes: maxOut)
                return JSEventLoop.makeUint8Array(from: output, in: ctx)
            } catch let err as ZlibError {
                session?.throwJSError(err.localizedDescription, code: err.code)
                return JSValue(undefinedIn: ctx)
            } catch {
                session?.throwJS("Error: zlib operation failed: \(error.localizedDescription)")
                return JSValue(undefinedIn: ctx)
            }
        }

        let zlibProcessAsync: @convention(block) (String, JSValue, JSValue, JSValue) -> Void = {
            [weak session, weak context] opName, dataVal, maxOutputVal, callbackVal in
            guard let session, let ctx = context else { return }
            guard let op = ZlibOperation(rawValue: opName) else {
                let err = JSValue(newErrorFromMessage: "Unsupported zlib operation '\(opName)'", in: ctx)
                _ = callbackVal.call(withArguments: [err as Any])
                return
            }
            guard let input = extractZlibInputData(from: dataVal, in: ctx, wasmBridge: session.wasmBridge) else {
                let err = JSValue(newErrorFromMessage: "TypeError: Invalid zlib input buffer", in: ctx)
                _ = callbackVal.call(withArguments: [err as Any])
                return
            }
            let maxOut = resolveZlibMaxOutput(maxOutputVal)
            let callbackBox = ZlibCallbackBox(callback: callbackVal)
            session.eventLoop.incrementPendingAsync()

            DispatchQueue.global(qos: .userInitiated).async {
                let result: Result<Data, Error>
                do {
                    result = .success(try performZlibOperation(op, input: input, maxOutputBytes: maxOut))
                } catch {
                    result = .failure(error)
                }

                let enqueued = session.eventLoop.enqueueAsync {
                    defer { session.eventLoop.decrementPendingAsync() }
                    guard let liveCtx = session.context else { return }
                    switch result {
                    case let .success(output):
                        let u8 = JSEventLoop.makeUint8Array(from: output, in: liveCtx)
                        if let makeBuf = liveCtx.evaluateScript("(function(u) { return Buffer.from(u); })"),
                           let buf = makeBuf.call(withArguments: [u8])
                        {
                            _ = callbackBox.callback.call(withArguments: [JSValue(nullIn: liveCtx) as Any, buf])
                        } else {
                            _ = callbackBox.callback.call(withArguments: [JSValue(nullIn: liveCtx) as Any, u8])
                        }
                    case let .failure(err):
                        let jsErr = JSValue(newErrorFromMessage: err.localizedDescription, in: liveCtx)
                        if let zErr = err as? ZlibError {
                            jsErr?.setObject(zErr.code, forKeyedSubscript: "code" as NSString)
                        }
                        _ = callbackBox.callback.call(withArguments: [jsErr as Any])
                    }
                    _ = liveCtx.evaluateScript("__vaDrainMicrotasks();")
                }
                if !enqueued {
                    session.eventLoop.decrementPendingAsync()
                }
            }
        }

        context.setObject(zlibProcessSync, forKeyedSubscript: "__vaZlibSync" as NSString)
        context.setObject(zlibProcessAsync, forKeyedSubscript: "__vaZlibAsync" as NSString)
        _ = context.evaluateScript(zlibJS)
    }

    private final class ZlibCallbackBox: @unchecked Sendable {
        let callback: JSValue
        init(callback: JSValue) {
            self.callback = callback
        }
    }

    private struct ZlibError: Error, LocalizedError {
        let code: String
        let message: String
        var errorDescription: String? { message }
    }

    private static func resolveZlibMaxOutput(_ val: JSValue) -> Int {
        if val.isNumber {
            let n = val.toDouble()
            if n.isFinite && n > 0 {
                return Int(min(n, Double(hardZlibMaxOutputBytes)))
            }
        }
        return defaultZlibMaxOutputBytes
    }

    private static func extractZlibInputData(
        from value: JSValue,
        in context: JSContext,
        wasmBridge: WebAssemblyBridge? = nil
    ) -> Data? {
        if value.isString {
            return Data((value.toString() ?? "").utf8)
        }
        return JSEventLoop.extractBytes(from: value, in: context, wasmBridge: wasmBridge)
    }

    static func performZlibOperation(
        _ op: ZlibOperation,
        input: Data,
        maxOutputBytes: Int = defaultZlibMaxOutputBytes
    ) throws -> Data {
        switch op {
        case .gzip:
            return try zlibDeflate(input: input, windowBits: MAX_WBITS + 16, maxOutputBytes: maxOutputBytes)
        case .deflate:
            return try zlibDeflate(input: input, windowBits: MAX_WBITS, maxOutputBytes: maxOutputBytes)
        case .deflateRaw:
            return try zlibDeflate(input: input, windowBits: -MAX_WBITS, maxOutputBytes: maxOutputBytes)
        case .gunzip:
            return try zlibInflate(input: input, windowBits: MAX_WBITS + 16, maxOutputBytes: maxOutputBytes)
        case .inflate:
            return try zlibInflate(input: input, windowBits: MAX_WBITS, maxOutputBytes: maxOutputBytes)
        case .inflateRaw:
            return try zlibInflate(input: input, windowBits: -MAX_WBITS, maxOutputBytes: maxOutputBytes)
        case .unzip:
            return try zlibInflate(input: input, windowBits: MAX_WBITS + 32, maxOutputBytes: maxOutputBytes)
        case .brotliCompress:
            return try brotliStream(input: input, operation: COMPRESSION_STREAM_ENCODE, maxOutputBytes: maxOutputBytes)
        case .brotliDecompress:
            return try brotliStream(input: input, operation: COMPRESSION_STREAM_DECODE, maxOutputBytes: maxOutputBytes)
        }
    }

    private static func zlibDeflate(input: Data, windowBits: Int32, maxOutputBytes: Int) throws -> Data {
        var stream = z_stream()
        let initRC = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            windowBits,
            8,
            Z_DEFAULT_STRATEGY,
            zlibVersion(),
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initRC == Z_OK else {
            throw ZlibError(code: "Z_STREAM_ERROR", message: "deflateInit2_ failed (\(initRC))")
        }
        defer { deflateEnd(&stream) }

        var out = Data()
        let chunkSize = 16_384
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        try input.withUnsafeBytes { rawInput in
            let basePtr = rawInput.bindMemory(to: Bytef.self).baseAddress
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: basePtr)
            stream.avail_in = uInt(input.count)

            while true {
                let rc: Int32 = buffer.withUnsafeMutableBytes { rawOut in
                    stream.next_out = rawOut.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(chunkSize)
                    return deflate(&stream, Z_FINISH)
                }

                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    if out.count + produced > maxOutputBytes {
                        throw ZlibError(
                            code: "ERR_BUFFER_TOO_LARGE",
                            message: "zlib output exceeded maxOutputLength (\(maxOutputBytes) bytes)"
                        )
                    }
                    out.append(buffer, count: produced)
                }

                if rc == Z_STREAM_END {
                    break
                }
                if rc != Z_OK && rc != Z_BUF_ERROR {
                    throw ZlibError(code: "Z_DATA_ERROR", message: "deflate failed (\(rc))")
                }
                if rc == Z_BUF_ERROR && produced == 0 && stream.avail_in == 0 {
                    throw ZlibError(code: "Z_BUF_ERROR", message: "deflate stalled with Z_BUF_ERROR")
                }
            }
        }
        return out
    }

    private static func zlibInflate(input: Data, windowBits: Int32, maxOutputBytes: Int) throws -> Data {
        if input.isEmpty {
            throw ZlibError(code: "Z_BUF_ERROR", message: "unexpected end of file")
        }
        var stream = z_stream()
        let initRC = inflateInit2_(
            &stream,
            windowBits,
            zlibVersion(),
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initRC == Z_OK else {
            throw ZlibError(code: "Z_STREAM_ERROR", message: "inflateInit2_ failed (\(initRC))")
        }
        defer { inflateEnd(&stream) }

        var out = Data()
        let chunkSize = 16_384
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        try input.withUnsafeBytes { rawInput in
            let basePtr = rawInput.bindMemory(to: Bytef.self).baseAddress
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: basePtr)
            stream.avail_in = uInt(input.count)

            while true {
                let rc: Int32 = buffer.withUnsafeMutableBytes { rawOut in
                    stream.next_out = rawOut.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(chunkSize)
                    return inflate(&stream, Z_NO_FLUSH)
                }

                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    if out.count + produced > maxOutputBytes {
                        throw ZlibError(
                            code: "ERR_BUFFER_TOO_LARGE",
                            message: "zlib decompression exceeded maxOutputLength (\(maxOutputBytes) bytes)"
                        )
                    }
                    out.append(buffer, count: produced)
                }

                if rc == Z_STREAM_END {
                    break
                }
                if rc != Z_OK {
                    let msg = stream.msg.map { String(cString: $0) } ?? "inflate failed (\(rc))"
                    throw ZlibError(code: rc == Z_BUF_ERROR ? "Z_BUF_ERROR" : "Z_DATA_ERROR", message: msg)
                }
            }
        }
        return out
    }

    private static func brotliStream(
        input: Data,
        operation: compression_stream_operation,
        maxOutputBytes: Int
    ) throws -> Data {
        if operation == COMPRESSION_STREAM_DECODE && input.isEmpty {
            throw ZlibError(code: "ERR_BROTLI_FAILED", message: "unexpected end of file")
        }
        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil
        )
        let initStatus = compression_stream_init(&stream, operation, COMPRESSION_BROTLI)
        guard initStatus != COMPRESSION_STATUS_ERROR else {
            throw ZlibError(code: "ERR_BROTLI_FAILED", message: "compression_stream_init(COMPRESSION_BROTLI) failed")
        }
        defer { compression_stream_destroy(&stream) }

        var out = Data()
        let chunkSize = 16_384
        var dstBuffer = [UInt8](repeating: 0, count: chunkSize)

        try input.withUnsafeBytes { rawInput in
            let srcBase = rawInput.bindMemory(to: UInt8.self).baseAddress
            stream.src_ptr = srcBase ?? UnsafePointer<UInt8>(bitPattern: 1)!
            stream.src_size = input.count

            while true {
                let status: compression_status = dstBuffer.withUnsafeMutableBytes { rawOut in
                    stream.dst_ptr = rawOut.bindMemory(to: UInt8.self).baseAddress!
                    stream.dst_size = chunkSize
                    return compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                }

                let produced = chunkSize - stream.dst_size
                if produced > 0 {
                    if out.count + produced > maxOutputBytes {
                        throw ZlibError(
                            code: "ERR_BUFFER_TOO_LARGE",
                            message: "brotli output exceeded maxOutputLength (\(maxOutputBytes) bytes)"
                        )
                    }
                    out.append(dstBuffer, count: produced)
                }

                switch status {
                case COMPRESSION_STATUS_END:
                    return
                case COMPRESSION_STATUS_OK:
                    continue
                default:
                    throw ZlibError(code: "ERR_BROTLI_FAILED", message: "Brotli compression/decompression failed")
                }
            }
        }
        return out
    }

    private static let zlibJS = """
    var __vaZlibModule = (function() {
        var constants = {
            Z_NO_FLUSH: 0,
            Z_PARTIAL_FLUSH: 1,
            Z_SYNC_FLUSH: 2,
            Z_FULL_FLUSH: 3,
            Z_FINISH: 4,
            Z_BLOCK: 5,
            Z_OK: 0,
            Z_STREAM_END: 1,
            Z_NEED_DICT: 2,
            Z_ERRNO: -1,
            Z_STREAM_ERROR: -2,
            Z_DATA_ERROR: -3,
            Z_MEM_ERROR: -4,
            Z_BUF_ERROR: -5,
            Z_VERSION_ERROR: -6,
            Z_NO_COMPRESSION: 0,
            Z_BEST_SPEED: 1,
            Z_BEST_COMPRESSION: 9,
            Z_DEFAULT_COMPRESSION: -1,
            Z_FILTERED: 1,
            Z_HUFFMAN_ONLY: 2,
            Z_RLE: 3,
            Z_FIXED: 4,
            Z_DEFAULT_STRATEGY: 0,
            BROTLI_OPERATION_PROCESS: 0,
            BROTLI_OPERATION_FLUSH: 1,
            BROTLI_OPERATION_FINISH: 2,
            BROTLI_PARAM_MODE: 0,
            BROTLI_PARAM_QUALITY: 1,
            BROTLI_PARAM_LGWIN: 2
        };

        function maxOutFromOpts(options) {
            return (options && typeof options.maxOutputLength === "number") ? options.maxOutputLength : null;
        }

        function runSync(op, data, options) {
            return Buffer.from(__vaZlibSync(op, data, maxOutFromOpts(options)));
        }

        function runAsync(op, data, options, callback) {
            if (typeof options === "function") {
                callback = options;
                options = undefined;
            }
            if (typeof callback !== "function") {
                throw new TypeError("Callback must be a function");
            }
            __vaZlibAsync(op, data, maxOutFromOpts(options), __vaAlsWrapCallback(callback));
        }

        function makeTransform(op, options) {
            var chunks = [];
            var maxOut = maxOutFromOpts(options);
            var Transform = __vaStreamModule.Transform;
            return new Transform({
                transform: function(chunk, encoding, cb) {
                    chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk, encoding));
                    cb();
                },
                flush: function(cb) {
                    try {
                        var combined = Buffer.concat(chunks);
                        chunks = [];
                        var out = Buffer.from(__vaZlibSync(op, combined, maxOut));
                        cb(null, out);
                    } catch (err) {
                        cb(err);
                    }
                }
            });
        }

        var mod = {
            constants: constants,
            gzipSync: function(data, opts) { return runSync("gzip", data, opts); },
            gunzipSync: function(data, opts) { return runSync("gunzip", data, opts); },
            deflateSync: function(data, opts) { return runSync("deflate", data, opts); },
            inflateSync: function(data, opts) { return runSync("inflate", data, opts); },
            deflateRawSync: function(data, opts) { return runSync("deflateRaw", data, opts); },
            inflateRawSync: function(data, opts) { return runSync("inflateRaw", data, opts); },
            unzipSync: function(data, opts) { return runSync("unzip", data, opts); },
            brotliCompressSync: function(data, opts) { return runSync("brotliCompress", data, opts); },
            brotliDecompressSync: function(data, opts) { return runSync("brotliDecompress", data, opts); },

            gzip: function(data, opts, cb) { return runAsync("gzip", data, opts, cb); },
            gunzip: function(data, opts, cb) { return runAsync("gunzip", data, opts, cb); },
            deflate: function(data, opts, cb) { return runAsync("deflate", data, opts, cb); },
            inflate: function(data, opts, cb) { return runAsync("inflate", data, opts, cb); },
            deflateRaw: function(data, opts, cb) { return runAsync("deflateRaw", data, opts, cb); },
            inflateRaw: function(data, opts, cb) { return runAsync("inflateRaw", data, opts, cb); },
            unzip: function(data, opts, cb) { return runAsync("unzip", data, opts, cb); },
            brotliCompress: function(data, opts, cb) { return runAsync("brotliCompress", data, opts, cb); },
            brotliDecompress: function(data, opts, cb) { return runAsync("brotliDecompress", data, opts, cb); },

            createGzip: function(opts) { return makeTransform("gzip", opts); },
            createGunzip: function(opts) { return makeTransform("gunzip", opts); },
            createDeflate: function(opts) { return makeTransform("deflate", opts); },
            createInflate: function(opts) { return makeTransform("inflate", opts); },
            createDeflateRaw: function(opts) { return makeTransform("deflateRaw", opts); },
            createInflateRaw: function(opts) { return makeTransform("inflateRaw", opts); },
            createUnzip: function(opts) { return makeTransform("unzip", opts); },
            createBrotliCompress: function(opts) { return makeTransform("brotliCompress", opts); },
            createBrotliDecompress: function(opts) { return makeTransform("brotliDecompress", opts); }
        };
        mod.default = mod;
        return mod;
    })();
    """
}
