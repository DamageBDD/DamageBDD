; SPDX-License-Identifier: Apache-2.0
; Semi-implicit Euler update. Regenerate with python3 tests/emit_particles.py.
target triple = "nvptx64-nvidia-cuda"

declare i32 @llvm.nvvm.read.ptx.sreg.ctaid.x()
declare i32 @llvm.nvvm.read.ptx.sreg.ntid.x()
declare i32 @llvm.nvvm.read.ptx.sreg.tid.x()
declare float @llvm.fma.f32(float, float, float)

define ptx_kernel void @advance_particles(ptr addrspace(1) noalias %positions,
                                          ptr addrspace(1) noalias %velocities,
                                          i32 %count, float %dt, float %acceleration) {
entry:
  %group = call i32 @llvm.nvvm.read.ptx.sreg.ctaid.x()
  %size = call i32 @llvm.nvvm.read.ptx.sreg.ntid.x()
  %lane = call i32 @llvm.nvvm.read.ptx.sreg.tid.x()
  %base = mul i32 %group, %size
  %index = add i32 %base, %lane
  %active = icmp ult i32 %index, %count
  br i1 %active, label %update, label %done

update:
  %i = zext i32 %index to i64
  %vp = getelementptr float, ptr addrspace(1) %velocities, i64 %i
  %xp = getelementptr float, ptr addrspace(1) %positions, i64 %i
  %v = load float, ptr addrspace(1) %vp, align 4
  %x = load float, ptr addrspace(1) %xp, align 4
  %v1 = call float @llvm.fma.f32(float %acceleration, float %dt, float %v)
  %x1 = call float @llvm.fma.f32(float %v1, float %dt, float %x)
  store float %v1, ptr addrspace(1) %vp, align 4
  store float %x1, ptr addrspace(1) %xp, align 4
  br label %done

done:
  ret void
}
