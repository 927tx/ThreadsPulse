#pragma once
#include <string.h>

// Compare numeric identifiers without converting them to machine integers.
static inline int TPVersionPart(const char *p, size_t n, const char *q, size_t m) {
    int a = 1, b = 1;
    for (size_t i=0; i<n; ++i) if (p[i]<'0'||p[i]>'9') a=0;
    for (size_t i=0; i<m; ++i) if (q[i]<'0'||q[i]>'9') b=0;
    if (a!=b) return a ? -1 : 1;
    if (a) {
        while (n && *p=='0') { p++; n--; }
        while (m && *q=='0') { q++; m--; }
        if (n!=m) return n<m ? -1 : 1;
    }
    int c = memcmp(p,q,n<m?n:m);
    return c<0 ? -1 : c>0 ? 1 : n<m ? -1 : n>m ? 1 : 0;
}
static inline int TPVersionOrder(const char *a, const char *b) {
    if (!a || !b) return 0;
    for (int pre=0; pre<=1; pre++) {
        const char *delim = pre ? ".+" : ".-+";
        for (;;) {
            size_t n=strcspn(a,delim), m=strcspn(b,delim);
            int c=TPVersionPart(a,n,b,m);
            if (c) return c;
            a+=n; b+=m;
            if (*a!='.' && *b!='.') break;
            if (pre && (*a!='.' || *b!='.')) return *a=='.' ? 1 : -1;
            if (*a=='.') ++a;
            if (*b=='.') ++b;
        }
        if (pre) return 0;
        if (*a!='-' || *b!='-') return *a=='-' ? -1 : *b=='-' ? 1 : 0;
        ++a; ++b;
    }
    return 0;
}
