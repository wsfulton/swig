%module ruby_typeddata_embedded

/* Regression test for the per-class TypedData wrapper using Ruby's embedded data
   slot (RUBY_TYPED_EMBEDDABLE) on Ruby 3.3 and later. If the per-class cext_type
   descriptor does not request embedding, the swig_ruby_wrapped_object is malloc'd
   and, because the free callback skips ruby_xfree when embedding is compiled in,
   leaked on every object. The runme checks that the descriptor requests embedding
   so the leak can not silently come back. */

%inline %{
class Thing {
public:
  int value;
  Thing(int v) : value(v) {}
};

/* True when obj's TypedData descriptor requests embedding. Always false on Ruby older than 3.3. */
bool wrapper_embeddable(VALUE obj) {
#ifdef TYPED_DATA_EMBEDDED
  return (RTYPEDDATA_TYPE(obj)->flags & RUBY_TYPED_EMBEDDABLE) != 0;
#else
  (void)obj;
  return false;
#endif
}

/* True when obj's TypedData wrapper is stored inside the Ruby object slot rather
   than a separate allocation. Always false on Ruby older than 3.3, which has no
   embedding support. */
bool wrapper_embedded(VALUE obj) {
#ifdef TYPED_DATA_EMBEDDED
  /* The data of an embedded wrapper is at the data member. RTYPEDDATA_EMBEDDED_P is internal only from Ruby 4.1. */
  return RTYPEDDATA_GET_DATA(obj) == (void *)&RTYPEDDATA(obj)->data;
#else
  (void)obj;
  return false;
#endif
}
%}
