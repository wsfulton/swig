/* -----------------------------------------------------------------------------
 * pyrun.swg
 *
 * This file contains the runtime support for Python modules and includes code for managing global variables and pointer
 * type checking. The overview below describes how the runtime data, the classes and the wrapped objects are made, shared
 * and freed, including the differences with -builtin.
 *
 * Terms
 * -----
 *
 * Python runtime: Py_Initialize() sets it up and Py_FinalizeEx() tears it down. An application embedding Python can run
 *   one Python runtime after another in a process. Python never unloads the shared library of an extension module, so the
 *   C/C++ static variables of a module keep their values from one Python runtime to the next.
 *
 * Interpreter: the main interpreter or a sub-interpreter, such as one created by Py_NewInterpreter(). Each interpreter
 *   imports a module separately into its own sys.modules, so it has its own module object and its own Python objects for
 *   the module. A Python object must only be used by the interpreter that created it. The interpreters share the C/C++
 *   data, such as the static variables. See the Sub-interpreters section of the Python chapter of the manual
 *   (Doc/Manual/Python.html#Python_subinterpreters).
 *
 * Module: the extension module built from a generated wrapper, a shared library such as _example.so. Its init function,
 *   SWIG_init(), uses multi-phase initialization: Python calls the exec function, SWIG_mod_exec(), for each module object
 *   it creates, so once in each interpreter importing the module. With proxy classes, the generated Python module, such as
 *   example.py, imports the extension module and defines the proxy classes. The SWIG runtime is compiled into each module
 *   as static functions and variables (SWIGRUNTIME), so each module has its own copy of the static variables of this file.
 *   A module can only reach the static variables of another module through functions of that module, such as those in its
 *   SwigPyModuleClientData.
 *
 * Runtime type data: the C data of the SWIG runtime in swigrun.swg, the same for every target language, describing the
 *   wrapped C/C++ types: a swig_type_info for each type, the swig_cast_info entries of the types a pointer converts to and
 *   a swig_module_info for each module listing its types. It is made of static variables of the modules, so every
 *   interpreter shares it and it is kept from one Python runtime to the next. The clientdata members of swig_type_info and
 *   swig_module_info are left to the target language, see "Class data" below.
 *
 * Runtime data module: the Python module called SWIG_RUNTIME_MODULE, "swig_runtime_data" followed by
 *   SWIG_RUNTIME_VERSION, which the first SWIG module imported into an interpreter adds to its sys.modules. It holds the
 *   Python objects shared by the SWIG modules of the interpreter: the runtime types and two capsules described below. See
 *   the Python runtime module section of the manual (Doc/Manual/Python.html#Python_runtime_module).
 *
 * The list of modules and the module capsule
 * ------------------------------------------
 *
 * SWIG_InitializeModule() in swiginit.swg links the swig_module_info of each module into a circular list through its next
 * member. A type already in a module in the list is used instead of the module's own swig_type_info for it, so every module
 * uses one swig_type_info for each C/C++ type and a pointer can pass from one module to another. A module sets up its types
 * the first time it is imported into the process and stays in the list. Modules built with another SWIG_RUNTIME_VERSION or
 * another SWIG_TYPE_TABLE name have a list of their own, as do modules built with -builtin, so they share no types.
 *
 * The first module imported in a Python runtime wraps its swig_module_info in a capsule named SWIGPY_CAPSULE_NAME, the
 * module capsule, through which the modules imported later find the list (SWIG_Python_GetModule() and
 * SWIG_Python_SetModule()). It is held by:
 *   - the runtime data module of each interpreter using the types, as its SWIGPY_CAPSULE_ATTR_NAME attribute;
 *   - the runtime data module of the main interpreter from Python 3.15, or else its state dict, so that the first SWIG
 *     module imported into a sub-interpreter joins the list used by the other interpreters (SWIGPY_PROCESS_CAPSULE, not
 *     available before Python 3.8, nor with the limited API before Python 3.15);
 *   - the runtime data record of each interpreter, so that it outlives every record.
 * Each module using the module capsule also keeps a borrowed pointer to it in its static Swig_Capsule_global, which it adds
 * to the runtime data module of another interpreter importing it. The module capsule is destroyed once no interpreter uses
 * the types, normally in Py_FinalizeEx(). Its destructor, SWIG_Python_DestroyModule(), calls SWIG_Python_ClearModule() of
 * every module in the list through the clientdata of the module's swig_module_info, a SwigPyModuleClientData. Each module
 * that used the module capsule then frees the class data of its types and the records it allocated. It also forgets its
 * pointers to the module capsule and to the records. Without SWIGPY_PROCESS_CAPSULE, the first module imported into a
 * sub-interpreter can create another module capsule, so a module capsule can be destroyed while another interpreter
 * uses some of the types. Their class data is then left as it is.
 *
 * The runtime data of an interpreter
 * ----------------------------------
 *
 * A SwigPyInterpreterData record holds the Python objects of the SWIG runtime for one interpreter:
 *   - the runtime types SwigPyObject, SwigPyPacked and SwigVarLink, as well as SwigPyObjectType and SwigPyStaticVar with
 *     -builtin, which the runtime data module also holds;
 *   - the "this" string, the name of the attribute holding the SwigPyObject of a proxy object (SWIG_This());
 *   - the type query cache of SWIG_Python_TypeQuery();
 *   - a module in the list of modules, to go through every type;
 *   - a reference on the module capsule.
 * The exec function of the first module imported into an interpreter creates the record and the runtime types
 * (SWIG_Python_NewInterpreterData()). The modules find the record of the current interpreter through the runtime data
 * module and the id of the interpreter (SWIG_Python_InterpreterData()), caching the record last used in their static
 * Swig_InterpreterData_global. Without interpreter ids, before Python 3.7 or with the limited API before Python 3.9, every
 * interpreter shares one record, so sub-interpreters are not supported. In an interpreter with no record, as no SWIG module
 * was imported into it, a function needing the record fails with a RuntimeError (SWIG_Python_NoInterpreterData()), such as
 * when C/C++ code uses the external runtime header made by the -external-runtime option.
 *
 * Two capsules named SWIGPY_INTERPRETER_CAPSULE_NAME wrap the record:
 *   - capsule, held by classes_capsule and by each owning wrapper made in the interpreter, as the destructor of the wrapper
 *     needs the class data. Its destructor, SWIG_Python_DestroyInterpreterData(), resets the class data of the interpreter
 *     in every type and releases the Python objects of the record.
 *   - classes_capsule, held by the runtime data module as its SWIGPY_INTERPRETER_CAPSULE_ATTR_NAME attribute. Its
 *     destructor, SWIG_Python_ReleaseInterpreterClasses(), runs when the runtime data module is cleared at the end of the
 *     interpreter. It releases the proxy classes of the interpreter, then capsule.
 * The proxy classes are released at the end of the interpreter, rather than with capsule, as a class can hold an owning
 * wrapper, such as in a class attribute. The wrapper holds capsule, so the class would otherwise keep capsule for ever.
 *
 * The record is reset when capsule is destroyed, with its id set to SWIGPY_INTERPRETER_ID_RESET, but not freed, as a
 * module can still have a pointer to it in its Swig_InterpreterData_global. The module that allocated it reuses it for
 * another interpreter (Swig_InterpreterData_allocated) and frees it in SWIG_Python_ClearModule().
 *
 * Class data: swig_type_info::clientdata and SwigPyClientData
 * -----------------------------------------------------------
 *
 * The SWIG runtime leaves the clientdata member of swig_type_info to the target language. Python keeps the class data of
 * the type there, a SwigPyClientData giving the Python class of the type: its proxy class or its -builtin type. As each
 * interpreter has its own classes, clientdata starts a list of the class data of each interpreter with a class for the
 * type, linked by the next member, with interp giving the record of the interpreter (SWIG_Python_ClientData()).
 * SWIG_TypeClientData() also gives the clientdata to the equivalent types, which a pointer converts to without a cast, such
 * as a typedef of the class.
 *   - A proxy class is registered by its swigregister function, which the Python module calls after the class statement.
 *     It calls SWIG_Python_TypeNewClientData(), which sets owndata in the swig_type_info the class data is made for, as
 *     opposed to its equivalent types. The class data holds references on the class (klass) and on the destructor
 *     wrapper given by the __swig_destroy__ attribute of the class (destroy). It also holds the __new__ method of the class
 *     and the arguments to call it with (newraw and newargs), which make a proxy object for a returned pointer without
 *     calling __init__.
 *   - A -builtin type is set by the exec function with SWIG_Python_SetBuiltinClientData(). The first class data of the
 *     list is a static variable of the module defining the class, which its generated swig_type_info points to. The class
 *     data holds no reference on the type (pytype), as the module object holds it. Its klass is the type too, without a
 *     reference, for a class with implicit conversions.
 * The proxy classes are released at the end of their interpreter, see above. The destroy method is kept until the record
 * is destroyed, as an owning wrapper can be freed after its interpreter has ended, such as one that C/C++ code holds a
 * reference on. The class data of the interpreter is then reset, to be reused by the next interpreter using the class.
 * SWIG_Python_ClearModule() frees the class data when the module capsule is destroyed.
 *
 * SwigPyModuleClientData, the clientdata of the swig_module_info of each module, holds the functions with which the module
 * that created the module capsule makes every module clear or forget its runtime data, see "The end of an interpreter and
 * of the Python runtime" below.
 *
 * Wrapped objects: SwigPyObject
 * -----------------------------
 *
 * A SwigPyObject wraps a C/C++ pointer (ptr) of a type (ty). It owns the pointer when own is SWIG_POINTER_OWN, so freeing
 * it deletes the C/C++ object. The thisown attribute, the disown(), acquire() and own() methods and the conversion of an
 * argument with SWIG_POINTER_DISOWN change the ownership, always through SwigPyObject_SetOwn(). An owning wrapper holds a
 * reference on the capsule of the record of its interpreter (SwigPyObject::capsule), which moves with the ownership.
 *
 * With proxy classes, a proxy object is an instance of a proxy class whose "this" attribute holds a SwigPyObject:
 *   - Calling the class runs __init__, which calls the constructor wrapper of the extension module, such as new_Foo. It
 *     returns an owning SwigPyObject (SWIG_POINTER_NEW), which swiginit sets as "this" (SWIG_Python_InitShadowInstance()).
 *   - A wrapper returning a pointer makes the SwigPyObject and a proxy object for it with the class data of the current
 *     interpreter, using newraw so that __init__ is not called (SWIG_Python_NewPointerObj()). The pointer of a type with no
 *     class in the interpreter is returned as a SwigPyObject.
 *   - Freeing the proxy object releases its "this" SwigPyObject. When an owning SwigPyObject is freed, SwigPyObject_dealloc()
 *     calls the destroy method from the class data of the interpreter that made it, found through its capsule rather than
 *     from the current interpreter. The destructor wrapper converts the SwigPyObject with SWIG_POINTER_DISOWN and deletes
 *     the C/C++ object. The capsule is released last, as it keeps the class data. An owning SwigPyObject with no destroy
 *     method, such as one of a type with no class, prints a memory leak message unless SWIG_PYTHON_SILENT_MEMLEAK is defined.
 *
 * With -builtin, the Python type of a class is a subtype of SwigPyObject, so an object is its own SwigPyObject, with no
 * "this" attribute:
 *   - Calling the type runs its tp_init slot, the constructor wrapper, which fills in the object (SWIG_BUILTIN_INIT).
 *   - A wrapper returning a pointer makes an object of the type in the class data of the current interpreter (pytype).
 *   - The tp_dealloc slot of the type calls the destructor wrapper directly (SwigPyBuiltin_destructor_closure()), so an
 *     owning object of a -builtin type needs no class data and holds no capsule. Only a SwigPyObject of a type with no
 *     class holds one, as it is freed by SwigPyObject_dealloc().
 *
 * The other members of SwigPyObject: next chains further SwigPyObjects added to the same object, such as by __init__
 * running again, which converting an argument also searches; swigdict is the __dict__ of a -builtin object; weakreflist
 * holds the weak references to the object.
 *
 * Other wrapped objects: a SwigPyPacked holds a copy of a value, such as a C++ member pointer, freed with it. For a smart
 * pointer, such as std::shared_ptr, the wrapped pointer points to a smart pointer made for the wrapper, which the
 * destructor wrapper deletes. A director object holds its Python object (swig_self) without a reference while the Python
 * object owns the C++ object, then with one once the ownership passes to C++, such as by calling __disown__().
 *
 * Classes
 * -------
 *
 * A proxy class is created by the class statement in the Python module, once in each interpreter importing it. It is held
 * by the Python module, by its instances and by the class data, which releases it at the end of the interpreter. The
 * garbage collector frees it once the Python module and its instances are gone.
 *
 * A -builtin type is a heap type made by the exec function for each module object with PyType_FromSpecWithBases(), its
 * base being SwigPyObject or the -builtin types of its C++ base classes. Its metaclass is the SwigPyObjectType of the
 * interpreter, which implements the static member variables. Each type holds a reference on its metaclass
 * (SwigPyBuiltin_SetMetaType()), which the tp_traverse and tp_dealloc slots of SwigPyObjectType visit and release. The
 * module object holds the type, as do its instances and Python subclasses, so the type is freed once the module object is
 * cleared at the end of the interpreter and its instances are gone.
 *
 * When SWIG_NO_HEAPTYPES is defined, the runtime types and the -builtin types are static types, made ready once and then
 * shared by every interpreter. Sub-interpreters cannot then be used with -builtin and Py_Initialize() cannot be called
 * again after Py_FinalizeEx().
 *
 * Global variables (cvar) and constants
 * -------------------------------------
 *
 * The exec function makes a SwigVarLink object for the global variables of a module and adds it to the module object as
 * cvar, which the Python module also makes available. It holds the name and the getter and setter functions of each
 * variable (SWIG_addvarlink()). These convert the value on every access, so no Python object is kept for it. A getter of a
 * class type returns a wrapper that does not own the variable. Each module object has its own cvar object, but the C/C++
 * variables are shared by every interpreter and kept from one Python runtime to the next.
 *
 * The static member variables of a class use the same getter and setter functions, as properties of a proxy class or, with
 * -builtin, as SwigPyStaticVar descriptors in the type, through which the SwigPyObjectType metaclass also sets them. A
 * read only global variable of a -builtin module is also added to the module object, as its value when imported. Constants
 * are added to the module object as Python objects, a pointer constant as a SwigPyObject not owning the pointer
 * (SWIG_Python_InstallConstants()).
 *
 * The end of an interpreter and of the Python runtime
 * ---------------------------------------------------
 *
 * Py_EndInterpreter() clears the modules of a sub-interpreter. Clearing its runtime data module destroys classes_capsule,
 * which releases the proxy classes of the interpreter, then capsule. Once the last owning wrapper of the interpreter is
 * freed, normally then too, capsule is destroyed. The class data of the interpreter is reset and the record releases its
 * runtime types, "this" string, type query cache and module capsule. The module capsule lives on while the main interpreter
 * or another interpreter holds it.
 *
 * Py_FinalizeEx() ends the main interpreter in the same way and clears its state dict. The module capsule is destroyed once the
 * main interpreter no longer holds it, in its runtime data module or state dict, and every record is destroyed.
 * SWIG_Python_DestroyModule() then makes each module clear its runtime data, as described above. The module that created the
 * module capsule also registered SWIG_Python_ForgetModules() with Py_AtExit(), once for each Python runtime. Python calls it at
 * the end of Py_FinalizeEx(). It calls SWIG_Python_ForgetModule() of each module in the list, which forgets the Python objects
 * still kept without releasing them, as Python can no longer be used. This only matters when an object leaked past
 * Py_FinalizeEx(), such as an owning wrapper whose last reference is never released, kept the module capsule from being
 * destroyed. The next Python runtime then neither uses nor releases the Python objects of the previous one. A record kept by a
 * leaked object is never reused or freed.
 *
 * When Py_Initialize() is called again, the list of modules and the runtime type data are kept from the previous Python
 * runtime. The first module imported creates a new module capsule for the list.
 *
 * Differences with -builtin
 * -------------------------
 *
 *   - A -builtin type is made in C by the exec function. A proxy class is made in Python by the Python module.
 *   - A -builtin object is its own SwigPyObject. A proxy object holds one as its "this" attribute.
 *   - The class data of a -builtin type holds no reference on it and starts with a static variable of the module. The
 *     class data of a proxy class holds references on the class and on its methods.
 *   - An owning -builtin object holds no capsule, as its tp_dealloc slot calls the destructor wrapper directly. The
 *     SwigPyObject of an owning proxy object holds one, as SwigPyObject_dealloc() finds the destructor wrapper in the class
 *     data.
 *   - SWIG_Python_ReleaseInterpreterClasses() only releases proxy classes, as the module object holds a -builtin type.
 *   - -builtin adds the SwigPyObjectType metaclass, with SwigPyStaticVar descriptors for the static member variables.
 *   - The capsules of modules built with -builtin have other names, so these modules share no types or records with the
 *     modules built without it.
 *
 * Modules built by other SWIG releases
 * ------------------------------------
 *
 * Modules built by SWIG releases with the same SWIG_RUNTIME_VERSION share the runtime data module, the list of modules, the
 * records and the class data. SwigPyInterpreterData and SwigPyModuleClientData have a version member, so that a later
 * release can add members after the existing ones. SwigPyObject and SwigPyClientData have none, so a change to either needs
 * a new SWIG_RUNTIME_VERSION. Modules built with another SWIG_RUNTIME_VERSION use another runtime data module and share
 * nothing with these modules.
 *
 * Threads
 * -------
 *
 * The runtime data is changed while a module is imported, when a proxy class is registered and at the end of an interpreter.
 * From Python 3.15, the runtime lock makes these changes happen one at a time, see SWIGPY_RUNTIME_LOCK. So a free threading
 * build of Python can import modules built with -nogil at the same time in different threads, into the same interpreter or
 * into sub-interpreters running at the same time. Before Python 3.15, the changes rely on the GIL or, with a free threading
 * build of Python 3.13 or 3.14, on not running at the same time in different threads. The runtime data is read without a
 * lock, such as when converting a pointer. A module adds itself to the list of the modules before setting up its types and
 * adds casts to the types already in the list, so a thread using the types while another thread imports a module sharing
 * them can still find a type or a cast not set up yet in a free threading build. See the Free threading Python section of
 * the manual (Doc/Manual/Python.html#Python_free_threading).
 * ----------------------------------------------------------------------------- */

#if PY_VERSION_HEX < 0x03050000
# error "This version of SWIG only supports Python >= 3.5"
#endif

/* Common SWIG API */

/* for raw pointers */
#define SWIG_Python_ConvertPtr(obj, pptr, type, flags)  SWIG_Python_ConvertPtrAndOwn(obj, pptr, type, flags, 0)
#define SWIG_ConvertPtr(obj, pptr, type, flags)         SWIG_Python_ConvertPtr(obj, pptr, type, flags)
#define SWIG_ConvertPtrAndOwn(obj,pptr,type,flags,own)  SWIG_Python_ConvertPtrAndOwn(obj, pptr, type, flags, own)

#ifdef SWIGPYTHON_BUILTIN
#define SWIG_NewPointerObj(ptr, type, flags)            SWIG_Python_NewPointerObj(self, ptr, type, flags)
#else
#define SWIG_NewPointerObj(ptr, type, flags)            SWIG_Python_NewPointerObj(NULL, ptr, type, flags)
#endif

#define SWIG_InternalNewPointerObj(ptr, type, flags)	SWIG_Python_NewPointerObj(NULL, ptr, type, flags)

#define SWIG_CheckImplicit(ty)                          SWIG_Python_CheckImplicit(ty) 
#define SWIG_AcquirePtr(ptr, src)                       SWIG_Python_AcquirePtr(ptr, src)
#define swig_owntype                                    int

/* for raw packed data */
#define SWIG_ConvertPacked(obj, ptr, sz, ty)            SWIG_Python_ConvertPacked(obj, ptr, sz, ty)
#define SWIG_NewPackedObj(ptr, sz, type)                SWIG_Python_NewPackedObj(ptr, sz, type)

/* for class or struct pointers */
#define SWIG_ConvertInstance(obj, pptr, type, flags)    SWIG_ConvertPtr(obj, pptr, type, flags)
#define SWIG_NewInstanceObj(ptr, type, flags)           SWIG_NewPointerObj(ptr, type, flags)

/* for C or C++ function pointers */
#define SWIG_ConvertFunctionPtr(obj, pptr, type)        SWIG_Python_ConvertFunctionPtr(obj, pptr, type)
#define SWIG_NewFunctionPtrObj(ptr, type)               SWIG_Python_NewPointerObj(NULL, ptr, type, 0)

/* for C++ member pointers, ie, member methods */
#define SWIG_ConvertMember(obj, ptr, sz, ty)            SWIG_Python_ConvertPacked(obj, ptr, sz, ty)
#define SWIG_NewMemberObj(ptr, sz, type)                SWIG_Python_NewPackedObj(ptr, sz, type)


/* Runtime API */

#define SWIG_GetModule(clientdata)                      SWIG_Python_GetModule(clientdata)
#define SWIG_SetModule(clientdata, pointer)             SWIG_Python_SetModule(pointer)
#define SWIG_NewClientData(obj)                         SwigPyClientData_New(obj)

#define SWIG_SetErrorObj                                SWIG_Python_SetErrorObj                            
#define SWIG_SetErrorMsg                        	SWIG_Python_SetErrorMsg				   
#define SWIG_ErrorType(code)                    	SWIG_Python_ErrorType(code)                        
#define SWIG_Error(code, msg)            		SWIG_Python_SetErrorMsg(SWIG_ErrorType(code), msg) 
#define SWIG_fail                        		goto fail					   

/* Runtime API implementation */

/* Error manipulation */

SWIGINTERN void 
SWIG_Python_SetErrorObj(PyObject *errtype, PyObject *obj) {
  SWIG_PYTHON_THREAD_BEGIN_BLOCK; 
  PyErr_SetObject(errtype, obj);
  SWIG_Py_DECREF(obj);
  SWIG_PYTHON_THREAD_END_BLOCK;
}

SWIGINTERN void 
SWIG_Python_SetErrorMsg(PyObject *errtype, const char *msg) {
  SWIG_PYTHON_THREAD_BEGIN_BLOCK;
  PyErr_SetString(errtype, msg);
  SWIG_PYTHON_THREAD_END_BLOCK;
}

#define SWIG_Python_Raise(obj, type, desc)  SWIG_Python_SetErrorObj(SWIG_Python_ExceptionType(desc), obj)

/* Set a constant value */

#if defined(SWIGPYTHON_BUILTIN)

SWIGINTERN int
SwigPyBuiltin_AddPublicSymbol(PyObject *seq, const char *key) {
  PyObject *s = PyUnicode_InternFromString(key);
  int res = s ? PyList_Append(seq, s) : -1;
  SWIG_Py_XDECREF(s);
  return res;
}

SWIGINTERN void
SWIG_Python_SetConstant(PyObject *d, PyObject *public_interface, const char *name, PyObject *obj) {   
  PyDict_SetItemString(d, name, obj);
  SWIG_Py_DECREF(obj);
  if (public_interface)
    SwigPyBuiltin_AddPublicSymbol(public_interface, name);
}

#else

SWIGINTERN void
SWIG_Python_SetConstant(PyObject *d, const char *name, PyObject *obj) {   
  PyDict_SetItemString(d, name, obj);
  SWIG_Py_DECREF(obj);
}

#endif

/* Create/obtain the swig_runtime_data module of the current (sub-)interpreter, which is used across different SWIG generated
   modules, NULL with an exception set on failure. It is not cached, as each (sub-)interpreter has its own module. */
SWIGINTERN PyObject *
SWIG_runtime_data_module(void) {
#if (PY_VERSION_HEX >= 0x030d0000) && (!defined(Py_LIMITED_API) || Py_LIMITED_API+0 >= 0x030d0000)
  return PyImport_AddModuleRef(SWIG_RUNTIME_MODULE);
#else
  PyObject *runtime_data_module = PyImport_AddModule(SWIG_RUNTIME_MODULE);
  SWIG_Py_XINCREF(runtime_data_module);
  return runtime_data_module;
#endif
}

/* PyModule_AddObject() for the swig_runtime_data module */
SWIGINTERN int
SWIG_Python_AddRuntimeObject(const char *name, PyObject *obj) {
  PyObject *runtime_data_module = SWIG_runtime_data_module();
  int res = runtime_data_module ? PyModule_AddObject(runtime_data_module, name, obj) : -1;
  SWIG_Py_XDECREF(runtime_data_module);
  return res;
}

/* PyObject_GetAttrString() for the swig_runtime_data module */
SWIGINTERN PyObject *
SWIG_Python_GetRuntimeObject(const char *name) {
  PyObject *runtime_data_module = SWIG_runtime_data_module();
  PyObject *obj = runtime_data_module ? PyObject_GetAttrString(runtime_data_module, name) : 0;
  SWIG_Py_XDECREF(runtime_data_module);
  return obj;
}

/* The object called name in the swig_runtime_data module of the current (sub-)interpreter, or NULL. Neither is the module
   created nor the import system run, which could run Python code. Any exception set is kept. */
SWIGINTERN PyObject *
SWIG_Python_FindRuntimeObject(const char *name) {
  PyObject *obj = 0;
  PyObject *type = 0;
  PyObject *value = 0;
  PyObject *traceback = 0;
  PyObject *module;
  PyErr_Fetch(&type, &value, &traceback);
#if (PY_VERSION_HEX >= 0x03070000) && (!defined(Py_LIMITED_API) || Py_LIMITED_API+0 >= 0x03080000)
  {
    PyObject *module_name = PyUnicode_FromString(SWIG_RUNTIME_MODULE);
    module = module_name ? PyImport_GetModule(module_name) : 0;
    SWIG_Py_XDECREF(module_name);
  }
#else
  {
    /* Not PyImport_GetModuleDict(), which is a fatal error once the interpreter has cleared its modules */
    PyObject *modules = PySys_GetObject("modules");
    module = modules ? PyDict_GetItemString(modules, SWIG_RUNTIME_MODULE) : 0;
    SWIG_Py_XINCREF(module);
  }
#endif
  if (module) {
    obj = PyObject_GetAttrString(module, name);
    SWIG_Py_DECREF(module);
  }
  PyErr_Clear();
  PyErr_Restore(type, value, traceback);
  return obj;
}

/* -----------------------------------------------------------------------------
 * The runtime data of each (sub-)interpreter
 * ----------------------------------------------------------------------------- */

#ifdef __cplusplus
extern "C" {
#endif

/* The id of the current (sub-)interpreter can be found from Python 3.7, or 3.9 with the limited API, which has no
   PyInterpreterState_Get() before then. Otherwise every interpreter is taken to have id 0, so the interpreters share the
   runtime data and the classes, as in SWIG 4.5 and earlier. */
#if defined(Py_LIMITED_API)
# if Py_LIMITED_API+0 >= 0x03090000
#  define SWIGPY_INTERPRETER_IDS
# endif
#elif PY_VERSION_HEX >= 0x03070000
# define SWIGPY_INTERPRETER_IDS
#endif

SWIGRUNTIMEINLINE int64_t
SWIG_Python_InterpreterId(void) {
#if !defined(SWIGPY_INTERPRETER_IDS)
  return 0;
#elif PY_VERSION_HEX >= 0x03090000
  return PyInterpreterState_GetID(PyInterpreterState_Get());
#else
  return PyInterpreterState_GetID(PyThreadState_Get()->interp);
#endif
}

/* From Python 3.15, one lock for every SWIG module in the process, the runtime lock, makes the changes to the C data that the
   modules share with each other and with the other (sub-)interpreters happen one at a time. A free threading build of Python
   imports modules into an interpreter at the same time in different threads and runs the sub-interpreters created by
   Py_NewInterpreter() at the same time once the modules they import support it, as a module built with -nogil does. With
   the GIL, switching to the main interpreter, as SWIG_Python_CallInMainInterpreter() does, lets other threads run. The lock
   is held:
     - by the exec function of a module while it sets up the runtime data of its (sub-)interpreter and SWIG_InitializeModule()
       adds the module to the list of the modules and adds the casts between the types, after finding the module capsule or
       adding it, see SWIG_Python_ExecRuntime()
     - while class data (SwigPyClientData) is added to or reused in the list of the class data of a type, or made free for reuse
     - while the capsule destructor of a runtime data record (SwigPyInterpreterData) makes it free for reuse
   The lock is not recursive, so the code holding it runs no Python code and frees no Python object whose deallocation could
   run code, such as a SWIG capsule destructor taking the lock. A thread waiting for the lock lets other threads run Python
   code, so that it does not hold up the garbage collector of a free threading build. The data is read without the lock.
   Every module sharing the data must take the same lock, including the modules built by other SWIG releases with the same
   SWIG_RUNTIME_VERSION, so the lock is a PyThread lock found through the swig_runtime_data module of the main interpreter, as
   its SWIGPY_RUNTIME_LOCK_ATTR_NAME attribute. The exec function of each module finds it, as a main interpreter created by
   Py_Initialize() after Py_FinalizeEx() has another one. The lock is never freed, as a module can still point to it. */
#if PY_VERSION_HEX >= 0x030f0000 && (!defined(Py_LIMITED_API) || Py_LIMITED_API+0 >= 0x030f0000)
# define SWIGPY_RUNTIME_LOCK
#endif

#ifdef SWIGPY_RUNTIME_LOCK

#define SWIGPY_RUNTIME_LOCK_ATTR_NAME "runtime_lock"
#define SWIGPY_RUNTIME_LOCK_NAME SWIG_RUNTIME_MODULE "." SWIGPY_RUNTIME_LOCK_ATTR_NAME

/* The runtime lock, found by SWIG_Python_FindRuntimeLock() */
static PyThread_type_lock Swig_RuntimeLock_global = NULL;

/* Call func with arg in the main interpreter, switching the thread to it with the PEP 788 functions unless it runs the main
   interpreter already, so that func uses the Python objects of the main interpreter. Returns what func returns, which is -1
   on failure. An exception set by func in the main interpreter is replaced by a RuntimeError in the current interpreter, as
   a Python object must only be used by the interpreter that created it. */
SWIGRUNTIME int
SWIG_Python_CallInMainInterpreter(int (*func)(void *arg), void *arg) {
  PyInterpreterView *view;
  PyThreadStateToken *token;
  int res;
  if (SWIG_Python_InterpreterId() == 0)
    return func(arg);
  view = PyInterpreterView_FromMain();
  if (!view) {
    PyErr_NoMemory();
    return -1;
  }
  token = PyThreadState_EnsureFromView(view);
  if (!token) {
    PyInterpreterView_Close(view);
    if (!PyErr_Occurred())
      PyErr_SetString(PyExc_RuntimeError, "the SWIG runtime cannot switch to the main interpreter");
    return -1;
  }
  res = func(arg);
  if (res < 0)
    PyErr_Clear();
  PyThreadState_Release(token);
  PyInterpreterView_Close(view);
  if (res < 0)
    PyErr_SetString(PyExc_RuntimeError, "the SWIG runtime failed to use the swig_runtime_data module of the main interpreter");
  return res;
}

/* Find the runtime lock in the swig_runtime_data module of the current interpreter, the main interpreter, adding a new lock if
   there is none. 0 on success or -1 with an exception set. */
SWIGRUNTIME int
SWIG_Python_FindMainRuntimeLock(void *SWIGUNUSEDPARM(arg)) {
  PyObject *module = SWIG_runtime_data_module();
  PyObject *dict = module ? PyModule_GetDict(module) : 0;
  PyObject *key = dict ? PyUnicode_FromString(SWIGPY_RUNTIME_LOCK_ATTR_NAME) : 0;
  PyObject *capsule = 0;
  PyThread_type_lock lock = 0;
  void *found = 0;
  int res = key ? PyDict_GetItemRef(dict, key, &capsule) : -1;
  if (res == 0) {
    PyObject *own;
    lock = PyThread_allocate_lock();
    if (!lock)
      PyErr_NoMemory();
    own = lock ? PyCapsule_New((void *)lock, SWIGPY_RUNTIME_LOCK_NAME, 0) : 0;
    /* A lock added at the same time by a module in another thread is used rather than replaced */
    res = own ? PyDict_SetDefaultRef(dict, key, own, &capsule) : -1;
    SWIG_Py_XDECREF(own);
  }
  if (res >= 0)
    found = PyCapsule_GetPointer(capsule, SWIGPY_RUNTIME_LOCK_NAME);
  if (lock && found != lock)
    PyThread_free_lock(lock);
  /* The same lock is found until the main interpreter ends, so the variable only changes in a new Python runtime */
  if (found && Swig_RuntimeLock_global != found)
    Swig_RuntimeLock_global = (PyThread_type_lock) found;
  SWIG_Py_XDECREF(capsule);
  SWIG_Py_XDECREF(key);
  SWIG_Py_XDECREF(module);
  return found ? 0 : -1;
}

/* Find the runtime lock for the exec function of the module. 0 on success or -1 with an exception set. */
SWIGRUNTIME int
SWIG_Python_FindRuntimeLock(void) {
  return SWIG_Python_CallInMainInterpreter(SWIG_Python_FindMainRuntimeLock, 0);
}

SWIGRUNTIME void
SWIG_Python_LockRuntime(void) {
  if (!PyThread_acquire_lock(Swig_RuntimeLock_global, NOWAIT_LOCK)) {
    /* A PyThread lock waits with the thread attached to its interpreter, which would stop a free threading build of Python
       collecting garbage, so the thread detaches first */
    PyThreadState *state = PyEval_SaveThread();
    PyThread_acquire_lock(Swig_RuntimeLock_global, WAIT_LOCK);
    PyEval_RestoreThread(state);
  }
}

SWIGRUNTIME void
SWIG_Python_UnlockRuntime(void) {
  PyThread_release_lock(Swig_RuntimeLock_global);
}

#else

# define SWIG_Python_FindRuntimeLock() 0
# define SWIG_Python_LockRuntime()
# define SWIG_Python_UnlockRuntime()

#endif

/* The runtime data of a (sub-)interpreter, shared by the modules using the same capsule wrapping the module information. Python
   objects such as the SwigPyObject type must not be used by more than one interpreter. Two capsules hold the record. The first,
   capsule, is held by each owning wrapper made in the interpreter, as its destructor needs the class data. The record is reset
   for reuse when this capsule is destroyed. The second, classes_capsule, is held by the swig_runtime_data module of the
   interpreter and holds a reference on the first. It releases the proxy classes when the module is cleared at the end of the
   interpreter, as a class holding an owning wrapper, such as in a class attribute, would otherwise keep the first capsule for
   ever. Only the module that made the record resets it. It reuses or frees the record once its id is
   SWIGPY_INTERPRETER_ID_RESET and its capsule is NULL. Modules built by other SWIG releases with the same SWIG_RUNTIME_VERSION
   use the record too, as the classes of an interpreter are found through its one record, which can be older or newer than the
   module. A later release can only add members after these and increase SWIGPY_INTERPRETER_DATA_VERSION. It must check the
   version of a record before using a member it added and keep that data elsewhere for an older record. Any other change, such
   as a member that older modules would have to keep up to date, needs a new SWIG_RUNTIME_VERSION. */
typedef struct SwigPyInterpreterData {
  int version;
  int64_t id;                           /* the id of the interpreter, negative once the record is reset */
  PyObject *capsule;                    /* the capsule held by the owning wrappers, a borrowed reference */
  PyObject *classes_capsule;            /* the capsule held by the swig_runtime_data module, a borrowed reference */
  struct SwigPyInterpreterData *next;   /* the next record allocated by the same module */
  swig_module_info *modules;            /* a module in the list of the modules using the types */
  PyObject *module_capsule;             /* the capsule wrapping the module information, if there is one */
  PyTypeObject *object_type;            /* SwigPyObject */
  PyTypeObject *packed_type;            /* SwigPyPacked */
  PyTypeObject *varlink_type;           /* SwigVarLink */
  PyTypeObject *objecttype_type;        /* SwigPyObjectType, the -builtin metaclass */
  PyTypeObject *staticvar_type;         /* SwigPyStaticVar, the -builtin static member variable descriptor */
  PyObject *this_string;                /* the name of the 'this' attribute of a proxy object */
  PyObject *type_cache;                 /* the dict caching the types found by SWIG_Python_TypeQuery() */
} SwigPyInterpreterData;

#define SWIGPY_INTERPRETER_DATA_VERSION 1

/* The id of a reset record, which the module that allocated it can reuse for another (sub-)interpreter */
#define SWIGPY_INTERPRETER_ID_RESET -1
/* The id of a record while its capsule destructor resets it, so that it is not reused yet */
#define SWIGPY_INTERPRETER_ID_RESETTING -2

/* The runtime data this module last used, kept while the current (sub-)interpreter stays the same */
static SwigPyInterpreterData *Swig_InterpreterData_global = NULL;

/* The runtime data records this module allocated, a reset record being reused for another (sub-)interpreter */
static SwigPyInterpreterData *Swig_InterpreterData_allocated = NULL;

/* Look up the runtime data of the current (sub-)interpreter without creating it. Any exception set is kept. */
SWIGRUNTIME SwigPyInterpreterData *
SWIG_Python_FindInterpreterData(void) {
  SwigPyInterpreterData *interp = 0;
  PyObject *capsule = SWIG_Python_FindRuntimeObject(SWIGPY_INTERPRETER_CAPSULE_ATTR_NAME);
  if (capsule) {
    if (PyCapsule_IsValid(capsule, SWIGPY_INTERPRETER_CAPSULE_NAME)) {
      SwigPyInterpreterData *data = (SwigPyInterpreterData *) PyCapsule_GetPointer(capsule, SWIGPY_INTERPRETER_CAPSULE_NAME);
      /* A record of any version is used, as a second record would hide the classes of the modules using the first */
      if (data->id == SWIG_Python_InterpreterId())
        interp = data;
    }
    SWIG_Py_DECREF(capsule);
  }
  return interp;
}

/* The runtime data of the current (sub-)interpreter, or NULL if it has none */
SWIGRUNTIME SwigPyInterpreterData *
SWIG_Python_InterpreterData(void) {
  SwigPyInterpreterData *interp = Swig_InterpreterData_global;
  if (!interp || interp->id != SWIG_Python_InterpreterId()) {
    interp = SWIG_Python_FindInterpreterData();
    if (interp)
      Swig_InterpreterData_global = interp;
  }
  return interp;
}

/* Set the exception for a (sub-)interpreter with no runtime data and return NULL */
SWIGRUNTIME void *
SWIG_Python_NoInterpreterData(void) {
  if (!PyErr_Occurred())
    PyErr_SetString(PyExc_RuntimeError, "no SWIG runtime data in this interpreter, as no SWIG module was imported into it");
  return NULL;
}

SWIGRUNTIME void SWIG_Python_DestroyInterpreterData(PyObject *capsule);
SWIGRUNTIME void SWIG_Python_ReleaseInterpreterClasses(PyObject *classes_capsule);

/* Add the capsule of the runtime data held by the swig_runtime_data module to that module of the current (sub-)interpreter,
   creating it if there is none. 0 on success, -1 with an exception set. */
SWIGRUNTIME int
SWIG_Python_AddInterpreterCapsule(SwigPyInterpreterData *interp) {
  PyObject *classes_capsule = interp->classes_capsule;
  if (classes_capsule) {
    SWIG_Py_INCREF(classes_capsule);
  } else {
    classes_capsule = PyCapsule_New((void *) interp, SWIGPY_INTERPRETER_CAPSULE_NAME, 0);
    if (!classes_capsule)
      return -1;
  }
  if (SWIG_Python_AddRuntimeObject(SWIGPY_INTERPRETER_CAPSULE_ATTR_NAME, classes_capsule) != 0) {
    SWIG_Py_DECREF(classes_capsule);
    return -1;
  }
  if (!interp->classes_capsule) {
    /* The destructor is only set once the capsule is added, so that it does not run if adding the capsule fails */
    SWIG_Py_INCREF(interp->capsule);
    PyCapsule_SetDestructor(classes_capsule, SWIG_Python_ReleaseInterpreterClasses);
    interp->classes_capsule = classes_capsule;
  }
  return 0;
}

/* The runtime data of the current (sub-)interpreter, created if it has none, or NULL with an exception set on failure */
SWIGRUNTIME SwigPyInterpreterData *
SWIG_Python_NewInterpreterData(void) {
  SwigPyInterpreterData *interp = SWIG_Python_InterpreterData();
  PyObject *capsule;
#if !defined(SWIGPY_INTERPRETER_IDS)
  /* The (sub-)interpreters cannot be told apart, so each one adds the same capsule, which is destroyed after the last one ends */
  if (interp && !SWIG_Python_FindInterpreterData() && SWIG_Python_AddInterpreterCapsule(interp) != 0)
    return NULL;
#endif
  if (interp)
    return interp;
  interp = Swig_InterpreterData_allocated;
  while (interp && (interp->id != SWIGPY_INTERPRETER_ID_RESET || interp->capsule))
    interp = interp->next;
  if (!interp) {
    interp = (SwigPyInterpreterData *) calloc(1, sizeof(SwigPyInterpreterData));
    if (!interp) {
      PyErr_NoMemory();
      return NULL;
    }
    interp->version = SWIGPY_INTERPRETER_DATA_VERSION;
    interp->id = SWIGPY_INTERPRETER_ID_RESET;
    interp->next = Swig_InterpreterData_allocated;
    Swig_InterpreterData_allocated = interp;
  }
  capsule = PyCapsule_New((void *) interp, SWIGPY_INTERPRETER_CAPSULE_NAME, 0);
  if (!capsule)
    return NULL;
  interp->capsule = capsule;
  if (SWIG_Python_AddInterpreterCapsule(interp) != 0) {
    interp->capsule = 0;
    SWIG_Py_DECREF(capsule);
    return NULL;
  }
  /* The destructor is only set once the other capsule holds the capsule, so that it does not run if adding that one fails */
  PyCapsule_SetDestructor(capsule, SWIG_Python_DestroyInterpreterData);
  SWIG_Py_DECREF(capsule);
  interp->id = SWIG_Python_InterpreterId();
  Swig_InterpreterData_global = interp;
  return interp;
}

/* Set the list of the modules whose types the (sub-)interpreter uses. Also keep a reference on the capsule wrapping the module
   information, so that it outlives the runtime data of every interpreter using it. 0 on success, -1 with an exception set. */
SWIGRUNTIME int
SWIG_Python_InterpreterDataUseModule(SwigPyInterpreterData *interp, swig_module_info *swig_module) {
  if (!interp->modules)
    interp->modules = swig_module;
  if (!interp->module_capsule) {
    interp->module_capsule = SWIG_Python_GetRuntimeObject(SWIGPY_CAPSULE_ATTR_NAME);
    if (!interp->module_capsule) {
      if (!PyErr_ExceptionMatches(PyExc_AttributeError))
        return -1;
      PyErr_Clear();
    }
  }
  return 0;
}

#ifdef __cplusplus
}
#endif

#ifndef SWIG_HEAPTYPES
/* Ready a static SWIG runtime type copied from type_template, with base as its tp_base if not NULL, and add it to the swig_runtime_data module.
   The type is copied only while it is not ready, so a retry after PyModule_AddObject() failed does not overwrite the readied type. */
SWIGINTERN int
SWIG_Python_ReadyStaticType(PyTypeObject *type, const PyTypeObject *type_template, PyTypeObject *base, const char *name) {
  if (!PyType_HasFeature(type, Py_TPFLAGS_READY)) {
    *type = *type_template;
    if (base)
      type->tp_base = base;
    if (PyType_Ready(type) < 0)
      return -1;
  }
  if (SWIG_Python_AddRuntimeObject(name, (PyObject *)type) != 0)
    return -1;
  SWIG_Py_INCREF((PyObject *)type);
  return 0;
}
#endif

/* Append a value to the result obj */
SWIGINTERN PyObject*
SWIG_Python_AppendOutput(PyObject* result, PyObject* obj, int is_void) {
  if (!result) {
    result = obj;
  } else if (result == Py_None && is_void) {
    SWIG_Py_DECREF(result);
    result = obj;
  } else {
    if (!PyList_Check(result)) {
      PyObject *o2 = result;
      result = PyList_New(1);
      if (result) {
        PyList_SET_ITEM(result, 0, o2);
      } else {
        SWIG_Py_DECREF(obj);
        return o2;
      }
    }
    PyList_Append(result,obj);
    SWIG_Py_DECREF(obj);
  }
  return result;
}

/* Unpack the argument tuple */

SWIGINTERN Py_ssize_t
SWIG_Python_UnpackTuple(PyObject *args, const char *name, Py_ssize_t min, Py_ssize_t max, PyObject **objs)
{
  if (!args) {
    if (!min && !max) {
      return 1;
    } else {
      PyErr_Format(PyExc_TypeError, "%s expected %s%d arguments, got none", 
		   name, (min == max ? "" : "at least "), (int)min);
      return 0;
    }
  }  
  if (!PyTuple_Check(args)) {
    if (min <= 1 && max >= 1) {
      Py_ssize_t i;
      objs[0] = args;
      for (i = 1; i < max; ++i) {
	objs[i] = 0;
      }
      return 2;
    }
    PyErr_SetString(PyExc_SystemError, "UnpackTuple() argument list is not a tuple");
    return 0;
  } else {
    Py_ssize_t l = PyTuple_GET_SIZE(args);
    if (l < min) {
      PyErr_Format(PyExc_TypeError, "%s expected %s%d arguments, got %d", 
		   name, (min == max ? "" : "at least "), (int)min, (int)l);
      return 0;
    } else if (l > max) {
      PyErr_Format(PyExc_TypeError, "%s expected %s%d arguments, got %d", 
		   name, (min == max ? "" : "at most "), (int)max, (int)l);
      return 0;
    } else {
      Py_ssize_t i;
      for (i = 0; i < l; ++i) {
	objs[i] = PyTuple_GET_ITEM(args, i);
      }
      for (; l < max; ++l) {
	objs[l] = 0;
      }
      return i + 1;
    }    
  }
}

SWIGINTERN int
SWIG_Python_CheckNoKeywords(PyObject *kwargs, const char *name) {
  int no_kwargs = 1;
  if (kwargs) {
    assert(PyDict_Check(kwargs));
    if (PyDict_Size(kwargs) > 0) {
      PyErr_Format(PyExc_TypeError, "%s() does not take keyword arguments", name);
      no_kwargs = 0;
    }
  }
  return no_kwargs;
}

/* A functor is a function object with one single object argument */
#define SWIG_Python_CallFunctor(functor, obj)	        PyObject_CallFunctionObjArgs(functor, obj, NULL);

#ifdef __cplusplus
extern "C" {
#endif

/* Python-specific SWIG API */
#define SWIG_newvarlink()                             SWIG_Python_newvarlink()
#define SWIG_addvarlink(p, name, get_attr, set_attr)  SWIG_Python_addvarlink(p, name, get_attr, set_attr)
#define SWIG_InstallConstants(d, constants)           SWIG_Python_InstallConstants(d, constants)
 
/* -----------------------------------------------------------------------------
 * global variable support code.
 * ----------------------------------------------------------------------------- */
 
typedef struct swig_globalvar {   
  char       *name;                  /* Name of global variable */
  PyObject *(*get_attr)(void);       /* Return the current value */
  int       (*set_attr)(PyObject *); /* Set the value */
  struct swig_globalvar *next;
} swig_globalvar;

typedef struct swig_varlinkobject {
  PyObject_HEAD
  swig_globalvar *vars;
} swig_varlinkobject;

SWIGINTERN PyObject *
SwigVarLink_repr(PyObject *SWIGUNUSEDPARM(v)) {
  return PyUnicode_InternFromString("<Swig global variables>");
}

SWIGINTERN PyObject *
SwigVarLink_str(PyObject *o) {
  swig_varlinkobject *v = (swig_varlinkobject *) o;
  PyObject *str = PyUnicode_InternFromString("(");
  PyObject *tail;
  PyObject *joined;
  swig_globalvar *var;
  for (var = v->vars; var; var=var->next) {
    tail = PyUnicode_FromString(var->name);
    joined = PyUnicode_Concat(str, tail);
    SWIG_Py_DECREF(str);
    SWIG_Py_DECREF(tail);
    str = joined;
    if (var->next) {
        tail = PyUnicode_InternFromString(", ");
        joined = PyUnicode_Concat(str, tail);
        SWIG_Py_DECREF(str);
        SWIG_Py_DECREF(tail);
        str = joined;
    }
  }
  tail = PyUnicode_InternFromString(")");
  joined = PyUnicode_Concat(str, tail);
  SWIG_Py_DECREF(str);
  SWIG_Py_DECREF(tail);
  str = joined;
  return str;
}

SWIGINTERN void
SwigVarLink_dealloc(PyObject *o) {
  swig_varlinkobject *v = (swig_varlinkobject *) o;
  PyTypeObject *tp = Py_TYPE(o);
  swig_globalvar *var = v->vars;
  while (var) {
    swig_globalvar *n = var->next;
    free(var->name);
    free(var);
    var = n;
  }
  PyObject_Free(o);
  SWIG_PyType_DeallocRelease(tp);
}

SWIGINTERN PyObject *
SwigVarLink_getattr(PyObject *o, char *n) {
  swig_varlinkobject *v = (swig_varlinkobject *) o;
  PyObject *res = NULL;
  swig_globalvar *var = v->vars;
  while (var) {
    if (strcmp(var->name,n) == 0) {
      res = (*var->get_attr)();
      break;
    }
    var = var->next;
  }
  if (res == NULL && !PyErr_Occurred()) {
    PyErr_Format(PyExc_AttributeError, "Unknown C global variable '%s'", n);
  }
  return res;
}

SWIGINTERN int
SwigVarLink_setattr(PyObject *o, char *n, PyObject *p) {
  swig_varlinkobject *v = (swig_varlinkobject *) o;
  int res = 1;
  swig_globalvar *var = v->vars;
  while (var) {
    if (strcmp(var->name,n) == 0) {
      res = (*var->set_attr)(p);
      break;
    }
    var = var->next;
  }
  if (res == 1 && !PyErr_Occurred()) {
    PyErr_Format(PyExc_AttributeError, "Unknown C global variable '%s'", n);
  }
  return res;
}

SWIGINTERN PyTypeObject*
SwigVarLink_TypeOnce(void) {
  static char SwigVarLink_doc[] = "Swig variable link object";
#ifndef SWIG_HEAPTYPES
  static PyTypeObject varlink_type;
  static int type_init = 0;
  if (!type_init) {
    const PyTypeObject type_template = {
      PyVarObject_HEAD_INIT(NULL, 0)
      SWIG_RUNTIME_MODULE ".SwigVarLink", /* tp_name */
      sizeof(swig_varlinkobject),         /* tp_basicsize */
      0,                                  /* tp_itemsize */
      (destructor) SwigVarLink_dealloc,   /* tp_dealloc */
#if PY_VERSION_HEX < 0x030800b4
      (printfunc)0,                       /* tp_print */
#else
      (Py_ssize_t)0,                      /* tp_vectorcall_offset */
#endif
      (getattrfunc) SwigVarLink_getattr,  /* tp_getattr */
      (setattrfunc) SwigVarLink_setattr,  /* tp_setattr */
      0,                                  /* tp_compare */
      (reprfunc) SwigVarLink_repr,        /* tp_repr */
      0,                                  /* tp_as_number */
      0,                                  /* tp_as_sequence */
      0,                                  /* tp_as_mapping */
      0,                                  /* tp_hash */
      0,                                  /* tp_call */
      (reprfunc) SwigVarLink_str,         /* tp_str */
      0,                                  /* tp_getattro */
      0,                                  /* tp_setattro */
      0,                                  /* tp_as_buffer */
      0,                                  /* tp_flags */
      SwigVarLink_doc,                    /* tp_doc */
      0,                                  /* tp_traverse */
      0,                                  /* tp_clear */
      0,                                  /* tp_richcompare */
      0,                                  /* tp_weaklistoffset */
      0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0, /* tp_iter -> tp_weaklist */
      0,                                  /* tp_del */
      0,                                  /* tp_version_tag */
      0,                                  /* tp_finalize */
#if PY_VERSION_HEX >= 0x03080000
      0,                                  /* tp_vectorcall */
#endif
#if (PY_VERSION_HEX >= 0x03080000) && (PY_VERSION_HEX < 0x03090000)
      0,                                  /* tp_print */
#endif
#if PY_VERSION_HEX >= 0x030c0000
      0,                                  /* tp_watched */
#endif
#if PY_VERSION_HEX >= 0x030d00a4
      0,                                  /* tp_versions_used */
#endif
#ifdef COUNT_ALLOCS
      0,                                  /* tp_allocs */
      0,                                  /* tp_frees */
      0,                                  /* tp_maxalloc */
      0,                                  /* tp_prev */
      0                                   /* tp_next */
#endif
    };
    if (SWIG_Python_ReadyStaticType(&varlink_type, &type_template, NULL, "SwigVarLink") != 0)
      return NULL;
    type_init = 1;
  }
  SWIG_Py_INCREF((PyObject *)&varlink_type);
  return &varlink_type;
#else
  PyType_Slot slots[] = {
    { Py_tp_dealloc, (void *)SwigVarLink_dealloc },
    { Py_tp_repr, (void *)SwigVarLink_repr },
    { Py_tp_getattr, (void *)SwigVarLink_getattr },
    { Py_tp_setattr, (void *)SwigVarLink_setattr },
    { Py_tp_str, (void *)SwigVarLink_str },
    { Py_tp_doc, (void *)SwigVarLink_doc },
    { 0, NULL }
  };
  PyType_Spec spec = {
    SWIG_RUNTIME_MODULE ".SwigVarLink",
    sizeof(swig_varlinkobject),
    0,
    Py_TPFLAGS_DEFAULT,
    slots
  };
  PyObject *pytype = PyType_FromSpec(&spec);
  if (pytype && SWIG_Python_AddRuntimeObject("SwigVarLink", pytype) != 0) {
    SWIG_Py_DECREF(pytype);
    return NULL;
  }
  SWIG_Py_XINCREF(pytype);
  return (PyTypeObject *)pytype;
#endif
}

/* The SwigVarLink type of the current (sub-)interpreter, NULL if it has no runtime data */
SWIGRUNTIME PyTypeObject*
SwigVarLink_Type(void) {
  SwigPyInterpreterData *interp = SWIG_Python_InterpreterData();
  if (interp && !interp->varlink_type)
    interp->varlink_type = SwigVarLink_TypeOnce();
  return interp ? interp->varlink_type : 0;
}

/* Create a variable linking object for use later */
SWIGINTERN PyObject *
SWIG_Python_newvarlink(void) {
  PyTypeObject *type = SwigVarLink_Type();
  swig_varlinkobject *result = type ? PyObject_New(swig_varlinkobject, type) : (swig_varlinkobject *) SWIG_Python_NoInterpreterData();
  if (result) {
    result->vars = 0;
  }
  return ((PyObject*) result);
}

SWIGINTERN void 
SWIG_Python_addvarlink(PyObject *p, const char *name, PyObject *(*get_attr)(void), int (*set_attr)(PyObject *p)) {
  swig_varlinkobject *v = (swig_varlinkobject *) p;
  swig_globalvar *gv = (swig_globalvar *) malloc(sizeof(swig_globalvar));
  if (gv) {
    size_t size = strlen(name)+1;
    gv->name = (char *)malloc(size);
    if (gv->name) {
      memcpy(gv->name, name, size);
      gv->get_attr = get_attr;
      gv->set_attr = set_attr;
      gv->next = v->vars;
    }
  }
  v->vars = gv;
}


/* Create the object holding the global variables of the module in the current (sub-)interpreter */
SWIGINTERN PyObject *
SWIG_globals(void) {
  return SWIG_newvarlink();
}

#ifdef __cplusplus
}
#endif

/* -----------------------------------------------------------------------------
 * Pointer declarations
 * ----------------------------------------------------------------------------- */

/* Flags for new pointer objects */
#define SWIG_POINTER_NOSHADOW       (SWIG_POINTER_OWN      << 1)
#define SWIG_POINTER_NEW            (SWIG_POINTER_NOSHADOW | SWIG_POINTER_OWN)

#define SWIG_POINTER_IMPLICIT_CONV  (SWIG_POINTER_DISOWN   << 1)

#define SWIG_BUILTIN_TP_INIT	    (SWIG_POINTER_OWN << 2)
#define SWIG_BUILTIN_INIT	    (SWIG_BUILTIN_TP_INIT | SWIG_POINTER_OWN)

#ifdef __cplusplus
extern "C" {
#endif

/* The python void return value */

SWIGRUNTIMEINLINE PyObject * 
SWIG_Py_Void(void)
{
  PyObject *none = Py_None;
  SWIG_Py_INCREF(none);
  return none;
}

/* SwigPyClientData, the Python class of a type in a (sub-)interpreter, as each interpreter has its own classes. The clientdata
   of a swig_type_info is the class data of the first interpreter using the class, which starts the list of the class data of
   each interpreter. The class data of an interpreter is reset, not freed, when its runtime data is destroyed, so that the next
   interpreter using the class reuses it. A proxy class is released before then, at the end of the interpreter, with klass,
   newraw and newargs set to NULL. A -builtin type is not a reference, unlike the objects of a proxy class.
   Modules built by other SWIG releases with the same SWIG_RUNTIME_VERSION allocate, reuse, reset and free the class data of the
   same types. It has no version, so any change to it needs a new SWIG_RUNTIME_VERSION. */

typedef struct SwigPyClientData {
  PyObject *klass;
  PyObject *newraw;
  PyObject *newargs;
  PyObject *destroy;
  int delargs;
  PyTypeObject *pytype;
  SwigPyInterpreterData *interp;   /* the interpreter using the class data, NULL once it is reset */
  struct SwigPyClientData *next;   /* the class data of the type in the next interpreter */
} SwigPyClientData;

/* The class data of a type in a (sub-)interpreter, NULL if the type has no class there */
SWIGRUNTIME SwigPyClientData *
SWIG_Python_InterpreterClientData(swig_type_info *ty, SwigPyInterpreterData *interp) {
  SwigPyClientData *data = (ty && interp) ? (SwigPyClientData *) ty->clientdata : 0;
  while (data && data->interp != interp)
    data = data->next;
  return data;
}

/* The class data of a type in the current (sub-)interpreter, NULL if the type has no class there */
SWIGRUNTIME SwigPyClientData *
SWIG_Python_ClientData(swig_type_info *ty) {
  return (ty && ty->clientdata) ? SWIG_Python_InterpreterClientData(ty, SWIG_Python_InterpreterData()) : 0;
}

/* The -builtin type of a type in the current (sub-)interpreter, NULL if it has none */
SWIGRUNTIME PyTypeObject *
SWIG_Python_BuiltinType(swig_type_info *ty) {
  SwigPyClientData *data = SWIG_Python_ClientData(ty);
  return data ? data->pytype : 0;
}

/* Whether pytype is the -builtin type of a type in any (sub-)interpreter, so not a Python subclass of it. It can be called
   without holding the GIL, as it does not need the current interpreter. */
SWIGRUNTIME int
SWIG_Python_IsBuiltinType(PyTypeObject *pytype, swig_type_info *ty) {
  SwigPyClientData *data = ty ? (SwigPyClientData *) ty->clientdata : 0;
  while (data && data->pytype != pytype)
    data = data->next;
  return data != 0;
}

/* The key in the thread state dict marking that the current thread is calling the class of data to convert an argument to it
   implicitly, which is kept for each thread as other threads can convert arguments meanwhile, even with the GIL */
SWIGRUNTIME PyObject *
SWIG_Python_ImplicitConvKey(SwigPyClientData *data) {
  return PyUnicode_FromFormat("swig_implicitconv %p", (void *)data);
}

/* Whether the current thread is calling the class of data to convert an argument to it implicitly */
SWIGRUNTIME int
SWIG_Python_ImplicitConvRunning(SwigPyClientData *data) {
  PyObject *dict = PyThreadState_GetDict();
  PyObject *key = dict ? SWIG_Python_ImplicitConvKey(data) : 0;
  int running = dict ? -1 : 0;
  if (key) {
    running = PyDict_Contains(dict, key);
    SWIG_Py_DECREF(key);
  }
  if (running < 0) {
    PyErr_Clear();
    running = 0;
  }
  return running;
}

/* Mark whether the current thread is calling the class of data to convert an argument to it implicitly, 0 on success or -1
   with an exception set */
SWIGRUNTIME int
SWIG_Python_SetImplicitConvRunning(SwigPyClientData *data, int running) {
  PyObject *dict = PyThreadState_GetDict();
  PyObject *key = dict ? SWIG_Python_ImplicitConvKey(data) : 0;
  int res = -1;
  if (key) {
    res = running ? PyDict_SetItem(dict, key, Py_True) : PyDict_DelItem(dict, key);
    SWIG_Py_DECREF(key);
  } else if (!dict) {
    PyErr_SetString(PyExc_RuntimeError, "no thread state dict");
  }
  return res;
}

/* An 'explicit' constructor fails when called to convert an argument implicitly */
SWIGRUNTIMEINLINE int
SWIG_Python_CheckImplicit(swig_type_info *ty)
{
  SwigPyClientData *data = SWIG_Python_ClientData(ty);
  int fail = data ? SWIG_Python_ImplicitConvRunning(data) : 0;
  if (fail)
    PyErr_SetString(PyExc_TypeError, "Implicit conversion is prohibited for explicit constructors.");
  return fail;
}

SWIGRUNTIMEINLINE PyObject *
SWIG_Python_ExceptionType(swig_type_info *desc) {
  SwigPyClientData *data = SWIG_Python_ClientData(desc);
  PyObject *klass = data ? data->klass : 0;
  return (klass ? klass : PyExc_RuntimeError);
}

/* Set the class data from the proxy class obj for the current (sub-)interpreter, 0 on success or -1 with an exception set */
SWIGRUNTIME int
SwigPyClientData_Init(SwigPyClientData *data, PyObject *obj)
{
  /* the klass element */
  data->klass = obj;
  SWIG_Py_INCREF(data->klass);
  /* the newraw method and newargs arguments used to create a new raw instance */
  if (PyObject_IsInstance(obj, (PyObject *)&PyType_Type)) {
    data->newraw = 0;
    SWIG_Py_INCREF(obj);
    data->newargs = obj;
  } else {
    data->newraw = PyObject_GetAttrString(data->klass, "__new__");
    if (data->newraw) {
      data->newargs = PyTuple_New(1);
      if (data->newargs) {
        SWIG_Py_INCREF(obj);
        PyTuple_SET_ITEM(data->newargs, 0, obj);
      } else {
        SWIG_Py_DECREF(data->newraw);
        SWIG_Py_DECREF(data->klass);
        data->newraw = 0;
        data->klass = 0;
        return -1;
      }
    } else {
      SWIG_Py_INCREF(obj);
      data->newargs = obj;
    }
  }
  /* the destroy method, aka as the C++ delete method */
  data->destroy = PyObject_GetAttrString(data->klass, "__swig_destroy__");
  if (PyErr_Occurred()) {
    PyErr_Clear();
    data->destroy = 0;
  }
  if (data->destroy) {
    data->delargs = !(PyCFunction_GET_FLAGS(data->destroy) & METH_O);
  } else {
    data->delargs = 0;
  }
  data->pytype = 0;
  data->interp = SWIG_Python_InterpreterData();
  return 0;
}

SWIGRUNTIME SwigPyClientData *
SwigPyClientData_New(PyObject* obj)
{
  SwigPyClientData *data = obj ? (SwigPyClientData *)calloc(1, sizeof(SwigPyClientData)) : 0;
  if (obj && !data) {
    PyErr_NoMemory();
  } else if (data && SwigPyClientData_Init(data, obj) != 0) {
    free(data);
    data = 0;
  }
  return data;
}

/* Reset the class data, which releases a proxy class. The interpreter using it is kept, so that the class data is not reused
   before the caller sets interp to NULL with the runtime lock held. */
SWIGRUNTIME void
SwigPyClientData_Clear(SwigPyClientData *data)
{
  PyObject *klass = data->klass;
  PyObject *newraw = data->newraw;
  PyObject *newargs = data->newargs;
  PyObject *destroy = data->destroy;
  int proxy = !data->pytype;
  data->klass = 0;
  data->newraw = 0;
  data->newargs = 0;
  data->destroy = 0;
  data->delargs = 0;
  data->pytype = 0;
  if (proxy) {
    SWIG_Py_XDECREF(klass);
    SWIG_Py_XDECREF(newraw);
    SWIG_Py_XDECREF(newargs);
    SWIG_Py_XDECREF(destroy);
  }
}

SWIGRUNTIME void
SwigPyClientData_Del(SwigPyClientData *data)
{
  SwigPyClientData_Clear(data);
  free(data);
}

/* Set the proxy class obj of a type in the current (sub-)interpreter, 0 on success or -1 with an exception set. The class data
   is made before taking the runtime lock, as making it runs Python code. With the lock held, it is then added to the list or
   copied into the class data it replaces or reuses. A class it replaces is released once the lock is released. */
SWIGRUNTIME int
SWIG_Python_TypeNewClientData(swig_type_info *ty, PyObject *obj)
{
  SwigPyInterpreterData *interp = SWIG_Python_InterpreterData();
  SwigPyClientData *created;
  SwigPyClientData *data;
  SwigPyClientData *last = 0;
  SwigPyClientData *unused = 0;
  SwigPyClientData replaced = {0, 0, 0, 0, 0, 0, 0, 0};
  if (!interp) {
    SWIG_Python_NoInterpreterData();
    return -1;
  }
  created = SwigPyClientData_New(obj);
  if (!created)
    return -1;
  SWIG_Python_LockRuntime();
  /* A type with the class data of an equivalent type, which it was given by SWIG_TypeClientData(), starts a list of its own */
  data = ty->owndata ? (SwigPyClientData *) ty->clientdata : 0;
  while (data && data->interp != interp) {
    if (!data->interp && !unused)
      unused = data;
    last = data;
    data = data->next;
  }
  /* The class data of the interpreter is replaced when the class is set again */
  if (!data)
    data = unused;
  if (data) {
    replaced = *data;
    created->next = data->next;
    *data = *created;
  } else if (last) {
    last->next = created;
    created = 0;
  } else {
    SWIG_TypeNewClientData(ty, created);
    created = 0;
  }
  SWIG_Python_UnlockRuntime();
  if (created) {
    SwigPyClientData_Clear(&replaced);
    free(created);
  }
  return 0;
}

/* Set the -builtin type of a class in the current (sub-)interpreter, in the list of class data starting with data, also using
   the type for implicit conversions if klass is set. 0 on success or -1 with an exception set. */
SWIGRUNTIME int
SWIG_Python_SetBuiltinClientData(SwigPyClientData *data, PyTypeObject *pytype, int klass)
{
  SwigPyInterpreterData *interp = SWIG_Python_InterpreterData();
  SwigPyClientData *last = data;
  SwigPyClientData *unused = 0;
  if (!interp) {
    SWIG_Python_NoInterpreterData();
    return -1;
  }
  SWIG_Python_LockRuntime();
  while (data && data->interp != interp) {
    if (!data->interp && !unused)
      unused = data;
    last = data;
    data = data->next;
  }
  if (!data)
    data = unused;
  if (!data) {
    data = (SwigPyClientData *)calloc(1, sizeof(SwigPyClientData));
    if (data)
      last->next = data;
  }
  if (data) {
    data->pytype = pytype;
    data->klass = klass ? (PyObject *)pytype : 0;
    data->interp = interp;
  }
  SWIG_Python_UnlockRuntime();
  if (!data) {
    PyErr_NoMemory();
    return -1;
  }
  return 0;
}

/* Free the class data after the first in a list and reset the first, which a -builtin class has as a static variable */
SWIGRUNTIME void
SWIG_Python_ClearClientDataList(SwigPyClientData *data)
{
  SwigPyClientData *next = data->next;
  data->next = 0;
  SwigPyClientData_Clear(data);
  data->interp = 0;
  while (next) {
    data = next;
    next = data->next;
    SwigPyClientData_Del(data);
  }
}

/* The destructor of the capsule of the runtime data held by the swig_runtime_data module of a (sub-)interpreter, which releases
   the proxy classes of the interpreter when the module is cleared at its end. The class data keeps the destroy method, as an
   owning wrapper can be freed later. */
SWIGRUNTIME void
SWIG_Python_ReleaseInterpreterClasses(PyObject *classes_capsule)
{
  SwigPyInterpreterData *interp = (SwigPyInterpreterData *) PyCapsule_GetPointer(classes_capsule, SWIGPY_INTERPRETER_CAPSULE_NAME);
  PyObject *capsule = interp ? interp->capsule : 0;
  swig_module_info *head = interp ? interp->modules : 0;
  swig_module_info *iter = head;
  size_t i;
  if (!interp)
    return;
  interp->classes_capsule = 0;
  if (head) {
    do {
      for (i = 0; i < iter->size; ++i) {
        SwigPyClientData *data = (SwigPyClientData *) iter->types[i]->clientdata;
        for (; data; data = data->next) {
          if (data->interp == interp && !data->pytype) {
            PyObject *klass = data->klass;
            PyObject *newraw = data->newraw;
            PyObject *newargs = data->newargs;
            data->klass = 0;
            data->newraw = 0;
            data->newargs = 0;
            SWIG_Py_XDECREF(klass);
            SWIG_Py_XDECREF(newraw);
            SWIG_Py_XDECREF(newargs);
          }
        }
      }
      iter = iter->next;
    } while (iter != head);
  }
  SWIG_Py_XDECREF(capsule);
}

/* Reset the class data of a (sub-)interpreter in every type of the modules in the list starting with head, which releases its
   classes. Once that is done, a second call with unused set, which needs the runtime lock, lets other (sub-)interpreters reuse
   the class data. */
SWIGRUNTIME void
SWIG_Python_ClearInterpreterClientData(swig_module_info *head, SwigPyInterpreterData *interp, int unused)
{
  swig_module_info *iter = head;
  size_t i;
  if (!head)
    return;
  do {
    for (i = 0; i < iter->size; ++i) {
      SwigPyClientData *data = (SwigPyClientData *) iter->types[i]->clientdata;
      for (; data; data = data->next) {
        if (data->interp == interp) {
          if (unused) {
            data->interp = 0;
          } else {
            SwigPyClientData_Clear(data);
          }
        }
      }
    }
    iter = iter->next;
  } while (iter != head);
}

/* The destructor of the capsule of the runtime data held by the owning wrappers of a (sub-)interpreter, which resets the class
   data of the interpreter in every type and releases its runtime types, so that the record can be reused. The Python objects
   are released without the runtime lock, as releasing them can run Python code, such as another capsule destructor. Meanwhile
   neither the record nor its class data can be reused, until they are made free for reuse with the lock held. */
SWIGRUNTIME void
SWIG_Python_DestroyInterpreterData(PyObject *capsule)
{
  SwigPyInterpreterData *interp = (SwigPyInterpreterData *) PyCapsule_GetPointer(capsule, SWIGPY_INTERPRETER_CAPSULE_NAME);
  PyObject *module_capsule = interp ? interp->module_capsule : 0;
  PyObject *this_string = interp ? interp->this_string : 0;
  PyObject *type_cache = interp ? interp->type_cache : 0;
  swig_module_info *head = interp ? interp->modules : 0;
  PyTypeObject *types[5];
  size_t i;
  if (!interp)
    return;
  /* The record is no longer found once its id is reset, so the code run by releasing a class does not use it */
  interp->id = SWIGPY_INTERPRETER_ID_RESETTING;
  interp->capsule = 0;
  interp->modules = 0;
  interp->module_capsule = 0;
  interp->this_string = 0;
  interp->type_cache = 0;
  SWIG_Python_ClearInterpreterClientData(head, interp, 0);
  types[0] = interp->object_type;
  types[1] = interp->packed_type;
  types[2] = interp->varlink_type;
  types[3] = interp->objecttype_type;
  types[4] = interp->staticvar_type;
  interp->object_type = 0;
  interp->packed_type = 0;
  interp->varlink_type = 0;
  interp->objecttype_type = 0;
  interp->staticvar_type = 0;
  for (i = 0; i < sizeof(types)/sizeof(types[0]); ++i)
    SWIG_Py_XDECREF((PyObject *)types[i]);
  SWIG_Py_XDECREF(this_string);
  SWIG_Py_XDECREF(type_cache);
  SWIG_Python_LockRuntime();
  SWIG_Python_ClearInterpreterClientData(head, interp, 1);
  interp->id = SWIGPY_INTERPRETER_ID_RESET;
  SWIG_Python_UnlockRuntime();
  SWIG_Py_XDECREF(module_capsule);
}

/* =============== SwigPyObject =====================*/

typedef struct {
  PyObject_HEAD
  void *ptr;
  swig_type_info *ty;
  int own;
  PyObject *next;
  PyObject *swigdict;
  PyObject *weakreflist;
  PyObject *capsule; /* the reference an owning wrapper holds on the capsule of the runtime data of its (sub-)interpreter */
} SwigPyObject;


#ifdef SWIGPYTHON_BUILTIN

SWIGRUNTIME PyObject *
SwigPyObject_get___dict__(PyObject *v, PyObject *SWIGUNUSEDPARM(args))
{
  SwigPyObject *sobj = (SwigPyObject *)v;

  if (!sobj->swigdict)
    sobj->swigdict = PyDict_New();

  SWIG_Py_XINCREF(sobj->swigdict);
  return sobj->swigdict;
}

#endif

SWIGRUNTIME PyObject *
SwigPyObject_long(SwigPyObject *v)
{
  return PyLong_FromVoidPtr(v->ptr);
}

SWIGRUNTIME PyObject *
SwigPyObject_format(const char* fmt, SwigPyObject *v)
{
  PyObject *res = NULL;
  PyObject *args = PyTuple_New(1);
  if (args) {
    PyObject *val = SwigPyObject_long(v);
    if (val) {
      PyObject *ofmt;
      PyTuple_SET_ITEM(args, 0, val);
      ofmt = PyUnicode_FromString(fmt);
      if (ofmt) {
        res = PyUnicode_Format(ofmt,args);
        SWIG_Py_DECREF(ofmt);
      }
    }
    SWIG_Py_DECREF(args);
  }
  return res;
}

SWIGRUNTIME PyObject *
SwigPyObject_oct(SwigPyObject *v)
{
  return SwigPyObject_format("%o",v);
}

SWIGRUNTIME PyObject *
SwigPyObject_hex(SwigPyObject *v)
{
  return SwigPyObject_format("%x",v);
}

SWIGRUNTIME PyObject *
SwigPyObject_repr(SwigPyObject *v)
{
  const char *name = SWIG_TypePrettyName(v->ty);
  PyObject *repr = PyUnicode_FromFormat("<Swig Object of type '%s' at %p>", (name ? name : "unknown"), (void *)v);
  if (repr && v->next) {
    PyObject *nrep = SwigPyObject_repr((SwigPyObject *)v->next);
    if (nrep) {
      PyObject *joined = PyUnicode_Concat(repr, nrep);
      SWIG_Py_DECREF(repr);
      SWIG_Py_DECREF(nrep);
      repr = joined;
    } else {
      SWIG_Py_DECREF(repr);
      repr = NULL;
    }
  }
  return repr;
}

/* We need a version taking two PyObject* parameters so it's a valid
 * PyCFunction to use in SwigPyObject_methods[]. */
SWIGRUNTIME PyObject *
SwigPyObject_repr2(PyObject *v, PyObject *SWIGUNUSEDPARM(args))
{
  return SwigPyObject_repr((SwigPyObject*)v);
}

SWIGRUNTIME int
SwigPyObject_compare(PyObject *v, PyObject *w)
{
  /* tp_compare is only called when both objects have the same type, so
   * the casts are guaranteed to be ok. */
  void *i = ((SwigPyObject *)v)->ptr;
  void *j = ((SwigPyObject *)w)->ptr;
  return (i < j) ? -1 : ((i > j) ? 1 : 0);
}

SWIGRUNTIMEINLINE int SwigPyObject_Check(PyObject *);

/* Rich comparison support */
SWIGRUNTIME PyObject*
SwigPyObject_richcompare(PyObject *v, PyObject *w, int op)
{
  PyObject* res = NULL;
  if (!PyErr_Occurred()) {
    /* Per https://docs.python.org/3/c-api/typeobj.html#c.PyTypeObject.tp_richcompare
     * the first argument is guaranteed to be an instance of SwigPyObject, but the
     * second is not, so we typecheck that one. */
    if ((op != Py_EQ && op != Py_NE) || !SwigPyObject_Check(w)) {
      SWIG_Py_INCREF(Py_NotImplemented);
      return Py_NotImplemented;
    }
    res = PyBool_FromLong( (SwigPyObject_compare(v, w)==0) == (op == Py_EQ) ? 1 : 0);
  }
  return res;
}


SWIGRUNTIME PyTypeObject* SwigPyObject_TypeOnce(void);

#ifdef SWIGPYTHON_BUILTIN
static swig_type_info *SwigPyObject_stype = 0;
/* The start of the class data list of SwigPyObject_stype if this module is the first to set it */
static SwigPyClientData SwigPyObject_clientdata = {0, 0, 0, 0, 0, 0, 0, 0};
#endif

/* The SwigPyObject type of the current (sub-)interpreter, NULL if it has no runtime data */
SWIGRUNTIME PyTypeObject*
SwigPyObject_Type(void) {
  SwigPyInterpreterData *interp = SWIG_Python_InterpreterData();
  if (interp && !interp->object_type)
    interp->object_type = SwigPyObject_TypeOnce();
  return interp ? interp->object_type : 0;
}

#ifdef Py_LIMITED_API
/* Return 1 if type is the type called name in the SWIG runtime module, or 0 otherwise.
   The module is only looked up when the name matches, which it does not for most types. */
SWIGRUNTIME int
SWIG_Python_IsRuntimeType(PyTypeObject *type, const char *name) {
  int match = 0;
  PyObject *qualname = SWIG_PyType_GetQualName(type);
  if (qualname) {
    if (PyUnicode_Check(qualname) && PyUnicode_CompareWithASCIIString(qualname, name) == 0) {
      PyObject *modname = SWIG_PyType_GetModuleName(type);
      if (modname) {
        match = PyUnicode_Check(modname) && PyUnicode_CompareWithASCIIString(modname, SWIG_RUNTIME_MODULE) == 0;
        SWIG_Py_DECREF(modname);
      } else {
        PyErr_Clear();
      }
    }
    SWIG_Py_DECREF(qualname);
  } else {
    PyErr_Clear();
  }
  return match;
}
#endif

SWIGRUNTIMEINLINE int
SwigPyObject_Check(PyObject *op) {
  PyTypeObject *target_tp = SwigPyObject_Type();
  PyTypeObject *op_type = Py_TYPE(op);
#ifdef SWIGPYTHON_BUILTIN
  /* Only builtin types have SwigPyObject as a base type. The base is found by name for an object of another (sub-)interpreter,
     or one freed after the runtime data of its interpreter, such as by its destructor. */
  if (target_tp && PyType_IsSubtype(op_type, target_tp))
    return 1;
#ifdef Py_LIMITED_API
  /* SwigPyObject and the classes derived from it are all heap types with the limited API */
  for (; op_type && PyType_HasFeature(op_type, Py_TPFLAGS_HEAPTYPE); op_type = (PyTypeObject *)PyType_GetSlot(op_type, Py_tp_base)) {
    if (SWIG_Python_IsRuntimeType(op_type, "SwigPyObject"))
      return 1;
  }
#else
  for (; op_type; op_type = op_type->tp_base) {
    if (strcmp(op_type->tp_name, SWIG_RUNTIME_MODULE ".SwigPyObject") == 0)
      return 1;
  }
#endif
  return 0;
#else
  /* Check for an exact match to SwigPyObject */
  if (op_type == target_tp) {
    return 1;
  } else {
    /* Fallback for multiple modules */
#ifdef Py_LIMITED_API
    return SWIG_Python_IsRuntimeType(op_type, "SwigPyObject");
#else
    return strcmp(op_type->tp_name, SWIG_RUNTIME_MODULE ".SwigPyObject") == 0;
#endif
  }
#endif
}

SWIGRUNTIME PyObject *
SwigPyObject_New(void *ptr, swig_type_info *ty, int own);

/* The capsule wrapping the module information, which this module adds to the swig_runtime_data module of a (sub-)interpreter */
static PyObject* Swig_Capsule_global = NULL;

/* An owning wrapper holds a reference on the capsule of the runtime data of its (sub-)interpreter, so that the class data it
   needs, such as for its destructor, is kept until it is freed. A -builtin class instance needs none, as its tp_dealloc, which can
   be a %feature("python:tp_dealloc") function, does not use the type's clientdata. */
SWIGRUNTIME void
SwigPyObject_SetCapsule(SwigPyObject *sobj) {
  SwigPyInterpreterData *interp;
#ifdef SWIGPYTHON_BUILTIN
  if (Py_TYPE((PyObject *)sobj) != SwigPyObject_Type())
    return;
#endif
  interp = sobj->capsule ? 0 : SWIG_Python_InterpreterData();
  if (interp && interp->capsule) {
    sobj->capsule = interp->capsule;
    SWIG_Py_INCREF(sobj->capsule);
  }
}

SWIGRUNTIME void
SwigPyObject_ClearCapsule(SwigPyObject *sobj) {
  PyObject *capsule = sobj->capsule;
  sobj->capsule = 0;
  SWIG_Py_XDECREF(capsule);
}

/* Change whether a wrapper owns its pointer, so that the reference on the capsule moves with the ownership. Every change
   of SwigPyObject::own after creation must go through here. */
SWIGRUNTIME void
SwigPyObject_SetOwn(SwigPyObject *sobj, int own) {
  if (own == SWIG_POINTER_OWN) {
    SwigPyObject_SetCapsule(sobj);
  } else {
    SwigPyObject_ClearCapsule(sobj);
  }
  sobj->own = own;
}

/* Clear the weak references to a wrapper being freed. A free-threaded build calls PyObject_ClearWeakRefs() without first
   reading the list, as another thread freeing a weak reference to the wrapper can be changing it. CPython's own
   FT_CLEAR_WEAKREFS() does the same. */
SWIGRUNTIME void
SwigPyObject_ClearWeakRefs(SwigPyObject *sobj) {
#ifdef Py_GIL_DISABLED
  PyObject_ClearWeakRefs((PyObject *)sobj);
#else
  if (sobj->weakreflist)
    PyObject_ClearWeakRefs((PyObject *)sobj);
#endif
}

SWIGRUNTIME void
SwigPyObject_dealloc(PyObject *v)
{
  SwigPyObject *sobj = (SwigPyObject *) v;
  PyTypeObject *tp = Py_TYPE(v);
  PyObject *next = sobj->next;
  /* Release the capsule last as it must outlive the use of the type's data below. It is taken out of the wrapper first,
     so that the destructor wrapper disowning the wrapper does not release it. */
  PyObject *capsule = sobj->capsule;
  sobj->capsule = 0;
  SwigPyObject_ClearWeakRefs(sobj);
  if (sobj->own == SWIG_POINTER_OWN) {
    swig_type_info *ty = sobj->ty;
    /* The class data of the interpreter that made the wrapper, which can be freed while another interpreter is current */
    SwigPyInterpreterData *interp =
        capsule ? (SwigPyInterpreterData *) PyCapsule_GetPointer(capsule, SWIGPY_INTERPRETER_CAPSULE_NAME) : SWIG_Python_InterpreterData();
    SwigPyClientData *data = SWIG_Python_InterpreterClientData(ty, interp);
    PyObject *destroy = data ? data->destroy : 0;
    if (destroy) {
      /* destroy is always a VARARGS method */
      PyObject *res;

      /* PyObject_CallFunction() has the potential to silently drop
         the active exception.  In cases of unnamed temporary
         variable or where we just finished iterating over a generator
         StopIteration will be active right now, and this needs to
         remain true upon return from SwigPyObject_dealloc.  So save
         and restore. */
      
      PyObject *type = NULL, *value = NULL, *traceback = NULL;
      PyErr_Fetch(&type, &value, &traceback);

      if (data->delargs) {
        /* we need to create a temporary object to carry the destroy operation */
        PyObject *tmp = SwigPyObject_New(sobj->ptr, ty, 0);
        if (tmp) {
          res = SWIG_Python_CallFunctor(destroy, tmp);
        } else {
          res = 0;
        }
        SWIG_Py_XDECREF(tmp);
      } else {
        PyCFunction meth = PyCFunction_GET_FUNCTION(destroy);
        PyObject *mself = PyCFunction_GET_SELF(destroy);
        res = ((*meth)(mself, v));
      }
      if (!res)
        PyErr_WriteUnraisable(destroy);

      PyErr_Restore(type, value, traceback);

      SWIG_Py_XDECREF(res);
    } 
#if !defined(SWIG_PYTHON_SILENT_MEMLEAK)
    else {
      const char *name = SWIG_TypePrettyName(ty);
      printf("swig/python detected a memory leak of type '%s', no destructor found.\n", (name ? name : "unknown"));
    }
#endif
  }
  SWIG_Py_XDECREF(next);
  SWIG_Py_XDECREF(sobj->swigdict);
  if (PyType_IS_GC(tp)) {
    PyObject_GC_Del(v);
  } else {
    PyObject_Free(v);
  }
  SWIG_PyType_DeallocRelease(tp);
  SWIG_Py_XDECREF(capsule);
}

SWIGRUNTIME PyObject* 
SwigPyObject_append(PyObject* v, PyObject* next)
{
  SwigPyObject *sobj = (SwigPyObject *) v;
  if (!SwigPyObject_Check(next)) {
    PyErr_SetString(PyExc_TypeError, "Attempt to append a non SwigPyObject");
    return NULL;
  }
  ((SwigPyObject *)next)->next = sobj->next;
  sobj->next = next;
  SWIG_Py_INCREF(next);
  return SWIG_Py_Void();
}

SWIGRUNTIME PyObject* 
SwigPyObject_next(PyObject* v, PyObject *SWIGUNUSEDPARM(args))
{
  SwigPyObject *sobj = (SwigPyObject *) v;
  if (sobj->next) {    
    SWIG_Py_INCREF(sobj->next);
    return sobj->next;
  } else {
    return SWIG_Py_Void();
  }
}

SWIGINTERN PyObject*
SwigPyObject_disown(PyObject* v, PyObject *SWIGUNUSEDPARM(args))
{
  SwigPyObject *sobj = (SwigPyObject *)v;
  SwigPyObject_SetOwn(sobj, 0);
  return SWIG_Py_Void();
}

SWIGINTERN PyObject*
SwigPyObject_acquire(PyObject* v, PyObject *SWIGUNUSEDPARM(args))
{
  SwigPyObject *sobj = (SwigPyObject *)v;
  SwigPyObject_SetOwn(sobj, SWIG_POINTER_OWN);
  return SWIG_Py_Void();
}

SWIGINTERN PyObject*
SwigPyObject_own(PyObject *v, PyObject *args)
{
  PyObject *val = 0;
  if (!PyArg_UnpackTuple(args, "own", 0, 1, &val)) {
    return NULL;
  } else {
    SwigPyObject *sobj = (SwigPyObject *)v;
    PyObject *obj = PyBool_FromLong(sobj->own);
    if (val) {
      if (PyObject_IsTrue(val)) {
        SWIG_Py_DECREF(SwigPyObject_acquire(v,args));
      } else {
        SWIG_Py_DECREF(SwigPyObject_disown(v,args));
      }
    } 
    return obj;
  }
}

static PyMethodDef
SwigPyObject_methods[] = {
  {"disown",  SwigPyObject_disown,  METH_NOARGS,  "releases ownership of the pointer"},
  {"acquire", SwigPyObject_acquire, METH_NOARGS,  "acquires ownership of the pointer"},
  {"own",     SwigPyObject_own,     METH_VARARGS, "returns/sets ownership of the pointer"},
  {"append",  SwigPyObject_append,  METH_O,       "appends another 'this' object"},
  {"next",    SwigPyObject_next,    METH_NOARGS,  "returns the next 'this' object"},
  {"__repr__",SwigPyObject_repr2,   METH_NOARGS,  "returns object representation"},
  {0, 0, 0, 0}  
};

SWIGRUNTIME PyTypeObject*
SwigPyObject_TypeOnce(void) {
  static char SwigPyObject_doc[] = "Swig object holding a C/C++ pointer";
#ifndef SWIG_HEAPTYPES
  static PyNumberMethods SwigPyObject_as_number = {
    (binaryfunc)0, /*nb_add*/
    (binaryfunc)0, /*nb_subtract*/
    (binaryfunc)0, /*nb_multiply*/
    (binaryfunc)0, /*nb_remainder*/
    (binaryfunc)0, /*nb_divmod*/
    (ternaryfunc)0,/*nb_power*/
    (unaryfunc)0,  /*nb_negative*/
    (unaryfunc)0,  /*nb_positive*/
    (unaryfunc)0,  /*nb_absolute*/
    (inquiry)0,    /*nb_bool*/
    0,		   /*nb_invert*/
    0,		   /*nb_lshift*/
    0,		   /*nb_rshift*/
    0,		   /*nb_and*/
    0,		   /*nb_xor*/
    0,		   /*nb_or*/
    (unaryfunc)SwigPyObject_long, /*nb_int*/
    0, /*nb_reserved*/
    (unaryfunc)0,                 /*nb_float*/
    0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0 /* nb_inplace_add -> nb_inplace_matrix_multiply */
  };

  static PyTypeObject swigpyobject_type;
  static int type_init = 0;
  if (!type_init) {
    const PyTypeObject type_template = {
      PyVarObject_HEAD_INIT(NULL, 0)
      SWIG_RUNTIME_MODULE ".SwigPyObject",  /* tp_name */
      sizeof(SwigPyObject),                 /* tp_basicsize */
      0,                                    /* tp_itemsize */
      (destructor)SwigPyObject_dealloc,     /* tp_dealloc */
#if PY_VERSION_HEX < 0x030800b4
      (printfunc)0,                         /* tp_print */
#else
      (Py_ssize_t)0,                        /* tp_vectorcall_offset */
#endif
      (getattrfunc)0,                       /* tp_getattr */
      (setattrfunc)0,                       /* tp_setattr */
      0, /* tp_reserved in 3.0.1, tp_compare in 3.0.0 but not used */
      (reprfunc)SwigPyObject_repr,          /* tp_repr */
      &SwigPyObject_as_number,              /* tp_as_number */
      0,                                    /* tp_as_sequence */
      0,                                    /* tp_as_mapping */
      (hashfunc)0,                          /* tp_hash */
      (ternaryfunc)0,                       /* tp_call */
      0,                                    /* tp_str */
      PyObject_GenericGetAttr,              /* tp_getattro */
      0,                                    /* tp_setattro */
      0,                                    /* tp_as_buffer */
      Py_TPFLAGS_DEFAULT,                   /* tp_flags */
      SwigPyObject_doc,                     /* tp_doc */
      0,                                    /* tp_traverse */
      0,                                    /* tp_clear */
      (richcmpfunc)SwigPyObject_richcompare,/* tp_richcompare */
      offsetof(SwigPyObject, weakreflist),  /* tp_weaklistoffset */
      0,                                    /* tp_iter */
      0,                                    /* tp_iternext */
      SwigPyObject_methods,                 /* tp_methods */
      0,                                    /* tp_members */
      0,                                    /* tp_getset */
      0,                                    /* tp_base */
      0,                                    /* tp_dict */
      0,                                    /* tp_descr_get */
      0,                                    /* tp_descr_set */
      0,                                    /* tp_dictoffset */
      0,                                    /* tp_init */
      0,                                    /* tp_alloc */
      0,                                    /* tp_new */
      0,                                    /* tp_free */
      0,                                    /* tp_is_gc */
      0,                                    /* tp_bases */
      0,                                    /* tp_mro */
      0,                                    /* tp_cache */
      0,                                    /* tp_subclasses */
      0,                                    /* tp_weaklist */
      0,                                    /* tp_del */
      0,                                    /* tp_version_tag */
      0,                                    /* tp_finalize */
#if PY_VERSION_HEX >= 0x03080000
      0,                                    /* tp_vectorcall */
#endif
#if (PY_VERSION_HEX >= 0x03080000) && (PY_VERSION_HEX < 0x03090000)
      0,                                    /* tp_print */
#endif
#if PY_VERSION_HEX >= 0x030c0000
      0,                                    /* tp_watched */
#endif
#if PY_VERSION_HEX >= 0x030d00a4
      0,                                    /* tp_versions_used */
#endif
#ifdef COUNT_ALLOCS
      0,                                    /* tp_allocs */
      0,                                    /* tp_frees */
      0,                                    /* tp_maxalloc */
      0,                                    /* tp_prev */
      0                                     /* tp_next */
#endif
    };
    if (SWIG_Python_ReadyStaticType(&swigpyobject_type, &type_template, NULL, "SwigPyObject") != 0)
      return NULL;
    type_init = 1;
  }
  SWIG_Py_INCREF((PyObject *)&swigpyobject_type);
  return &swigpyobject_type;
#else
  static PyMemberDef SwigPyObject_members[] = {
      { (char *)"__dictoffset__", Py_T_PYSSIZET, offsetof(SwigPyObject, swigdict), Py_READONLY, NULL },
      { (char *)"__weaklistoffset__", Py_T_PYSSIZET, offsetof(SwigPyObject, weakreflist), Py_READONLY, NULL },
      { NULL, 0, 0, 0, NULL }
  };
  PyType_Slot slots[] = {
    { Py_tp_dealloc, (void *)SwigPyObject_dealloc },
    { Py_tp_repr, (void *)SwigPyObject_repr },
    { Py_tp_getattro, (void *)PyObject_GenericGetAttr },
    { Py_tp_doc, (void *)SwigPyObject_doc },
    { Py_tp_richcompare, (void *)SwigPyObject_richcompare },
    { Py_tp_methods, (void *)SwigPyObject_methods },
    { Py_nb_int, (void *)SwigPyObject_long },
    { Py_tp_members, (void *)SwigPyObject_members },
    { 0, NULL }
  };
  PyType_Spec spec = {
    SWIG_RUNTIME_MODULE ".SwigPyObject",
    sizeof(SwigPyObject),
    0,
    Py_TPFLAGS_DEFAULT|Py_TPFLAGS_BASETYPE,
    slots
  };
  PyObject *pytype = PyType_FromSpec(&spec);
#if !defined(Py_LIMITED_API)
/* While this __dictoffset__ is only used with the builtin wrappers, SwigPyObject ought to be
   identical when created for use by proxy class wrappers in case it is shared across multiple modules. */
#if PY_VERSION_HEX < 0x03090000
    /* Workaround as __dictoffset__ and __weaklistoffset__ above are only supported from python-3.9 */
  if (pytype) {
    ((PyTypeObject *)pytype)->tp_dictoffset = offsetof(SwigPyObject, swigdict);
    ((PyTypeObject *)pytype)->tp_weaklistoffset = offsetof(SwigPyObject, weakreflist);
  }
#endif
#endif
  if (pytype && SWIG_Python_AddRuntimeObject("SwigPyObject", pytype) != 0) {
    SWIG_Py_DECREF(pytype);
    return NULL;
  }
  SWIG_Py_XINCREF(pytype);
  return (PyTypeObject *)pytype;
#endif
}

SWIGRUNTIME PyObject *
SwigPyObject_New(void *ptr, swig_type_info *ty, int own)
{
  PyTypeObject *type = SwigPyObject_Type();
  SwigPyObject *sobj = type ? PyObject_New(SwigPyObject, type) : (SwigPyObject *) SWIG_Python_NoInterpreterData();
  if (sobj) {
    sobj->ptr  = ptr;
    sobj->ty   = ty;
    sobj->own  = own;
    sobj->next = 0;
    sobj->swigdict = 0;
    sobj->weakreflist = 0;
    sobj->capsule = 0;
    if (own == SWIG_POINTER_OWN)
      SwigPyObject_SetCapsule(sobj);
  }
  return (PyObject *)sobj;
}

/* -----------------------------------------------------------------------------
 * Implements a simple Swig Packed type, and use it instead of string
 * ----------------------------------------------------------------------------- */

typedef struct {
  PyObject_HEAD
  void *pack;
  swig_type_info *ty;
  size_t size;
} SwigPyPacked;

SWIGRUNTIME PyObject *
SwigPyPacked_repr(SwigPyPacked *v)
{
  char result[SWIG_BUFFER_SIZE];
  if (SWIG_PackDataName(result, v->pack, v->size, 0, sizeof(result))) {
    return PyUnicode_FromFormat("<Swig Packed at %s%s>", result, v->ty->name);
  } else {
    return PyUnicode_FromFormat("<Swig Packed %s>", v->ty->name);
  }  
}

SWIGRUNTIME PyObject *
SwigPyPacked_str(SwigPyPacked *v)
{
  char result[SWIG_BUFFER_SIZE];
  if (SWIG_PackDataName(result, v->pack, v->size, 0, sizeof(result))){
    return PyUnicode_FromFormat("%s%s", result, v->ty->name);
  } else {
    return PyUnicode_FromString(v->ty->name);
  }
}

SWIGRUNTIME int
SwigPyPacked_compare(SwigPyPacked *v, SwigPyPacked *w)
{
  size_t i = v->size;
  size_t j = w->size;
  int s = (i < j) ? -1 : ((i > j) ? 1 : 0);
  return s ? s : strncmp((const char *)v->pack, (const char *)w->pack, 2*v->size);
}

SWIGRUNTIME PyTypeObject* SwigPyPacked_TypeOnce(void);

/* The SwigPyPacked type of the current (sub-)interpreter, NULL if it has no runtime data */
SWIGRUNTIME PyTypeObject*
SwigPyPacked_Type(void) {
  SwigPyInterpreterData *interp = SWIG_Python_InterpreterData();
  if (interp && !interp->packed_type)
    interp->packed_type = SwigPyPacked_TypeOnce();
  return interp ? interp->packed_type : 0;
}

SWIGRUNTIMEINLINE int
SwigPyPacked_Check(PyObject *op) {
  PyTypeObject *target_tp = SwigPyPacked_Type();
  PyTypeObject *op_type = Py_TYPE(op);
  /* Check for an exact match to SwigPyPacked */
  if (op_type == target_tp) {
    return 1;
  } else {
    /* Fallback for multiple modules */
#ifdef Py_LIMITED_API
    return SWIG_Python_IsRuntimeType(op_type, "SwigPyPacked");
#else
    return strcmp(op_type->tp_name, SWIG_RUNTIME_MODULE ".SwigPyPacked") == 0;
#endif
  }
}

SWIGRUNTIME void
SwigPyPacked_dealloc(PyObject *v)
{
  PyTypeObject *tp = Py_TYPE(v);
  if (SwigPyPacked_Check(v)) {
    SwigPyPacked *sobj = (SwigPyPacked *) v;
    free(sobj->pack);
  }
  PyObject_Free(v);
  SWIG_PyType_DeallocRelease(tp);
}

SWIGRUNTIME PyTypeObject*
SwigPyPacked_TypeOnce(void) {
  static char SwigPyPacked_doc[] = "Swig object holding a C/C++ function pointer";
#ifndef SWIG_HEAPTYPES
  static PyTypeObject swigpypacked_type;
  static int type_init = 0;
  if (!type_init) {
    const PyTypeObject type_template = {
      PyVarObject_HEAD_INIT(NULL, 0)
      SWIG_RUNTIME_MODULE ".SwigPyPacked",  /* tp_name */
      sizeof(SwigPyPacked),                 /* tp_basicsize */
      0,                                    /* tp_itemsize */
      (destructor)SwigPyPacked_dealloc,     /* tp_dealloc */
#if PY_VERSION_HEX < 0x030800b4
      (printfunc)0,                         /* tp_print */
#else
      (Py_ssize_t)0,                        /* tp_vectorcall_offset */
#endif
      (getattrfunc)0,                       /* tp_getattr */
      (setattrfunc)0,                       /* tp_setattr */
      0, /* tp_reserved in 3.0.1 */
      (reprfunc)SwigPyPacked_repr,          /* tp_repr */
      0,                                    /* tp_as_number */
      0,                                    /* tp_as_sequence */
      0,                                    /* tp_as_mapping */
      (hashfunc)0,                          /* tp_hash */
      (ternaryfunc)0,                       /* tp_call */
      (reprfunc)SwigPyPacked_str,           /* tp_str */
      PyObject_GenericGetAttr,              /* tp_getattro */
      0,                                    /* tp_setattro */
      0,                                    /* tp_as_buffer */
      Py_TPFLAGS_DEFAULT,                   /* tp_flags */
      SwigPyPacked_doc,                     /* tp_doc */
      0,                                    /* tp_traverse */
      0,                                    /* tp_clear */
      0,                                    /* tp_richcompare */
      0,                                    /* tp_weaklistoffset */
      0,                                    /* tp_iter */
      0,                                    /* tp_iternext */
      0,                                    /* tp_methods */
      0,                                    /* tp_members */
      0,                                    /* tp_getset */
      0,                                    /* tp_base */
      0,                                    /* tp_dict */
      0,                                    /* tp_descr_get */
      0,                                    /* tp_descr_set */
      0,                                    /* tp_dictoffset */
      0,                                    /* tp_init */
      0,                                    /* tp_alloc */
      0,                                    /* tp_new */
      0,                                    /* tp_free */
      0,                                    /* tp_is_gc */
      0,                                    /* tp_bases */
      0,                                    /* tp_mro */
      0,                                    /* tp_cache */
      0,                                    /* tp_subclasses */
      0,                                    /* tp_weaklist */
      0,                                    /* tp_del */
      0,                                    /* tp_version_tag */
      0,                                    /* tp_finalize */
#if PY_VERSION_HEX >= 0x03080000
      0,                                    /* tp_vectorcall */
#endif
#if (PY_VERSION_HEX >= 0x03080000) && (PY_VERSION_HEX < 0x03090000)
      0,                                    /* tp_print */
#endif
#if PY_VERSION_HEX >= 0x030c0000
      0,                                    /* tp_watched */
#endif
#if PY_VERSION_HEX >= 0x030d00a4
      0,                                    /* tp_versions_used */
#endif
#ifdef COUNT_ALLOCS
      0,                                    /* tp_allocs */
      0,                                    /* tp_frees */
      0,                                    /* tp_maxalloc */
      0,                                    /* tp_prev */
      0                                     /* tp_next */
#endif
    };
    if (SWIG_Python_ReadyStaticType(&swigpypacked_type, &type_template, NULL, "SwigPyPacked") != 0)
      return NULL;
    type_init = 1;
  }
  SWIG_Py_INCREF((PyObject *)&swigpypacked_type);
  return &swigpypacked_type;
#else
  PyType_Slot slots[] = {
    { Py_tp_dealloc, (void *)SwigPyPacked_dealloc },
    { Py_tp_repr, (void *)SwigPyPacked_repr },
    { Py_tp_str, (void *)SwigPyPacked_str },
    { Py_tp_getattro, (void *)PyObject_GenericGetAttr },
    { Py_tp_doc, (void *)SwigPyPacked_doc },
    { 0, NULL }
  };
  PyType_Spec spec = {
    SWIG_RUNTIME_MODULE ".SwigPyPacked",
    sizeof(SwigPyPacked),
    0,
    Py_TPFLAGS_DEFAULT,
    slots
  };
  PyObject *pytype = PyType_FromSpec(&spec);
  if (pytype && SWIG_Python_AddRuntimeObject("SwigPyPacked", pytype) != 0) {
    SWIG_Py_DECREF(pytype);
    return NULL;
  }
  SWIG_Py_XINCREF(pytype);
  return (PyTypeObject *)pytype;
#endif
}

SWIGRUNTIME PyObject *
SwigPyPacked_New(void *ptr, size_t size, swig_type_info *ty)
{
  PyTypeObject *type = SwigPyPacked_Type();
  SwigPyPacked *sobj = type ? PyObject_New(SwigPyPacked, type) : (SwigPyPacked *) SWIG_Python_NoInterpreterData();
  if (sobj) {
    void *pack = malloc(size);
    if (pack) {
      memcpy(pack, ptr, size);
      sobj->pack = pack;
      sobj->ty   = ty;
      sobj->size = size;
    } else {
      sobj->pack = 0;
      SWIG_Py_DECREF((PyObject *)sobj);
      sobj = 0;
      PyErr_NoMemory();
    }
  }
  return (PyObject *) sobj;
}

SWIGRUNTIME swig_type_info *
SwigPyPacked_UnpackData(PyObject *obj, void *ptr, size_t size)
{
  if (SwigPyPacked_Check(obj)) {
    SwigPyPacked *sobj = (SwigPyPacked *)obj;
    if (sobj->size != size) return 0;
    memcpy(ptr, sobj->pack, size);
    return sobj->ty;
  } else {
    return 0;
  }
}

/* -----------------------------------------------------------------------------
 * pointers/data manipulation
 * ----------------------------------------------------------------------------- */

/* The name of the 'this' attribute in the current (sub-)interpreter, or NULL with an exception set if it has no runtime data */
SWIGRUNTIME PyObject *
SWIG_This(void)
{
  SwigPyInterpreterData *interp = SWIG_Python_InterpreterData();
  if (!interp)
    return (PyObject *) SWIG_Python_NoInterpreterData();
  if (!interp->this_string)
    interp->this_string = PyUnicode_FromString("this");
  return interp->this_string;
}

/* Returns a new reference to the 'this' object */
SWIGRUNTIME SwigPyObject *
SWIG_Python_GetSwigThis(PyObject *pyobj) 
{
  PyObject *obj;

  if (SwigPyObject_Check(pyobj)) {
    SWIG_Py_INCREF(pyobj);
    return (SwigPyObject *) pyobj;
  }

#ifdef SWIGPYTHON_BUILTIN
  obj = NULL;
  if (PyWeakref_CheckProxy(pyobj)) {
#if (PY_VERSION_HEX >= 0x030d0000) && (!defined(Py_LIMITED_API) || Py_LIMITED_API+0 >= 0x030d0000)
    if (PyWeakref_GetRef(pyobj, &obj) <= 0)
      obj = NULL;
#elif !defined(Py_LIMITED_API)
    obj = PyWeakref_GetObject(pyobj);
    SWIG_Py_XINCREF(obj);
#else
    /* PyWeakref_GetObject() is deprecated in Python 3.13 and removed from the 3.15 headers, but a proxy passes on getting the 'this'
       attribute to the object it refers to, which returns itself */
    PyObject *this_string = SWIG_This();
    if (!this_string || SWIG_PyObject_GetOptionalAttr(pyobj, this_string, &obj) < 0)
      PyErr_Clear();
#endif
    if (obj && SwigPyObject_Check(obj))
      return (SwigPyObject*) obj;
    SWIG_Py_XDECREF(obj);
  }
  return NULL;
#else

  {
    PyObject *this_string = SWIG_This();
    obj = 0;
    if (this_string)
      SWIG_PyObject_GetOptionalAttr(pyobj, this_string, &obj);
  }
  if (!obj) {
    if (PyErr_Occurred()) PyErr_Clear();
    return 0;
  }
  if (!SwigPyObject_Check(obj)) {
    /* a PyObject is called 'this', try to get the 'real this'
       SwigPyObject from it */ 
    SwigPyObject *sobj = SWIG_Python_GetSwigThis(obj);
    SWIG_Py_DECREF(obj);
    return sobj;
  }
  return (SwigPyObject *)obj;
#endif
}

/* Acquire a pointer value */

SWIGRUNTIME int
SWIG_Python_AcquirePtr(PyObject *obj, int own) {
  if (own == SWIG_POINTER_OWN) {
    SwigPyObject *sobj = SWIG_Python_GetSwigThis(obj);
    if (sobj) {
      int oldown = sobj->own;
      SwigPyObject_SetOwn(sobj, own);
      SWIG_Py_DECREF((PyObject *)sobj);
      return oldown;
    }
  }
  return 0;
}

/* Convert a pointer value */

SWIGRUNTIME int
SWIG_Python_ConvertPtrAndOwn(PyObject *obj, void **ptr, swig_type_info *ty, int flags, int *own) {
  int res;
  SwigPyObject *sthis = 0;
  SwigPyObject *sobj;
  int implicit_conv = (flags & SWIG_POINTER_IMPLICIT_CONV) != 0;

  if (!obj)
    return SWIG_ERROR;
  if (obj == Py_None && !implicit_conv) {
    if (ptr)
      *ptr = 0;
    return (flags & SWIG_POINTER_NO_NULL) ? SWIG_NullReferenceError : SWIG_OK;
  }

  res = SWIG_ERROR;

  if (SwigPyObject_Check(obj)) {
    /* No reference is taken as destructor wrappers are passed a SwigPyObject that is being deallocated */
    sobj = (SwigPyObject *)obj;
  } else {
    sthis = SWIG_Python_GetSwigThis(obj);
    sobj = sthis;
  }
  if (own)
    *own = 0;
  while (sobj) {
    void *vptr = sobj->ptr;
    if (ty) {
      swig_type_info *to = sobj->ty;
      if (to == ty) {
        /* no type cast needed */
        if (ptr) *ptr = vptr;
        break;
      } else {
        swig_cast_info *tc = SWIG_TypeCheck(to->name,ty);
        if (!tc) {
          sobj = (SwigPyObject *)sobj->next;
        } else {
          if (ptr) {
            int newmemory = 0;
            *ptr = SWIG_TypeCast(tc,vptr,&newmemory);
            if (newmemory == SWIG_CAST_NEW_MEMORY) {
              assert(own); /* badly formed typemap which will lead to a memory leak - it must set and use own to delete *ptr */
              if (own)
                *own = *own | SWIG_CAST_NEW_MEMORY;
            }
          }
          break;
        }
      }
    } else {
      if (ptr) *ptr = vptr;
      break;
    }
  }
  if (sobj) {
    if (((flags & SWIG_POINTER_RELEASE) == SWIG_POINTER_RELEASE) && !sobj->own) {
      res = SWIG_ERROR_RELEASE_NOT_OWNED;
    } else {
      if (own)
        *own = *own | sobj->own;
      if (flags & SWIG_POINTER_DISOWN) {
        SwigPyObject_SetOwn(sobj, 0);
      }
      if (flags & SWIG_POINTER_CLEAR) {
        sobj->ptr = 0;
      }
      res = SWIG_OK;
    }
  } else {
    if (implicit_conv) {
      SwigPyClientData *data = SWIG_Python_ClientData(ty);
      if (data && !SWIG_Python_ImplicitConvRunning(data)) {
        PyObject *klass = data->klass;
        /* marked to avoid recursion and to make 'explicit' constructors fail */
        if (klass && SWIG_Python_SetImplicitConvRunning(data, 1) != 0) {
          PyErr_Clear();
        } else if (klass) {
          PyObject *impconv = SWIG_Python_CallFunctor(klass, obj);
          if (PyErr_Occurred()) {
            PyErr_Clear();
            impconv = 0;
          }
          if (SWIG_Python_SetImplicitConvRunning(data, 0) != 0)
            PyErr_Clear();
          if (impconv) {
            SwigPyObject *iobj = SWIG_Python_GetSwigThis(impconv);
            if (iobj) {
              void *vptr;
              res = SWIG_Python_ConvertPtrAndOwn((PyObject*)iobj, &vptr, ty, 0, 0);
              if (SWIG_IsOK(res)) {
                if (ptr) {
                  *ptr = vptr;
                  /* transfer the ownership to 'ptr' */
                  SwigPyObject_SetOwn(iobj, 0);
                  res = SWIG_AddCast(res);
                  res = SWIG_AddNewMask(res);
                } else {
                  res = SWIG_AddCast(res);		    
                }
              }
              SWIG_Py_DECREF((PyObject *)iobj);
            }
            SWIG_Py_DECREF(impconv);
          }
        }
      }
      if (!SWIG_IsOK(res) && obj == Py_None) {
        if (ptr)
          *ptr = 0;
        if (PyErr_Occurred())
          PyErr_Clear();
        res = SWIG_OK;
      }
    }
  }
  SWIG_Py_XDECREF((PyObject *)sthis);
  return res;
}

/* Convert a function ptr value */

SWIGRUNTIME int
SWIG_Python_ConvertFunctionPtr(PyObject *obj, void **ptr, swig_type_info *ty) {
  if (!PyCFunction_Check(obj)) {
    return SWIG_ConvertPtr(obj, ptr, ty, 0);
  } else {
    void *vptr = 0;
    swig_cast_info *tc;

    /* here we get the method pointer for callbacks */
#ifndef Py_LIMITED_API
    const char *doc = (((PyCFunctionObject *)obj) -> m_ml -> ml_doc);
#else
    PyObject* pystr_doc = PyObject_GetAttrString(obj, "__doc__");
    PyObject *bytes = NULL;
    const char *doc = pystr_doc ? SWIG_PyUnicode_AsUTF8AndSize(pystr_doc, NULL, &bytes) : 0;
#endif
    const char *desc = doc ? strstr(doc, "swig_ptr: ") : 0;
    if (desc)
      desc = ty ? SWIG_UnpackVoidPtr(desc + 10, &vptr, ty->name) : 0;
#ifdef Py_LIMITED_API
    SWIG_Py_XDECREF(bytes);
    SWIG_Py_XDECREF(pystr_doc);
#endif
    if (!desc)
      return SWIG_ERROR;
    tc = SWIG_TypeCheck(desc,ty);
    if (tc) {
      int newmemory = 0;
      *ptr = SWIG_TypeCast(tc,vptr,&newmemory);
      assert(!newmemory); /* newmemory handling not yet implemented */
    } else {
      return SWIG_ERROR;
    }
    return SWIG_OK;
  }
}

/* Convert a packed pointer value */

SWIGRUNTIME int
SWIG_Python_ConvertPacked(PyObject *obj, void *ptr, size_t sz, swig_type_info *ty) {
  swig_type_info *to = SwigPyPacked_UnpackData(obj, ptr, sz);
  if (!to) return SWIG_ERROR;
  if (ty) {
    if (to != ty) {
      /* check type cast? */
      swig_cast_info *tc = SWIG_TypeCheck(to->name,ty);
      if (!tc) return SWIG_ERROR;
    }
  }
  return SWIG_OK;
}  

/* -----------------------------------------------------------------------------
 * Create a new pointer object
 * ----------------------------------------------------------------------------- */

SWIGRUNTIME int
SWIG_Python_SetSwigThis(PyObject *inst, PyObject *swig_this)
{
  PyObject *this_string = SWIG_This();
  return this_string ? PyObject_SetAttr(inst, this_string, swig_this) : -1;
}

/*
  Create a new instance object, without calling __init__, and set the
  'this' attribute.
*/

SWIGRUNTIME PyObject* 
SWIG_Python_NewShadowInstance(SwigPyClientData *data, PyObject *swig_this)
{
  PyObject *inst = 0;
  PyObject *newraw = data->newraw;
  if (newraw) {
    inst = PyObject_Call(newraw, data->newargs, NULL);
    if (inst) {
      if (SWIG_Python_SetSwigThis(inst, swig_this) == -1) {
        SWIG_Py_DECREF(inst);
        inst = 0;
      }
    }
  } else {
    PyObject *empty_args = PyTuple_New(0);
    if (empty_args) {
      PyObject *empty_kwargs = PyDict_New();
      if (empty_kwargs) {
#ifndef Py_LIMITED_API
        newfunc newfn = ((PyTypeObject *)data->newargs)->tp_new;
#else
        newfunc newfn = (newfunc)PyType_GetSlot((PyTypeObject *)data->newargs, Py_tp_new);
#endif
        inst = newfn((PyTypeObject *)data->newargs, empty_args, empty_kwargs);
        SWIG_Py_DECREF(empty_kwargs);
        if (inst) {
          if (SWIG_Python_SetSwigThis(inst, swig_this) == -1) {
            SWIG_Py_DECREF(inst);
            inst = 0;
          } else {
            PyType_Modified(Py_TYPE(inst));
          }
        }
      }
      SWIG_Py_DECREF(empty_args);
    }
  }
  return inst;
}


SWIGINTERN PyObject *
SWIG_Python_InitShadowInstance(PyObject *args) {
  PyObject *obj[2];
  if (!SWIG_Python_UnpackTuple(args, "swiginit", 2, 2, obj)) {
    return NULL;
  } else {
    SwigPyObject *sthis = SWIG_Python_GetSwigThis(obj[0]);
    if (sthis) {
      SWIG_Py_DECREF(SwigPyObject_append((PyObject*) sthis, obj[1]));
      SWIG_Py_DECREF((PyObject *)sthis);
    } else {
      if (SWIG_Python_SetSwigThis(obj[0], obj[1]) != 0)
        return NULL;
    }
    return SWIG_Py_Void();
  }
}

/* Create a new pointer object */

SWIGRUNTIME PyObject *
SWIG_Python_NewPointerObj(PyObject *self, void *ptr, swig_type_info *type, int flags) {
  SwigPyClientData *clientdata;
  PyObject * robj;
  int own;

  if (!ptr)
    return SWIG_Py_Void();

  clientdata = SWIG_Python_ClientData(type);
  own = (flags & SWIG_POINTER_OWN) ? SWIG_POINTER_OWN : 0;
  if (clientdata && clientdata->pytype) {
    SwigPyObject *newobj;
    if (flags & SWIG_BUILTIN_TP_INIT) {
      newobj = (SwigPyObject*) self;
      if (newobj->ptr) {
#ifndef Py_LIMITED_API
        allocfunc alloc = clientdata->pytype->tp_alloc;
#else
        allocfunc alloc = (allocfunc)PyType_GetSlot(clientdata->pytype, Py_tp_alloc);
#endif
        PyObject *next_self = alloc(clientdata->pytype, 0);
        while (newobj->next)
	  newobj = (SwigPyObject *) newobj->next;
        newobj->next = next_self;
        newobj = (SwigPyObject *)next_self;
        newobj->swigdict = 0;
        newobj->weakreflist = 0;
        newobj->capsule = 0;
      }
    } else {
      newobj = PyObject_New(SwigPyObject, clientdata->pytype);
      if (newobj) {
        newobj->swigdict = 0;
        newobj->weakreflist = 0;
        newobj->capsule = 0;
      }
    }
    if (newobj) {
      newobj->ptr = ptr;
      newobj->ty = type;
      newobj->own = own;
      newobj->next = 0;
      return (PyObject*) newobj;
    }
    return SWIG_Py_Void();
  }

  assert(!(flags & SWIG_BUILTIN_TP_INIT));

  robj = SwigPyObject_New(ptr, type, own);
  /* The class data has no class once it is released at the end of the interpreter */
  if (robj && clientdata && clientdata->klass && !(flags & SWIG_POINTER_NOSHADOW)) {
    PyObject *inst = SWIG_Python_NewShadowInstance(clientdata, robj);
    SWIG_Py_DECREF(robj);
    robj = inst;
  }
  return robj;
}

/* Create a new packed object */

SWIGRUNTIMEINLINE PyObject *
SWIG_Python_NewPackedObj(void *ptr, size_t sz, swig_type_info *type) {
  return ptr ? SwigPyPacked_New((void *) ptr, sz, type) : SWIG_Py_Void();
}

/* -----------------------------------------------------------------------------*
 *  Get type list 
 * -----------------------------------------------------------------------------*/

#ifdef SWIG_LINK_RUNTIME
void *SWIG_ReturnGlobalTypeList(void *);
#endif

/* The dict caching the types found by SWIG_Python_TypeQuery() in the current (sub-)interpreter, NULL if it has no runtime data */
SWIGRUNTIME PyObject *
SWIG_Python_TypeCache(void) {
  SwigPyInterpreterData *interp = SWIG_Python_InterpreterData();
  if (interp && !interp->type_cache)
    interp->type_cache = PyDict_New();
  return interp ? interp->type_cache : 0;
}

/* The capsule wrapping the module information is also kept where a module in any (sub-)interpreter finds it, so that a module
   first imported into a (sub-)interpreter using no other module joins the list of the modules of the other interpreters, which
   unifies their types. From Python 3.15, the swig_runtime_data module of the main interpreter holds it, as in any interpreter
   using the types. A module in a sub-interpreter switches to the main interpreter to find the capsule or to create it there.
   From Python 3.8 to 3.14, the state dict of the main interpreter holds it too, except with the limited API, which has no
   PyInterpreterState_Main(). The capsule and even the state dict can then be created by a sub-interpreter, which they outlive.
   Otherwise, such as before Python 3.8, which has no PyInterpreterState_GetDict(), a module starts a new list, joined to the
   other list but with its types not unified when a module of the other list is imported. */
#if !defined(SWIG_LINK_RUNTIME) && (defined(SWIGPY_RUNTIME_LOCK) || (!defined(Py_LIMITED_API) && PY_VERSION_HEX >= 0x03080000))
# define SWIGPY_PROCESS_CAPSULE
#endif

#if defined(SWIGPY_PROCESS_CAPSULE) && defined(SWIGPY_RUNTIME_LOCK)

/* Find the module capsule in the swig_runtime_data module of the current interpreter, the main interpreter, setting the
   PyObject pointed to by capsule to a new reference or NULL. Always 0. */
SWIGRUNTIME int
SWIG_Python_FindMainModuleCapsule(void *capsule) {
  *(PyObject **)capsule = SWIG_Python_FindRuntimeObject(SWIGPY_CAPSULE_ATTR_NAME);
  return 0;
}

#endif

SWIGRUNTIME swig_module_info *
SWIG_Python_GetModule(void *SWIGUNUSEDPARM(clientdata)) {
#ifdef SWIG_LINK_RUNTIME
  static void *type_pointer = (void *)0;
  /* first check if module already created */
  if (!type_pointer) {
    type_pointer = SWIG_ReturnGlobalTypeList((void *)0);
  }
#else
  void *type_pointer = (void *)0;
  /* Not PyCapsule_Import(), as the import system can run Python code, while SWIG_InitializeModule() calls this with the runtime
     lock held */
  PyObject *module_capsule = SWIG_Python_FindRuntimeObject(SWIGPY_CAPSULE_ATTR_NAME);
  if (module_capsule && PyCapsule_IsValid(module_capsule, SWIGPY_CAPSULE_NAME))
    type_pointer = PyCapsule_GetPointer(module_capsule, SWIGPY_CAPSULE_NAME);
  SWIG_Py_XDECREF(module_capsule);
#ifdef SWIGPY_PROCESS_CAPSULE
  /* The first module used in a (sub-)interpreter adds the capsule kept in the main interpreter */
  if (!type_pointer) {
    PyObject *capsule = 0;
#ifdef SWIGPY_RUNTIME_LOCK
    if (SWIG_Python_InterpreterId() != 0)
      SWIG_Python_CallInMainInterpreter(SWIG_Python_FindMainModuleCapsule, &capsule);
#else
    PyObject *dict = PyInterpreterState_GetDict(PyInterpreterState_Main());
    if (dict)
      SWIG_PyDict_GetItemStringRef(dict, SWIGPY_CAPSULE_NAME, &capsule);
#endif
    if (capsule && PyCapsule_IsValid(capsule, SWIGPY_CAPSULE_NAME)) {
      type_pointer = PyCapsule_GetPointer(capsule, SWIGPY_CAPSULE_NAME);
      if (SWIG_Python_AddRuntimeObject(SWIGPY_CAPSULE_ATTR_NAME, capsule) != 0) {
        SWIG_Py_DECREF(capsule);
        type_pointer = (void *)0;
      }
    } else {
      SWIG_Py_XDECREF(capsule);
    }
    if (PyErr_Occurred())
      PyErr_Clear();
  }
#endif
#endif
  return (swig_module_info *) type_pointer;
}


/* The clientdata of a module's swig_module_info, as SwigPyClientData is the clientdata of a swig_type_info. The module that
   created the capsule wrapping the module information uses it to clear the runtime data of every module using the capsule and
   to make every module in the list of the modules forget the runtime data at the end of Py_FinalizeEx(). Every module must be
   cleared to forget its pointer to the capsule, so the clientdata of any version is used. A later release can only add members
   after these and increase SWIGPY_MODULE_CLIENTDATA_VERSION, checking the version before using one. */
typedef struct {
  int version;
  void (*clear)(swig_module_info *swig_module, PyObject *capsule);
  void (*forget)(swig_module_info *swig_module);
} SwigPyModuleClientData;

#define SWIGPY_MODULE_CLIENTDATA_VERSION 1

SWIGRUNTIME SwigPyModuleClientData *
SWIG_Python_GetModuleClientData(swig_module_info *swig_module) {
  return (SwigPyModuleClientData *) swig_module->clientdata;
}

#ifndef SWIGPYTHON_BUILTIN
/* Clear the class data of a type and of the equivalent types that SWIG_TypeClientData() gave it to */
SWIGRUNTIME void
SWIG_Python_TypeClearClientData(swig_type_info *ty, void *clientdata) {
  swig_cast_info *head;
  ty->clientdata = 0;
  for (head = ty->cast; head; head = head->next) {
    swig_cast_info *cast;
    for (cast = head; (unsigned int)(cast - head) <= head->value; cast++) {
      if (!cast->converter && cast->type->clientdata == clientdata)
        SWIG_Python_TypeClearClientData(cast->type, clientdata);
    }
  }
}
#endif

/* Whether an interpreter still uses the class data in the list starting with data */
SWIGRUNTIME int
SWIG_Python_ClientDataUsed(SwigPyClientData *data) {
  for (; data; data = data->next) {
    if (data->interp)
      return 1;
  }
  return 0;
}

/* Called for every module using the capsule wrapping the module information when the capsule is destroyed, after the runtime
   data of every (sub-)interpreter using the capsule. The module forgets the capsule if it uses it. It also forgets the runtime
   data record it last used, which another module using the capsule can have allocated and frees. A module that used the
   capsule or created it also frees the class data of its types and its runtime data records.
   Without SWIGPY_PROCESS_CAPSULE, another interpreter can still use some of the types through another capsule: the first module
   imported into a sub-interpreter can create a capsule, whose list of modules a module imported into both interpreters then
   joins to the list of the other capsule. The class data of a type that an interpreter still uses is left as it is, for a
   module using the other capsule to free. */
SWIGRUNTIME void
SWIG_Python_ClearModule(swig_module_info *swig_module, PyObject *capsule) {
  int used = Swig_Capsule_global == capsule;
  SwigPyInterpreterData *interp;
  size_t i;
  Swig_InterpreterData_global = NULL;
  if (used)
    Swig_Capsule_global = NULL;
  if (!(used || PyCapsule_GetPointer(capsule, SWIGPY_CAPSULE_NAME) == swig_module))
    return;
  for (i = 0; i < swig_module->size; ++i) {
    swig_type_info *ty = swig_module->types[i];
    if (SWIG_Python_ClientDataUsed((SwigPyClientData *) ty->clientdata))
      continue;
#ifdef SWIGPYTHON_BUILTIN
    /* The class data list of a -builtin class starts with a static variable, as no module using the capsule has proxy classes */
    if (ty->clientdata)
      SWIG_Python_ClearClientDataList((SwigPyClientData *) ty->clientdata);
#else
    if (ty->owndata) {
      SwigPyClientData *data = (SwigPyClientData *) ty->clientdata;
      SWIG_Python_TypeClearClientData(ty, data);
      ty->owndata = 0;
      while (data) {
        SwigPyClientData *next = data->next;
        SwigPyClientData_Del(data);
        data = next;
      }
    }
#endif
  }
  while (Swig_InterpreterData_allocated) {
    interp = Swig_InterpreterData_allocated;
    Swig_InterpreterData_allocated = interp->next;
    /* A record still in use is left, as its capsule did not keep the capsule wrapping the module information */
    if (interp->id == SWIGPY_INTERPRETER_ID_RESET && !interp->capsule)
      free(interp);
  }
}

/* Called for every module in the list of the modules at the end of Py_FinalizeEx(), once the Python runtime has ended. The
   runtime data is normally cleared by then, but not when an object leaked past Py_FinalizeEx(), such as an owning wrapper whose
   last reference is never released, keeps the capsule wrapping the module information. The module then forgets the Python
   objects it kept without releasing them, as the Python API can no longer be used, so that the next Python runtime neither uses
   nor releases them. A record kept by such an object is left as it is: its capsule is set, so it is neither reused nor freed,
   and no module finds it once the cached record is forgotten. */
SWIGRUNTIME void
SWIG_Python_ForgetModule(swig_module_info *swig_module) {
  size_t i;
  for (i = 0; i < swig_module->size; ++i) {
    swig_type_info *ty = swig_module->types[i];
#ifdef SWIGPYTHON_BUILTIN
    SwigPyClientData *data = (SwigPyClientData *) ty->clientdata;
#else
    SwigPyClientData *data = ty->owndata ? (SwigPyClientData *) ty->clientdata : 0;
#endif
    for (; data; data = data->next) {
      SwigPyClientData *next = data->next;
      memset(data, 0, sizeof(SwigPyClientData));
      data->next = next;
    }
  }
  Swig_InterpreterData_global = NULL;
  Swig_Capsule_global = NULL;
}

/* Set the clientdata of a module so that the module that created the capsule can call SWIG_Python_ClearModule() and
   SWIG_Python_ForgetModule() for it */
SWIGRUNTIME void
SWIG_Python_SetModuleClientData(swig_module_info *swig_module) {
  static SwigPyModuleClientData clientdata = { SWIGPY_MODULE_CLIENTDATA_VERSION, SWIG_Python_ClearModule, SWIG_Python_ForgetModule };
  swig_module->clientdata = &clientdata;
}

/* The module whose list of modules SWIG_Python_ForgetModules() goes through, set while the function is registered */
static swig_module_info *Swig_ForgetModules_module = NULL;

/* Registered with Py_AtExit() by the module creating the capsule wrapping the module information, once for each Python runtime,
   which Py_Initialize() sets up and Py_FinalizeEx() tears down, as Py_FinalizeEx() forgets the functions after calling them.
   One function goes through the list of the modules, as Py_AtExit() takes at most 32 functions. */
SWIGRUNTIME void
SWIG_Python_ForgetModules(void) {
  swig_module_info *head = Swig_ForgetModules_module;
  swig_module_info *iter = head;
  Swig_ForgetModules_module = NULL;
  do {
    SwigPyModuleClientData *data = SWIG_Python_GetModuleClientData(iter);
    if (data)
      data->forget(iter);
    iter = iter->next;
  } while (iter != head);
}

SWIGRUNTIME void
SWIG_Python_DestroyModule(PyObject *obj)
{
  swig_module_info *swig_module = (swig_module_info *) PyCapsule_GetPointer(obj, SWIGPY_CAPSULE_NAME);
  swig_module_info *iter;
  SWIG_Python_ClearModule(swig_module, obj);
  for (iter = swig_module->next; iter != swig_module; iter = iter->next) {
    SwigPyModuleClientData *data = SWIG_Python_GetModuleClientData(iter);
    if (data)
      data->clear(iter, obj);
  }
}

#if defined(SWIGPY_PROCESS_CAPSULE) && defined(SWIGPY_RUNTIME_LOCK)

typedef struct {
  swig_module_info *swig_module;
  PyObject *capsule;
} SwigPyNewModuleCapsule;

/* Add a new module capsule for the module information in new_capsule to the swig_runtime_data module of the main interpreter,
   the current one, setting its capsule member to a new reference. 0 on success or -1 with an exception set. */
SWIGRUNTIME int
SWIG_Python_AddMainModuleCapsule(void *new_capsule) {
  SwigPyNewModuleCapsule *new_module_capsule = (SwigPyNewModuleCapsule *) new_capsule;
  PyObject *capsule = PyCapsule_New((void *) new_module_capsule->swig_module, SWIGPY_CAPSULE_NAME, 0);
  if (!capsule)
    return -1;
  SWIG_Py_INCREF(capsule);
  if (SWIG_Python_AddRuntimeObject(SWIGPY_CAPSULE_ATTR_NAME, capsule) != 0) {
    SWIG_Py_DECREF(capsule);
    SWIG_Py_DECREF(capsule);
    return -1;
  }
  /* The destructor is only set once the capsule is added, so that it does not run if adding the capsule fails */
  PyCapsule_SetDestructor(capsule, SWIG_Python_DestroyModule);
  new_module_capsule->capsule = capsule;
  return 0;
}

#endif

/* A new capsule wrapping the module information, NULL with an exception set on failure. From Python 3.15, a module in a
   sub-interpreter creates it in the main interpreter, whose swig_runtime_data module then holds it until the main interpreter
   ends, after the sub-interpreters. */
SWIGRUNTIME PyObject *
SWIG_Python_NewModuleCapsule(swig_module_info *swig_module) {
#if defined(SWIGPY_PROCESS_CAPSULE) && defined(SWIGPY_RUNTIME_LOCK)
  if (SWIG_Python_InterpreterId() != 0) {
    SwigPyNewModuleCapsule new_capsule;
    new_capsule.swig_module = swig_module;
    new_capsule.capsule = 0;
    return SWIG_Python_CallInMainInterpreter(SWIG_Python_AddMainModuleCapsule, &new_capsule) == 0 ? new_capsule.capsule : 0;
  }
#endif
  return PyCapsule_New((void *) swig_module, SWIGPY_CAPSULE_NAME, 0);
}

/* Add the capsule wrapping the module information to the swig_runtime_data module of the current (sub-)interpreter. A module
   already loaded into another (sub-)interpreter adds the capsule it uses there, as every (sub-)interpreter shares the types.
   A new capsule is also kept where a module in another (sub-)interpreter finds it, see SWIGPY_PROCESS_CAPSULE.
   SWIG_InitializeModule() calls this with the runtime lock held after SWIG_Python_GetModule() found no capsule, so that
   modules first imported at the same time into different (sub-)interpreters do not each add a capsule. */
SWIGRUNTIME void
SWIG_Python_SetModule(swig_module_info *swig_module) {
  PyObject *pointer = Swig_Capsule_global;
  if (pointer) {
    SWIG_Py_INCREF(pointer);
    if (SWIG_Python_AddRuntimeObject(SWIGPY_CAPSULE_ATTR_NAME, pointer) != 0)
      SWIG_Py_DECREF(pointer);
    return;
  }
  /* The destructor is only set once the capsule is added, so that it does not run if adding the capsule fails */
  pointer = SWIG_Python_NewModuleCapsule(swig_module);
  if (pointer) {
    if (SWIG_Python_AddRuntimeObject(SWIGPY_CAPSULE_ATTR_NAME, pointer) == 0) {
#if defined(SWIGPY_PROCESS_CAPSULE) && !defined(SWIGPY_RUNTIME_LOCK)
      PyObject *dict = PyInterpreterState_GetDict(PyInterpreterState_Main());
      if (dict)
        PyDict_SetItemString(dict, SWIGPY_CAPSULE_NAME, pointer);
#endif
      PyCapsule_SetDestructor(pointer, SWIG_Python_DestroyModule);
      Swig_Capsule_global = pointer;
      if (!Swig_ForgetModules_module && Py_AtExit(SWIG_Python_ForgetModules) == 0)
        Swig_ForgetModules_module = swig_module;
    } else {
      SWIG_Py_DECREF(pointer);
    }
  }
}

/* A module loaded after the first one, which created the capsule wrapping the module information, keeps the capsule too, so
   that it adds the capsule to the swig_runtime_data module of another (sub-)interpreter importing it. The pointer is borrowed,
   as in the first module. It is forgotten when the capsule is destroyed. Returns -1 with an exception set on failure. */
SWIGRUNTIME int
SWIG_Python_UseCapsule(void) {
  PyObject *capsule;
  if (Swig_Capsule_global)
    return 0;
  capsule = SWIG_Python_GetRuntimeObject(SWIGPY_CAPSULE_ATTR_NAME);
  if (!capsule) {
    if (!PyErr_ExceptionMatches(PyExc_AttributeError))
      return -1;
    PyErr_Clear();
    return 0;
  }
  if (PyCapsule_IsValid(capsule, SWIGPY_CAPSULE_NAME))
    Swig_Capsule_global = capsule; /* the swig_runtime_data module holds a reference */
  SWIG_Py_DECREF(capsule);
  return 0;
}

SWIGRUNTIME swig_type_info *
SWIG_Python_TypeQuery(const char *type)
{
  swig_type_info *descriptor;
  PyObject *cache = SWIG_Python_TypeCache();
  PyObject *obj = 0;
  if (cache)
    SWIG_PyDict_GetItemStringRef(cache, type, &obj);
  if (obj) {
    descriptor = (swig_type_info *) PyCapsule_GetPointer(obj, NULL);
  } else {
    swig_module_info *swig_module = SWIG_GetModule(0);
    descriptor = SWIG_TypeQueryModule(swig_module, swig_module, type);
    if (descriptor && cache) {
      obj = PyCapsule_New((void*) descriptor, NULL, NULL);
      if (obj) PyDict_SetItemString(cache, type, obj);
    }
  }
  SWIG_Py_XDECREF(obj);
  return descriptor;
}

/* 
   For backward compatibility only
*/
#define SWIG_POINTER_EXCEPTION  0
#define SWIG_arg_fail(arg)      SWIG_Python_ArgFail(arg)
#define SWIG_MustGetPtr(p, type, argnum, flags)  SWIG_Python_MustGetPtr(p, type, argnum, flags)

SWIGRUNTIME int
SWIG_Python_AddErrMesg(const char* mesg, int infront)
{  
  if (PyErr_Occurred()) {
    PyObject *type = 0;
    PyObject *value = 0;
    PyObject *traceback = 0;
    PyErr_Fetch(&type, &value, &traceback);
    if (value) {
      PyObject *old_str = PyObject_Str(value);
      PyObject *bytes = NULL;
      const char *tmp = SWIG_PyUnicode_AsUTF8AndSize(old_str, NULL, &bytes);
      const char *errmesg = tmp ? tmp : "Invalid error message";
      SWIG_Py_XINCREF(type);
      PyErr_Clear();
      if (infront) {
	PyErr_Format(type, "%s %s", mesg, errmesg);
      } else {
	PyErr_Format(type, "%s %s", errmesg, mesg);
      }
      SWIG_Py_XDECREF(bytes);
      SWIG_Py_DECREF(old_str);
    }
    return 1;
  } else {
    return 0;
  }
}
  
SWIGRUNTIME int
SWIG_Python_ArgFail(int argnum)
{
  if (PyErr_Occurred()) {
    /* add information about failing argument */
    char mesg[256];
    PyOS_snprintf(mesg, sizeof(mesg), "argument number %d:", argnum);
    return SWIG_Python_AddErrMesg(mesg, 1);
  } else {
    return 0;
  }
}

SWIGRUNTIMEINLINE const char *
SwigPyObject_GetDesc(PyObject *self)
{
  SwigPyObject *v = (SwigPyObject *)self;
  swig_type_info *ty = v ? v->ty : 0;
  return ty ? ty->str : "";
}

/* Convert a pointer value, signal an exception on a type mismatch */
SWIGRUNTIME void *
SWIG_Python_MustGetPtr(PyObject *obj, swig_type_info *ty, int SWIGUNUSEDPARM(argnum), int flags) {
  void *result;
  if (SWIG_Python_ConvertPtr(obj, &result, ty, flags) == -1) {
    PyErr_Clear();
  }
  return result;
}

#ifdef SWIGPYTHON_BUILTIN
/* Look up name in the dictionaries of type and its bases in method resolution order, as _PyType_Lookup() does, but return a new reference.
   Return NULL with an exception set only if the look up fails. */
SWIGRUNTIME PyObject *
SWIG_Python_TypeLookup(PyTypeObject *type, PyObject *name) {
#ifdef Py_LIMITED_API
  PyObject *result = NULL;
  PyObject *mro = PyObject_GetAttrString((PyObject *)type, "__mro__");
  Py_ssize_t size = mro ? PyTuple_Size(mro) : -1;
  Py_ssize_t i;
  for (i = 0; i < size && !result; ++i) {
    PyObject *dict = PyObject_GetAttrString(PyTuple_GetItem(mro, i), "__dict__");
    if (!dict)
      break;
    result = PyObject_GetItem(dict, name);
    SWIG_Py_DECREF(dict);
    if (!result) {
      if (!PyErr_ExceptionMatches(PyExc_KeyError))
        break;
      PyErr_Clear();
    }
  }
  SWIG_Py_XDECREF(mro);
  return result;
#else
  PyObject *result = _PyType_Lookup(type, name);
  SWIG_Py_XINCREF(result);
  return result;
#endif
}

SWIGRUNTIME int
SWIG_Python_NonDynamicSetAttr(PyObject *obj, PyObject *name, PyObject *value) {
  PyTypeObject *tp = Py_TYPE(obj);
  PyObject *descr;
  PyObject *encoded_name;
  PyObject *tpname;
  descrsetfunc f;
  int res = -1;

# ifdef Py_USING_UNICODE
  if (PyBytes_Check(name)) {
    name = PyUnicode_Decode(PyBytes_AsString(name), PyBytes_Size(name), NULL, NULL);
    if (!name)
      return -1;
  } else if (!PyUnicode_Check(name))
# else
  if (!PyBytes_Check(name))
# endif
  {
    tpname = SWIG_PyType_GetFullyQualifiedName(Py_TYPE(name));
    PyErr_Format(PyExc_TypeError, "attribute name must be string, not '%S'", tpname);
    SWIG_Py_DECREF(tpname);
    return -1;
  } else {
    SWIG_Py_INCREF(name);
  }

  descr = SWIG_Python_TypeLookup(tp, name);
  if (!descr && PyErr_Occurred())
    goto done;
  f = NULL;
  if (descr != NULL) {
#ifdef Py_LIMITED_API
    f = (descrsetfunc)PyType_GetSlot(Py_TYPE(descr), Py_tp_descr_set);
#else
    f = Py_TYPE(descr)->tp_descr_set;
#endif
  }
  if (!f) {
    if (PyBytes_Check(name)) {
      encoded_name = name;
      SWIG_Py_INCREF(name);
    } else {
      encoded_name = PyUnicode_AsUTF8String(name);
      if (!encoded_name)
        goto done;
    }
    tpname = SWIG_PyType_GetFullyQualifiedName(tp);
    PyErr_Format(PyExc_AttributeError, "'%S' object has no attribute '%s'", tpname, PyBytes_AsString(encoded_name));
    SWIG_Py_DECREF(tpname);
    SWIG_Py_DECREF(encoded_name);
  } else {
    res = f(descr, obj, value);
  }

  done:
  SWIG_Py_XDECREF(descr);
  SWIG_Py_DECREF(name);
  return res;
}
#endif


#ifdef __cplusplus
}
#endif
