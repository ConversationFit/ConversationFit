# R8 / ProGuard rules for the release build.
#
# Without this file `flutter build apk --release` fails outright at
# :app:minifyReleaseWithR8 ("Missing classes detected while running R8"), so
# release APKs could not be produced at all.
#
# Two distinct concerns below — do not collapse them:
#   -dontwarn  silences a reference to a class that isn't on the classpath.
#              It does NOT keep anything; it only says "this dangling
#              reference is expected".
#   -keep      prevents R8 from removing or renaming code. Needed for
#              anything reached by JNI or reflection, which R8 cannot see.

# --- MediaPipe (flutter_gemma, our on-device LLM) -------------------------
#
# MediaPipe's Java layer ships references to two protobuf classes that are
# not packaged with the AAR, because the features using them are optional:
#   GraphProfiler.getCalculatorProfiles()  -> CalculatorProfileProto
#   Graph.loadBinaryGraphTemplate(..)      -> GraphTemplateProto
# Neither is on the .litertlm inference path this app uses. Silencing the
# warning is therefore correct — there is nothing to keep, the classes
# genuinely are not there.
-dontwarn com.google.mediapipe.proto.CalculatorProfileProto$CalculatorProfile
-dontwarn com.google.mediapipe.proto.GraphTemplateProto$CalculatorGraphTemplate

# The rest of MediaPipe is reached from native code through JNI: the C++ side
# looks classes/methods up by their literal names, which R8 has no way to
# see, so shrinking or renaming them fails only at runtime — as a crash when
# capture starts and the model warms up, long after the build went green.
# Keeping the package is deliberate insurance on the one path we cannot
# fully exercise on an x86_64 emulator (the .litertlm model is arm64-only).
-keep class com.google.mediapipe.** { *; }

# --- ONNX Runtime (flutter_onnxruntime, Silero VAD) -----------------------
#
# Same JNI story: the ORT Java API is a thin binding over native code that
# resolves these types by name. The VAD is what gates every capture cycle,
# so a stripped symbol here would silently break detection rather than
# crash loudly.
-keep class ai.onnxruntime.** { *; }
-dontwarn ai.onnxruntime.**

# --- Notes ---------------------------------------------------------------
# whisper_ggml needs nothing here: it binds through dart:ffi, which resolves
# native symbols in the .so directly and never crosses R8's Java view.
