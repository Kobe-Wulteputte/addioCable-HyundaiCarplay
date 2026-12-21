/* aawireless.c - in-process Wireless Android Auto controller for Gen5W_L (AppProjection).
 *
 * Clean-room implementation for Hyundai/Kia Gen5W_L (260128 / 260820):
 *   - Captures CAAPCtrl* via QTimer::QTimer(QObject*) interposition without hardcoded offsets.
 *   - Starts the OEM AAP interface (onStartAAPInterface) and enables Wi-Fi AA service.
 *   - Bridges RFCOMM WPP frames from iap2bt (/run/iap2bt/aa_spp.sock) to a POSIX PTY passed
 *     to CAndroidAutoMain::setWifiConnectionInfo().
 *   - Keeps the PTY open across the Wi-Fi + TCP :5288 handover window (45 s) and resets
 *     cleanly when the session ends or times out.
 */
#define _GNU_SOURCE
#include <ctype.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#include "aawireless.h"

#define AAW_MODE_FILE   CPAAC_RUNDIR "/mode"
#define AAW_OFF_FLAG    CPAAC_RUNDIR "/aa.off"
#define AAW_ENV_FILE    CPAAC_RUNDIR "/aa.env"
#define AAW_SOCK_PATH   CPAAC_RUNDIR "/aa_spp.sock"
#define AAW_READY_FILE  CPAAC_RUNDIR "/aa.ready"
#define AAW_ACTIVE_FILE CPAAC_RUNDIR "/aa.active"

#define AAW_BUF_SIZE    4096

/* ---- Global state for QTimer interposer ---- */
static int g_aaw_want_capture = 0;
static void *g_caap_ctrl = NULL;

/* ---- GCC std::__cxx11::basic_string<char> ABI (32 bytes) ---- */
typedef struct {
	char *ptr;
	size_t len;
	union {
		char buf[16];
		size_t cap;
	} u;
} CxxString;
_Static_assert(sizeof(CxxString) == 32, "CxxString ABI size");

/* ---- liblinux-head-unit.so WifiInfo ABI (176 = 0xB0 bytes) ---- */
typedef struct {
	CxxString bssid;          /* +0x00: lowercase wlan0 MAC "aa:bb:cc:dd:ee:ff" */
	int32_t   channel_type;   /* +0x20: 0 = 5GHZ_ONLY (freq >= 5000), 1 = 24GHZ_ONLY */
	int32_t   _pad0;          /* +0x24 */
	CxxString ip_address;     /* +0x28: "10.42.0.1" */
	int32_t   port;           /* +0x48: 5288 */
	int32_t   _pad1;          /* +0x4C */
	CxxString ssid;           /* +0x50: AP SSID */
	CxxString password;       /* +0x70: AP WPA2 PSK */
	int32_t   security_mode;  /* +0x90: 5 (maps to WPP WPA2_PERSONAL = 8) */
	int32_t   _pad2;          /* +0x94 */
	int32_t  *chan_begin;     /* +0x98: std::vector<int32_t> begin (&freq_mhz) */
	int32_t  *chan_end;       /* +0xA0: std::vector<int32_t> end   (&freq_mhz + 1) */
	int32_t  *chan_cap;       /* +0xA8: std::vector<int32_t> cap   (&freq_mhz + 1) */
} AaWifiInfo;
_Static_assert(sizeof(AaWifiInfo) == 0xB0, "AaWifiInfo ABI size");

/* ---- Qt5 QMetaObject::invokeMethod ABI ---- */
typedef struct {
	const char *name;
	const void *data;
} QGenArg;

typedef unsigned char (*InvokeMethodFn)(
	void *obj, const char *member, int conn_type,
	QGenArg ret,
	QGenArg v0, QGenArg v1, QGenArg v2, QGenArg v3, QGenArg v4,
	QGenArg v5, QGenArg v6, QGenArg v7, QGenArg v8, QGenArg v9);

/* ---- Dynamic symbol table ---- */
typedef void (*SetAaSettingFn)(void *, unsigned char);
typedef void (*SetWifiInfoFn)(void *, const CxxString *, const AaWifiInfo *);
typedef void (*CloseBtConnFn)(void *, const CxxString *);
typedef unsigned char (*IsAapEstFn)(void *);
typedef void (*SetWifiSvcFn)(void *, unsigned char);
typedef void (*CloseTcpConnFn)(void *, unsigned char);
typedef int (*GetDevTypeFn)(void *);
typedef void (*ClearDlmFn)(void *, const CxxString *, unsigned char);
typedef void *(*CxxStrReplaceFn)(CxxString *, size_t, size_t, const char *, size_t);
typedef void (*CxxDeleteFn)(void *);

typedef struct {
	void **p_aa_main;
	void **p_dm_cb;
	SetAaSettingFn set_aa_setting;
	SetWifiInfoFn set_wifi_info;
	CloseBtConnFn close_bt_conn;
	IsAapEstFn is_aap_est;
	SetWifiSvcFn set_wifi_svc;
	CloseTcpConnFn close_tcp_conn;
	GetDevTypeFn get_dev_type;
	ClearDlmFn clear_dlm;
	InvokeMethodFn invoke_method;
	CxxStrReplaceFn cxx_str_replace;
	CxxDeleteFn cxx_delete;
} AawSyms;

/* ---- Runtime environment from /run/iap2bt/aa.env ---- */
typedef struct {
	char ssid[128];
	char psk[128];
	char bssid[32];
	char ip[64];
	int32_t port;
	int32_t freq;
} AaEnv;

/* ---- Forwarding ring/offset buffer ---- */
typedef struct {
	unsigned char data[AAW_BUF_SIZE];
	size_t off;
	size_t len;
} FwdBuf;

static double aaw_mono_ms(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}

static void trim_right(char *s)
{
	size_t n = strlen(s);
	while (n > 0 && (s[n - 1] == '\r' || s[n - 1] == '\n' || s[n - 1] == ' ' || s[n - 1] == '\t')) {
		s[--n] = '\0';
	}
}

static int read_small_file(const char *path, char *buf, size_t cap)
{
	if (!buf || cap == 0) return -1;
	buf[0] = '\0';
	int fd = open(path, O_RDONLY | O_CLOEXEC);
	if (fd < 0) return -1;
	ssize_t n = read(fd, buf, cap - 1);
	close(fd);
	if (n < 0) {
		buf[0] = '\0';
		return -1;
	}
	buf[n] = '\0';
	trim_right(buf);
	return 0;
}

static void write_status_file(const char *path, const char *content)
{
	int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
	if (fd < 0) return;
	if (content && content[0]) {
		(void)!write(fd, content, strlen(content));
	}
	close(fd);
	(void)chmod(path, 0644);
}

static void cxx_str_init(const AawSyms *syms, CxxString *s, const char *cstr)
{
	s->ptr = s->u.buf;
	s->len = 0;
	s->u.buf[0] = '\0';
	if (cstr && cstr[0]) {
		syms->cxx_str_replace(s, 0, 0, cstr, strlen(cstr));
	}
}

static void cxx_str_destroy(const AawSyms *syms, CxxString *s)
{
	if (s->ptr && s->ptr != s->u.buf) {
		syms->cxx_delete(s->ptr);
	}
	s->ptr = s->u.buf;
	s->len = 0;
	s->u.buf[0] = '\0';
}

static void *get_device_manager(void *aa_main, void **p_dm_cb)
{
	if (p_dm_cb && *p_dm_cb) {
		void *dm = *((void **)(*p_dm_cb) + 1);
		if (dm) return dm;
	}
	return *(void **)((char *)aa_main + 0x80160);
}

static void read_aa_env(AaEnv *env)
{
	memset(env, 0, sizeof(*env));
	snprintf(env->ip, sizeof(env->ip), "10.42.0.1");
	env->port = 5288;
	env->freq = 5745;

	FILE *f = fopen(AAW_ENV_FILE, "r");
	if (f) {
		char line[256];
		while (fgets(line, sizeof(line), f)) {
			trim_right(line);
			char *eq = strchr(line, '=');
			if (!eq) continue;
			*eq = '\0';
			char *k = line;
			char *v = eq + 1;
			while (*k == ' ' || *k == '\t') k++;
			trim_right(k);
			if (strcmp(k, "ssid") == 0) {
				snprintf(env->ssid, sizeof(env->ssid), "%s", v);
			} else if (strcmp(k, "psk") == 0) {
				snprintf(env->psk, sizeof(env->psk), "%s", v);
			} else if (strcmp(k, "bssid") == 0) {
				snprintf(env->bssid, sizeof(env->bssid), "%s", v);
			} else if (strcmp(k, "ip") == 0) {
				if (v[0]) snprintf(env->ip, sizeof(env->ip), "%s", v);
			} else if (strcmp(k, "port") == 0) {
				long p = strtol(v, NULL, 10);
				if (p > 0 && p <= 65535) env->port = (int32_t)p;
			} else if (strcmp(k, "freq") == 0) {
				long fr = strtol(v, NULL, 10);
				if (fr >= 2400 && fr <= 7125) env->freq = (int32_t)fr;
			}
		}
		fclose(f);
	}

	if (!env->bssid[0]) {
		(void)read_small_file("/sys/class/net/wlan0/address", env->bssid, sizeof(env->bssid));
	}
	for (size_t i = 0; env->bssid[i]; i++) {
		env->bssid[i] = (char)tolower((unsigned char)env->bssid[i]);
	}
}

static void log_wpp_frame(const char *dir, const unsigned char *buf, size_t len)
{
	if (len >= 4 && buf[2] == 0 && buf[3] >= 1 && buf[3] <= 7) {
		cpaac_log_ext("aaw: %s %zu B (WPP msg_id=%u)", dir, len, (unsigned)buf[3]);
	} else {
		cpaac_log_ext("aaw: %s %zu B", dir, len);
	}
}

static int set_nonblock(int fd)
{
	int fl = fcntl(fd, F_GETFL, 0);
	if (fl < 0) return -1;
	return fcntl(fd, F_SETFL, fl | O_NONBLOCK);
}

static void teardown_pty(const AawSyms *syms, void *aa_main,
			 int *rfcomm_fd, int *pty_m, char *pty_path, size_t pty_path_cap,
			 int *was_established, double *handover_deadline_ms,
			 FwdBuf *pty_to_bt, FwdBuf *bt_to_pty)
{
	if (*rfcomm_fd >= 0) {
		close(*rfcomm_fd);
		*rfcomm_fd = -1;
	}
	int have_path = (pty_path && pty_path[0] != '\0');
	CxxString path_cxx;
	if (have_path) {
		cxx_str_init(syms, &path_cxx, pty_path);
	}
	if (syms->close_bt_conn && have_path) {
		syms->close_bt_conn(aa_main, &path_cxx);
	}
	void *dm = get_device_manager(aa_main, syms->p_dm_cb);
	int dtype = (dm && syms->get_dev_type) ? syms->get_dev_type(dm) : 2;
	if (!*was_established && dtype == 2 /* DEVICE_TYPE_NONE */) {
		if (dm && syms->close_tcp_conn) {
			syms->close_tcp_conn(dm, 0);
		}
		if (dm && syms->clear_dlm && have_path) {
			syms->clear_dlm(dm, &path_cxx, 0);
		}
	}
	if (have_path) {
		cxx_str_destroy(syms, &path_cxx);
	}
	if (*pty_m >= 0) {
		close(*pty_m);
		*pty_m = -1;
	}
	if (pty_path_cap > 0) pty_path[0] = '\0';
	*was_established = 0;
	*handover_deadline_ms = 0.0;
	pty_to_bt->off = pty_to_bt->len = 0;
	bt_to_pty->off = bt_to_pty->len = 0;
	unlink(AAW_ACTIVE_FILE);
}

static int open_raw_pty(char *slave_path, size_t slave_cap)
{
	int m = posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC);
	if (m < 0) {
		cpaac_log_ext("aaw: posix_openpt failed: errno=%d", errno);
		return -1;
	}
	if (grantpt(m) != 0 || unlockpt(m) != 0 || ptsname_r(m, slave_path, slave_cap) != 0) {
		cpaac_log_ext("aaw: pty setup failed: errno=%d", errno);
		close(m);
		return -1;
	}
	struct termios tio;
	if (tcgetattr(m, &tio) == 0) {
		cfmakeraw(&tio);
		(void)tcsetattr(m, TCSANOW, &tio);
	}
	(void)set_nonblock(m);
	return m;
}

static int flush_buf(int fd, FwdBuf *fb)
{
	while (fb->off < fb->len) {
		ssize_t w = write(fd, fb->data + fb->off, fb->len - fb->off);
		if (w > 0) {
			fb->off += (size_t)w;
		} else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
			return 0;
		} else if (w < 0 && errno == EINTR) {
			continue;
		} else {
			return -1;
		}
	}
	fb->off = 0;
	fb->len = 0;
	return 0;
}

/* ---- Qt5 QTimer::QTimer(QObject *parent) interposer ---- */
__attribute__((visibility("default")))
void _ZN6QTimerC1EP7QObject(void *timer_this, void *parent)
{
	typedef void (*QTimerCtorFn)(void *, void *);
	static QTimerCtorFn real = NULL;
	QTimerCtorFn fn = __atomic_load_n(&real, __ATOMIC_ACQUIRE);
	if (!fn) {
		fn = (QTimerCtorFn)dlsym(RTLD_NEXT, "_ZN6QTimerC1EP7QObject");
		if (fn) __atomic_store_n(&real, fn, __ATOMIC_RELEASE);
	}
	if (!fn) return;

	fn(timer_this, parent);

	if (__atomic_load_n(&g_aaw_want_capture, __ATOMIC_RELAXED) &&
	    parent != NULL &&
	    __atomic_load_n(&g_caap_ctrl, __ATOMIC_ACQUIRE) == NULL) {
		typedef const char *(*QMetaClassNameFn)(const void *);
		static QMetaClassNameFn qmeta_class_name = NULL;
		QMetaClassNameFn cls_fn = __atomic_load_n(&qmeta_class_name, __ATOMIC_ACQUIRE);
		if (!cls_fn) {
			cls_fn = (QMetaClassNameFn)dlsym(RTLD_DEFAULT, "_ZNK11QMetaObject9classNameEv");
			if (cls_fn) __atomic_store_n(&qmeta_class_name, cls_fn, __ATOMIC_RELEASE);
		}
		void *const *vtable = *(void *const **)parent;
		if (vtable && vtable[0] && cls_fn) {
			const void *(*meta_fn)(const void *) = (const void *(*)(const void *))vtable[0];
			const void *mo = meta_fn(parent);
			const char *cls = mo ? cls_fn(mo) : NULL;
			if (cls && strcmp(cls, "CAAPCtrl") == 0) {
				__atomic_store_n(&g_caap_ctrl, parent, __ATOMIC_RELEASE);
				cpaac_log_ext("aaw: captured CAAPCtrl=%p via QTimer ctor", parent);
			}
		}
	}
}

static void *aaw_thread(void *arg)
{
	(void)arg;
	AawSyms syms;
	memset(&syms, 0, sizeof(syms));

	syms.p_aa_main       = (void **)dlsym(RTLD_DEFAULT, "_ZN5Timer7mAAMainE");
	syms.p_dm_cb         = (void **)dlsym(RTLD_DEFAULT, "_ZN13RfcommManager22mDeviceManagerCallbackE");
	syms.set_aa_setting  = (SetAaSettingFn)dlsym(RTLD_DEFAULT, "_ZN16CAndroidAutoMain18setAASettingStatusEb");
	syms.set_wifi_info   = (SetWifiInfoFn)dlsym(RTLD_DEFAULT, "_ZN16CAndroidAutoMain21setWifiConnectionInfoERKNSt7__cxx1112basic_stringIcSt11char_traitsIcESaIcEEERK8WifiInfo");
	syms.close_bt_conn   = (CloseBtConnFn)dlsym(RTLD_DEFAULT, "_ZN16CAndroidAutoMain28sendCloseBluetoothConnectionERKNSt7__cxx1112basic_stringIcSt11char_traitsIcESaIcEEE");
	syms.is_aap_est      = (IsAapEstFn)dlsym(RTLD_DEFAULT, "_ZN16CAndroidAutoMain16isAAPEstablishedEv");
	syms.set_wifi_svc    = (SetWifiSvcFn)dlsym(RTLD_DEFAULT, "_ZN13DeviceManager14setWifiServiceEb");
	syms.close_tcp_conn  = (CloseTcpConnFn)dlsym(RTLD_DEFAULT, "_ZN13DeviceManager18closeTcpConnectionEb");
	syms.get_dev_type    = (GetDevTypeFn)dlsym(RTLD_DEFAULT, "_ZN13DeviceManager13getDeviceTypeEv");
	syms.clear_dlm       = (ClearDlmFn)dlsym(RTLD_DEFAULT, "_ZN13DeviceManager22clearDeviceListManagerERKNSt7__cxx1112basic_stringIcSt11char_traitsIcESaIcEEEb");
	syms.invoke_method   = (InvokeMethodFn)dlsym(RTLD_DEFAULT, "_ZN11QMetaObject12invokeMethodEP7QObjectPKcN2Qt14ConnectionTypeE22QGenericReturnArgument16QGenericArgumentS7_S7_S7_S7_S7_S7_S7_S7_S7_");
	syms.cxx_str_replace = (CxxStrReplaceFn)dlsym(RTLD_DEFAULT, "_ZNSt7__cxx1112basic_stringIcSt11char_traitsIcESaIcEE10_M_replaceEmmPKcm");
	syms.cxx_delete      = (CxxDeleteFn)dlsym(RTLD_DEFAULT, "_ZdlPv");

	if (!syms.p_aa_main || !syms.set_wifi_info || !syms.cxx_str_replace || !syms.cxx_delete) {
		cpaac_log_ext("aaw: missing critical symbols (mAAMain=%p setWifiInfo=%p strReplace=%p delete=%p) - exiting",
			      (void *)syms.p_aa_main, (void *)syms.set_wifi_info,
			      (void *)syms.cxx_str_replace, (void *)syms.cxx_delete);
		return NULL;
	}

	/* Wait up to 30 s for CAndroidAutoMain* to be initialized. */
	void *aa_main = NULL;
	int invoke_count = 0;
	double first_invoke_ms = 0.0;
	for (int i = 0; i < 300; i++) {
		aa_main = *syms.p_aa_main;
		if (aa_main) break;

		void *caap = __atomic_load_n(&g_caap_ctrl, __ATOMIC_ACQUIRE);
		if (caap && syms.invoke_method) {
			double now = aaw_mono_ms();
			if (invoke_count == 0 || (invoke_count == 1 && (now - first_invoke_ms) >= 3000.0)) {
				if (invoke_count == 0) {
					usleep(300000); /* let CAAPCtrl::CAAPCtrl() finish & QCoreApplication::exec() start */
				}
				QGenArg z = { NULL, NULL };
				unsigned char ok = syms.invoke_method(
					caap, "onStartAAPInterface", 2 /* Qt::QueuedConnection */,
					z, z, z, z, z, z, z, z, z, z, z);
				cpaac_log_ext("aaw: QMetaObject::invokeMethod(CAAPCtrl=%p, onStartAAPInterface, Queued) -> %u",
					      caap, (unsigned)ok);
				if (invoke_count == 0) first_invoke_ms = aaw_mono_ms();
				invoke_count++;
			}
		}
		usleep(100000);
	}

	if (!aa_main) {
		cpaac_log_ext("aaw: timed out waiting for CAndroidAutoMain (30 s) - exiting");
		return NULL;
	}

	if (syms.set_aa_setting) syms.set_aa_setting(aa_main, 1);
	void *dm = get_device_manager(aa_main, syms.p_dm_cb);
	if (dm && syms.set_wifi_svc) syms.set_wifi_svc(dm, 1);
	cpaac_log_ext("aaw: CAndroidAutoMain=%p DeviceManager=%p initialized", aa_main, dm);

	unlink(AAW_SOCK_PATH);
	int srv_fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
	if (srv_fd < 0) {
		cpaac_log_ext("aaw: socket(AF_UNIX) failed: errno=%d", errno);
		return NULL;
	}
	struct sockaddr_un sa;
	memset(&sa, 0, sizeof(sa));
	sa.sun_family = AF_UNIX;
	snprintf(sa.sun_path, sizeof(sa.sun_path), "%s", AAW_SOCK_PATH);
	if (bind(srv_fd, (struct sockaddr *)&sa, sizeof(sa)) != 0) {
		cpaac_log_ext("aaw: bind(%s) failed: errno=%d", AAW_SOCK_PATH, errno);
		close(srv_fd);
		return NULL;
	}
	(void)chmod(AAW_SOCK_PATH, 0666);
	if (listen(srv_fd, 4) != 0) {
		cpaac_log_ext("aaw: listen(%s) failed: errno=%d", AAW_SOCK_PATH, errno);
		close(srv_fd);
		return NULL;
	}

	char ready_buf[64];
	snprintf(ready_buf, sizeof(ready_buf), "pid=%d\n", (int)getpid());
	write_status_file(AAW_READY_FILE, ready_buf);

	int rfcomm_fd = -1;
	int pty_m = -1;
	char pty_path[128] = "";
	int was_established = 0;
	double handover_deadline_ms = 0.0;
	FwdBuf pty_to_bt = { {0}, 0, 0 };
	FwdBuf bt_to_pty = { {0}, 0, 0 };

	for (;;) {
		struct pollfd pfds[3];
		int nfds = 0;
		int idx_srv = -1, idx_rf = -1, idx_pty = -1;

		idx_srv = nfds++;
		pfds[idx_srv].fd = srv_fd;
		pfds[idx_srv].events = POLLIN;
		pfds[idx_srv].revents = 0;

		if (rfcomm_fd >= 0) {
			idx_rf = nfds++;
			pfds[idx_rf].fd = rfcomm_fd;
			pfds[idx_rf].events = POLLIN | (pty_to_bt.off < pty_to_bt.len ? POLLOUT : 0);
			pfds[idx_rf].revents = 0;
		}
		if (pty_m >= 0) {
			idx_pty = nfds++;
			pfds[idx_pty].fd = pty_m;
			pfds[idx_pty].events = POLLIN | (bt_to_pty.off < bt_to_pty.len ? POLLOUT : 0);
			pfds[idx_pty].revents = 0;
		}

		int pr = poll(pfds, (nfds_t)nfds, 500);
		if (pr < 0 && errno == EINTR) continue;

		/* 1. Accept new RFCOMM bridge connection from iap2bt */
		if (pr > 0 && idx_srv >= 0 && (pfds[idx_srv].revents & POLLIN)) {
			int cfd = accept4(srv_fd, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC);
			if (cfd >= 0) {
				/* Open the new PTY before tearing down the old one so devpts allocates
				 * a distinct /dev/pts/N and never collides with an old deviceId entry. */
				char new_path[128] = "";
				int new_pty = open_raw_pty(new_path, sizeof(new_path));
				if (new_pty < 0) {
					close(cfd);
				} else {
					if (pty_m >= 0 || rfcomm_fd >= 0) {
						cpaac_log_ext("aaw: new RFCOMM connection - resetting previous PTY");
						teardown_pty(&syms, aa_main, &rfcomm_fd, &pty_m, pty_path, sizeof(pty_path),
							     &was_established, &handover_deadline_ms, &pty_to_bt, &bt_to_pty);
					}

					rfcomm_fd = cfd;
					pty_m = new_pty;
					snprintf(pty_path, sizeof(pty_path), "%s", new_path);
					was_established = 0;
					handover_deadline_ms = 0.0;
					pty_to_bt.off = pty_to_bt.len = 0;
					bt_to_pty.off = bt_to_pty.len = 0;

					AaEnv env;
					read_aa_env(&env);
					if (!env.ssid[0] || !env.psk[0] || !env.bssid[0]) {
						for (int w = 0; w < 75; w++) {
							usleep(200000);
							read_aa_env(&env);
							if (env.ssid[0] && env.psk[0] && env.bssid[0]) break;
						}
					}
					if (!env.ssid[0] || !env.psk[0]) {
						cpaac_log_ext("aaw: " AAW_ENV_FILE " missing ssid/psk after wait - rejecting connection");
						close(rfcomm_fd);
						close(pty_m);
						rfcomm_fd = -1;
						pty_m = -1;
						pty_path[0] = '\0';
						continue;
					}

					if (syms.set_aa_setting) syms.set_aa_setting(aa_main, 1);
					dm = get_device_manager(aa_main, syms.p_dm_cb);
					if (dm && syms.set_wifi_svc) syms.set_wifi_svc(dm, 1);

					if (dm && syms.get_dev_type && syms.is_aap_est) {
						for (int w = 0; w < 30 && syms.get_dev_type(dm) == 1 && !syms.is_aap_est(aa_main); w++) {
							usleep(100000);
						}
					}

					int32_t freq_mhz = env.freq;
					AaWifiInfo winfo;
					memset(&winfo, 0, sizeof(winfo));
					cxx_str_init(&syms, &winfo.bssid, env.bssid);
					winfo.channel_type = (freq_mhz >= 5000) ? 0 : 1;
					cxx_str_init(&syms, &winfo.ip_address, env.ip);
					winfo.port = env.port;
					cxx_str_init(&syms, &winfo.ssid, env.ssid);
					cxx_str_init(&syms, &winfo.password, env.psk);
					winfo.security_mode = 5;
					winfo.chan_begin = &freq_mhz;
					winfo.chan_end = &freq_mhz + 1;
					winfo.chan_cap = &freq_mhz + 1;

					CxxString path_cxx;
					cxx_str_init(&syms, &path_cxx, pty_path);

					cpaac_log_ext("aaw: starting WPP on %s (ssid=%s bssid=%s ip=%s:%d freq=%d)",
						      pty_path, env.ssid, env.bssid, env.ip, env.port, freq_mhz);
					syms.set_wifi_info(aa_main, &path_cxx, &winfo);

					cxx_str_destroy(&syms, &path_cxx);
					cxx_str_destroy(&syms, &winfo.bssid);
					cxx_str_destroy(&syms, &winfo.ip_address);
					cxx_str_destroy(&syms, &winfo.ssid);
					cxx_str_destroy(&syms, &winfo.password);
				}
			}
			/* Skip processing stale revents from old fds on this iteration */
			continue;
		}

		/* 2. Flush pending writes */
		int rf_closed = 0;
		if (pr > 0 && idx_rf >= 0 && (pfds[idx_rf].revents & POLLOUT)) {
			if (flush_buf(rfcomm_fd, &pty_to_bt) < 0) rf_closed = 1;
		}
		if (pr > 0 && idx_pty >= 0 && (pfds[idx_pty].revents & POLLOUT)) {
			if (flush_buf(pty_m, &bt_to_pty) < 0) {
				cpaac_log_ext("aaw: pty write error (errno=%d) - resetting PTY", errno);
				teardown_pty(&syms, aa_main, &rfcomm_fd, &pty_m, pty_path, sizeof(pty_path),
					     &was_established, &handover_deadline_ms, &pty_to_bt, &bt_to_pty);
				continue;
			}
		}

		/* 3. Read from RFCOMM -> PTY */
		if (pr > 0 && idx_rf >= 0 && !rf_closed && (pfds[idx_rf].revents & (POLLIN | POLLHUP | POLLERR))) {
			if (bt_to_pty.off == bt_to_pty.len) {
				ssize_t r = read(rfcomm_fd, bt_to_pty.data, sizeof(bt_to_pty.data));
				if (r > 0) {
					bt_to_pty.off = 0;
					bt_to_pty.len = (size_t)r;
					log_wpp_frame("bt->pty", bt_to_pty.data, bt_to_pty.len);
					if (pty_m >= 0 && flush_buf(pty_m, &bt_to_pty) < 0) {
						cpaac_log_ext("aaw: pty write error (errno=%d) - resetting PTY", errno);
						teardown_pty(&syms, aa_main, &rfcomm_fd, &pty_m, pty_path, sizeof(pty_path),
							     &was_established, &handover_deadline_ms, &pty_to_bt, &bt_to_pty);
						continue;
					}
				} else if (r == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
					rf_closed = 1;
				}
			} else if (pfds[idx_rf].revents & (POLLHUP | POLLERR)) {
				rf_closed = 1;
			}
		}

		if (rf_closed && rfcomm_fd >= 0) {
			close(rfcomm_fd);
			rfcomm_fd = -1;
			pty_to_bt.off = pty_to_bt.len = 0;
			if (!was_established) {
				handover_deadline_ms = aaw_mono_ms() + 45000.0;
				cpaac_log_ext("aaw: RFCOMM closed - keeping PTY open for TCP :5288 handover (45 s)");
			} else {
				cpaac_log_ext("aaw: RFCOMM closed (session already established)");
			}
		}

		/* 4. Read from PTY -> RFCOMM (or drain if RFCOMM is closed) */
		if (pr > 0 && idx_pty >= 0 && pty_m >= 0 && (pfds[idx_pty].revents & (POLLIN | POLLHUP | POLLERR))) {
			if (rfcomm_fd < 0) {
				unsigned char drain[512];
				ssize_t r = read(pty_m, drain, sizeof(drain));
				(void)r;
			} else if (pty_to_bt.off == pty_to_bt.len) {
				ssize_t r = read(pty_m, pty_to_bt.data, sizeof(pty_to_bt.data));
				if (r > 0) {
					pty_to_bt.off = 0;
					pty_to_bt.len = (size_t)r;
					log_wpp_frame("pty->bt", pty_to_bt.data, pty_to_bt.len);
					if (flush_buf(rfcomm_fd, &pty_to_bt) < 0) {
						close(rfcomm_fd);
						rfcomm_fd = -1;
						pty_to_bt.off = pty_to_bt.len = 0;
						if (!was_established) {
							handover_deadline_ms = aaw_mono_ms() + 45000.0;
							cpaac_log_ext("aaw: RFCOMM write closed - keeping PTY open for TCP :5288 handover (45 s)");
						}
					}
				}
			}
		}

		/* 5. Periodic session state check */
		if (pty_m >= 0) {
			int est = syms.is_aap_est ? (syms.is_aap_est(aa_main) != 0) : 0;
			if (est && !was_established) {
				was_established = 1;
				handover_deadline_ms = 0.0;
				write_status_file(AAW_ACTIVE_FILE, "1\n");
				cpaac_log_ext("aaw: wireless Android Auto session ESTABLISHED (:5288)");
			} else if (!est && was_established) {
				cpaac_log_ext("aaw: wireless Android Auto session ENDED - resetting PTY");
				teardown_pty(&syms, aa_main, &rfcomm_fd, &pty_m, pty_path, sizeof(pty_path),
					     &was_established, &handover_deadline_ms, &pty_to_bt, &bt_to_pty);
			} else if (!est && rfcomm_fd < 0 && handover_deadline_ms > 0.0 &&
				   aaw_mono_ms() > handover_deadline_ms) {
				cpaac_log_ext("aaw: TCP :5288 handover timed out (45 s) - resetting PTY");
				teardown_pty(&syms, aa_main, &rfcomm_fd, &pty_m, pty_path, sizeof(pty_path),
					     &was_established, &handover_deadline_ms, &pty_to_bt, &bt_to_pty);
			}
		}
	}

	return NULL;
}

void aaw_init(const char *exe)
{
	if (!exe) return;
	size_t elen = strlen(exe);
	static const char suffix[] = "/AppProjection";
	size_t slen = sizeof(suffix) - 1;
	if (elen < slen || strcmp(exe + elen - slen, suffix) != 0) return;

	if (access(AAW_OFF_FLAG, F_OK) == 0) {
		cpaac_log_ext("aaw: disabled by aa.off");
		return;
	}

	char mode[32] = "";
	if (read_small_file(AAW_MODE_FILE, mode, sizeof(mode)) != 0) return;
	if (strcmp(mode, "aa") != 0 && strcmp(mode, "both") != 0) return;

	__atomic_store_n(&g_aaw_want_capture, 1, __ATOMIC_RELEASE);
	cpaac_log_ext("aaw: mode=%s - armed CAAPCtrl capture and starting controller thread", mode);

	pthread_t tid;
	pthread_attr_t attr;
	pthread_attr_init(&attr);
	pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
	if (pthread_create(&tid, &attr, aaw_thread, NULL) != 0) {
		cpaac_log_ext("aaw: pthread_create failed: errno=%d", errno);
	}
	pthread_attr_destroy(&attr);
}
