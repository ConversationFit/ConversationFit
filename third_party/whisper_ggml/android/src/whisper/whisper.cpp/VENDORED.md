# Vendored whisper.cpp

Upstream: https://github.com/ggml-org/whisper.cpp
Tag: v1.9.5, commit d2a764c. License: MIT (see LICENSE).

Subset kept for the Android CPU build: top-level CMakeLists.txt, cmake/,
include/, src/ (whisper, parakeet, aneforge) and ggml/ (core + ggml-cpu). Other
backends, examples, tests and bindings are removed. Sources are unmodified;
local behaviour lives in ../main.cpp.

The plugin CMakeLists.txt builds it for arm64-v8a with plain armv8-a
(no dotprod/fp16/i8mm: the target SoC would SIGILL), OpenMP off.
