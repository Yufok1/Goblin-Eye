"""Coordinate dashboard restarts within one Windows session, per TCP port."""
from contextlib import ExitStack, contextmanager
import sys
import time


@contextmanager
def dashboard_instance(port):
    if sys.platform != 'win32':
        yield lambda: False
        return

    import ctypes
    from ctypes import wintypes as win

    kernel = ctypes.WinDLL('kernel32', use_last_error=True)

    def api(name, result, *args):
        function = getattr(kernel, name)
        function.argtypes = args
        function.restype = result
        return function

    create_mutex = api('CreateMutexW', win.HANDLE, win.LPVOID, win.BOOL, win.LPCWSTR)
    create_event = api('CreateEventW', win.HANDLE, win.LPVOID, win.BOOL, win.BOOL, win.LPCWSTR)
    close = api('CloseHandle', win.BOOL, win.HANDLE)
    release = api('ReleaseMutex', win.BOOL, win.HANDLE)
    signal = api('SetEvent', win.BOOL, win.HANDLE)
    reset = api('ResetEvent', win.BOOL, win.HANDLE)
    wait = api('WaitForSingleObject', win.DWORD, win.HANDLE, win.DWORD)
    acquired, abandoned, timeout = 0, 0x80, 0x102
    name = f'Local\\GoblinEye.Dashboard.{port}'

    # Kernel handles disappear on process exit. A crashed server cannot leave
    # a stale PID file, and a different program on the port is never signalled.
    with ExitStack() as stack:
        mutex = create_mutex(None, False, name + '.Owner')
        if not mutex:
            raise ctypes.WinError(ctypes.get_last_error())
        stack.callback(close, mutex)
        stop = create_event(None, True, False, name + '.Stop')
        if not stop:
            raise ctypes.WinError(ctypes.get_last_error())
        stack.callback(close, stop)

        deadline = time.monotonic() + 60
        status = wait(mutex, 0)
        if status == timeout:
            print(f'Closing the previous Goblin Eye dashboard on port {port}...', flush=True)
        while status == timeout:
            if time.monotonic() >= deadline:
                raise TimeoutError(f'The previous Goblin Eye dashboard on port {port} is still shutting down.')
            if not signal(stop):
                raise ctypes.WinError(ctypes.get_last_error())
            status = wait(mutex, 250)
        if status not in (acquired, abandoned):
            raise ctypes.WinError(ctypes.get_last_error())
        stack.callback(release, mutex)
        if not reset(stop):
            raise ctypes.WinError(ctypes.get_last_error())
        yield lambda: wait(stop, 0) == acquired
