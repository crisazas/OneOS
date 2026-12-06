#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>
#include <sys/mman.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <GLES2/gl2ext.h>

/* minimal native_handle_t + libgralloc symbols */
typedef struct native_handle {
    int version;
    int numFds;
    int numInts;
    int data[0];
} native_handle_t;

extern void hybris_gralloc_initialize(int framebuffer);
extern int hybris_gralloc_allocate(int width, int height, int format, int usage,
                                   const native_handle_t **handle, uint32_t *stride);
extern int hybris_gralloc_release(const native_handle_t *handle, int was_allocated);

#ifndef DRM_FORMAT_ABGR8888
#define DRM_FORMAT_ABGR8888 0x34324241 /* 'AB24' = RGBA8888 in memory */
#define DRM_FORMAT_ARGB8888 0x34325241 /* 'AR24' = BGRA8888 in memory */
#define DRM_FORMAT_XBGR8888 0x34324258
#define DRM_FORMAT_XRGB8888 0x34325258
#endif

static void fourcc_str(EGLint f, char out[5]) {
    out[0] = (char)(f & 0xff);
    out[1] = (char)((f >> 8) & 0xff);
    out[2] = (char)((f >> 16) & 0xff);
    out[3] = (char)((f >> 24) & 0xff);
    out[4] = 0;
}

int main(void) {
    EGLDisplay dpy = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    EGLint maj = 0, min = 0;
    if (!eglInitialize(dpy, &maj, &min)) {
        fprintf(stderr, "eglInitialize failed 0x%x\n", eglGetError());
        return 1;
    }
    eglBindAPI(EGL_OPENGL_ES_API);
    EGLint cfg_attr[] = {
        EGL_SURFACE_TYPE, EGL_PBUFFER_BIT,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT,
        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
        EGL_NONE
    };
    EGLConfig cfg; EGLint ncfg = 0;
    eglChooseConfig(dpy, cfg_attr, &cfg, 1, &ncfg);
    EGLint ctx_attr[] = { EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE };
    EGLContext ctx = eglCreateContext(dpy, cfg, EGL_NO_CONTEXT, ctx_attr);
    eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, ctx);

    PFNEGLQUERYDMABUFFORMATSEXTPROC qFormats =
        (PFNEGLQUERYDMABUFFORMATSEXTPROC)eglGetProcAddress("eglQueryDmaBufFormatsEXT");
    PFNEGLQUERYDMABUFMODIFIERSEXTPROC qMods =
        (PFNEGLQUERYDMABUFMODIFIERSEXTPROC)eglGetProcAddress("eglQueryDmaBufModifiersEXT");
    PFNEGLCREATEIMAGEKHRPROC createImg =
        (PFNEGLCREATEIMAGEKHRPROC)eglGetProcAddress("eglCreateImageKHR");
    PFNEGLDESTROYIMAGEKHRPROC destroyImg =
        (PFNEGLDESTROYIMAGEKHRPROC)eglGetProcAddress("eglDestroyImageKHR");
    PFNGLEGLIMAGETARGETTEXTURE2DOESPROC imgTex2D =
        (PFNGLEGLIMAGETARGETTEXTURE2DOESPROC)eglGetProcAddress("glEGLImageTargetTexture2DOES");

    printf("procs: qFormats=%p qMods=%p createImg=%p imgTex2D=%p\n",
           (void*)qFormats, (void*)qMods, (void*)createImg, (void*)imgTex2D);

    if (qFormats) {
        EGLint nf = 0;
        qFormats(dpy, 0, NULL, &nf);
        EGLint *fmts = calloc(nf > 0 ? nf : 1, sizeof(EGLint));
        qFormats(dpy, nf, fmts, &nf);
        printf("dmabuf formats (%d):", nf);
        for (int i = 0; i < nf; i++) {
            char s[5]; fourcc_str(fmts[i], s);
            printf(" %s", s);
        }
        printf("\n");
        if (qMods) {
            EGLint check[] = { DRM_FORMAT_ABGR8888, DRM_FORMAT_ARGB8888 };
            for (int c = 0; c < 2; c++) {
                EGLint nm = 0;
                qMods(dpy, check[c], 0, NULL, NULL, &nm);
                EGLuint64KHR *mods = calloc(nm > 0 ? nm : 1, sizeof(EGLuint64KHR));
                EGLBoolean *ext = calloc(nm > 0 ? nm : 1, sizeof(EGLBoolean));
                qMods(dpy, check[c], nm, mods, ext, &nm);
                char s[5]; fourcc_str(check[c], s);
                printf("modifiers for %s (%d):", s, nm);
                for (int i = 0; i < nm; i++)
                    printf(" 0x%llx(ext=%d)", (unsigned long long)mods[i], (int)ext[i]);
                printf("\n");
                free(mods); free(ext);
            }
        }
        free(fmts);
    }

    /* Test Gralloc 4 allocation -> dma-buf fd -> EGLImage -> GLES FBO render -> readback */
    hybris_gralloc_initialize(0);
    const native_handle_t *h = NULL;
    uint32_t stride = 0;
    /* HAL_PIXEL_FORMAT_RGBA_8888 = 1; usage: HW_TEXTURE(0x100) | HW_RENDER(0x200) | SW_READ_OFTEN(0x3) */
    int rc = hybris_gralloc_allocate(256, 256, 1, 0x303, &h, &stride);
    printf("gralloc_allocate rc=%d handle=%p stride=%u\n", rc, (void*)h, stride);
    if (rc == 0 && h) {
        char link[128] = {0};
        char fdpath[64];
        printf("native_handle: numFds=%d numInts=%d", h->numFds, h->numInts);
        for (int i = 0; i < h->numFds; i++) {
            snprintf(fdpath, sizeof(fdpath), "/proc/self/fd/%d", h->data[i]);
            ssize_t n = readlink(fdpath, link, sizeof(link) - 1);
            if (n > 0) link[n] = 0; else strcpy(link, "?");
            printf(" fd[%d]=%d(%s)", i, h->data[i], link);
        }
        printf("\n");

        EGLint attrs[] = {
            EGL_WIDTH, 256,
            EGL_HEIGHT, 256,
            EGL_LINUX_DRM_FOURCC_EXT, DRM_FORMAT_ABGR8888,
            EGL_DMA_BUF_PLANE0_FD_EXT, h->data[0],
            EGL_DMA_BUF_PLANE0_OFFSET_EXT, 0,
            EGL_DMA_BUF_PLANE0_PITCH_EXT, (EGLint)(stride * 4),
            EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT, 0,
            EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT, 0,
            EGL_NONE
        };
        EGLImageKHR img = createImg(dpy, EGL_NO_CONTEXT, EGL_LINUX_DMA_BUF_EXT, NULL, attrs);
        printf("eglCreateImageKHR(dmabuf) = %p (err=0x%x)\n", img, eglGetError());
        if (img) {
            GLuint tex = 0, fbo = 0;
            glGenTextures(1, &tex);
            glBindTexture(GL_TEXTURE_2D, tex);
            imgTex2D(GL_TEXTURE_2D, img);
            glGenFramebuffers(1, &fbo);
            glBindFramebuffer(GL_FRAMEBUFFER, fbo);
            glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex, 0);
            GLenum st = glCheckFramebufferStatus(GL_FRAMEBUFFER);
            printf("FBO status = 0x%x (COMPLETE=0x%x)\n", st, GL_FRAMEBUFFER_COMPLETE);
            if (st == GL_FRAMEBUFFER_COMPLETE) {
                glViewport(0, 0, 256, 256);
                glClearColor(0.2f, 0.8f, 0.4f, 1.0f);
                glClear(GL_COLOR_BUFFER_BIT);
                glFinish();
                unsigned char px[4] = {0};
                glReadPixels(128, 128, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
                printf("GL readback: %u %u %u %u\n", px[0], px[1], px[2], px[3]);

                /* Also verify via direct CPU mmap of the dma-buf fd! */
                size_t sz = (size_t)stride * 4 * 256;
                unsigned char *m = mmap(NULL, sz, PROT_READ, MAP_SHARED, h->data[0], 0);
                if (m != MAP_FAILED) {
                    size_t off = (128 * (size_t)stride + 128) * 4;
                    printf("DMABUF mmap readback: %u %u %u %u -> %s\n",
                           m[off], m[off+1], m[off+2], m[off+3],
                           (m[off] > 40 && m[off] < 60 && m[off+1] > 195 && m[off+1] < 215) ? "ZERO-COPY OK" : "MISMATCH");
                    munmap(m, sz);
                } else {
                    perror("mmap dmabuf");
                }
            }
            destroyImg(dpy, img);
        }
        hybris_gralloc_release(h, 1);
    }
    return 0;
}
