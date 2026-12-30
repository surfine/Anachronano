// SPDX-License-Identifier: MIT
static inline uint16_t lduw_le_p(const void*p){uint16_t v;memcpy(&v,p,2);return v;}
static inline uint32_t ldl_le_p(const void*p){uint32_t v;memcpy(&v,p,4);return v;}
static inline void stw_le_p(void*p,uint16_t v){memcpy(p,&v,2);}
static inline void stl_le_p(void*p,uint32_t v){memcpy(p,&v,4);}
#define cpu_to_le64(x) ((uint64_t)(x))
