#+build amd64
#+private
package mirai_physics

// The tasks and procedures that work in lanes, once more for the processors with AVX2 (Step.avx2). The compiler
// never fuses a product and a sum of lanes, so both give the same bits. What they call with lanes has to be inlined:
// a procedure without the feature takes them in other registers.
@(enable_target_feature="avx2")
solve_color_avx2_task :: proc(data:rawptr,first,last,worker:int) {solve_color_task(data,first,last,worker)}
@(enable_target_feature="avx2")
contacts_prepare_avx2_task :: proc(data:rawptr,first,last,worker:int) {contacts_prepare_task(data,first,last,worker)}
@(enable_target_feature="avx2")
contacts_store_avx2_task :: proc(data:rawptr,first,last,worker:int) {contacts_store_task(data,first,last,worker)}
@(enable_target_feature="avx2")
narrow_avx2_task :: proc(data:rawptr,first,last,worker:int) {narrow_task(data,first,last,worker)}
@(enable_target_feature="avx2")
integrate_velocities_avx2_task :: proc(data:rawptr,first,last,worker:int) {integrate_velocities_task(data,first,last,worker)}
@(enable_target_feature="avx2")
integrate_positions_avx2_task :: proc(data:rawptr,first,last,worker:int) {integrate_positions_task(data,first,last,worker)}
@(enable_target_feature="avx2")
solver_bodies_avx2_task :: proc(data:rawptr,first,last,worker:int) {solver_bodies_task(data,first,last,worker)}
@(enable_target_feature="avx2")
collide_hulls_avx2 :: proc "contextless" (m:^Local_Manifold,a,b:^Hull,xf:Transform,speculative:f32,cache:^Sat_Cache,exact:bool) -> f32 {
    return collide_hulls_lanes(m,a,b,xf,speculative,cache,exact)
}
@(enable_target_feature="avx2")
joint_blocks_prepare_avx2_task :: proc(data:rawptr,first,last,worker:int) {joint_blocks_prepare_task(data,first,last,worker)}
