// SPDX-License-Identifier: Apache-2.0
#pragma once
// Internal helpers shared by the runtime and GL bridge. All return runtime
// status codes. A successful stream check includes context initialization.
int ecai_rt_init(void);
int ecai_rt_stream(void *stream);
int ecai_rt_result(int driver_status);
int cudaSetDevice(int device);
int cudaGetDevice(int *device);
