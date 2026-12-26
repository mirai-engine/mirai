package mirai_physics

// The tasks and procedures that work in lanes, once more for the processors with AVX2 (Step.avx2). The compiler never fuses a
// product and a sum of lanes, so both give the same bits. What they call with lanes has to be inlined: a
// procedure without the feature takes them in other registers.
when ODIN_ARCH==.amd64 {
    @(private,enable_target_feature="avx2")
    solve_color_avx2_task :: proc(data:rawptr,first,last,worker:int) {solve_color_task(data,first,last,worker)}
    @(private,enable_target_feature="avx2")
    contacts_prepare_avx2_task :: proc(data:rawptr,first,last,worker:int) {contacts_prepare_task(data,first,last,worker)}
    @(private,enable_target_feature="avx2")
    contacts_store_avx2_task :: proc(data:rawptr,first,last,worker:int) {contacts_store_task(data,first,last,worker)}
    @(private,enable_target_feature="avx2")
    narrow_avx2_task :: proc(data:rawptr,first,last,worker:int) {narrow_task(data,first,last,worker)}
    @(private,enable_target_feature="avx2")
    integrate_velocities_avx2_task :: proc(data:rawptr,first,last,worker:int) {integrate_velocities_task(data,first,last,worker)}
    @(private,enable_target_feature="avx2")
    integrate_positions_avx2_task :: proc(data:rawptr,first,last,worker:int) {integrate_positions_task(data,first,last,worker)}
    @(private,enable_target_feature="avx2")
    solver_bodies_avx2_task :: proc(data:rawptr,first,last,worker:int) {solver_bodies_task(data,first,last,worker)}
    @(private,enable_target_feature="avx2")
    collide_hulls_avx2 :: proc "contextless" (m:^Local_Manifold,a,b:^Hull,xf:Transform,speculative:f32,cache:^Sat_Cache,exact:bool) -> f32 {
        return collide_hulls_lanes(m,a,b,xf,speculative,cache,exact)
    }
    @(private,enable_target_feature="avx2")
    joint_blocks_prepare_avx2_task :: proc(data:rawptr,first,last,worker:int) {joint_blocks_prepare_task(data,first,last,worker)}
} else {
    @(private) joint_blocks_prepare_avx2_task :: joint_blocks_prepare_task
    @(private) collide_hulls_avx2 :: collide_hulls_lanes
    @(private) solver_bodies_avx2_task :: solver_bodies_task
    @(private) integrate_positions_avx2_task :: integrate_positions_task
    @(private) integrate_velocities_avx2_task :: integrate_velocities_task
    @(private) narrow_avx2_task :: narrow_task
    @(private) solve_color_avx2_task :: solve_color_task
    @(private) contacts_prepare_avx2_task :: contacts_prepare_task
    @(private) contacts_store_avx2_task :: contacts_store_task
}
