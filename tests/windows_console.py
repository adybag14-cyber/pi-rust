"""Offline integration fixture for pi.exe in a private Windows pseudoconsole.

Only invoked from the CLI suite with a temporary working directory and a
provider-free environment. No input events are sent to the user's console.
https://learn.microsoft.com/windows/console/creating-a-pseudoconsole-session
"""
import ctypes as c
from ctypes import wintypes as wt
import msvcrt
import os
import subprocess
import threading
from contextlib import ExitStack

kernel = c.WinDLL("kernel32", use_last_error=True)


class Coord(c.Structure):
    _fields_ = [("x", wt.SHORT), ("y", wt.SHORT)]


class Startup(c.Structure):
    _fields_ = [
        ("cb", wt.DWORD), ("reserved", wt.LPWSTR), ("desktop", wt.LPWSTR), ("title", wt.LPWSTR),
        ("x", wt.DWORD), ("y", wt.DWORD), ("width", wt.DWORD), ("height", wt.DWORD),
        ("columns", wt.DWORD), ("rows", wt.DWORD), ("fill", wt.DWORD), ("flags", wt.DWORD),
        ("show", wt.WORD), ("size", wt.WORD), ("padding", c.c_void_p),
        ("stdin", wt.HANDLE), ("stdout", wt.HANDLE), ("stderr", wt.HANDLE),
        ("attributes", c.c_void_p),
    ]


class Process(c.Structure):
    _fields_ = [("process", wt.HANDLE), ("thread", wt.HANDLE), ("pid", wt.DWORD), ("tid", wt.DWORD)]


def bind(name, result, *types):
    fn = getattr(kernel, name)
    fn.argtypes = types
    fn.restype = result
    return fn


def check(ok):
    if not ok:
        raise c.WinError(c.get_last_error())


def run_editor(pi, path, env, keys, fixture_url=None, resume=False):
    void, number, size, handle = c.c_void_p, wt.DWORD, c.c_size_t, wt.HANDLE
    create = bind("CreatePseudoConsole", wt.LONG, Coord, handle, handle, number, c.POINTER(handle))
    close = bind("ClosePseudoConsole", None, handle)
    init_attrs = bind("InitializeProcThreadAttributeList", wt.BOOL, void, number, number, c.POINTER(size))
    set_attr = bind("UpdateProcThreadAttribute", wt.BOOL, void, number, size, void, size, void, void)
    free_attrs = bind("DeleteProcThreadAttributeList", None, void)
    spawn = bind("CreateProcessW", wt.BOOL, wt.LPCWSTR, wt.LPWSTR, void, void, wt.BOOL,
                 number, void, wt.LPCWSTR, c.POINTER(Startup), c.POINTER(Process))
    wait = bind("WaitForSingleObject", number, handle, number)
    status = bind("GetExitCodeProcess", wt.BOOL, handle, c.POINTER(number))
    drop = bind("CloseHandle", wt.BOOL, handle)
    output = bytearray()
    ready = threading.Event()

    def collect(fd):
        while True:
            try:
                chunk = os.read(fd, 4096)
            except OSError:
                return
            if not chunk:
                return
            if len(output) < 1024 * 1024:
                output.extend(chunk)
                if (b"Filter:" in output if resume else b">" in output and b"session entries" in output):
                    ready.set()

    with ExitStack() as cleanup:
        read, write = os.pipe()
        receive, send = os.pipe()
        cleanup.callback(os.close, receive)
        console = handle()
        try:
            hr = create(Coord(100, 30), msvcrt.get_osfhandle(read), msvcrt.get_osfhandle(send),
                        0, c.byref(console))
        finally:
            os.close(read)
            os.close(send)
        if hr != 0:
            os.close(write)
            raise OSError("CreatePseudoConsole failed: " + hex(hr))
        reader = threading.Thread(target=collect, args=(receive,), daemon=True)
        reader.start()
        cleanup.callback(reader.join, 3)
        cleanup.callback(close, console)
        cleanup.callback(os.close, write)

        size_bytes = size()
        init_attrs(None, 1, 0, c.byref(size_bytes))
        attrs = c.create_string_buffer(size_bytes.value)
        check(init_attrs(attrs, 1, 0, c.byref(size_bytes)))
        cleanup.callback(free_attrs, attrs)
        # PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE
        check(set_attr(attrs, 0, 0x00020016, console, c.sizeof(handle), None, None))
        start = Startup(cb=c.sizeof(Startup), attributes=c.addressof(attrs))
        proc = Process()
        provider = ["--offline", "--mock-script", "answers.json"]
        if fixture_url is not None:
            if not fixture_url.startswith("http://127.0.0.1:"):
                raise ValueError("loopback provider only")
            provider = ["--provider", "openai", "--base-url", fixture_url, "--api-key", "dummy",
                        "--no-tools", "--stream", "--request-timeout-ms", "6000"]
        session = ["--resume"] if resume else ["--session", "windows.jsonl"]
        command = c.create_unicode_buffer(subprocess.list2cmdline([
            str(pi), *provider, "-i", *session, "--tui-mode", "fullscreen",
        ]))
        block = c.create_unicode_buffer("\0".join(k + "=" + v for k, v in sorted(env.items()))+"\0")
        # EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT
        # Don't let redirected build logs / stdin become the child's standard
        # handles. Restore the test process's handle slots immediately after
        # CreateProcess, without closing the original streams.
        getstd = bind("GetStdHandle", handle, number)
        setstd = bind("SetStdHandle", wt.BOOL, number, handle)
        saved = {k: getstd(k) for k in (-10, -11, -12)}
        try:
            for k in saved:
                check(setstd(k, None))
            check(spawn(str(pi), command, None, None, False, 0x00080000 | 0x00000400,
                    block, str(path), c.byref(start), c.byref(proc)))
        finally:
            for k, v in saved.items():
                check(setstd(k, v))
        cleanup.callback(drop, proc.process)
        cleanup.callback(drop, proc.thread)
        if not ready.wait(timeout=6):
            raise AssertionError(f"console did not become ready: {output[-600:]!r}")
        if callable(keys):
            keys(write, output)
        else:
            os.write(write, keys)
        if wait(proc.process, 8000) != 0:
            raise AssertionError(f"console timeout: {output[-600:]!r}")
        code = number()
        check(status(proc.process, c.byref(code)))
    return code.value, bytes(output)
