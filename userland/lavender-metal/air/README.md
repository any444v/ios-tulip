# AIR -> NIR front end

Reads the LLVM bitcode of a function in a Metal library and makes Mesa NIR of it, without LLVM.

From hakios, `graphics/arcturus/tools/mesa/air` (oosexgang/hakios-xnu-kernel, commit f6255b6), MIT license, see
`LICENSE`. Left out: the command line tools and the test runner (`air2nir.c`, `air_run.c`, `air_print.c`).

Changes here:

- `air_to_nir.c`: a fragment input is listed under its link name (the string after `air.fragment_input`), which is what
  the vertex stage's output has, instead of the argument's name.
- `air_to_nir.c`: a called function's result comes back whole. A member of a returned struct that is an array or a struct
  itself used to be dropped without a message (PridePoster's `setup` lost its particles' positions).
- `air_module_function_constants` also gives each constant's MSL type (LVMetal has a vector's components one by one).

What binds the result to LVMetal is `../lvair.c`.
