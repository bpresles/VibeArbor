import Foundation

/// Shared constants, smoke-test WASI module, and WebKit HTML/JS WASI Preview 1 shim.
public enum WASIHostConstants {
    /// Hand-assembled WASI Preview 1 binary (`\0asm\x01\0\0\0`) that imports
    /// `wasi_snapshot_preview1.fd_write` and `proc_exit`, writes `"WASI_OK\n"`
    /// to fd 1, and exits with code 0.
    public static let smokeTestWasmBase64 =
        "AGFzbQEAAAABEANgBH9/f38Bf2ABfwBgAAACRgIWd2FzaV9zbmFwc2hvdF9wcmV2aWV3MQhmZF93cml0ZQAAFndhc2lfc25hcHNob3RfcHJldmlldzEJcHJvY19leGl0AAEDAgECBQMBAAEHEwIGbWVtb3J5AgAGX3N0YXJ0AAIKEwERAEEBQQBBAUEgEAAaQQAQAQsLGwIAQQALCBAAAAAIAAAAAEEQCwhXQVNJX09LCg=="

    /// Self-contained WebKit HTML + JS runtime implementing `wasi_snapshot_preview1`.
    public static let runtimeHTML = """
    <!doctype html>
    <html>
    <head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline' 'wasm-unsafe-eval'; connect-src 'none';"><title>VibeArbor WASIHost</title></head>
    <body>
    <script>
    (function () {
        "use strict";

        const WASI_ESUCCESS = 0;
        const WASI_EBADF = 8;
        const WASI_EINVAL = 28;
        const WASI_ENOSYS = 52;

        function WASIExit(code) {
            this.code = code | 0;
        }

        function decodeBase64(b64) {
            const bin = atob(b64);
            const bytes = new Uint8Array(bin.length);
            for (let i = 0; i < bin.length; i++) {
                bytes[i] = bin.charCodeAt(i);
            }
            return bytes;
        }

        function createWASIImports(argsList, envDict, memoryRef, stdoutBuf, stderrBuf) {
            const encoder = new TextEncoder();
            const decoder = new TextDecoder("utf-8", { fatal: false });
            const argBytes = argsList.map((s) => encoder.encode(String(s) + "\\0"));
            const envEntries = Object.keys(envDict || {}).map((k) =>
                encoder.encode(String(k) + "=" + String(envDict[k]) + "\\0")
            );

            function getViews() {
                const mem = memoryRef.current;
                return {
                    view: new DataView(mem.buffer),
                    u8: new Uint8Array(mem.buffer),
                };
            }

            return {
                fd_write(fd, iovsPtr, iovsLen, nwrittenPtr) {
                    const { view, u8 } = getViews();
                    if (fd !== 1 && fd !== 2) {
                        return WASI_EBADF;
                    }
                    let total = 0;
                    let text = "";
                    for (let i = 0; i < iovsLen; i++) {
                        const base = iovsPtr + i * 8;
                        const ptr = view.getUint32(base, true);
                        const len = view.getUint32(base + 4, true);
                        text += decoder.decode(u8.subarray(ptr, ptr + len));
                        total += len;
                    }
                    if (fd === 1) stdoutBuf.push(text);
                    else stderrBuf.push(text);
                    view.setUint32(nwrittenPtr, total >>> 0, true);
                    return WASI_ESUCCESS;
                },
                fd_read(fd, _iovsPtr, _iovsLen, nreadPtr) {
                    if (fd !== 0) return WASI_EBADF;
                    const { view } = getViews();
                    view.setUint32(nreadPtr, 0, true);
                    return WASI_ESUCCESS;
                },
                fd_close(_fd) {
                    return WASI_ESUCCESS;
                },
                fd_seek(_fd, _offset, _whence, newOffsetPtr) {
                    const { view } = getViews();
                    view.setBigUint64(newOffsetPtr, 0n, true);
                    return WASI_ENOSYS;
                },
                fd_fdstat_get(fd, statPtr) {
                    if (fd < 0 || fd > 2) return WASI_EBADF;
                    const { u8 } = getViews();
                    u8.fill(0, statPtr, statPtr + 24);
                    u8[statPtr] = 2; // __WASI_FILETYPE_CHARACTER_DEVICE
                    return WASI_ESUCCESS;
                },
                fd_prestat_get(_fd, _prestatPtr) {
                    return WASI_EBADF;
                },
                fd_prestat_dir_name(_fd, _pathPtr, _pathLen) {
                    return WASI_EBADF;
                },
                args_sizes_get(argcPtr, argvBufSizePtr) {
                    const { view } = getViews();
                    let totalBytes = 0;
                    for (const b of argBytes) totalBytes += b.length;
                    view.setUint32(argcPtr, argBytes.length >>> 0, true);
                    view.setUint32(argvBufSizePtr, totalBytes >>> 0, true);
                    return WASI_ESUCCESS;
                },
                args_get(argvPtr, argvBufPtr) {
                    const { view, u8 } = getViews();
                    let offset = argvBufPtr;
                    for (let i = 0; i < argBytes.length; i++) {
                        view.setUint32(argvPtr + i * 4, offset >>> 0, true);
                        u8.set(argBytes[i], offset);
                        offset += argBytes[i].length;
                    }
                    return WASI_ESUCCESS;
                },
                environ_sizes_get(environCountPtr, environBufSizePtr) {
                    const { view } = getViews();
                    let totalBytes = 0;
                    for (const b of envEntries) totalBytes += b.length;
                    view.setUint32(environCountPtr, envEntries.length >>> 0, true);
                    view.setUint32(environBufSizePtr, totalBytes >>> 0, true);
                    return WASI_ESUCCESS;
                },
                environ_get(environPtr, environBufPtr) {
                    const { view, u8 } = getViews();
                    let offset = environBufPtr;
                    for (let i = 0; i < envEntries.length; i++) {
                        view.setUint32(environPtr + i * 4, offset >>> 0, true);
                        u8.set(envEntries[i], offset);
                        offset += envEntries[i].length;
                    }
                    return WASI_ESUCCESS;
                },
                clock_time_get(clockId, _precision, timePtr) {
                    const { view } = getViews();
                    let ns;
                    if (clockId === 0) {
                        ns = BigInt(Date.now()) * 1000000n;
                    } else if (clockId === 1) {
                        ns = BigInt(Math.round(performance.now() * 1000000));
                    } else {
                        return WASI_EINVAL;
                    }
                    view.setBigUint64(timePtr, ns, true);
                    return WASI_ESUCCESS;
                },
                random_get(bufPtr, bufLen) {
                    const { u8 } = getViews();
                    const slice = u8.subarray(bufPtr, bufPtr + bufLen);
                    crypto.getRandomValues(slice);
                    return WASI_ESUCCESS;
                },
                poll_oneoff(_inPtr, _outPtr, _nsubscriptions, neventsPtr) {
                    const { view } = getViews();
                    view.setUint32(neventsPtr, 0, true);
                    return WASI_ENOSYS;
                },
                proc_exit(code) {
                    throw new WASIExit(code);
                },
            };
        }

        function postResult(payload) {
            try {
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.vaWASI) {
                    window.webkit.messageHandlers.vaWASI.postMessage(payload);
                }
            } catch (_) {}
        }

        window.vibearborRunWASI = async function (requestJSON) {
            const started = performance.now();
            let req;
            try {
                req = typeof requestJSON === "string" ? JSON.parse(requestJSON) : requestJSON;
            } catch (err) {
                const bad = {
                    requestId: "",
                    exitCode: 1,
                    stdout: "",
                    stderr: "Invalid WASI request JSON: " + String(err),
                    durationMs: performance.now() - started,
                };
                postResult(bad);
                return bad;
            }

            const requestId = String(req.requestId || "");
            const stdoutBuf = [];
            const stderrBuf = [];
            let exitCode = 0;

            try {
                const wasmBytes = decodeBase64(req.wasmBase64 || "");
                const memoryRef = { current: null };
                const argsList = [req.moduleName || "module.wasm"].concat(req.args || []);
                const wasiImports = createWASIImports(
                    argsList,
                    req.env || {},
                    memoryRef,
                    stdoutBuf,
                    stderrBuf
                );
                const { instance } = await WebAssembly.instantiate(wasmBytes, {
                    wasi_snapshot_preview1: wasiImports,
                });
                memoryRef.current = instance.exports.memory || null;
                if (typeof instance.exports._start === "function") {
                    instance.exports._start();
                } else if (typeof instance.exports.main === "function") {
                    exitCode = instance.exports.main() | 0;
                }
            } catch (err) {
                if (err instanceof WASIExit) {
                    exitCode = err.code;
                } else {
                    exitCode = 1;
                    stderrBuf.push(err && err.stack ? String(err.stack) : String(err));
                }
            }

            const result = {
                requestId,
                exitCode,
                stdout: stdoutBuf.join(""),
                stderr: stderrBuf.join(""),
                durationMs: performance.now() - started,
            };
            postResult(result);
            return result;
        };

        window.vibearborPGliteStatus = function () {
            return {
                ready: true,
                engine: "webkit-wasm",
                wasiPreview1: true,
            };
        };
    })();
    </script>
    </body>
    </html>
    """
}
