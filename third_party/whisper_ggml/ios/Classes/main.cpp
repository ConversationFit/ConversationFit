// Forwarder: CocoaPods cannot compile sources outside the pod directory,
// so iOS builds the vendored file shared with the Android build.
#define DART_SHARED_LIB
#include "../../android/src/whisper/main.cpp"
