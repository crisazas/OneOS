/* linux-x400: minimal native Mali-G68 EGL + GLES 3.2 PoC & benchmark over libhybris.
 * Tests direct in-process loading of /vendor/lib64/egl/libGLES_mali.so from Arch glibc:
 *   1. eglGetDisplay + eglInitialize + prints EGL vendor/version/extensions
 *   2. Creates a 512x512 Pbuffer surface + GLES 3.0/2.0 context
 *   3. Prints GL_VENDOR, GL_RENDERER, GL_VERSION
 *   4. Draws an orange triangle on a blue background, checks pixels via glReadPixels
 *   5. Benchmarks 500 frames (clear + draw + glFinish) to compare directly against Venus/Zink
 */
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

static double now_s(void)
{
   struct timespec t;
   clock_gettime(CLOCK_MONOTONIC, &t);
   return t.tv_sec + t.tv_nsec * 1e-9;
}

static GLuint compile(GLenum type, const char *src)
{
   GLuint s = glCreateShader(type);
   glShaderSource(s, 1, &src, NULL);
   glCompileShader(s);
   GLint ok = 0; glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
   if (!ok) {
      char log[512]; glGetShaderInfoLog(s, sizeof log, NULL, log);
      fprintf(stderr, "shader compile failed: %s\n", log);
      exit(3);
   }
   return s;
}

int main(void)
{
   EGLDisplay dpy = eglGetDisplay(EGL_DEFAULT_DISPLAY);
   if (dpy == EGL_NO_DISPLAY) { fprintf(stderr, "eglGetDisplay failed\n"); return 1; }
   EGLint maj = 0, min = 0;
   if (!eglInitialize(dpy, &maj, &min)) { fprintf(stderr, "eglInitialize failed (0x%x)\n", eglGetError()); return 1; }
   printf("EGL %d.%d | vendor=%s | version=%s\n", maj, min, eglQueryString(dpy, EGL_VENDOR), eglQueryString(dpy, EGL_VERSION));
   printf("EGL extensions: %s\n", eglQueryString(dpy, EGL_EXTENSIONS));

   const EGLint cfg_attr[] = {
      EGL_SURFACE_TYPE, EGL_PBUFFER_BIT,
      EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
      EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
      EGL_NONE
   };
   EGLConfig cfg = NULL; EGLint ncfg = 0;
   if (!eglChooseConfig(dpy, cfg_attr, &cfg, 1, &ncfg) || ncfg < 1) {
      fprintf(stderr, "eglChooseConfig failed (ncfg=%d err=0x%x)\n", ncfg, eglGetError());
      return 2;
   }
   const EGLint pb_attr[] = { EGL_WIDTH, 512, EGL_HEIGHT, 512, EGL_NONE };
   EGLSurface surf = eglCreatePbufferSurface(dpy, cfg, pb_attr);
   if (surf == EGL_NO_SURFACE) { fprintf(stderr, "eglCreatePbufferSurface failed (0x%x)\n", eglGetError()); return 2; }
   const EGLint ctx_attr[] = { EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE };
   EGLContext ctx = eglCreateContext(dpy, cfg, EGL_NO_CONTEXT, ctx_attr);
   if (ctx == EGL_NO_CONTEXT) {
      const EGLint ctx2[] = { EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE };
      ctx = eglCreateContext(dpy, cfg, EGL_NO_CONTEXT, ctx2);
   }
   if (ctx == EGL_NO_CONTEXT) { fprintf(stderr, "eglCreateContext failed (0x%x)\n", eglGetError()); return 2; }
   if (!eglMakeCurrent(dpy, surf, surf, ctx)) { fprintf(stderr, "eglMakeCurrent failed (0x%x)\n", eglGetError()); return 2; }

   printf("GL_VENDOR   = %s\n", glGetString(GL_VENDOR));
   printf("GL_RENDERER = %s\n", glGetString(GL_RENDERER));
   printf("GL_VERSION  = %s\n", glGetString(GL_VERSION));

   const char *vs = "attribute vec2 p; void main(){ gl_Position = vec4(p, 0.0, 1.0); }";
   const char *fs = "precision mediump float; void main(){ gl_FragColor = vec4(1.0, 0.5, 0.0, 1.0); }";
   GLuint prog = glCreateProgram();
   glAttachShader(prog, compile(GL_VERTEX_SHADER, vs));
   glAttachShader(prog, compile(GL_FRAGMENT_SHADER, fs));
   glLinkProgram(prog);
   glUseProgram(prog);
   GLint loc = glGetAttribLocation(prog, "p");
   const GLfloat verts[] = { 0.0f, 0.6f, -0.6f, -0.6f, 0.6f, -0.6f };
   glEnableVertexAttribArray(loc);
   glVertexAttribPointer(loc, 2, GL_FLOAT, GL_FALSE, 0, verts);
   glViewport(0, 0, 512, 512);

   glClearColor(0.1f, 0.2f, 0.9f, 1.0f);
   glClear(GL_COLOR_BUFFER_BIT);
   glDrawArrays(GL_TRIANGLES, 0, 3);
   glFinish();

   uint8_t center[4] = {0}, corner[4] = {0};
   glReadPixels(256, 256, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, center);
   glReadPixels(8, 8, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, corner);
   printf("center=%u %u %u %u | corner=%u %u %u %u -> %s\n",
          center[0], center[1], center[2], center[3],
          corner[0], corner[1], corner[2], corner[3],
          (center[0] > 240 && center[1] > 110 && center[1] < 145 && corner[2] > 215) ? "PIXELS OK" : "PIXELS BAD");

   int nf = 500;
   double t0 = now_s();
   for (int i = 0; i < nf; i++) {
      glClear(GL_COLOR_BUFFER_BIT);
      glDrawArrays(GL_TRIANGLES, 0, 3);
      glFinish();
   }
   double dt = now_s() - t0;
   printf("benchmark: %d frames in %.3f s = %.1f fps (%.3f ms/frame)\n", nf, dt, nf / dt, dt * 1000.0 / nf);

   eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
   eglDestroyContext(dpy, ctx);
   eglDestroySurface(dpy, surf);
   eglTerminate(dpy);
   return 0;
}
