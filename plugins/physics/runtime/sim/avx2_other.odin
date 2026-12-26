#+build !amd64
#+private
package mirai_physics

// Without AVX2 there is nothing to choose: Step.avx2 stays false.
joint_blocks_prepare_avx2_task :: joint_blocks_prepare_task
collide_hulls_avx2 :: collide_hulls_lanes
solver_bodies_avx2_task :: solver_bodies_task
integrate_positions_avx2_task :: integrate_positions_task
integrate_velocities_avx2_task :: integrate_velocities_task
narrow_avx2_task :: narrow_task
solve_color_avx2_task :: solve_color_task
contacts_prepare_avx2_task :: contacts_prepare_task
contacts_store_avx2_task :: contacts_store_task
