// LD_PRELOAD shim for KWin 6.3.6 (Debian 13): VirtualBackend::createInputBackend() -> new LibinputBackend(kwinApp()->session()). Only the Application::m_session offset differs from x400/input/kwin-input-shim.c (136 -> 144, read from setSession in libkwin 6.3.6); symbols, vtable slot 15 and the 0x30 object size were checked identical
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdio.h>
#include <stdint.h>
#include <sys/mman.h>
#include <unistd.h>
void x400_create_input(void);
__attribute__((visibility("hidden"), used)) void *x400_qapp_self, *x400_libinput_ctor;
__asm__(
".text\n.balign 4\n.globl x400_create_input\n.type x400_create_input,%function\n"
"x400_create_input:\n"
"  bti c\n"
"  stp x29, x30, [sp, #-32]!\n  mov x29, sp\n  stp x19, x20, [sp, #16]\n"
"  mov x19, x8\n"                                  // sret: std::unique_ptr<InputBackend>*
"  adrp x9, x400_qapp_self\n  ldr x9, [x9, :lo12:x400_qapp_self]\n  ldr x0, [x9]\n"   // QCoreApplication::self (instance() is inline in Qt 6: only the variable is exported)
"  ldr x20, [x0, #144]\n"                          // Application::m_session in KWin 6.3.6 (setSession: str x3,[x2,#144]); 136 in 6.6.7
"  mov x0, #0x30\n  bl malloc\n"   // the object is freed with operator delete, which is free() in libstdc++
"  mov x1, x20\n  mov x2, xzr\n  mov x20, x0\n"
"  adrp x9, x400_libinput_ctor\n  ldr x9, [x9, :lo12:x400_libinput_ctor]\n  blr x9\n"
"  str x20, [x19]\n"
"  ldp x19, x20, [sp, #16]\n  ldp x29, x30, [sp], #32\n  ret\n");
__attribute__((constructor)) static void patch(void) {
  x400_qapp_self = dlsym(RTLD_DEFAULT, "_ZN16QCoreApplication4selfE");
  x400_libinput_ctor = dlsym(RTLD_DEFAULT, "_ZN4KWin15LibinputBackendC1EPNS_7SessionEP7QObject");
  void **vt = dlsym(RTLD_DEFAULT, "_ZTVN4KWin14VirtualBackendE");
  void *base = dlsym(RTLD_DEFAULT, "_ZN4KWin13OutputBackend18createInputBackendEv");
  if (!vt || !base || !x400_qapp_self || !x400_libinput_ctor) { fprintf(stderr, "x400_kwin_input: not patched, vtable %p createInputBackend %p QCoreApplication::self %p LibinputBackend %p\n", (void *)vt, base, x400_qapp_self, x400_libinput_ctor); return; }
  long pg = sysconf(_SC_PAGESIZE);
  for (int i = 2; i < 26; i++) if (vt[i] == base) {
    void *p = (void *)((uintptr_t)&vt[i] & ~(pg - 1));
    int rc = mprotect(p, pg, PROT_READ | PROT_WRITE); if (rc) { fprintf(stderr, "x400_kwin_input: mprotect failed\n"); return; }
    vt[i] = (void *)x400_create_input; mprotect(p, pg, PROT_READ);
    fprintf(stderr, "x400_kwin_input: VirtualBackend::createInputBackend (vtable slot %d) now %p\n", i, (void *)vt[i]); return;
  }
  fprintf(stderr, "x400_kwin_input: createInputBackend %p is in no slot of VirtualBackend's vtable %p\n", base, (void *)vt);
}
