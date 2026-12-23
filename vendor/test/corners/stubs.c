/* CoreUtils helpers CF-lite references on paths this test never takes (scripts/test-corners.sh) */
#include <stdlib.h>
#define STUB(n) void n(void) { abort(); }
STUB(SecondsToYMD_HMS) STUB(TextCompareNatural) STUB(TextToInt32) STUB(VASPrintF) STUB(YMD_HMStoSeconds)
STUB(latin1_to_utf8_copy) STUB(strncasestr) STUB(strnstr) STUB(utf8_decodestr_copy) STUB(utf8_encodestr_copy)
