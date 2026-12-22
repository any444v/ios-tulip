# AIR -> NIR front end

Reads the LLVM bitcode of a function in a Metal library and makes Mesa NIR of it, without LLVM.

From hakios, `graphics/arcturus/tools/mesa/air` (oosexgang/hakios-xnu-kernel, commit f6255b6), MIT license, see
`LICENSE`. Left out: the command line tools and the test runner (`air2nir.c`, `air_run.c`, `air_print.c`).

Changes here:

- `air_to_nir.c`: a fragment input is listed under its link name (the string after `air.fragment_input`), which is what
  the vertex stage's output has, instead of the argument's name.

What binds the result to LVMetal is `../lvair.c`.
