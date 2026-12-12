#include "main.h"
#include "whisper.h"

#define DR_WAV_IMPLEMENTATION
#include "dr_wav.h"

#include <cstdio>
#include <string>
#include <thread>
#include <vector>
#include <cmath>
#include <iostream>
#include <fstream>
#if defined(__linux__)
#include <sched.h>
#endif
#include <stdio.h>
#include "json/json.hpp"

using json = nlohmann::json;

// PATCH (conversationfit fix-whisper-utf8-native-crash): the default dump()
// uses error_handler_t::strict, which THROWS type_error.316 when the whisper
// transcript contains invalid UTF-8 (whisper-tiny emits broken multibyte
// fragments on noisy speech). This function was `noexcept`, so the throw hit
// std::terminate -> SIGABRT, killing the app mid-capture and bypassing the
// try/catch in request(). Use error_handler_t::replace (invalid bytes -> U+FFFD)
// and drop noexcept so any residual throw is caught by request().
char *jsonToChar(json jsonData)
{
    std::string result = jsonData.dump(-1, ' ', false, nlohmann::json::error_handler_t::replace);
    char *ch = new char[result.size() + 1];
    strcpy(ch, result.c_str());
    return ch;
}

struct whisper_params
{
    int32_t seed = -1; // RNG seed, not used currently
    int32_t n_threads = std::min(4, (int32_t)std::thread::hardware_concurrency());

    int32_t n_processors = 1;
    int32_t offset_t_ms = 0;
    int32_t offset_n = 0;
    int32_t duration_ms = 0;
    int32_t max_context = -1;
    int32_t max_len = 0;
    int32_t best_of = 5;
    int32_t beam_size = -1;

    float word_thold = 0.01f;
    float entropy_thold = 2.40f;
    float logprob_thold = -1.00f;

    bool verbose = false;
    bool print_special_tokens = false;
    bool speed_up = false;
    bool translate = false;
    bool diarize = false;
    bool no_fallback = false;
    bool output_txt = false;
    bool output_vtt = false;
    bool output_srt = false;
    bool output_wts = false;
    bool output_csv = false;
    bool print_special = false;
    bool print_colors = false;
    bool print_progress = false;
    bool no_timestamps = false;
    bool split_on_word = false;

    std::string language = "auto";
    std::string prompt;
    std::string model = "models/ggml-tiny.bin";
    std::string audio = "samples/jfk.wav";
    std::vector<std::string> fname_inp = {};
    std::vector<std::string> fname_outp = {};
};

struct whisper_print_user_data
{
    const whisper_params *params;

    const std::vector<std::vector<float>> *pcmf32s;
};

// PATCH (conversationfit fix-whisper-utf8-native-crash): dropped `noexcept`.
// The unchecked jsonBody[...] field access below can throw type_error.302/.316;
// under noexcept that would std::terminate -> SIGABRT. Without it, request()'s
// existing try/catch handles the throw as an @type:error result instead.
// PATCH (conversationfit pin-whisper-to-fast-cores): with the screen off the
// capture service's cpuset is /foreground (cores 0-7) without a schedtune
// boost, so the scheduler kept the decode threads on the little cores: small
// took 41-60 s per 30 s window where the same library takes 17 s from a shell.
// The calling thread is pinned to the cores with the highest cpuinfo_max_freq
// for the duration of the call; ggml worker threads are created inside
// whisper_full and inherit the mask. The previous mask is restored on every
// exit path. Silent no-op when sysfs is unreadable, all cores are equal, or
// sched_setaffinity fails (e.g. EINVAL in a little-only cpuset).
// PATCH (conversationfit prepare-ios-build): CPU affinity exists on Linux
// (Android) only; elsewhere the pin is an empty no-op (decode runs unpinned).
#if defined(__linux__)
struct FastCorePin
{
    cpu_set_t previous;
    bool active = false;

    FastCorePin()
    {
        long maxFreq[CPU_SETSIZE];
        long best = 0;
        long worst = -1;
        int n = 0;
        for (; n < CPU_SETSIZE; ++n)
        {
            std::ifstream f("/sys/devices/system/cpu/cpu" + std::to_string(n) + "/cpufreq/cpuinfo_max_freq");
            long v = 0;
            if (!f.is_open()) break;
            if (!(f >> v) || v <= 0) v = 0;
            maxFreq[n] = v;
            if (v > best) best = v;
            if (v > 0 && (worst < 0 || v < worst)) worst = v;
        }
        if (best <= 0 || worst == best) return;
        cpu_set_t fast;
        CPU_ZERO(&fast);
        for (int i = 0; i < n; ++i)
        {
            if (maxFreq[i] == best) CPU_SET(i, &fast);
        }
        CPU_ZERO(&previous);
        if (sched_getaffinity(0, sizeof(previous), &previous) != 0) return;
        if (sched_setaffinity(0, sizeof(fast), &fast) == 0) active = true;
    }

    ~FastCorePin()
    {
        if (active) sched_setaffinity(0, sizeof(previous), &previous);
    }
};
#else
struct FastCorePin
{
};
#endif

json transcribe(json jsonBody)
{
    whisper_params params;

    params.n_threads = jsonBody["threads"];
    params.verbose = jsonBody["is_verbose"];
    params.translate = jsonBody["is_translate"];
    params.language = jsonBody["language"];
    params.print_special_tokens = jsonBody["is_special_tokens"];
    params.no_timestamps = jsonBody["is_no_timestamps"];
    params.model = jsonBody["model"];
    params.audio = jsonBody["audio"];
    params.split_on_word = jsonBody["split_on_word"];
    params.diarize = jsonBody["diarize"];
    json jsonResult;
    jsonResult["@type"] = "transcribe";

    if (params.language != "" && params.language != "auto" && whisper_lang_id(params.language.c_str()) == -1)
    {
        jsonResult["@type"] = "error";
        jsonResult["message"] = "error: unknown language = " + params.language;
        return jsonResult;
    }

    if (params.seed < 0)
    {
        params.seed = time(NULL);
    }

    // whisper init (model load and decode run pinned to the fast cores)
    FastCorePin fastCorePin;
    struct whisper_context_params cparams = whisper_context_default_params();
    struct whisper_context *ctx = whisper_init_from_file_with_params(params.model.c_str(), cparams);
    // PATCH (conversationfit fix-whisper-utf8-native-crash): whisper_init_from_file
    // returns NULL on a missing/corrupt model; the original code dereferenced it
    // unchecked (via whisper_full) -> SIGSEGV. Fail loud with a catchable error.
    if (ctx == nullptr)
    {
        jsonResult["@type"] = "error";
        jsonResult["message"] = "failed to load whisper model: " + params.model;
        return jsonResult;
    }
    std::string text_result = "";
    const auto fname_inp = params.audio;
    // WAV input
    std::vector<float> pcmf32;
    {
        drwav wav;
        if (!drwav_init_file(&wav, fname_inp.c_str(), NULL))
        {
            jsonResult["@type"] = "error";
            jsonResult["message"] = " failed to open WAV file ";
            return jsonResult;
        }

        if (wav.channels != 1 && wav.channels != 2)
        {
            jsonResult["@type"] = "error";
            jsonResult["message"] = "must be mono or stereo";
            return jsonResult;
        }

        if (wav.sampleRate != WHISPER_SAMPLE_RATE)
        {
            jsonResult["@type"] = "error";
            jsonResult["message"] = "WAV file  must be 16 kHz";
            return jsonResult;
        }

        if (wav.bitsPerSample != 16)
        {
            jsonResult["@type"] = "error";
            jsonResult["message"] = "WAV file  must be 16 bit";
            return jsonResult;
        }

        int n = wav.totalPCMFrameCount;

        std::vector<int16_t> pcm16;
        pcm16.resize(n * wav.channels);
        drwav_read_pcm_frames_s16(&wav, n, pcm16.data());
        drwav_uninit(&wav);

        // convert to mono, float
        pcmf32.resize(n);
        if (wav.channels == 1)
        {
            for (int i = 0; i < n; i++)
            {
                pcmf32[i] = float(pcm16[i]) / 32768.0f;
            }
        }
        else
        {
            for (int i = 0; i < n; i++)
            {
                pcmf32[i] = float(pcm16[2 * i] + pcm16[2 * i + 1]) / 65536.0f;
            }
        }
    }

    {
        if (params.language == "" && params.language == "auto")
        {
            params.language = "auto";
            params.translate = false;
        }
    }
    // run the inference
    {
        whisper_full_params wparams = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);

        wparams.print_realtime = false;
        wparams.print_progress = false;
        wparams.print_timestamps = !params.no_timestamps;
        // wparams.print_special_tokens = params.print_special_tokens;
        wparams.translate = params.translate;
        wparams.language = params.language.c_str();
        wparams.n_threads = params.n_threads;
        wparams.split_on_word = params.split_on_word;

        // PATCH (conversationfit suppress-invented-sound-events): whisper.cpp
        // leaves suppress_nst (non-speech tokens) off by default, so the decoder may
        // emit bracket/asterisk/musical-note sound events - "[Musik]",
        // "* Klicken *", "[Gesang von der 2002 Euro-Team]". None of them is
        // speech. In this app they are pure harm: the operator reads them as
        // transcript, the classifier can quote one as evidence of
        // comprehension trouble, and runs of them are what the repetition
        // gate has to catch after the fact.
        //
        // With the flag on the model invents fewer sound events and transcribes
        // more real words - it spends the same audio on speech instead. On the
        // synthetic far-field benchmark it does not cost accuracy.
        //
        // Cost: whisper also suppresses '"', ':' and ';' as part of the same
        // token list, so quoted speech loses its quotation marks. That is a
        // cosmetic loss against removing invented content.
        wparams.suppress_nst = true;

        // PATCH (conversationfit raise-whisper-entropy-threshold): the default
        // entropy_thold of 2.4 lets a repetitive, low-information decode pass
        // as acceptable, so a narrowband window can loop one phrase many
        // times. 2.8 treats such a segment as a failure and retries it at a
        // higher temperature through whisper's own fallback.
        //
        // Measured with this engine on the host (greedy, language de, base
        // q8_0 and q5_1, 7 files, 3 runs each, runs identical): a looping
        // window of 9 repeats dropped to 1 with no word lost to a loop and
        // no change on synthetic speech. Limiting the text context to 0 was
        // measured too and rejected: alone it did not stop loops and one
        // window began to loop (8 repeats).
        //
        // Cost: a window that triggers the fallback decodes again, up to
        // about twice the time (3.6 s -> 6.2 s on the host).
        wparams.entropy_thold = 2.8f;

        if (params.split_on_word) {
            wparams.max_len = 1;
            wparams.token_timestamps = true;
        }

        if (whisper_full(ctx, wparams, pcmf32.data(), pcmf32.size()) != 0)
        {
            jsonResult["@type"] = "error";
            jsonResult["message"] = "failed to process audio";
            return jsonResult;
        }

        

        // print result;
        if (!wparams.print_realtime)
        {

            const int n_segments = whisper_full_n_segments(ctx);

            std::vector<json> segmentsJson = {};

            for (int i = 0; i < n_segments; ++i)
            {
                const char *text = whisper_full_get_segment_text(ctx, i);

                std::string str(text);
                text_result += str;
                if (params.no_timestamps)
                {
                    // printf("%s", text);
                    // fflush(stdout);
                } else {
                    json jsonSegment;
                    const int64_t t0 = whisper_full_get_segment_t0(ctx, i);
                    const int64_t t1 = whisper_full_get_segment_t1(ctx, i);

                    // printf("[%s --> %s]  %s\n", to_timestamp(t0).c_str(), to_timestamp(t1).c_str(), text);

                    jsonSegment["from_ts"] = t0;
                    jsonSegment["to_ts"] = t1;
                    jsonSegment["text"] = text;

                    segmentsJson.push_back(jsonSegment);
                }
            }

            if (!params.no_timestamps) {
                jsonResult["segments"] = segmentsJson;
            }
        }
    }
    jsonResult["text"] = text_result;
    
    whisper_free(ctx);
    return jsonResult;
}
extern "C"
{
    FUNCTION_ATTRIBUTE
    char *request(char *body)
    {
        try
        {
            json jsonBody = json::parse(body);
            json jsonResult;

            if (jsonBody["@type"] == "getTextFromWavFile")
            {
                try
                {
                    return jsonToChar(transcribe(jsonBody));
                }
                catch (const std::exception &e)
                {
                    jsonResult["@type"] = "error";
                    jsonResult["message"] = e.what();
                    return jsonToChar(jsonResult);
                }
            }
            if (jsonBody["@type"] == "getVersion")
            {
                jsonResult["@type"] = "version";
                jsonResult["message"] = "lib version: v1.0.1";
                return jsonToChar(jsonResult);
            }

            jsonResult["@type"] = "error";
            jsonResult["message"] = "method not found";
            return jsonToChar(jsonResult);
        }
        catch (const std::exception &e)
        {
            json jsonResult;
            jsonResult["@type"] = "error";
            jsonResult["message"] = e.what();
            return jsonToChar(jsonResult);
        }
    }
}
