# iOS build of the vendored whisper.cpp v1.9.5 (CPU backend) and the patched
# FFI entry point main.cpp. The sources live under ../android/src/whisper and
# are shared with the Android CMake build; Classes/ holds one forwarder per
# source (CocoaPods cannot compile files outside the pod directory). Defines
# mirror the Android CMake configuration: CPU only, no OpenMP, no llamafile,
# no KleidiAI, no Metal, no Accelerate.
Pod::Spec.new do |s|
  s.name             = 'whisper_ggml'
  s.version          = '1.7.0'
  s.summary          = 'whisper.cpp FFI binding (vendored).'
  s.description      = 'whisper.cpp v1.9.5 CPU build behind the request() FFI entry point.'
  s.homepage         = 'https://github.com/sk3llo/whisper_ggml'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'whisper_ggml' => 'https://github.com/sk3llo/whisper_ggml' }
  s.source           = { :path => '.' }
  s.dependency 'Flutter'
  s.platform = :ios, '16.0'

  s.source_files = 'Classes/**/*.{c,cpp}'
  s.preserve_paths = 'Classes/**/*.h', '../android/src/whisper/**/*'
  s.library = 'c++'

  w = '$(PODS_TARGET_SRCROOT)/../android/src/whisper'
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386 x86_64',
    'CLANG_CXX_LANGUAGE_STANDARD' => 'c++20',
    'GCC_C_LANGUAGE_STANDARD' => 'gnu11',
    'GCC_OPTIMIZATION_LEVEL' => '3',
    'GCC_PREPROCESSOR_DEFINITIONS' => '$(inherited) NDEBUG=1 GGML_USE_CPU=1 GGML_USE_CPU_REPACK=1 GGML_SCHED_MAX_COPIES=4 _XOPEN_SOURCE=600 _DARWIN_C_SOURCE=1',
    'HEADER_SEARCH_PATHS' => [
      '"$(PODS_TARGET_SRCROOT)/Classes"',
      "\"#{w}\"",
      "\"#{w}/whisper.cpp/include\"",
      "\"#{w}/whisper.cpp/src\"",
      "\"#{w}/whisper.cpp/ggml\"",
      "\"#{w}/whisper.cpp/ggml/include\"",
      "\"#{w}/whisper.cpp/ggml/src\"",
      "\"#{w}/whisper.cpp/ggml/src/ggml-cpu\"",
    ].join(' '),
    'OTHER_CFLAGS' => '$(inherited) -Wno-shorten-64-to-32 -Wno-comma',
  }
end
