package org.openlabs.conversationfit

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothHeadset
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import androidx.annotation.RequiresApi
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executor

/// Mic-route channel: reports the
/// audio devices as facts and brings a Bluetooth microphone route up or
/// down. The choice itself is made in Dart (`chooseMic`).
///
/// - SDK <= 30: classic SCO via startBluetoothSco + setBluetoothScoOn,
///   waiting for SCO_AUDIO_STATE_CONNECTED.
/// - SDK >= 31: setCommunicationDevice (SCO or LE Audio headset), waiting
///   until the communication device is the target; clearCommunicationDevice
///   on release.
///
/// The communication device route holds MODE_IN_COMMUNICATION while it is
/// up and restores the previous mode on release. The SCO route keeps
/// MODE_NORMAL: in MODE_IN_COMMUNICATION the Qualcomm HAL up to Android 11
/// derives the input from the output device and records the phone's
/// speaker mic instead of the headset.
///
/// Device changes and a lost route are pushed to Dart as "devicesChanged"
/// and "routeLost". Every call answers on the main thread.
class MicRoute(private val context: Context, private val channel: MethodChannel) {
    private val audioManager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private val main = Handler(Looper.getMainLooper())

    private var scoReceiver: BroadcastReceiver? = null
    private var scoHeld = false
    private var commHeld = false
    private var commTargetId: Int? = null
    private var commListener: Any? = null
    private var pending: MethodChannel.Result? = null
    private var timeout: Runnable? = null
    private var savedMode: Int? = null

    /// Hands-free profile proxy. Up to Android 11 the SCO input reports the
    /// phone's own model as its name and no address, so the connected
    /// headset's name and address come from here.
    private var headsetProxy: BluetoothHeadset? = null
    private val proxyListener = object : BluetoothProfile.ServiceListener {
        override fun onServiceConnected(profile: Int, proxy: BluetoothProfile) {
            if (profile == BluetoothProfile.HEADSET) headsetProxy = proxy as BluetoothHeadset
        }

        override fun onServiceDisconnected(profile: Int) {
            if (profile == BluetoothProfile.HEADSET) headsetProxy = null
        }
    }

    private val deviceCallback = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<AudioDeviceInfo>) {
            channel.invokeMethod("devicesChanged", null)
        }

        override fun onAudioDevicesRemoved(removedDevices: Array<AudioDeviceInfo>) {
            channel.invokeMethod("devicesChanged", null)
        }
    }

    init {
        audioManager.registerAudioDeviceCallback(deviceCallback, main)
        try {
            (context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)
                ?.adapter?.getProfileProxy(context, proxyListener, BluetoothProfile.HEADSET)
        } catch (_: Exception) {
        }
    }

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "snapshot" -> try {
                result.success(snapshot())
            } catch (e: Exception) {
                result.error("snapshot_failed", e.message, null)
            }
            "route" -> route(call, result)
            "release" -> {
                release()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    /// Releases any route and stops listening; the activity is going away.
    fun dispose() {
        release()
        audioManager.unregisterAudioDeviceCallback(deviceCallback)
        headsetProxy?.let {
            try {
                (context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)
                    ?.adapter?.closeProfileProxy(BluetoothProfile.HEADSET, it)
            } catch (_: Exception) {
            }
        }
        headsetProxy = null
    }

    private fun hasBluetoothPermission(): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            context.checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) ==
                PackageManager.PERMISSION_GRANTED
        } else {
            true
        }

    @SuppressLint("MissingPermission")
    private fun snapshot(): Map<String, Any?> {
        val sdk = Build.VERSION.SDK_INT
        val permission = hasBluetoothPermission()
        val adapter = try {
            (context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter
        } catch (_: Exception) {
            null
        }
        val btOn: Boolean? = try {
            adapter?.isEnabled
        } catch (_: Exception) {
            null
        }
        val inputs = audioManager.getDevices(AudioManager.GET_DEVICES_INPUTS)
        val outputs = audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
        // Addresses on the ASHA hearing aid profile: a TYPE_HEARING_AID output.
        val ashaAddresses = outputs
            .filter { it.type == AudioDeviceInfo.TYPE_HEARING_AID }
            .mapNotNull { addressOf(it) }
            .filter { it.isNotEmpty() }
            .toSet()
        val commIds: Set<Int> = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            audioManager.availableCommunicationDevices.map { it.id }.toSet()
        } else {
            emptySet()
        }
        // The hands-free headset an SCO entry without its own address stands
        // for: the only connected one, or the active one when several are.
        val hfp = if (permission) {
            try {
                headsetProxy?.connectedDevices?.let { list ->
                    if (list.size == 1) list.first() else null
                }
            } catch (_: Exception) {
                null
            }
        } else {
            null
        }
        val uuidCache = HashMap<String, Set<String>>()
        fun uuidsOf(address: String): Set<String> = uuidCache.getOrPut(address) {
            if (!permission || adapter == null || address.isEmpty()) return@getOrPut emptySet()
            try {
                adapter.getRemoteDevice(address).uuids
                    ?.map { it.uuid.toString().lowercase() }?.toSet() ?: emptySet()
            } catch (_: Exception) {
                emptySet()
            }
        }
        val devices = (inputs.asList() + outputs.asList())
            .filter { it.type != TYPE_TELEPHONY && it.type != TYPE_REMOTE_SUBMIX }
            .map { d ->
                val sco = d.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO
                val own = addressOf(d) ?: ""
                val stand = sco && hfp != null && (own.isEmpty() || own == NO_ADDRESS)
                val address = if (stand) hfp!!.address else own
                val name = if (stand) {
                    val headsetName: String? = try {
                        hfp!!.name
                    } catch (_: Exception) {
                        null
                    }
                    headsetName ?: d.productName?.toString()
                } else {
                    d.productName?.toString()
                }
                val bluetooth = d.type in BLUETOOTH_TYPES
                val uuids = if (bluetooth) uuidsOf(address) else emptySet()
                mapOf(
                    "id" to d.id,
                    "type" to d.type,
                    "name" to name,
                    "address" to address,
                    "source" to d.isSource,
                    "sink" to d.isSink,
                    "comm" to (d.id in commIds),
                    "ashaProfile" to (bluetooth &&
                        (address in ashaAddresses || ASHA_UUID in uuids)),
                    "hearingAccess" to (bluetooth && HAS_UUID in uuids),
                )
            }
        return mapOf(
            "sdkInt" to sdk,
            "btPermission" to permission,
            "btOn" to btOn,
            "devices" to devices,
        )
    }

    private fun addressOf(d: AudioDeviceInfo): String? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) d.address else null

    private fun route(call: MethodCall, result: MethodChannel.Result) {
        val method = call.argument<String>("method")
        val deviceId = call.argument<Int>("deviceId")
        release()
        when (method) {
            "sco" -> startSco(result)
            "communication" -> if (deviceId == null ||
                Build.VERSION.SDK_INT < Build.VERSION_CODES.S
            ) {
                result.success(false)
            } else {
                startCommunication(deviceId, result)
            }
            else -> result.success(true)
        }
    }

    @Suppress("DEPRECATION")
    private fun startSco(result: MethodChannel.Result) {
        if (!audioManager.isBluetoothScoAvailableOffCall) {
            result.success(false)
            return
        }
        pending = result
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context, intent: Intent) {
                if (isInitialStickyBroadcast) return
                when (intent.getIntExtra(AudioManager.EXTRA_SCO_AUDIO_STATE, -1)) {
                    AudioManager.SCO_AUDIO_STATE_CONNECTED -> answer(true)
                    AudioManager.SCO_AUDIO_STATE_DISCONNECTED -> if (pending != null) {
                        // Still connecting: the timeout decides.
                    } else if (scoHeld) {
                        channel.invokeMethod("routeLost", null)
                    }
                }
            }
        }
        scoReceiver = receiver
        context.registerReceiver(
            receiver,
            IntentFilter(AudioManager.ACTION_SCO_AUDIO_STATE_UPDATED),
        )
        scoHeld = true
        try {
            audioManager.startBluetoothSco()
            audioManager.isBluetoothScoOn = true
        } catch (e: Exception) {
            answer(false)
            return
        }
        armTimeout()
    }

    @RequiresApi(Build.VERSION_CODES.S)
    private fun startCommunication(deviceId: Int, result: MethodChannel.Result) {
        val target = audioManager.availableCommunicationDevices.firstOrNull { it.id == deviceId }
        if (target == null) {
            result.success(false)
            return
        }
        pending = result
        commTargetId = deviceId
        val listener = AudioManager.OnCommunicationDeviceChangedListener { device ->
            if (device?.id == commTargetId) {
                answer(true)
            } else if (pending == null && commHeld) {
                channel.invokeMethod("routeLost", null)
            }
        }
        commListener = listener
        audioManager.addOnCommunicationDeviceChangedListener(MainExecutor(main), listener)
        commHeld = true
        val accepted = try {
            enterCommunicationMode()
            audioManager.setCommunicationDevice(target)
        } catch (e: Exception) {
            false
        }
        if (!accepted) {
            answer(false)
            return
        }
        if (audioManager.communicationDevice?.id == deviceId) {
            answer(true)
            return
        }
        armTimeout()
    }

    private fun enterCommunicationMode() {
        if (savedMode == null) savedMode = audioManager.mode
        audioManager.mode = AudioManager.MODE_IN_COMMUNICATION
    }

    private fun restoreMode() {
        val mode = savedMode ?: return
        savedMode = null
        try {
            audioManager.mode = mode
        } catch (_: Exception) {
        }
    }

    private fun armTimeout() {
        val r = Runnable { answer(false) }
        timeout = r
        main.postDelayed(r, ROUTE_TIMEOUT_MS)
    }

    /// Answers the pending route call once; a failed route is released.
    private fun answer(ok: Boolean) {
        val result = pending ?: return
        pending = null
        timeout?.let { main.removeCallbacks(it) }
        timeout = null
        if (!ok) release()
        result.success(ok)
    }

    @Suppress("DEPRECATION")
    fun release() {
        pending?.let {
            pending = null
            it.success(false)
        }
        timeout?.let { main.removeCallbacks(it) }
        timeout = null
        if (scoHeld) {
            scoHeld = false
            scoReceiver?.let {
                try {
                    context.unregisterReceiver(it)
                } catch (_: Exception) {
                }
            }
            scoReceiver = null
            try {
                audioManager.isBluetoothScoOn = false
                audioManager.stopBluetoothSco()
            } catch (_: Exception) {
            }
        }
        if (commHeld && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            commHeld = false
            commTargetId = null
            (commListener as? AudioManager.OnCommunicationDeviceChangedListener)?.let {
                audioManager.removeOnCommunicationDeviceChangedListener(it)
            }
            commListener = null
            try {
                audioManager.clearCommunicationDevice()
            } catch (_: Exception) {
            }
        }
        restoreMode()
    }

    private class MainExecutor(private val handler: Handler) : Executor {
        override fun execute(command: Runnable) {
            handler.post(command)
        }
    }

    companion object {
        const val CHANNEL = "org.openlabs.conversationfit/mic_route"
        private const val ROUTE_TIMEOUT_MS = 4_000L
        private const val TYPE_TELEPHONY = 18
        private const val TYPE_REMOTE_SUBMIX = 25
        private const val NO_ADDRESS = "00:00:00:00:00:00"
        private val BLUETOOTH_TYPES = setOf(
            AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
            AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
            AudioDeviceInfo.TYPE_HEARING_AID,
            26, // TYPE_BLE_HEADSET
            27, // TYPE_BLE_SPEAKER
        )

        /// ASHA (Audio Streaming for Hearing Aids) service.
        private val ASHA_UUID =
            ParcelUuid.fromString("0000FDF0-0000-1000-8000-00805F9B34FB").uuid.toString().lowercase()

        /// LE Audio Hearing Access Service.
        private val HAS_UUID =
            ParcelUuid.fromString("00001854-0000-1000-8000-00805F9B34FB").uuid.toString().lowercase()
    }
}
