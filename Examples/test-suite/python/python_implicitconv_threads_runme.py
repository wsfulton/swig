import threading
from swig_test_utils import swig_check
import python_implicitconv_threads

swig_check(python_implicitconv_threads.num_value(5), 5)
swig_check(python_implicitconv_threads.Num("x").v, -1)

# A -builtin class calls no Python code while converting, so another thread cannot run then
if not python_implicitconv_threads.is_python_builtin():
    converting = threading.Event()
    release = threading.Event()

    def hook(args):
        if args == (6,):
            converting.set()
            release.wait(60)

    python_implicitconv_threads.constructor_hook = hook
    results = []
    thread = threading.Thread(target=lambda: results.append(python_implicitconv_threads.num_value(6)))
    thread.start()
    swig_check(converting.wait(60), True)
    try:
        # The other thread is converting 6 to Num by calling the Num class
        swig_check(python_implicitconv_threads.Num("y").v, -1)
        swig_check(python_implicitconv_threads.num_value(7), 7)
    finally:
        release.set()
        thread.join()
    python_implicitconv_threads.constructor_hook = None
    swig_check(results, [6])
