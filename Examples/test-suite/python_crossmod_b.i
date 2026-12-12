%module python_crossmod_b

%{
#include "python_crossmod.h"
%}

%import(module="python_crossmod_a") "python_crossmod_a.i"

class B {
public:
    B();
    int methB();
};

class C : public A, public B {
public:
    C();
    int methC();
};

%inline %{
int *get_int_ptr() { static int i = 4; return &i; }
%}

%newobject get_owned_int_ptr;
%apply SWIGTYPE *DISOWN { int *disowned };
%inline %{
int *get_owned_int_ptr() { static int i = 5; return &i; }
int disown_int_ptr(int *disowned) { return *disowned; }

int d_destroyed = 0;
int d_live = 0;

struct D {
  D() { ++d_live; }
  ~D() { ++d_destroyed; --d_live; }
};
%}

%{
/* Exit the process with 1 if a D object is still alive, run by Py_AtExit() after Python has ended */
static void check_d_deleted() {
  if (d_live != 0) {
    fprintf(stderr, "%d D objects not deleted\n", d_live);
    _Exit(1);
  }
}
%}

%inline %{
/* Make the process exit with 1 if a D object is still alive after Python has ended. Only for a separate process. */
void check_d_deleted_at_exit() { Py_AtExit(check_d_deleted); }
%}
