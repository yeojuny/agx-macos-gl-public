__kernel __attribute__((reqd_work_group_size(1,1,1)))
void affine(__global uint *result, uint input) { *result = input * 3u + 7u; }
