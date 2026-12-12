package org.openlabs.conversationfit

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMuxer
import android.os.BatteryManager
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.TimeZone
import java.util.concurrent.Executors

/// Hosts the NUI-audio platform channel: encode a PCM16
/// mono snippet to AAC-LC/M4A with Android's built-in MediaCodec. When the
/// encoder cannot be initialised the Dart side ([AacMethodChannelEncoder])
/// falls back to WAV, so a failure here surfaces as `result.error` rather
/// than a crash.
class MainActivity : FlutterActivity() {
    // Encoding runs off the platform (main) thread; results are posted back
    // to it because MethodChannel.Result must be answered on the main thread.
    private val ioExecutor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())
    private var micRoute: MicRoute? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, NUI_AUDIO_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "encodePcm16ToM4a" -> handleEncode(call, result)
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, BATTERY_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getStatus" -> handleBatteryStatus(result)
                    else -> result.notImplemented()
                }
            }
        // Device IANA zone id for the daily reminder schedule.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, TIMEZONE_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "localTimeZoneId" -> result.success(TimeZone.getDefault().id)
                    else -> result.notImplemented()
                }
            }
        // Headset microphone routing: device
        // facts and the Bluetooth route; the choice is made in Dart.
        val micChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, MicRoute.CHANNEL)
        micRoute?.dispose()
        val route = MicRoute(applicationContext, micChannel)
        micRoute = route
        micChannel.setMethodCallHandler { call, result -> route.handle(call, result) }
        // The installed version name for Settings > About.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, APP_INFO_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "versionName" -> try {
                        result.success(packageManager.getPackageInfo(packageName, 0).versionName)
                    } catch (e: Exception) {
                        result.error("version_unavailable", e.message, null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    /// Answers the current power state as {"level": Int 0..100, "charging":
    /// Boolean} for the Dart battery reader.
    ///
    /// Both reads are cheap and synchronous, so unlike the encoder this stays
    /// on the platform thread. Charging is judged from BOTH the status extra
    /// and the plugged extra: a phone on a slow charger can report PLUGGED
    /// while its status is still DISCHARGING for a moment. Any failure is reported as
    /// `result.error`, which the Dart side reads as "no reading" and treats
    /// as "carry on".
    private fun handleBatteryStatus(result: MethodChannel.Result) {
        try {
            val manager = getSystemService(Context.BATTERY_SERVICE) as BatteryManager
            val level = manager.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
            val sticky: Intent? = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
            val status = sticky?.getIntExtra(BatteryManager.EXTRA_STATUS, -1) ?: -1
            val plugged = sticky?.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) ?: 0
            val charging = status == BatteryManager.BATTERY_STATUS_CHARGING ||
                status == BatteryManager.BATTERY_STATUS_FULL ||
                plugged != 0
            result.success(
                mapOf(
                    "level" to level.coerceIn(0, 100),
                    "charging" to charging,
                ),
            )
        } catch (e: Exception) {
            result.error("battery_unavailable", e.message, null)
        }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        micRoute?.dispose()
        micRoute = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onDestroy() {
        // The route must not outlive the app: SCO or a communication device
        // left set keeps the headset in call mode.
        micRoute?.dispose()
        micRoute = null
        ioExecutor.shutdown()
        super.onDestroy()
    }

    private fun handleEncode(call: MethodCall, result: MethodChannel.Result) {
        val pcm = call.argument<ByteArray>("pcm")
        val sampleRateHz = call.argument<Int>("sampleRateHz")
        val bitRateBps = call.argument<Int>("bitRateBps")
        val outPath = call.argument<String>("outPath")
        if (pcm == null || sampleRateHz == null || bitRateBps == null || outPath == null) {
            result.error(
                "bad_args",
                "encodePcm16ToM4a requires pcm, sampleRateHz, bitRateBps, outPath",
                null,
            )
            return
        }
        ioExecutor.execute {
            try {
                encodePcm16ToM4a(pcm, sampleRateHz, bitRateBps, outPath)
                mainHandler.post { result.success(true) }
            } catch (e: Exception) {
                mainHandler.post { result.error("encode_failed", e.message, null) }
            }
        }
    }

    /// Encodes signed 16-bit little-endian mono PCM to AAC-LC muxed into an
    /// MPEG-4 container at [outPath]. Feeds the whole buffer through the
    /// codec, queues an explicit end-of-stream, and drains until the encoder
    /// reports BUFFER_FLAG_END_OF_STREAM. Codec and muxer are always
    /// released in the finally block. Any failure propagates to the caller.
    private fun encodePcm16ToM4a(
        pcm: ByteArray,
        sampleRateHz: Int,
        bitRateBps: Int,
        outPath: String,
    ) {
        val format = MediaFormat.createAudioFormat(
            MediaFormat.MIMETYPE_AUDIO_AAC,
            sampleRateHz,
            1, // mono
        ).apply {
            setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
            setInteger(MediaFormat.KEY_BIT_RATE, bitRateBps)
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, MAX_INPUT_SIZE)
        }

        val codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC)
        var muxer: MediaMuxer? = null
        var muxerStarted = false
        try {
            codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            codec.start()
            muxer = MediaMuxer(outPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            val activeMuxer = muxer

            val bufferInfo = MediaCodec.BufferInfo()
            var trackIndex = -1
            var inputOffset = 0
            var samplesFed = 0L
            var sawInputEOS = false
            var sawOutputEOS = false

            while (!sawOutputEOS) {
                if (!sawInputEOS) {
                    val inIndex = codec.dequeueInputBuffer(TIMEOUT_US)
                    if (inIndex >= 0) {
                        val inBuf = codec.getInputBuffer(inIndex)!!
                        inBuf.clear()
                        val remaining = pcm.size - inputOffset
                        val chunk = minOf(inBuf.capacity(), remaining)
                        if (chunk > 0) {
                            inBuf.put(pcm, inputOffset, chunk)
                        }
                        // Presentation time of the first sample in this chunk.
                        val ptsUs = samplesFed * 1_000_000L / sampleRateHz
                        if (remaining <= inBuf.capacity()) {
                            codec.queueInputBuffer(
                                inIndex, 0, chunk, ptsUs,
                                MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                            )
                            sawInputEOS = true
                        } else {
                            codec.queueInputBuffer(inIndex, 0, chunk, ptsUs, 0)
                        }
                        inputOffset += chunk
                        samplesFed += (chunk / BYTES_PER_SAMPLE).toLong()
                    }
                }

                val outIndex = codec.dequeueOutputBuffer(bufferInfo, TIMEOUT_US)
                when {
                    outIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        check(!muxerStarted) { "output format changed twice" }
                        trackIndex = activeMuxer.addTrack(codec.outputFormat)
                        activeMuxer.start()
                        muxerStarted = true
                    }
                    outIndex >= 0 -> {
                        val outBuf = codec.getOutputBuffer(outIndex)!!
                        // The codec-config buffer carries csd only; the muxer
                        // already has it from the output format, so drop it.
                        if (bufferInfo.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) {
                            bufferInfo.size = 0
                        }
                        if (bufferInfo.size > 0 && muxerStarted) {
                            outBuf.position(bufferInfo.offset)
                            outBuf.limit(bufferInfo.offset + bufferInfo.size)
                            activeMuxer.writeSampleData(trackIndex, outBuf, bufferInfo)
                        }
                        codec.releaseOutputBuffer(outIndex, false)
                        if (bufferInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
                            sawOutputEOS = true
                        }
                    }
                    // INFO_TRY_AGAIN_LATER / INFO_OUTPUT_BUFFERS_CHANGED: loop.
                }
            }
        } finally {
            try {
                codec.stop()
            } catch (_: Exception) {
                // Best-effort; releasing is what matters.
            }
            codec.release()
            val activeMuxer = muxer
            if (activeMuxer != null) {
                try {
                    if (muxerStarted) activeMuxer.stop()
                } catch (_: Exception) {
                    // Best-effort.
                }
                activeMuxer.release()
            }
        }
    }

    companion object {
        private const val NUI_AUDIO_CHANNEL =
            "org.openlabs.conversationfit/incident_audio"
        private const val BATTERY_CHANNEL =
            "org.openlabs.conversationfit/battery"
        private const val TIMEZONE_CHANNEL =
            "org.openlabs.conversationfit/timezone"
        private const val APP_INFO_CHANNEL =
            "org.openlabs.conversationfit/app_info"
        private const val TIMEOUT_US = 10_000L
        private const val MAX_INPUT_SIZE = 16_384
        private const val BYTES_PER_SAMPLE = 2 // signed 16-bit mono
    }
}
