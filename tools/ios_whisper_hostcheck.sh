#!/bin/bash
# Host check for the iOS whisper build:
# compiles every forwarder in third_party/whisper_ggml/ios/Classes with the
# podspec defines and links them, the arm arch files swapped for x86.
set -e
P="$(cd "$(dirname "$0")/.." && pwd)/third_party/whisper_ggml"
O=$(mktemp -d); C=$P/ios/Classes; W=$P/android/src/whisper
INC="-I$C -I$W -I$W/whisper.cpp/include -I$W/whisper.cpp/src -I$W/whisper.cpp/ggml -I$W/whisper.cpp/ggml/include -I$W/whisper.cpp/ggml/src -I$W/whisper.cpp/ggml/src/ggml-cpu"
DEF="-DNDEBUG=1 -DGGML_USE_CPU=1 -DGGML_USE_CPU_REPACK=1 -DGGML_SCHED_MAX_COPIES=4 -D_XOPEN_SOURCE=600 -D_DARWIN_C_SOURCE=1 -D_GNU_SOURCE"
mkdir -p $O/fw
for f in $C/*.c $C/*.cpp; do
  b=$(basename $f)
  case $b in ggml_cpu_arch_arm_*) sed 's|arch/arm/|arch/x86/|' $f > $O/fw/$b; f=$O/fw/$b;; esac
  # forwarder includes are relative to Classes/: run from there
  echo "$f"
done > $O/list
compile() {
  f=$1; b=$(basename $f); extra=""
  [ "$b" = main.cpp ] && extra="-U__linux__ -U__gnu_linux__"
  case $f in *.c) cc="clang -std=gnu11";; *) cc="clang++ -std=c++20";; esac
  (cd $C && $cc -O1 -fPIC -w $DEF $INC $extra -I$C -c "$f" -o $O/$b.o) || { echo "FAIL $b"; return 1; }
}
export -f compile; export O C DEF INC
xargs -P 6 -I{} bash -c 'compile {}' < $O/list
clang++ -shared -o $O/libwhisper_ios_check.so $O/*.o -lpthread
nm -D --defined-only $O/libwhisper_ios_check.so | grep -w request
echo "HOSTCHECK_OK $(ls $O/*.o | wc -l) objects"
