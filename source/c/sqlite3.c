/* ImportC bridge (dunjs build.d pattern): #pragma attribute marks the sqlite3
   declarations nothrow @nogc so D callers skip landing-pad/GC-root setup. */
#pragma attribute(push, nothrow, nogc)
#include <sqlite3.h>
#pragma attribute(pop)
