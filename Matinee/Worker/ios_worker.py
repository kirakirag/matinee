"""Runs matinee_worker inside the Matinee iOS app, which can't start processes.

The app starts Python once, then calls serve() on a thread of its own for each worker it starts, with the ends of
two pipes as the worker's stdin and stdout; serve() returns when the app closes stdin. Requests, replies and the
worker's code are the same as on the Mac.

yt-dlp's JS challenges run in JavaScriptCore instead of Deno: the app passes the address of a C function that
evaluates a script in a new, empty JSContext whose only addition is console.log, and returns what it logged. The
script gets no network, files or timers, like Deno with no permissions.
"""
import ctypes
import sys
import threading

from yt_dlp.extractor.youtube.jsc._builtin.ejs import EJSBaseJCP
from yt_dlp.extractor.youtube.jsc.provider import JsChallengeProviderError, register_preference, register_provider
from yt_dlp.extractor.youtube.pot._provider import BuiltinIEContentProvider
import yt_dlp.globals
from yt_dlp.utils._jsruntime import JsRuntime, JsRuntimeInfo

import matinee_worker

RUNTIME = 'javascriptcore'
# char *run_js(const char *script, char **error): the output, or NULL with *error set; both are freed with free_js.
_RUN_JS = ctypes.CFUNCTYPE(ctypes.c_void_p, ctypes.c_char_p, ctypes.POINTER(ctypes.c_void_p))
_FREE_JS = ctypes.CFUNCTYPE(None, ctypes.c_void_p)
_js = None   # (run, free), set by serve()


class JavaScriptCoreRuntime(JsRuntime):
    def _info(self):
        if _js is None:
            return None
        return JsRuntimeInfo(name=RUNTIME, path=RUNTIME, version='1', version_tuple=(1,))


@register_provider
class JavaScriptCoreJCP(EJSBaseJCP, BuiltinIEContentProvider):
    PROVIDER_NAME = RUNTIME
    JS_RUNTIME_NAME = RUNTIME

    def _run_js_runtime(self, stdin, /):
        return run_js(stdin)


@register_preference(JavaScriptCoreJCP)
def preference(provider, requests):
    return 1000


def run_js(script):
    run, free = _js
    error = ctypes.c_void_p()
    out = run(script.encode(), ctypes.byref(error))   # ctypes releases the GIL for the call
    try:
        if not out:
            message = ctypes.string_at(error.value).decode(errors='replace') if error.value else 'unknown error'
            raise JsChallengeProviderError(f'JavaScriptCore: {message}')
        return ctypes.string_at(out).decode()
    finally:
        free(out)
        free(error.value)


_tls = threading.local()


def options(log, clients, max_height=None):
    opts = _mac_options(log, clients, max_height)
    opts['js_runtimes'] = {RUNTIME: {}}
    if getattr(_tls, 'container', None) == 'mp4':
        opts['format'] = 'bv*[vcodec^=avc1][ext=mp4]+ba[acodec^=mp4a][ext=m4a]/b[ext=mp4]/b'
        opts['format_sort'] = ([f'res:{max_height}'] if max_height else []) + ['vcodec:h264', 'acodec:aac']
    return opts


def resolve(req):
    container = req.get('container')
    if container is not None and container != 'mp4':
        raise ValueError('invalid container')
    prev = getattr(_tls, 'container', None)
    _tls.container = container
    try:
        return _mac_resolve(req)
    finally:
        _tls.container = prev


_mac_options = matinee_worker.options
_mac_resolve = matinee_worker.resolve
yt_dlp.globals.supported_js_runtimes.value[RUNTIME] = JavaScriptCoreRuntime
matinee_worker.options = options
matinee_worker.resolve = resolve
# The Mac worker's warm-up starts Deno; here, importing yt-dlp (done above) is the slow part.
matinee_worker.warm = lambda: None
matinee_worker.JSC_DENO_MARKER = f'[jsc:{RUNTIME}]'   # the app reports which requests needed the JS challenges


def serve(stdin_fd, stdout_fd, run_js_address, free_js_address):
    """One worker's lifetime: requests from stdin_fd until the app closes it, replies to stdout_fd."""
    global _js
    _js = (_RUN_JS(run_js_address), _FREE_JS(free_js_address))
    # Swift owns both descriptors, including when a module import fails before serve() is entered.
    with open(stdin_fd, encoding='utf-8', closefd=False) as stdin, open(
            stdout_fd, 'w', encoding='utf-8', closefd=False) as stdout:
        try:
            matinee_worker.main(stdin, stdout)
        except OSError:
            pass   # the app closed our stdout: this worker was replaced


def log_to(fd):
    """Sends the workers' warnings (stderr) to the app, which logs them."""
    sys.stderr = open(fd, 'w', buffering=1, encoding='utf-8', errors='replace')
