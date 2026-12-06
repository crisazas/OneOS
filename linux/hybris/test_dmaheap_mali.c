#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <linux/dma-heap.h>
#include <linux/dma-buf.h>
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <GLES2/gl2ext.h>

#define DRM_FORMAT_ABGR8888 0x34324241
#define DRM_FORMAT_ARGB8888 0x34325241

int main(void) {
    int heap = open("/dev/dma_heap/system", O_RDWR | O_CLOEXEC);
    if (heap < 0) { perror("open /dev/dma_heap/system"); return 1; }

    const int W = 256, H = 256, PITCH = 256 * 4;
    struct dma_heap_allocation_data alloc = {
        .len = (uint64_t)PITCH * H,
        .fd_flags = O_RDWR | O_CLOEXEC,
        .heap_flags = 0,
    };
    if (ioctl(heap, DMA_HEAP_IOCTL_ALLOC, &alloc) < 0) {
        perror("DMA_HEAP_IOCTL_ALLOC");
        return 1;
    }
    int dmabuf_fd = (int)alloc.fd;
    printf("allocated dma-buf fd=%d len=%llu\n", dmabuf_fd, (unsigned long long)alloc.len);

    EGLDisplay dpy = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    EGLint maj = 0, min = 0;
    eglInitialize(dpy, &maj, &min);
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

    PFNEGLCREATEIMAGEKHRPROC createImg =
        (PFNEGLCREATEIMAGEKHRPROC)eglGetProcAddress("eglCreateImageKHR");
    PFNEGLDESTROYIMAGEKHRPROC destroyImg =
        (PFNEGLDESTROYIMAGEKHRPROC)eglGetProcAddress("eglDestroyImageKHR");
    PFNGLEGLIMAGETARGETTEXTURE2DOESPROC imgTex2D =
        (PFNGLEGLIMAGETARGETTEXTURE2DOESPROC)eglGetProcAddress("glEGLImageTargetTexture2DOES");

    EGLint attrs[] = {
        EGL_WIDTH, W,
        EGL_HEIGHT, H,
        EGL_LINUX_DRM_FOURCC_EXT, DRM_FORMAT_ABGR8888,
        EGL_DMA_BUF_PLANE0_FD_EXT, dmabuf_fd,
        EGL_DMA_BUF_PLANE0_OFFSET_EXT, 0,
        EGL_DMA_BUF_PLANE0_PITCH_EXT, PITCH,
        EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT, 0,
        EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT, 0,
        EGL_NONE
    };
    EGLImageKHR img = createImg(dpy, EGL_NO_CONTEXT, EGL_LINUX_DMA_BUF_EXT, NULL, attrs);
    printf("eglCreateImageKHR(dmabuf AB24) = %p (err=0x%x)\n", img, eglGetError());
    if (!img) return 2;

    GLuint tex = 0, fbo = 0;
    glGenTextures(1, &tex);
    glBindTexture(GL_TEXTURE_2D, tex);
    imgTex2D(GL_TEXTURE_2D, img);
    glGenFramebuffers(1, &fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex, 0);
    GLenum st = glCheckFramebufferStatus(GL_FRAMEBUFFER);
    printf("FBO status = 0x%x (COMPLETE=0x%x)\n", st, GL_FRAMEBUFFER_COMPLETE);

    glViewport(0, 0, W, H);
    glClearColor(0.2f, 0.8f, 0.4f, 1.0f);
    glClear(GL_COLOR_BUFFER_BIT);
    glFinish();

    unsigned char px[4] = {0};
    glReadPixels(128, 128, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
    printf("GL readback: %u %u %u %u\n", px[0], px[1], px[2], px[3]);

    struct dma_buf_sync sync_start = { .flags = DMA_BUF_SYNC_START | DMA_BUF_SYNC_READ };
    struct dma_buf_sync sync_end   = { .flags = DMA_BUF_SYNC_END   | DMA_BUF_SYNC_READ };
    ioctl(dmabuf_fd, DMA_BUF_IOCTL_SYNC, &sync_start);
    unsigned char *m = mmap(NULL, alloc.len, PROT_READ, MAP_SHARED, dmabuf_fd, 0);
    if (m != MAP_FAILED) {
        size_t off = (128 * (size_t)W + 128) * 4;
        printf("DMABUF mmap readback: %u %u %u %u -> %s\n",
               m[off], m[off+1], m[off+2], m[off+3],
               (m[off] > 40 && m[off] < 60 && m[off+1] > 195 && m[off+1] < 215 && m[off+2] > 95 && m[off+2] < 115)
               ? "ZERO-COPY DMA-BUF OK!" : "MISMATCH");
        munmap(m, alloc.len);
    }
    ioctl(dmabuf_fd, DMA_BUF_IOCTL_SYNC, &sync_end);

    destroyImg(dpy, img);
    close(dmabuf_fd);
    close(heap);
    return 0;
}
