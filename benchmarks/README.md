# `benchmarks/`

Benchmark datasets and recorded results for speech recognition, comprehension, analysis, learning and performance. Each JSON file records the configuration and versions it was measured with.

The [clip set](clips/README.md) contains source and preparation instructions for the STT benchmark. [Far-field clips](farfield/README.md) can be generated from it.

`tools/run_benchmarks.dart` scores STT or LLM results collected separately on a device. Run `dart run tools/run_benchmarks.dart --help` for usage; the input JSON formats are described at the top of the script. Specify `--out` to write results outside the checked-in directory.
