// linux-x400: registers ISensorManager/default for the Android camera HAL while One UI's system_server is stopped.
//   - Android 14-17 (AIDL, e.g. Galaxy S25): android.frameworks.sensorservice.ISensorManager/default via
//     libsensorserviceaidl.so (SensorManagerAidl) + android.frameworks.sensorservice-V1-ndk.so (BnSensorManager::createBinder).
//   - Android 12-15 (HIDL, e.g. Galaxy Tab x400): android.frameworks.sensorservice@1.0::ISensorManager/default via
//     libsensorservicehidl.so (SensorManager) + libhidlbase.so.
// Registers whichever interface(s) the device supports (both if available) and runs their binder thread pool(s).
// Needs /system/bin/sensorservice running (libsensor talks to it). The JavaVM is a stand-in used only to attach
// the looper thread that createEventQueue starts.
#include <dlfcn.h>
#include <jni.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static jint JNICALL vm_ok(JavaVM *) { return JNI_OK; }
static jint JNICALL vm_attach(JavaVM *, void **env, void *) { static char dummy[256]; *env = dummy; return JNI_OK; }
static jint JNICALL vm_getenv(JavaVM *, void **env, jint) { static char dummy[256]; *env = dummy; return JNI_OK; }

static JNIInvokeInterface iface = {
	nullptr, nullptr, nullptr,
	(jint (JNICALL *)(JavaVM *))vm_ok,
	(jint (JNICALL *)(JavaVM *, JNIEnv **, void *))vm_attach,
	(jint (JNICALL *)(JavaVM *))vm_ok,
	(jint (JNICALL *)(JavaVM *, void **, jint))vm_getenv,
	(jint (JNICALL *)(JavaVM *, JNIEnv **, void *))vm_attach
};
static struct { const JNIInvokeInterface *functions; } fake_vm = { &iface };

// Non-trivial C++ struct matching ndk::SpAIBinder (single AIBinder* returned indirectly via x8 on AArch64).
struct SpAIBinderOut {
	void *ptr;
	SpAIBinderOut() : ptr(nullptr) {}
	~SpAIBinderOut() {}
};

// libc++ (platform, std::__1) std::string, short form, enough for "default"
struct fake_string { unsigned char b[24]; };

static int (*g_abinder_setmax)(uint32_t) = nullptr;
static void (*g_abinder_start)(void) = nullptr;
static void (*g_abinder_join)(void) = nullptr;
static void (*g_hidl_conf)(unsigned long, bool) = nullptr;
static void (*g_hidl_join)(void) = nullptr;

static int register_aidl(void)
{
	void *aidl = dlopen("libsensorserviceaidl.so", RTLD_NOW);
	void *fw = dlopen("android.frameworks.sensorservice-V1-ndk.so", RTLD_NOW);
	void *bnd = dlopen("libbinder_ndk.so", RTLD_NOW);
	if (!aidl || !fw || !bnd)
		return -1;

	typedef void (*ctor_t)(void *self, void *vm);
	typedef SpAIBinderOut (*create_binder_t)(void *self);
	typedef int32_t (*add_svc_t)(void *binder, const char *instance);

	auto ctor = (ctor_t)dlsym(aidl, "_ZN7android10frameworks13sensorservice14implementation17SensorManagerAidlC1EP7_JavaVM");
	auto create_binder = (create_binder_t)dlsym(fw, "_ZN4aidl7android10frameworks13sensorservice15BnSensorManager12createBinderEv");
	auto add_svc = (add_svc_t)dlsym(bnd, "AServiceManager_addService");
	g_abinder_setmax = (int (*)(uint32_t))dlsym(bnd, "ABinderProcess_setThreadPoolMaxThreadCount");
	g_abinder_start = (void (*)(void))dlsym(bnd, "ABinderProcess_startThreadPool");
	g_abinder_join = (void (*)(void))dlsym(bnd, "ABinderProcess_joinThreadPool");

	if (!ctor || !create_binder || !add_svc || !g_abinder_setmax || !g_abinder_start || !g_abinder_join) {
		fprintf(stderr, "sensormgr: missing AIDL symbols %p %p %p\n",
			(void *)ctor, (void *)create_binder, (void *)add_svc);
		return -1;
	}

	// SensorManagerAidl is 0x98 bytes on Android 17; allocate generously and keep alive for process lifetime.
	void *obj = calloc(1, 0x200);
	if (!obj) return -1;

	ctor(obj, &fake_vm);
	SpAIBinderOut b = create_binder(obj);
	if (!b.ptr) {
		fprintf(stderr, "sensormgr: BnSensorManager::createBinder returned null\n");
		return -1;
	}

	int32_t r = add_svc(b.ptr, "android.frameworks.sensorservice.ISensorManager/default");
	printf("sensormgr: AIDL addService(android.frameworks.sensorservice.ISensorManager/default) = %d\n", r);
	fflush(stdout);
	return r == 0 ? 0 : -1;
}

static int register_hidl(void)
{
	void *hidl = dlopen("libsensorservicehidl.so", RTLD_NOW);
	void *base = dlopen("libhidlbase.so", RTLD_NOW);
	void *fw = dlopen("android.frameworks.sensorservice@1.0.so", RTLD_NOW);
	void *utils = dlopen("libutils.so", RTLD_NOW);
	if (!hidl || !base || !fw || !utils)
		return -1;

	typedef void (*ctor_t)(void *self, void *vm);
	typedef int (*reg_t)(void *self, const fake_string *name);
	typedef void (*inc_t)(const void *refbase, const void *id);

	auto ctor = (ctor_t)dlsym(hidl, "_ZN7android10frameworks13sensorservice4V1_014implementation13SensorManagerC1EP7_JavaVM");
	auto reg = (reg_t)dlsym(fw, "_ZN7android10frameworks13sensorservice4V1_014ISensorManager17registerAsServiceERKNSt3__112basic_stringIcNS4_11char_traitsIcEENS4_9allocatorIcEEEE");
	auto inc = (inc_t)dlsym(utils, "_ZNK7android7RefBase9incStrongEPKv");
	g_hidl_conf = (void (*)(unsigned long, bool))dlsym(base, "_ZN7android8hardware22configureRpcThreadpoolEmb");
	g_hidl_join = (void (*)(void))dlsym(base, "_ZN7android8hardware17joinRpcThreadpoolEv");

	if (!ctor || !reg || !inc || !g_hidl_conf || !g_hidl_join)
		return -1;

	void *obj = calloc(1, 0x200);	// the class is < 0x100 bytes; never freed
	if (!obj) return -1;

	ctor(obj, &fake_vm);
	inc((char *)obj + 0x50, obj);	// the virtual RefBase base sits at +0x50 (see the constructor); keep one strong ref
	fake_string name;
	memset(&name, 0, sizeof name);
	name.b[0] = 7 << 1;
	memcpy(name.b + 1, "default", 8);
	int r = reg(obj, &name);

	printf("sensormgr: HIDL registerAsService(default) = %d\n", r);
	fflush(stdout);
	return r == 0 ? 0 : -1;
}

int main()
{
	int aidl_ok = (register_aidl() == 0);
	int hidl_ok = (register_hidl() == 0);

	if (!aidl_ok && !hidl_ok) {
		fprintf(stderr, "sensormgr: neither AIDL nor HIDL ISensorManager could be registered\n");
		return 1;
	}
	if (aidl_ok) {
		g_abinder_setmax(4);
		g_abinder_start();
	}
	if (hidl_ok) {
		g_hidl_conf(1, true);
		g_hidl_join();
	} else {
		g_abinder_join();
	}
	return 0;
}
