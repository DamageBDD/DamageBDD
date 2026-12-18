// SPDX-License-Identifier: Apache-2.0
#pragma once
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <stdbool.h>
#include <stdint.h>

static inline void digits(char *s,unsigned n) {
    for (int i=3;i>=0;i--) { s[i]='0'+n%10; n/=10; }
}
static inline int number(const char *s) {
    int n=0;
    for(int i=0;i<4;i++) {
        if(s[i]<'0'||s[i]>'9') return -1;
        n=n*10+s[i]-'0';
    }
    return n;
}
static inline void name_of(char *s,unsigned d,unsigned i,bool changed) {
    s[0]=changed && d%10==0 && i<1000 ? 'b':'a';
    digits(s+1,d); s[5]='-'; digits(s+6,i);
    memcpy(s+10,i%100 ? ".dat":".erl",5);
}
