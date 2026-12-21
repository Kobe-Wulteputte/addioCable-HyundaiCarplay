#ifndef AAWIRELESS_H
#define AAWIRELESS_H

#ifndef CPAAC_RUNDIR
#define CPAAC_RUNDIR "/run/iap2bt"
#endif

/* Helpers provided by cpaac.c */
void cpaac_log_ext(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
int cpaac_carplay_session_active(void);

/* Entry point called from cpaac.c constructor */
void aaw_init(const char *exe);

#endif /* AAWIRELESS_H */
