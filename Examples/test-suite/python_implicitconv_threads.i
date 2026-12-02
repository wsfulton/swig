%module python_implicitconv_threads

// An implicit conversion running in one thread must not make the explicit constructor fail in another thread
%implicitconv Num;

%pythonprepend Num::Num %{
    _constructor_hook(args)
%}

%pythoncode %{
constructor_hook = None

def _constructor_hook(args):
    if constructor_hook:
        constructor_hook(args)
%}

%inline %{
struct Num {
  int v;
  Num(int v) : v(v) {}
  explicit Num(const char *) : v(-1) {}
};

int num_value(const Num &n) { return n.v; }

#ifdef SWIGPYTHON_BUILTIN
bool is_python_builtin() { return true; }
#else
bool is_python_builtin() { return false; }
#endif
%}
