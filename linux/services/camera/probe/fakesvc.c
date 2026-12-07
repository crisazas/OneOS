// Temporary stand-ins for the system_server services that cameraserver
// waits for (permission_checker, activity, appops, sensor_privacy, ...).
// One UI is stopped, so nobody registers them. Every transaction is logged
// to stdout (when FAKESVC_TRACE=1) and answered with "no exception" + 0,
// which for IPermissionChecker means PERMISSION_GRANTED. The services
// disappear when this process exits.
// Usage: fakesvc [seconds]   (0 = until killed)
#include <android/binder_ibinder.h>
#include <android/binder_parcel.h>
#include <sys/system_properties.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* The NDK stub of libbinder_ndk omits these; the device library exports them. */
static binder_exception_t (*AServiceManager_addService)(AIBinder *, const char *);
static void (*ABinderProcess_startThreadPool)(void);
static void (*ABinderProcess_joinThreadPool)(void);
static int (*ABinderProcess_setThreadPoolMaxThreadCount)(uint32_t);

#define SYM(h, n) do { *(void **)&n = dlsym(h, #n); if (!n) { fprintf(stderr, "no %s\n", #n); return 1; } } while (0)

struct svc_entry {
	const char *name;
	const char *desc;
};

/* service name -> interface descriptor; AIBinder_Class rejects any other token. */
static struct svc_entry svcs[] = {
	{ "permission_checker", "android.permission.IPermissionChecker" },
	{ "activity", "android.app.IActivityManager" },
	{ "appops", "com.android.internal.app.IAppOpsService" },
	{ "sensor_privacy", "android.hardware.ISensorPrivacyManager" },
	{ "media.camera.proxy", "android.hardware.ICameraServiceProxy" },
	{ "media.camera.worker", "com.samsung.android.camera.ICameraServiceWorker" },
	{ "edmnativehelper", "mdm.edmnativehelperservice" },
	{ "CustomFrequencyManagerService", "android.os.ICustomFrequencyManager" },
	{ "permission", "android.os.IPermissionController" },
	{ "processinfo", "android.os.IProcessInfoService" },
	{ "batterystats", "com.android.internal.app.IBatteryStats" },
	{ "package_native", "android.content.pm.IPackageManagerNative" },
	{ "virtualdevice_native", "android.companion.virtualdevice.IVirtualDeviceManagerNative" },
	{ NULL, NULL },
};

static int android_sdk_level(void)
{
	char prop[PROP_VALUE_MAX] = { 0 };

	if (__system_property_get("ro.build.version.sdk", prop) > 0)
		return atoi(prop);
	return 0;
}

static void *on_create(void *args) { return args; }
static void on_destroy(void *userdata) { (void)userdata; }

/* Replies by service. The wire formats are the ones libprocessinfo / the camera service clients use. */
static void dump_in(const char *svc, transaction_code_t code, const AParcel *in)
{
	if (!getenv("FAKESVC_TRACE"))
		return;
	int32_t size = AParcel_getDataSize(in), pos = AParcel_getDataPosition(in);

	printf("tx %s code=%u uid=%d datasize=%d pos=%d ints:", svc, code, AIBinder_getCallingUid(), size, pos);
	for (int i = 0; i < 6 && pos + 4 * (i + 1) <= size; i++) {
		int32_t v = 0;

		AParcel_setDataPosition(in, pos + 4 * i);
		AParcel_readInt32(in, &v);
		printf(" %d", v);
	}
	printf("\n");
	fflush(stdout);
	AParcel_setDataPosition(in, pos);
}

static binder_status_t on_transact(AIBinder *binder, transaction_code_t code,
				   const AParcel *in, AParcel *out)
{
	const char *svc = AIBinder_getUserData(binder);

	dump_in(svc, code, in);
	if (!strcmp(svc, "edmnativehelper")) {
		/* Samsung Knox EDMNativeHelper reads a single plain int32 with no exception header (1 = allowed). */
		AParcel_writeInt32(out, 1);
		return STATUS_OK;
	}
	if (!strcmp(svc, "SurfaceFlingerAIDL")) {
		/* Direct DRM/KMS mode has no SurfaceFlinger. Returning EX_UNSUPPORTED_OPERATION (-7)
		 * lets Camera3OutputStream's DisplayEventReceiver fail gracefully (initCheck() != OK)
		 * instead of blocking forever in waitForService("SurfaceFlingerAIDL"). */
		AParcel_writeInt32(out, EX_UNSUPPORTED_OPERATION);
		AParcel_writeInt32(out, -1);	/* null String16 message */
		AParcel_writeInt32(out, 0);	/* no remote stack trace header */
		return STATUS_OK;
	}
	if (!strcmp(svc, "media.camera.worker")) {
		/* ICameraServiceWorker (Samsung): 3=queryPackageName(uid,pid)->String16, 4=acquireRequestInjector->null,
		 * 6=getDeviceOrientation->0, 7=getDeviceInjectorOverride->false, others void. */
		AParcel_writeInt32(out, 0);	/* binder exception: none */
		if (code == 3)
			AParcel_writeInt32(out, -1);	/* null String16 */
		else if (code == 4)
			AParcel_writeStrongBinder(out, NULL);
		else if (code == 6 || code == 7)
			AParcel_writeInt32(out, 0);
		return STATUS_OK;
	}
	AParcel_writeInt32(out, 0);	/* binder exception: none */
	if (!strcmp(svc, "processinfo") && code == 2) {
		/* getProcessStatesAndOomScoresFromPids(int[] pids, out int[] states, out int[] scores):
		 * the request is the pid array (length, values) then two output lengths; answer with
		 * PROCESS_STATE_TOP (2) and OOM score 0 for every pid. */
		int32_t n = 0;

		AParcel_readInt32(in, &n);
		if (n < 0 || n > 64) n = 0;
		for (int pass = 0; pass < 2; pass++) {
			AParcel_writeInt32(out, n);
			for (int i = 0; i < n; i++)
				AParcel_writeInt32(out, pass == 0 ? 2 : 0);
		}
		return STATUS_OK;
	}
	AParcel_writeInt32(out, 0);	/* return value: 0 / false / GRANTED */
	return STATUS_OK;
}

int main(int argc, char **argv)
{
	int secs = 0;
	int fake_sf = 0;
	int sdk = android_sdk_level();

	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--fake-sf"))
			fake_sf = 1;
		else
			secs = atoi(argv[i]);
	}
	void *h = dlopen("libbinder_ndk.so", RTLD_NOW);

	if (!h) {
		fprintf(stderr, "dlopen: %s\n", dlerror());
		return 1;
	}
	SYM(h, AServiceManager_addService);
	SYM(h, ABinderProcess_startThreadPool);
	SYM(h, ABinderProcess_joinThreadPool);
	SYM(h, ABinderProcess_setThreadPoolMaxThreadCount);

	/* Android 16/17 renamed the virtualdevice_native package from virtualdevice to virtualnative. */
	if (sdk >= 36) {
		for (int i = 0; svcs[i].name; i++) {
			if (!strcmp(svcs[i].name, "virtualdevice_native"))
				svcs[i].desc = "android.companion.virtualnative.IVirtualDeviceManagerNative";
		}
	}

	for (int i = 0; svcs[i].name; i++) {
		AIBinder_Class *cls = AIBinder_Class_define(svcs[i].desc, on_create,
							     on_destroy, on_transact);
		AIBinder *b = AIBinder_new(cls, (void *)svcs[i].name);
		binder_exception_t r = AServiceManager_addService(b, svcs[i].name);

		printf("addService %s (%s): %d\n", svcs[i].name, svcs[i].desc, r);
	}
	if (fake_sf) {
		AIBinder_Class *cls = AIBinder_Class_define("android.gui.ISurfaceComposer", on_create,
							     on_destroy, on_transact);
		AIBinder *b = AIBinder_new(cls, (void *)"SurfaceFlingerAIDL");
		binder_exception_t r = AServiceManager_addService(b, "SurfaceFlingerAIDL");

		printf("addService SurfaceFlingerAIDL (android.gui.ISurfaceComposer): %d\n", r);
	}
	fflush(stdout);
	ABinderProcess_setThreadPoolMaxThreadCount(4);
	ABinderProcess_startThreadPool();
	if (secs)
		sleep(secs);
	else
		ABinderProcess_joinThreadPool();
	return 0;
}
