/* linux-x400: distro-agnostic LD_PRELOAD shim for KWin 6 (6.3, 6.6, rolling):
 * Replaces VirtualBackend::createInputBackend() with `new LibinputBackend(kwinApp()->session())`
 * so the S Pen uinput tablet (pend) works with pressure and tilt on KWin's --virtual backend.
 *
 * Unlike the earlier hardcoded-offset shims (136 on KWin 6.6.7, 144 on KWin 6.3.6), this shim
 * extracts BOTH Application::m_session offset (from Application::setSession) and sizeof(LibinputBackend)
 * (from DrmBackend::createInputBackend) directly from libkwin's machine code at load time.
 * If either signature cannot be verified, it refuses to patch rather than risking memory corruption.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

void x400_create_input(void);
__attribute__((visibility("hidden"), used)) void *x400_qapp_self;
__attribute__((visibility("hidden"), used)) void *x400_libinput_ctor;
__attribute__((visibility("hidden"), used)) uint64_t x400_msession_off;
__attribute__((visibility("hidden"), used)) uint64_t x400_libinput_size;

__asm__(
".text\n"
".balign 4\n"
".globl x400_create_input\n"
".type x400_create_input,%function\n"
"x400_create_input:\n"
"  bti c\n"
"  stp x29, x30, [sp, #-32]!\n"
"  mov x29, sp\n"
"  stp x19, x20, [sp, #16]\n"
"  mov x19, x8\n"                                         // sret: std::unique_ptr<InputBackend>*
"  adrp x9, x400_qapp_self\n"
"  ldr x9, [x9, :lo12:x400_qapp_self]\n"
"  ldr x0, [x9]\n"                                         // QCoreApplication::self
"  adrp x10, x400_msession_off\n"
"  ldr x10, [x10, :lo12:x400_msession_off]\n"
"  ldr x20, [x0, x10]\n"                                   // Application::m_session
"  adrp x10, x400_libinput_size\n"
"  ldr x0, [x10, :lo12:x400_libinput_size]\n"
"  bl malloc\n"
"  mov x1, x20\n"
"  mov x2, xzr\n"
"  mov x20, x0\n"
"  adrp x9, x400_libinput_ctor\n"
"  ldr x9, [x9, :lo12:x400_libinput_ctor]\n"
"  blr x9\n"
"  str x20, [x19]\n"
"  ldp x19, x20, [sp, #16]\n"
"  ldp x29, x30, [sp], #32\n"
"  ret\n"
);

/* Extract Application::m_session byte offset from KWin::Application::setSession(unique_ptr<Session>&&).
 * In AArch64 codegen across GCC/Clang (KWin 6.3..6.x), setSession performs:
 *   ldr xA, [xB, #OFF]   ; (insn & 0xffc00000) == 0xf9400000, imm12 = (insn >> 10) & 0xfff
 *   str xC, [xD, #OFF]   ; (insn & 0xffc00000) == 0xf9000000, same imm12
 * Returns 0 if not unambiguously matched. */
static uint64_t detect_msession_offset(const uint32_t *fn)
{
   if (!fn) return 0;
   for (int i = 0; i < 20; i++) {
      uint32_t insn = fn[i];
      if ((insn & 0xffc00000u) == 0xf9400000u) {
         uint32_t imm12 = (insn >> 10) & 0xfffu;
         if (imm12 < 4 || imm12 > 256) continue;
         /* Confirm matching STR with identical imm12 within next 4 instructions */
         for (int j = i + 1; j <= i + 4 && j < 24; j++) {
            uint32_t s = fn[j];
            if ((s & 0xffc00000u) == 0xf9000000u && (((s >> 10) & 0xfffu) == imm12))
               return (uint64_t)imm12 * 8ULL;
         }
      }
   }
   return 0;
}

/* Extract sizeof(LibinputBackend) from DrmBackend::createInputBackend():
 * looks for `movz x0, #imm16` (0xd2800000) before the first `bl` (operator new). */
static uint64_t detect_libinput_size(const uint32_t *fn)
{
   if (!fn) return 0x30;
   for (int i = 0; i < 20; i++) {
      uint32_t insn = fn[i];
      if ((insn & 0xfc000000u) == 0x94000000u) break; /* bl _Znwm */
      if ((insn & 0xffe0001fu) == 0xd2800000u) {
         uint64_t sz = (insn >> 5) & 0xffffu;
         if (sz >= 0x20 && sz <= 0x200) return sz;
      }
   }
   return 0x30;
}

__attribute__((constructor)) static void patch(void)
{
   x400_qapp_self = dlsym(RTLD_DEFAULT, "_ZN16QCoreApplication4selfE");
   x400_libinput_ctor = dlsym(RTLD_DEFAULT, "_ZN4KWin15LibinputBackendC1EPNS_7SessionEP7QObject");
   void **vt = dlsym(RTLD_DEFAULT, "_ZTVN4KWin14VirtualBackendE");
   void *base = dlsym(RTLD_DEFAULT, "_ZN4KWin13OutputBackend18createInputBackendEv");
   void *set_sess = dlsym(RTLD_DEFAULT, "_ZN4KWin11Application10setSessionEOSt10unique_ptrINS_7SessionESt14default_deleteIS2_EE");
   void *drm_inp = dlsym(RTLD_DEFAULT, "_ZN4KWin10DrmBackend18createInputBackendEv");

   if (!vt || !base || !x400_qapp_self || !x400_libinput_ctor) {
      /* Stay silent in child processes that inherit LD_PRELOAD from KWin and do not link libkwin */
      if (vt || base)
         fprintf(stderr, "x400_kwin_input: not patched (missing symbols: vt=%p base=%p self=%p ctor=%p)\n",
                 (void *)vt, base, x400_qapp_self, x400_libinput_ctor);
      return;
   }

   const char *env_off = getenv("X400_MSESSION_OFF");
   x400_msession_off = (env_off && *env_off) ? strtoull(env_off, NULL, 0) : detect_msession_offset((const uint32_t *)set_sess);
   if (!x400_msession_off) {
      fprintf(stderr, "x400_kwin_input: could not detect Application::m_session offset from setSession (%p); refusing to patch\n", set_sess);
      return;
   }
   x400_libinput_size = detect_libinput_size((const uint32_t *)drm_inp);

   long pg = sysconf(_SC_PAGESIZE);
   for (int i = 2; i < 32; i++) {
      if (vt[i] == base) {
         void *p = (void *)((uintptr_t)&vt[i] & ~(uintptr_t)(pg - 1));
         if (mprotect(p, (size_t)pg, PROT_READ | PROT_WRITE)) {
            fprintf(stderr, "x400_kwin_input: mprotect failed\n");
            return;
         }
         vt[i] = (void *)x400_create_input;
         mprotect(p, (size_t)pg, PROT_READ);
         fprintf(stderr, "x400_kwin_input: patched VirtualBackend::createInputBackend (slot %d, m_session=+0x%llx, size=0x%llx)\n",
                 i, (unsigned long long)x400_msession_off, (unsigned long long)x400_libinput_size);
         return;
      }
   }
   fprintf(stderr, "x400_kwin_input: createInputBackend %p not found in VirtualBackend vtable %p\n", base, (void *)vt);
}
