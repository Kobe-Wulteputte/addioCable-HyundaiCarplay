#ifndef AAWIRELESS_H
#define AAWIRELESS_H

#ifndef CPAAC_RUNDIR
#define CPAAC_RUNDIR "/run/iap2bt"
#endif

#define CPAAC_CTRL_SOCK  CPAAC_RUNDIR "/cp_ctrl.sock"
#define AAW_CTRL_SOCK    CPAAC_RUNDIR "/aa_ctrl.sock"
#define AAW_NAV_SOCK     CPAAC_RUNDIR "/aa_nav.sock"

/* Helpers provided by cpaac.c */
void cpaac_log_ext(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
int cpaac_carplay_session_active(void);
int cpaac_teardown_wireless_session(void);
int cpaac_dual_nav_enabled(void);
int cpaac_resolve_night_mode(int sensor_night);
int cpaac_tune_rewrite_aa_key(unsigned int *keycode, int action);

/* Entry points provided by aawireless.c */
void aaw_init(const char *exe);
int aaw_force_disconnect(void);
void aaw_dual_nav_grant_aa_focus(void);
void aaw_poll_vehicle_gui_theme(void);
void aaw_ensure_tune_got_hook(void);
int aaw_media_key(int play, const char **why);

#endif /* AAWIRELESS_H */
