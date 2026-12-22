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
#include <arpa/inet.h>
#include <ctype.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/xattr.h>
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

/* liblinux-head-unit.so enum DeviceType (verified from DeviceManager::setDeviceType @ 0x5d9d0) */
#define AA_DEV_TYPE_USB   0
#define AA_DEV_TYPE_WIFI  1
#define AA_DEV_TYPE_NONE  2

/* ---- Global state for QTimer / TCP / VideoSink interposers ---- */
static int g_aaw_want_capture = 0;
static int g_aaw_hooks_active = 0;
static int g_aa_tcp_fd = -1;
static uint64_t g_aa_tcp_accept_gen = 0;
static uint64_t g_aa_tcp_accept_ms = 0;
static void *g_caap_ctrl = NULL;
static pthread_t g_aaw_tid;
static int g_aaw_tid_valid = 0;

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
typedef void (*SetDevTypeFn)(void *, int);
typedef void (*ClearDlmFn)(void *, const CxxString *, unsigned char);
typedef const CxxString *(*GetConnDevIdFn)(void *);
typedef void (*RemoveDevFn)(void *, const CxxString *);
typedef void (*ReqByeByeFn)(void *, int);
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
	SetDevTypeFn set_dev_type;
	ClearDlmFn clear_dlm;
	GetConnDevIdFn get_conn_dev_id;
	RemoveDevFn remove_dev_id;
	RemoveDevFn remove_dev_rfcomm;
	ReqByeByeFn req_byebye;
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
	(void)setxattr(path, "security.SMACK64", "*", 1, 0);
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

/* ---- Wireless Android Auto Cluster/HUD Turn-by-Turn bridge ----
 * Stock Gen5W_L AppProjection leaves CAAPCtrlCBBase::callbackNavi* as empty stubs, while
 * libreceiver-lib.so already decodes NavigationStatusEndpoint (0x8003..0x8005) and dispatches
 * through NavigationStatusCallback's vtable in liblinux-head-unit.so. We hook those 3 vtable
 * slots (self-verified against their dlsym addresses) and emit non-blocking datagrams to iap2bt
 * (/run/iap2bt/aa_nav.sock), which renders Gen3 / Classic2D CAN + ISO-TP frames via hud.rs. */
typedef void (*NavStatusCbFn)(void *self, int status);
typedef void (*NavTurnCbFn)(void *self, const CxxString *road, int turn_side, int event,
			    const CxxString *image, int turn_angle, int turn_number);
typedef void (*NavDistCbFn)(void *self, int dist_m, int time_s, int disp_e3, int unit);

static NavStatusCbFn g_orig_nav_status = NULL;
static NavTurnCbFn   g_orig_nav_turn   = NULL;
static NavDistCbFn   g_orig_nav_dist   = NULL;
static int g_nav_dummy_installed = 0;
static pthread_mutex_t g_nav_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_nav_fd = -1;

/* Crash-proof dummy INavigationStatusServiceCB (zero hardcoded offsets).
 * Stock AppProjection never calls setInstanceINavigationStatusServiceCB, leaving
 * CAndroidAutoMain::mEnableNavigationStatusService == 0 so NavigationStatusService is omitted
 * from ServiceDiscoveryResponse. Passing this dummy instance enables the service and gives
 * CEventThread::handleOptionCallbackEvent a valid vtable if it ever dispatches to mNavStatusCB. */
static void aaw_dummy_nav_cb_noop(void) {}
static void *const g_dummy_nav_cb_vtable[8] = {
	(void *)aaw_dummy_nav_cb_noop, (void *)aaw_dummy_nav_cb_noop,
	(void *)aaw_dummy_nav_cb_noop, (void *)aaw_dummy_nav_cb_noop,
	(void *)aaw_dummy_nav_cb_noop, (void *)aaw_dummy_nav_cb_noop,
	(void *)aaw_dummy_nav_cb_noop, (void *)aaw_dummy_nav_cb_noop,
};
typedef struct {
	void *const *vptr;
} DummyNavServiceCb;
static const DummyNavServiceCb g_dummy_nav_cb = { g_dummy_nav_cb_vtable };

static void enable_nav_status_service(void *aa_main)
{
	if (!aa_main) return;
	typedef void (*SetNavCbFn)(void *, void *);
	static SetNavCbFn set_nav_cb = NULL;
	SetNavCbFn fn = __atomic_load_n(&set_nav_cb, __ATOMIC_ACQUIRE);
	if (!fn) {
		fn = (SetNavCbFn)dlsym(RTLD_DEFAULT,
			"_ZN16CAndroidAutoMain37setInstanceINavigationStatusServiceCBEP26INavigationStatusServiceCB");
		if (fn) __atomic_store_n(&set_nav_cb, fn, __ATOMIC_RELEASE);
	}
	if (!fn) return;
	__atomic_store_n(&g_nav_dummy_installed, 1, __ATOMIC_RELEASE);
	fn(aa_main, (void *)&g_dummy_nav_cb);
	static int logged = 0;
	if (!__atomic_exchange_n(&logged, 1, __ATOMIC_ACQ_REL)) {
		cpaac_log_ext("aaw-nav: enabled NavigationStatusService in ServiceDiscoveryResponse");
	}
}

static void aaw_nav_send(const char *msg, size_t len)
{
	if (!msg || len == 0) return;
	struct sockaddr_un sa;
	memset(&sa, 0, sizeof(sa));
	sa.sun_family = AF_UNIX;
	snprintf(sa.sun_path, sizeof(sa.sun_path), "%s", AAW_NAV_SOCK);

	pthread_mutex_lock(&g_nav_mu);
	if (g_nav_fd < 0) {
		g_nav_fd = socket(AF_UNIX, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
		if (g_nav_fd >= 0) {
			(void)fsetxattr(g_nav_fd, "security.SMACK64IPIN", "*", 1, 0);
			(void)fsetxattr(g_nav_fd, "security.SMACK64IPOUT", "@", 1, 0);
		}
	}
	if (g_nav_fd >= 0) {
		(void)sendto(g_nav_fd, msg, len, MSG_DONTWAIT | MSG_NOSIGNAL,
			     (const struct sockaddr *)&sa, sizeof(sa));
	}
	pthread_mutex_unlock(&g_nav_mu);
}

static void aaw_nav_status_cb(void *self, int status)
{
	char pkt[48];
	int n = snprintf(pkt, sizeof(pkt), "S\t%d\n", status);
	if (n > 0) aaw_nav_send(pkt, (size_t)n);
	cpaac_log_ext("aaw-nav: status=%d", status);
	if (!__atomic_load_n(&g_nav_dummy_installed, __ATOMIC_ACQUIRE)) {
		NavStatusCbFn orig = __atomic_load_n(&g_orig_nav_status, __ATOMIC_ACQUIRE);
		if (orig) orig(self, status);
	}
}

static void aaw_nav_turn_cb(void *self, const CxxString *road, int turn_side, int event,
			    const CxxString *image, int turn_angle, int turn_number)
{
	char clean_road[192];
	size_t rlen = (road && road->ptr && road->len > 0) ? road->len : 0;
	if (rlen >= sizeof(clean_road)) rlen = sizeof(clean_road) - 1;
	for (size_t i = 0; i < rlen; i++) {
		char c = road->ptr[i];
		clean_road[i] = (c == '\t' || c == '\r' || c == '\n' || c == '\0') ? ' ' : c;
	}
	clean_road[rlen] = '\0';

	char pkt[320];
	int n = snprintf(pkt, sizeof(pkt), "T\t%d\t%d\t%d\t%d\t%s\n",
			 turn_side, event, turn_angle, turn_number, clean_road);
	if (n > 0) {
		size_t plen = (size_t)n < sizeof(pkt) ? (size_t)n : sizeof(pkt) - 1;
		aaw_nav_send(pkt, plen);
	}
	cpaac_log_ext("aaw-nav: turn event=%d side=%d angle=%d num=%d road='%s'",
		      event, turn_side, turn_angle, turn_number, clean_road);
	if (!__atomic_load_n(&g_nav_dummy_installed, __ATOMIC_ACQUIRE)) {
		NavTurnCbFn orig = __atomic_load_n(&g_orig_nav_turn, __ATOMIC_ACQUIRE);
		if (orig) orig(self, road, turn_side, event, image, turn_angle, turn_number);
	}
}

static void aaw_nav_dist_cb(void *self, int dist_m, int time_s, int disp_e3, int unit)
{
	char pkt[128];
	int n = snprintf(pkt, sizeof(pkt), "D\t%d\t%d\t%d\t%d\n",
			 dist_m, time_s, disp_e3, unit);
	if (n > 0) aaw_nav_send(pkt, (size_t)n);
	if (!__atomic_load_n(&g_nav_dummy_installed, __ATOMIC_ACQUIRE)) {
		NavDistCbFn orig = __atomic_load_n(&g_orig_nav_dist, __ATOMIC_ACQUIRE);
		if (orig) orig(self, dist_m, time_s, disp_e3, unit);
	}
}

static void install_nav_vtable_hooks(void)
{
	static int installed = 0;
	if (__atomic_load_n(&installed, __ATOMIC_ACQUIRE)) return;

	void **vtv = (void **)dlsym(RTLD_DEFAULT, "_ZTV24NavigationStatusCallback");
	void *fn_st = dlsym(RTLD_DEFAULT, "_ZN24NavigationStatusCallback24navigationStatusCallbackEi");
	void *fn_tn = dlsym(RTLD_DEFAULT, "_ZN24NavigationStatusCallback26navigationNextTurnCallbackERKNSt7__cxx1112basic_stringIcSt11char_traitsIcESaIcEEEiiS7_ii");
	void *fn_ds = dlsym(RTLD_DEFAULT, "_ZN24NavigationStatusCallback34navigationNextTurnDistanceCallbackEiii45NavigationNextTurnDistanceEvent_DistanceUnits");
	if (!vtv || !fn_st || !fn_tn || !fn_ds) {
		cpaac_log_ext("aaw-nav: NavigationStatusCallback symbols unavailable (vtv=%p st=%p tn=%p ds=%p)",
			      (void *)vtv, fn_st, fn_tn, fn_ds);
		return;
	}
	if (vtv[4] != fn_st || vtv[5] != fn_tn || vtv[6] != fn_ds) {
		cpaac_log_ext("aaw-nav: vtable layout mismatch ([4]=%p [5]=%p [6]=%p) - left stock",
			      vtv[4], vtv[5], vtv[6]);
		return;
	}

	long psize = sysconf(_SC_PAGESIZE);
	if (psize <= 0) psize = 4096;
	uintptr_t mask = ~(uintptr_t)(psize - 1);
	uintptr_t p0 = (uintptr_t)&vtv[4] & mask;
	uintptr_t p1 = ((uintptr_t)(&vtv[7]) + (uintptr_t)psize - 1) & mask;
	if (mprotect((void *)p0, (size_t)(p1 - p0), PROT_READ | PROT_WRITE) != 0) {
		cpaac_log_ext("aaw-nav: mprotect RW failed (errno=%d)", errno);
		return;
	}
	__atomic_store_n(&g_orig_nav_status, (NavStatusCbFn)fn_st, __ATOMIC_RELEASE);
	__atomic_store_n(&g_orig_nav_turn,   (NavTurnCbFn)fn_tn,   __ATOMIC_RELEASE);
	__atomic_store_n(&g_orig_nav_dist,   (NavDistCbFn)fn_ds,   __ATOMIC_RELEASE);
	vtv[4] = (void *)aaw_nav_status_cb;
	vtv[5] = (void *)aaw_nav_turn_cb;
	vtv[6] = (void *)aaw_nav_dist_cb;
	(void)mprotect((void *)p0, (size_t)(p1 - p0), PROT_READ);
	__atomic_store_n(&installed, 1, __ATOMIC_RELEASE);
	cpaac_log_ext("aaw-nav: hooked NavigationStatusCallback vtable for Wireless AA Cluster/HUD TBT");
}

/* Purge any active/stale TCP :5288 client + server and DeviceListManager entries (both by the
 * phone's real mDeviceId and by the /dev/pts/N rfcommSocketPath) so isPossibleWirelessStart()
 * always returns true on the very next reconnect or CP->AA switch-back. */
static void reset_aa_dlm_and_tcp(const AawSyms *syms, void *aa_main, const char *rfcomm_path, int wait_gal_stop)
{
	int tfd = __atomic_exchange_n(&g_aa_tcp_fd, -1, __ATOMIC_ACQ_REL);
	if (tfd >= 0) {
		struct sockaddr_storage local, peer;
		socklen_t llen = sizeof(local), plen = sizeof(peer);
		int stype = 0;
		socklen_t slen = sizeof(stype);
		if (getsockname(tfd, (struct sockaddr *)&local, &llen) == 0 &&
		    (local.ss_family == AF_INET || local.ss_family == AF_INET6) &&
		    getsockopt(tfd, SOL_SOCKET, SO_TYPE, &stype, &slen) == 0 &&
		    stype == SOCK_STREAM &&
		    getpeername(tfd, (struct sockaddr *)&peer, &plen) == 0) {
			(void)shutdown(tfd, SHUT_RDWR);
		}
	}

	int have_path = (rfcomm_path && rfcomm_path[0] != '\0');
	CxxString path_cxx;
	if (have_path) {
		cxx_str_init(syms, &path_cxx, rfcomm_path);
		if (syms->close_bt_conn) {
			syms->close_bt_conn(aa_main, &path_cxx);
		}
	}

	void *dm = get_device_manager(aa_main, syms->p_dm_cb);
	if (dm) {
		/* Wait up to 2.5 s for GAL's reader thread to notice SHUT_RDWR / ByeBye and run
		 * DeviceManager::disconnectDevice() BEFORE we clear DeviceListManager; otherwise
		 * disconnectDevice() sees an empty connectedDeviceId and skips setDeviceType(NONE=2). */
		if (wait_gal_stop) {
			for (int w = 0; w < 125; w++) {
				int est_now = (syms->is_aap_est && syms->is_aap_est(aa_main) != 0);
				int dt_now = syms->get_dev_type ? syms->get_dev_type(dm) : AA_DEV_TYPE_NONE;
				if (!est_now && dt_now != AA_DEV_TYPE_WIFI) break;
				usleep(20000);
			}
		}
		if (syms->close_tcp_conn && *(void **)((char *)dm + 0x30) != NULL) {
			syms->close_tcp_conn(dm, 1);
		}
		void *dlm = *(void **)((char *)dm + 0x40);
		char saved_dev_id[128] = "";
		if (dlm && syms->get_conn_dev_id) {
			const CxxString *cid = syms->get_conn_dev_id(dlm);
			if (cid && cid->ptr && cid->len > 0 && cid->len < sizeof(saved_dev_id)) {
				memcpy(saved_dev_id, cid->ptr, cid->len);
				saved_dev_id[cid->len] = '\0';
			}
		}
		if (saved_dev_id[0] != '\0') {
			CxxString id_cxx;
			cxx_str_init(syms, &id_cxx, saved_dev_id);
			if (syms->clear_dlm) syms->clear_dlm(dm, &id_cxx, 0);
			if (dlm && syms->remove_dev_id) syms->remove_dev_id(dlm, &id_cxx);
			cxx_str_destroy(syms, &id_cxx);
		} else if (have_path && syms->clear_dlm) {
			syms->clear_dlm(dm, &path_cxx, 0);
		}
		if (dlm && syms->remove_dev_rfcomm && have_path) {
			syms->remove_dev_rfcomm(dlm, &path_cxx);
		}
		/* Guarantee mDeviceType is restored from WIFI(1) to NONE(2) so subsequent Wireless AA
		 * (:5288 setAcquirementDeviceType(1)) and physical Wired USB AA (setAcquirementDeviceType(0))
		 * can never wedge on getDeviceType() != DEVICE_TYPE_NONE(2). Never overwrite USB(0). */
		if (syms->get_dev_type && syms->set_dev_type &&
		    syms->get_dev_type(dm) == AA_DEV_TYPE_WIFI) {
			cpaac_log_ext("aaw: resetting stale DeviceManager mDeviceType WIFI(1) -> NONE(2)");
			syms->set_dev_type(dm, AA_DEV_TYPE_NONE);
		}
	}

	if (have_path) {
		cxx_str_destroy(syms, &path_cxx);
	}
	aaw_nav_send("S\t0\n", 4);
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
	int had_est = *was_established;
	reset_aa_dlm_and_tcp(syms, aa_main, pty_path, had_est);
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

static int force_teardown_aa(const AawSyms *syms, void *aa_main,
			     int *rfcomm_fd, int *pty_m, char *pty_path, size_t pty_path_cap,
			     int *was_established, double *handover_deadline_ms,
			     FwdBuf *pty_to_bt, FwdBuf *bt_to_pty)
{
	int est = (syms->is_aap_est && syms->is_aap_est(aa_main) != 0);
	int tracked_fd = __atomic_load_n(&g_aa_tcp_fd, __ATOMIC_ACQUIRE);
	void *dm = get_device_manager(aa_main, syms->p_dm_cb);
	void *dlm = dm ? *(void **)((char *)dm + 0x40) : NULL;
	const CxxString *cid = (dlm && syms->get_conn_dev_id) ? syms->get_conn_dev_id(dlm) : NULL;
	int have_dlm_id = (cid && cid->ptr && cid->len > 0);
	if (!est && !*was_established && *pty_m < 0 && *rfcomm_fd < 0 && tracked_fd < 0 && !have_dlm_id) {
		unlink(AAW_ACTIVE_FILE);
		return 0;
	}

	cpaac_log_ext("aaw: force_teardown_aa (est=%d was_est=%d pty=%d rfcomm=%d tcp_fd=%d dlm_id=%d)",
		      est, *was_established, *pty_m, *rfcomm_fd, tracked_fd, have_dlm_id);

	if (est && syms->req_byebye) {
		syms->req_byebye(aa_main, 2 /* DEVICE_SWITCH */);
		for (int w = 0; w < 6; w++) {
			usleep(20000);
			if (!syms->is_aap_est || !syms->is_aap_est(aa_main)) {
				est = 0;
				break;
			}
		}
	}

	*was_established = 1;
	teardown_pty(syms, aa_main, rfcomm_fd, pty_m, pty_path, pty_path_cap,
		     was_established, handover_deadline_ms, pty_to_bt, bt_to_pty);

	if (syms->is_aap_est) {
		for (int w = 0; w < 50 && syms->is_aap_est(aa_main) != 0; w++) {
			usleep(20000);
		}
	}
	if (dm && syms->get_dev_type && syms->set_dev_type &&
	    (!syms->is_aap_est || !syms->is_aap_est(aa_main)) &&
	    syms->get_dev_type(dm) == AA_DEV_TYPE_WIFI) {
		syms->set_dev_type(dm, AA_DEV_TYPE_NONE);
	}
	unlink(AAW_ACTIVE_FILE);
	return 1;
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

/* ---- setsockopt / accept / accept4 interposers: unleash 6 MB Linux TCP autotuning + WMM AC_VI QoS ---- */
typedef int (*SetsockoptFn)(int, int, int, const void *, socklen_t);

static SetsockoptFn real_setsockopt_fn(void)
{
	static SetsockoptFn real = NULL;
	SetsockoptFn fn = __atomic_load_n(&real, __ATOMIC_ACQUIRE);
	if (!fn) {
		fn = (SetsockoptFn)dlsym(RTLD_NEXT, "setsockopt");
		if (fn) __atomic_store_n(&real, fn, __ATOMIC_RELEASE);
	}
	return fn;
}

static void apply_aa_tcp_tuning(SetsockoptFn fn, int fd, int family)
{
	int one = 1;
	(void)fn(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
#ifdef TCP_QUICKACK
	(void)fn(fd, IPPROTO_TCP, TCP_QUICKACK, &one, sizeof(one));
#endif
	int prio = 5;
	(void)fn(fd, SOL_SOCKET, SO_PRIORITY, &prio, sizeof(prio));
	int tos = 0x88;
	if (family == AF_INET6) {
		(void)fn(fd, IPPROTO_IPV6, IPV6_TCLASS, &tos, sizeof(tos));
	} else {
		(void)fn(fd, IPPROTO_IP, IP_TOS, &tos, sizeof(tos));
	}
}

static void tune_accepted_aa_client(int cfd)
{
	if (cfd < 0 || !__atomic_load_n(&g_aaw_hooks_active, __ATOMIC_ACQUIRE) ||
	    access(AAW_OFF_FLAG, F_OK) == 0) {
		return;
	}
	int saved_errno = errno;
	struct sockaddr_storage local;
	socklen_t llen = sizeof(local);
	if (getsockname(cfd, (struct sockaddr *)&local, &llen) == 0 &&
	    (local.ss_family == AF_INET || local.ss_family == AF_INET6)) {
		uint16_t lport = (local.ss_family == AF_INET)
			? ntohs(((struct sockaddr_in *)&local)->sin_port)
			: ntohs(((struct sockaddr_in6 *)&local)->sin6_port);
		if (lport == 5288) {
			SetsockoptFn fn = real_setsockopt_fn();
			if (fn) apply_aa_tcp_tuning(fn, cfd, local.ss_family);
			__atomic_store_n(&g_aa_tcp_fd, cfd, __ATOMIC_RELEASE);
			__atomic_store_n(&g_aa_tcp_accept_ms, (uint64_t)aaw_mono_ms(), __ATOMIC_RELEASE);
			__atomic_add_fetch(&g_aa_tcp_accept_gen, 1, __ATOMIC_ACQ_REL);
			cpaac_log_ext("aaw: accepted :5288 client fd=%d (TCP_NODELAY + TCP_QUICKACK + WMM AC_VI)", cfd);
		}
	}
	errno = saved_errno;
}

__attribute__((visibility("default")))
int setsockopt(int fd, int level, int optname, const void *optval, socklen_t optlen)
{
	SetsockoptFn fn = real_setsockopt_fn();
	if (!fn) {
		errno = ENOSYS;
		return -1;
	}

	if (__atomic_load_n(&g_aaw_hooks_active, __ATOMIC_ACQUIRE) &&
	    level == SOL_SOCKET && optname == SO_RCVBUF &&
	    optval && optlen >= (socklen_t)sizeof(int) &&
	    access(AAW_OFF_FLAG, F_OK) != 0 &&
	    access(CPAAC_RUNDIR "/aa.stock_rcvbuf", F_OK) != 0) {
		int req = *(const int *)optval;
		if (req > 0 && req < 262144) {
			struct sockaddr_storage local;
			socklen_t llen = sizeof(local);
			int stype = 0;
			socklen_t slen = sizeof(stype);
			if (getsockname(fd, (struct sockaddr *)&local, &llen) == 0 &&
			    (local.ss_family == AF_INET || local.ss_family == AF_INET6) &&
			    getsockopt(fd, SOL_SOCKET, SO_TYPE, &stype, &slen) == 0 &&
			    stype == SOCK_STREAM) {
				struct sockaddr_storage peer;
				socklen_t plen = sizeof(peer);
				int is_client = (getpeername(fd, (struct sockaddr *)&peer, &plen) == 0);
				uint16_t lport = (local.ss_family == AF_INET)
					? ntohs(((struct sockaddr_in *)&local)->sin_port)
					: ntohs(((struct sockaddr_in6 *)&local)->sin6_port);
				if (is_client && lport == 5288) {
					__atomic_store_n(&g_aa_tcp_fd, fd, __ATOMIC_RELEASE);
				}
				apply_aa_tcp_tuning(fn, fd, local.ss_family);
				cpaac_log_ext("aaw: unlocked 6MB tcp_rmem autotuning + WMM AC_VI QoS on fd=%d (skipped %d B SO_RCVBUF lock, client=%d)",
					      fd, req, is_client);
				return 0;
			}
		}
	}

	return fn(fd, level, optname, optval, optlen);
}

__attribute__((visibility("default")))
int accept(int sockfd, struct sockaddr *addr, socklen_t *addrlen)
{
	typedef int (*AcceptFn)(int, struct sockaddr *, socklen_t *);
	static AcceptFn real = NULL;
	AcceptFn fn = __atomic_load_n(&real, __ATOMIC_ACQUIRE);
	if (!fn) {
		fn = (AcceptFn)dlsym(RTLD_NEXT, "accept");
		if (fn) __atomic_store_n(&real, fn, __ATOMIC_RELEASE);
	}
	if (!fn) {
		errno = ENOSYS;
		return -1;
	}
	int cfd = fn(sockfd, addr, addrlen);
	if (cfd >= 0) tune_accepted_aa_client(cfd);
	return cfd;
}

__attribute__((visibility("default")))
int accept4(int sockfd, struct sockaddr *addr, socklen_t *addrlen, int flags)
{
	typedef int (*Accept4Fn)(int, struct sockaddr *, socklen_t *, int);
	static Accept4Fn real = NULL;
	Accept4Fn fn = __atomic_load_n(&real, __ATOMIC_ACQUIRE);
	if (!fn) {
		fn = (Accept4Fn)dlsym(RTLD_NEXT, "accept4");
		if (fn) __atomic_store_n(&real, fn, __ATOMIC_RELEASE);
	}
	if (!fn) {
		errno = ENOSYS;
		return -1;
	}
	int cfd = fn(sockfd, addr, addrlen, flags);
	if (cfd >= 0) tune_accepted_aa_client(cfd);
	return cfd;
}

/* ---- LinuxVideoSinkBase::addSupportedConfigurations PLT interposer ---- */
__attribute__((visibility("default")))
void _ZN18LinuxVideoSinkBase26addSupportedConfigurationsEiRKSt6vectorI10ScreenInfoSaIS1_EE(
	void *self, int max_unacked, const void *screens)
{
	typedef void (*AddSupCfgFn)(void *, int, const void *);
	static AddSupCfgFn real = NULL;
	AddSupCfgFn fn = __atomic_load_n(&real, __ATOMIC_ACQUIRE);
	if (!fn) {
		fn = (AddSupCfgFn)dlsym(RTLD_NEXT,
			"_ZN18LinuxVideoSinkBase26addSupportedConfigurationsEiRKSt6vectorI10ScreenInfoSaIS1_EE");
		if (fn) __atomic_store_n(&real, fn, __ATOMIC_RELEASE);
	}
	if (!fn) return;

	if (__atomic_load_n(&g_aaw_hooks_active, __ATOMIC_ACQUIRE) &&
	    access(AAW_OFF_FLAG, F_OK) != 0 &&
	    access(CPAAC_RUNDIR "/aa.stock_unacked", F_OK) != 0 &&
	    max_unacked > 0 && max_unacked < 8) {
		cpaac_log_ext("aaw: increased VideoSink maxUnacked %d -> 8 for 60 FPS Wi-Fi streaming", max_unacked);
		max_unacked = 8;
	}
	fn(self, max_unacked, screens);
}

/* ---- CAndroidAutoMain::initOptionalServices PLT interposer ---- */
__attribute__((visibility("default")))
unsigned char _ZN16CAndroidAutoMain20initOptionalServicesEPh(void *aa_main, unsigned char *next_chan_id)
{
	typedef unsigned char (*InitOptSvcFn)(void *, unsigned char *);
	static InitOptSvcFn real = NULL;
	InitOptSvcFn fn = __atomic_load_n(&real, __ATOMIC_ACQUIRE);
	if (!fn) {
		fn = (InitOptSvcFn)dlsym(RTLD_NEXT, "_ZN16CAndroidAutoMain20initOptionalServicesEPh");
		if (fn) __atomic_store_n(&real, fn, __ATOMIC_RELEASE);
	}
	if (!fn) return 0;

	if (__atomic_load_n(&g_aaw_hooks_active, __ATOMIC_ACQUIRE) &&
	    access(AAW_OFF_FLAG, F_OK) != 0 &&
	    access(CPAAC_RUNDIR "/aa.no_tbt", F_OK) != 0 &&
	    aa_main != NULL) {
		install_nav_vtable_hooks();
		enable_nav_status_service(aa_main);
	}
	return fn(aa_main, next_chan_id);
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
	syms.set_dev_type    = (SetDevTypeFn)dlsym(RTLD_DEFAULT, "_ZN13DeviceManager13setDeviceTypeE10DeviceType");
	syms.clear_dlm       = (ClearDlmFn)dlsym(RTLD_DEFAULT, "_ZN13DeviceManager22clearDeviceListManagerERKNSt7__cxx1112basic_stringIcSt11char_traitsIcESaIcEEEb");
	syms.get_conn_dev_id   = (GetConnDevIdFn)dlsym(RTLD_DEFAULT, "_ZN17DeviceListManager20getConnectedDeviceIdB5cxx11Ev");
	syms.remove_dev_id     = (RemoveDevFn)dlsym(RTLD_DEFAULT, "_ZN17DeviceListManager28removeDeviceInfoWithDeviceIdERKNSt7__cxx1112basic_stringIcSt11char_traitsIcESaIcEEE");
	syms.remove_dev_rfcomm = (RemoveDevFn)dlsym(RTLD_DEFAULT, "_ZN17DeviceListManager36removeDeviceInfoWithRfcommSocketPathERKNSt7__cxx1112basic_stringIcSt11char_traitsIcESaIcEEE");
	syms.req_byebye      = (ReqByeByeFn)dlsym(RTLD_DEFAULT, "_ZN16CAndroidAutoMain20requestByeByeMessageEi");
	syms.invoke_method   = (InvokeMethodFn)dlsym(RTLD_DEFAULT, "_ZN11QMetaObject12invokeMethodEP7QObjectPKcN2Qt14ConnectionTypeE22QGenericReturnArgument16QGenericArgumentS7_S7_S7_S7_S7_S7_S7_S7_S7_");
	syms.cxx_str_replace = (CxxStrReplaceFn)dlsym(RTLD_DEFAULT, "_ZNSt7__cxx1112basic_stringIcSt11char_traitsIcESaIcEE10_M_replaceEmmPKcm");
	syms.cxx_delete      = (CxxDeleteFn)dlsym(RTLD_DEFAULT, "_ZdlPv");

	if (!syms.p_aa_main || !syms.set_wifi_info || !syms.cxx_str_replace || !syms.cxx_delete) {
		cpaac_log_ext("aaw: missing critical symbols (mAAMain=%p setWifiInfo=%p strReplace=%p delete=%p) - exiting",
			      (void *)syms.p_aa_main, (void *)syms.set_wifi_info,
			      (void *)syms.cxx_str_replace, (void *)syms.cxx_delete);
		return NULL;
	}

	install_nav_vtable_hooks();

	/* Wait up to 30 s for CAndroidAutoMain* to be initialized. */
	void *aa_main = NULL;
	int invoke_count = 0;
	double first_invoke_ms = 0.0;
	for (int i = 0; i < 1200; i++) {
		aa_main = *syms.p_aa_main;
		if (aa_main) break;

		void *caap = __atomic_load_n(&g_caap_ctrl, __ATOMIC_ACQUIRE);
		if (caap && syms.invoke_method) {
			double now = aaw_mono_ms();
			if (invoke_count == 0 || (invoke_count == 1 && (now - first_invoke_ms) >= 3000.0)) {
				if (invoke_count == 0) {
					usleep(40000); /* let CAAPCtrl::CAAPCtrl() finish & QCoreApplication::exec() start */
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
		usleep(25000);
	}

	if (!aa_main) {
		cpaac_log_ext("aaw: timed out waiting for CAndroidAutoMain (30 s) - exiting");
		return NULL;
	}

	if (syms.set_aa_setting) syms.set_aa_setting(aa_main, 1);
	if (access(CPAAC_RUNDIR "/aa.no_tbt", F_OK) != 0) {
		enable_nav_status_service(aa_main);
	}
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
	(void)setxattr(AAW_SOCK_PATH, "security.SMACK64", "*", 1, 0);
	(void)fsetxattr(srv_fd, "security.SMACK64IPIN", "*", 1, 0);
	(void)fsetxattr(srv_fd, "security.SMACK64IPOUT", "@", 1, 0);
	if (listen(srv_fd, 4) != 0) {
		cpaac_log_ext("aaw: listen(%s) failed: errno=%d", AAW_SOCK_PATH, errno);
		close(srv_fd);
		return NULL;
	}

	unlink(AAW_CTRL_SOCK);
	int ctrl_fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
	if (ctrl_fd >= 0) {
		struct sockaddr_un csa;
		memset(&csa, 0, sizeof(csa));
		csa.sun_family = AF_UNIX;
		snprintf(csa.sun_path, sizeof(csa.sun_path), "%s", AAW_CTRL_SOCK);
		if (bind(ctrl_fd, (struct sockaddr *)&csa, sizeof(csa)) == 0 && listen(ctrl_fd, 4) == 0) {
			(void)chmod(AAW_CTRL_SOCK, 0666);
			(void)setxattr(AAW_CTRL_SOCK, "security.SMACK64", "*", 1, 0);
			(void)fsetxattr(ctrl_fd, "security.SMACK64IPIN", "*", 1, 0);
			(void)fsetxattr(ctrl_fd, "security.SMACK64IPOUT", "@", 1, 0);
		} else {
			cpaac_log_ext("aaw: ctrl socket %s setup failed: errno=%d", AAW_CTRL_SOCK, errno);
			close(ctrl_fd);
			ctrl_fd = -1;
		}
	}

	char ready_buf[64];
	snprintf(ready_buf, sizeof(ready_buf), "pid=%d\n", (int)getpid());
	write_status_file(AAW_READY_FILE, ready_buf);

	int rfcomm_fd = -1;
	int pty_m = -1;
	char pty_path[128] = "";
	int was_established = 0;
	double handover_deadline_ms = 0.0;
	double session_start_ms = 0.0;
	uint64_t session_accept_gen = 0;
	FwdBuf pty_to_bt = { {0}, 0, 0 };
	FwdBuf bt_to_pty = { {0}, 0, 0 };

	for (;;) {
		struct pollfd pfds[4];
		int nfds = 0;
		int idx_srv = -1, idx_ctrl = -1, idx_rf = -1, idx_pty = -1;

		idx_srv = nfds++;
		pfds[idx_srv].fd = srv_fd;
		pfds[idx_srv].events = POLLIN;
		pfds[idx_srv].revents = 0;

		if (ctrl_fd >= 0) {
			idx_ctrl = nfds++;
			pfds[idx_ctrl].fd = ctrl_fd;
			pfds[idx_ctrl].events = POLLIN;
			pfds[idx_ctrl].revents = 0;
		}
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

		int pr = poll(pfds, (nfds_t)nfds, pty_m >= 0 ? 100 : 500);
		if (pr < 0 && errno == EINTR) continue;

		/* 0. Handle control socket (AAW_CTRL_SOCK) commands */
		if (pr > 0 && idx_ctrl >= 0 && (pfds[idx_ctrl].revents & POLLIN)) {
			int cfd = accept4(ctrl_fd, NULL, NULL, SOCK_CLOEXEC);
			if (cfd >= 0) {
				char cmd[64] = "";
				struct pollfd cp = { cfd, POLLIN, 0 };
				if (poll(&cp, 1, 200) > 0) {
					ssize_t n = read(cfd, cmd, sizeof(cmd) - 1);
					if (n > 0) cmd[n] = '\0';
				}
				if (strstr(cmd, "DISCONNECT") != NULL || cmd[0] == '\0') {
					(void)force_teardown_aa(&syms, aa_main, &rfcomm_fd, &pty_m, pty_path, sizeof(pty_path),
								&was_established, &handover_deadline_ms, &pty_to_bt, &bt_to_pty);
				}
				(void)!write(cfd, "OK\n", 3);
				close(cfd);
			}
			continue;
		}

		/* 1. Accept new RFCOMM bridge connection from iap2bt */
		if (pr > 0 && idx_srv >= 0 && (pfds[idx_srv].revents & POLLIN)) {
			int cfd = accept4(srv_fd, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC);
			if (cfd >= 0) {
				/* Tear down any active Wireless CarPlay session before starting AA */
				(void)cpaac_teardown_wireless_session();

				/* Open the new PTY before tearing down the old one so devpts allocates
				 * a distinct /dev/pts/N and never collides with an old deviceId entry. */
				char new_path[128] = "";
				int new_pty = open_raw_pty(new_path, sizeof(new_path));
				if (new_pty < 0) {
					close(cfd);
				} else {
					if (pty_m >= 0 || rfcomm_fd >= 0 ||
					    (syms.is_aap_est && syms.is_aap_est(aa_main) != 0)) {
						cpaac_log_ext("aaw: new RFCOMM connection - tearing down previous AA session");
						(void)force_teardown_aa(&syms, aa_main, &rfcomm_fd, &pty_m, pty_path, sizeof(pty_path),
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
						for (int w = 0; w < 375; w++) {
							usleep(40000);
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
						for (int w = 0; w < 50 && syms.get_dev_type(dm) == AA_DEV_TYPE_WIFI && !syms.is_aap_est(aa_main); w++) {
							usleep(20000);
						}
					}
					/* Ensure no stale mDeviceId / TCP / mDeviceType=WIFI(1) state lingers before setWifiConnectionInfo */
					if (dm) {
						void *dlm = *(void **)((char *)dm + 0x40);
						const CxxString *cid = (dlm && syms.get_conn_dev_id) ? syms.get_conn_dev_id(dlm) : NULL;
						if (cid && cid->ptr && cid->len > 0 && cid->len < 128) {
							char stale_id[128];
							memcpy(stale_id, cid->ptr, cid->len);
							stale_id[cid->len] = '\0';
							cpaac_log_ext("aaw: clearing stale DeviceListManager connectedDeviceId='%s' before WPP start", stale_id);
							if (syms.close_tcp_conn && *(void **)((char *)dm + 0x30) != NULL) {
								syms.close_tcp_conn(dm, 1);
							}
							CxxString id_cxx;
							cxx_str_init(&syms, &id_cxx, stale_id);
							if (syms.clear_dlm) syms.clear_dlm(dm, &id_cxx, 0);
							if (syms.remove_dev_id) syms.remove_dev_id(dlm, &id_cxx);
							cxx_str_destroy(&syms, &id_cxx);
						}
						if (syms.get_dev_type && syms.set_dev_type &&
						    (!syms.is_aap_est || !syms.is_aap_est(aa_main)) &&
						    syms.get_dev_type(dm) == AA_DEV_TYPE_WIFI) {
							cpaac_log_ext("aaw: clearing stale DeviceManager mDeviceType WIFI(1) -> NONE(2) before WPP start");
							syms.set_dev_type(dm, AA_DEV_TYPE_NONE);
						}
					}

					session_start_ms = aaw_mono_ms();
					session_accept_gen = __atomic_load_n(&g_aa_tcp_accept_gen, __ATOMIC_ACQUIRE);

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
			double now_ms = aaw_mono_ms();
			uint64_t cur_accept_gen = __atomic_load_n(&g_aa_tcp_accept_gen, __ATOMIC_ACQUIRE);
			uint64_t cur_accept_ms = __atomic_load_n(&g_aa_tcp_accept_ms, __ATOMIC_ACQUIRE);
			if (est && !was_established &&
			    (cur_accept_gen != session_accept_gen || (now_ms - session_start_ms) >= 1200.0)) {
				was_established = 1;
				handover_deadline_ms = 0.0;
				write_status_file(AAW_ACTIVE_FILE, "1\n");
				cpaac_log_ext("aaw: wireless Android Auto session ESTABLISHED (:5288)");
			} else if (!est && was_established) {
				cpaac_log_ext("aaw: wireless Android Auto session ENDED - resetting PTY");
				teardown_pty(&syms, aa_main, &rfcomm_fd, &pty_m, pty_path, sizeof(pty_path),
					     &was_established, &handover_deadline_ms, &pty_to_bt, &bt_to_pty);
			} else if (!est && !was_established && cur_accept_gen != session_accept_gen &&
				   cur_accept_ms > 0 && (now_ms - (double)cur_accept_ms) > 8000.0) {
				cpaac_log_ext("aaw: :5288 client accepted but AAP not established after 8 s - resetting wedged DeviceManager state");
				teardown_pty(&syms, aa_main, &rfcomm_fd, &pty_m, pty_path, sizeof(pty_path),
					     &was_established, &handover_deadline_ms, &pty_to_bt, &bt_to_pty);
			} else if (!est && rfcomm_fd < 0 && handover_deadline_ms > 0.0 &&
				   now_ms > handover_deadline_ms) {
				cpaac_log_ext("aaw: TCP :5288 handover timed out (45 s) - resetting PTY");
				teardown_pty(&syms, aa_main, &rfcomm_fd, &pty_m, pty_path, sizeof(pty_path),
					     &was_established, &handover_deadline_ms, &pty_to_bt, &bt_to_pty);
			}
		}
	}

	return NULL;
}

int aaw_force_disconnect(void)
{
	if (!__atomic_load_n(&g_aaw_hooks_active, __ATOMIC_ACQUIRE)) return 0;
	if (__atomic_load_n(&g_aaw_tid_valid, __ATOMIC_ACQUIRE) &&
	    pthread_equal(pthread_self(), g_aaw_tid)) {
		return 0;
	}
	int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
	if (fd < 0) return 0;
	struct sockaddr_un sa;
	memset(&sa, 0, sizeof(sa));
	sa.sun_family = AF_UNIX;
	snprintf(sa.sun_path, sizeof(sa.sun_path), "%s", AAW_CTRL_SOCK);
	if (connect(fd, (struct sockaddr *)&sa, sizeof(sa)) != 0) {
		close(fd);
		return 0;
	}
	(void)!write(fd, "DISCONNECT\n", 11);
	struct pollfd pf = { fd, POLLIN, 0 };
	int ok = 0;
	if (poll(&pf, 1, 600) > 0) {
		char reply[16] = "";
		ssize_t n = read(fd, reply, sizeof(reply) - 1);
		if (n > 0 && strncmp(reply, "OK", 2) == 0) ok = 1;
	}
	close(fd);
	return ok;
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

	__atomic_store_n(&g_aaw_hooks_active, 1, __ATOMIC_RELEASE);
	__atomic_store_n(&g_aaw_want_capture, 1, __ATOMIC_RELEASE);
	cpaac_log_ext("aaw: mode=%s - armed CAAPCtrl capture, TCP/VideoSink hooks, and starting controller thread", mode);

	pthread_t tid;
	pthread_attr_t attr;
	pthread_attr_init(&attr);
	pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
	if (pthread_create(&tid, &attr, aaw_thread, NULL) == 0) {
		g_aaw_tid = tid;
		__atomic_store_n(&g_aaw_tid_valid, 1, __ATOMIC_RELEASE);
	} else {
		cpaac_log_ext("aaw: pthread_create failed: errno=%d", errno);
	}
	pthread_attr_destroy(&attr);
}
