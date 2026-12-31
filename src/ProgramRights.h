#ifndef IOKITD_PROGRAMRIGHTS_H
#define IOKITD_PROGRAMRIGHTS_H

// Whether the program whose call is being answered has an entitlement, by the signature of the file it was started from (which the
// kernel's side keeps: nothing here is taken from what the program says). A program that asks for one it may not have doesn't start,
// so what stands there counts.
bool callerIsEntitled(const char* name);

#endif
