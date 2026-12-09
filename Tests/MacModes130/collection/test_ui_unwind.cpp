#include <cassert>
#include <stdexcept>
extern "C" int sc_test_run(const char*);
extern "C" int sc_test_after_unwind(void);
extern "C" void sc_test_throw_foreign(void){throw std::runtime_error("expected native allocation-style unwind");}
int main(int argc,char**argv){try{sc_test_run(argc>1?argv[1]:"unwind");assert(false);}catch(const std::runtime_error&){return sc_test_after_unwind();}}
