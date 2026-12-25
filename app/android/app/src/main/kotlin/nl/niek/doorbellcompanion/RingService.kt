package nl.niek.doorbellcompanion

import android.app.ActivityOptions
import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Person
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.drawable.Icon
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaPlayer
import android.media.RingtoneManager
import android.media.ThumbnailUtils
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.VibrationAttributes
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.provider.MediaStore
import android.provider.Settings
import android.telecom.DisconnectCause
import android.util.Log
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import java.lang.ref.WeakReference
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.max
import kotlin.math.roundToInt

class RingService : FirebaseMessagingService() {
    override fun onCreate() {
        super.onCreate()
        WebRtcEngine.warmUpAsync(this)
    }

    override fun onMessageReceived(message: RemoteMessage) {
        if (message.data["type"] != "doorbell_ring") return
        if (!HomeAssistantAuth.isConfigured(this) || HomeAssistantAuth.isPendingDisconnect(this)) {
            Log.i("DoorbellCompanion", "Ignoring doorbell push while disconnected")
            return
        }
        CallTiming.start(message.data["received_at"], message.data["event_ms"])
        Log.i("DoorbellCompanion", "Doorbell push received")

        val resolved = HomeAssistantAuth.resolveCameraForPush(this, message.data)
        val camId = resolved.first
        val doorbellName = resolved.second
        if (camId != null && camId in HomeAssistantAuth.getDisabledCameraIds(this)) {
            Log.i("DoorbellCompanion", "Ignoring doorbell push for disabled camera $camId")
            return
        }
        val editor = HomeAssistantAuth.prefs(this).edit()
            .putString("last_doorbell_name", doorbellName)
        if (camId != null) {
            editor.putString("last_ha_camera", camId)
        }
        editor.apply()
        val sharedId = message.data["ring_id"]?.takeIf { id ->
            id.matches(Regex("r[0-9]{26}")) &&
                HomeAssistantAuth.getEnabledDoorbells(this).any { it.cameraEntityId == camId }
        }
        // A short text from the ring, for example why the visitor rings. It replaces the doorbell name.
        val hint = message.data["hint"]?.trim()?.take(100)?.takeIf { it.isNotEmpty() }
            ?: HomeAssistantAuth.doorbellHint(this)
        RingNotification.show(this, hint ?: doorbellName, camId, sharedId)
    }

    override fun onNewToken(token: String) {
        HomeAssistantAuth.prefs(this).edit().putString("fcm_token", token).apply()
        HomeAssistantAuth.syncPushTokenIfRegistered(this, token)
    }
}

object RingNotification {
    private const val CHANNEL = "doorbell_calls"
    private const val LOOP_CHANNEL = "doorbell_calls_looping"
    private const val MISSED_CHANNEL = "doorbell_missed_calls"
    const val ID = 1
    const val RING_TIMEOUT_MS = 30_000L
    const val EXTRA_RING_ID = "ring_id"
    const val EXTRA_JOIN_RING = "join_ring"
    const val EXTRA_JOIN_NOTIFICATION = "join_notification"
    internal const val THUMBNAIL_SIZE_PX = 160
    private const val BIG_PICTURE_MAX_PX = 400
    @Volatile private var channelsCreated = false

    private val main = Handler(Looper.getMainLooper())
    private val ringSequence = AtomicLong(System.currentTimeMillis())
    private val missedNotificationId = AtomicInteger(((System.currentTimeMillis() % 1_000_000L).toInt()) + 1000)

    data class ActiveRing(val ringId: Long, val doorbellName: String, val cameraEntityId: String?)

    private var sharedCall: SharedCall? = null
    private var telecomCall: TelecomCall? = null
    private var activeRingId: Long = 0L
    private var activeDoorbellName: String = "Doorbell"
    private var activeCameraEntityId: String? = null
    private var activeSnapshot: Bitmap? = null
    private var activeCallActivity: WeakReference<CallActivity>? = null
    private var activeCallActivityRingId: Long = 0L
    private var ringTimeoutRunnable: Runnable? = null

    fun createChannel(context: Context) {
        if (channelsCreated) return
        val nm = context.getSystemService(NotificationManager::class.java)
        // This channel's sound is the ringtone RingtoneService loops, so users choose it in
        // the system notification settings. Android keeps a user's sound when the channel
        // is created again, so only the name and description below change on existing installs.
        val channel = NotificationChannel(CHANNEL, "Doorbell ringtone", NotificationManager.IMPORTANCE_HIGH).apply {
            description = "Choose the sound that rings when someone is at the door"
            setSound(
                RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE),
                AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE).build()
            )
            enableVibration(true)
        }
        val loopChannel = NotificationChannel(LOOP_CHANNEL, "Doorbell calls", NotificationManager.IMPORTANCE_HIGH).apply {
            description = "Incoming call screen. Choose the sound under Doorbell ringtone. " +
                "Turn on Override Do Not Disturb to ring during Do Not Disturb."
            setSound(null, null)
            enableVibration(true)
        }
        val missedChannel = NotificationChannel(
            MISSED_CHANNEL,
            "Missed doorbell calls",
            NotificationManager.IMPORTANCE_DEFAULT,
        ).apply {
            description = "Missed doorbell rings"
            setSound(null, null)
            enableVibration(false)
        }
        nm.createNotificationChannel(channel)
        nm.createNotificationChannel(loopChannel)
        nm.createNotificationChannel(missedChannel)
        channelsCreated = true
    }

    fun show(context: Context, doorbellName: String, cameraEntityId: String?, sharedId: String?) {
        val appContext = context.applicationContext
        val ringId = ringSequence.incrementAndGet()
        val existingActivity: CallActivity?
        synchronized(this) {
            clearActiveRingLocked()
            if (sharedId != null && cameraEntityId != null) {
                val call = SharedCall(appContext, sharedId, cameraEntityId) { active ->
                    answeredElsewhere(appContext, ringId, doorbellName, active)
                }
                sharedCall = call
                main.post { call.start() }
            }
            activeRingId = ringId
            activeDoorbellName = doorbellName
            activeCameraEntityId = cameraEntityId
            activeSnapshot = null
            telecomCall = TelecomCall(
                appContext,
                doorbellName,
                onSystemAnswer = { answerFromSystem(appContext, ringId) },
                onSystemEnd = { decline(appContext, ringId) },
            )
            existingActivity = activeCallActivity?.get()
            if (existingActivity != null) {
                activeCallActivityRingId = ringId
            }
            val runnable = Runnable { handleRingTimeout(appContext, ringId) }
            ringTimeoutRunnable = runnable
            main.postDelayed(runnable, RING_TIMEOUT_MS)
        }
        existingActivity?.let { activity ->
            main.post { activity.updateUnansweredRing(ringId, doorbellName, cameraEntityId) }
        }
        try {
            context.startForegroundService(
                Intent(context, RingtoneService::class.java)
                    .putExtra("doorbell_name", doorbellName)
                    .putExtra("camera_entity_id", cameraEntityId)
                    .putExtra(EXTRA_RING_ID, ringId)
            )
        } catch (e: RuntimeException) {
            Log.w("DoorbellCompanion", "Unable to start ringtone service", e)
            cameraEntityId?.let {
                HomeAssistantPrewarm.start(context, it) { snapshot ->
                    recordSnapshot(ringId, snapshot)
                }
            }
            context.getSystemService(NotificationManager::class.java)
                .notify(ID, build(context, false, doorbellName, cameraEntityId, ringId = ringId))
        }
    }

    fun recordSnapshot(ringId: Long, snapshot: Bitmap) {
        if (ringId == 0L || !isRingActive(ringId)) return
        if (Looper.myLooper() == Looper.getMainLooper()) {
            HomeAssistantAuth.ioExecutor.execute { storeScaledSnapshot(ringId, snapshot) }
        } else {
            storeScaledSnapshot(ringId, snapshot)
        }
    }

    private fun storeScaledSnapshot(ringId: Long, snapshot: Bitmap) {
        if (!isRingActive(ringId)) return
        val scaled = scaleForNotification(snapshot, BIG_PICTURE_MAX_PX)
        synchronized(this) {
            if (activeRingId == ringId) {
                activeSnapshot = scaled
            }
        }
    }

    fun isRingActive(ringId: Long): Boolean = synchronized(this) {
        ringId != 0L && activeRingId == ringId
    }

    fun hasActiveRing(): Boolean = synchronized(this) {
        activeRingId != 0L
    }

    fun currentRing(): ActiveRing? = synchronized(this) {
        if (activeRingId == 0L) null else ActiveRing(activeRingId, activeDoorbellName, activeCameraEntityId)
    }

    fun attachUnansweredCall(ringId: Long, activity: CallActivity): Boolean = synchronized(this) {
        if (ringId != 0L && activeRingId != ringId) return false
        activeCallActivity = WeakReference(activity)
        activeCallActivityRingId = ringId
        true
    }

    fun detachCall(activity: CallActivity) {
        synchronized(this) {
            if (activeCallActivity?.get() === activity) {
                activeCallActivity = null
                activeCallActivityRingId = 0L
            }
        }
    }

    fun hasAttachedActivityFor(cameraEntityId: String): Boolean = synchronized(this) {
        val activity = activeCallActivity?.get()
        activity != null && !activity.isFinishing && !activity.isDestroyed &&
            activity.isShowingCamera(cameraEntityId)
    }

    fun hasTelecomCall(ringId: Long = activeRingId): Boolean = synchronized(this) {
        ringId == activeRingId && telecomCall?.isLive == true
    }

    /** Answered on a headset, car or watch. */
    private fun answerFromSystem(context: Context, ringId: Long) {
        val activity: CallActivity?
        val intent: Intent
        synchronized(this) {
            if (activeRingId != ringId) return
            activity = activeCallActivity?.get()?.takeIf {
                activeCallActivityRingId == ringId && !it.isFinishing && !it.isDestroyed
            }
            intent = callIntent(context, activeDoorbellName, activeCameraEntityId, ringId).putExtra("answer", true)
        }
        if (activity != null) {
            val onScreen = activity.isOnScreen
            activity.answerCall()
            if (onScreen) return
        }
        // Android silences the microphone of a call screen nobody can see. From the
        // background this needs the "Display over other apps" permission.
        try {
            context.startActivity(intent)
        } catch (e: RuntimeException) {
            Log.w("DoorbellCompanion", "Unable to open the call screen", e)
        }
    }

    private fun clearActiveRingLocked(cause: Int = DisconnectCause.LOCAL) {
        telecomCall?.end(cause)
        telecomCall = null
        sharedCall?.let { main.post { it.close() } }
        sharedCall = null
        ringTimeoutRunnable?.let(main::removeCallbacks)
        ringTimeoutRunnable = null
        activeRingId = 0L
        activeCameraEntityId = null
        activeSnapshot = null
    }

    private fun stopRingingUi(context: Context, cancelPrewarm: Boolean) {
        if (cancelPrewarm) HomeAssistantPrewarm.cancel()
        context.stopService(Intent(context, RingtoneService::class.java))
        context.getSystemService(NotificationManager::class.java).cancel(ID)
    }

    fun stopIfCurrent(context: Context, ringId: Long): Boolean {
        if (ringId == 0L) return false
        val stopped = synchronized(this) {
            if (activeRingId != ringId) return@synchronized false
            clearActiveRingLocked()
            true
        }
        if (!stopped) return false
        stopRingingUi(context, cancelPrewarm = false)
        return true
    }

    /** Transfer the subscription to the answered activity before clearing the ringing UI. */
    internal fun answer(ringId: Long, activity: CallActivity): Boolean {
        val call: SharedCall?
        val telecom: TelecomCall?
        synchronized(this) {
            if (activeRingId != ringId || ringId == 0L) return false
            call = sharedCall
            sharedCall = null
            telecom = telecomCall
            telecomCall = null
            clearActiveRingLocked()
        }
        activity.acceptTelecomCall(telecom)
        stopRingingUi(activity, cancelPrewarm = false)
        if (call != null) activity.acceptSharedCall(call)
        return true
    }

    fun decline(context: Context, ringId: Long, completion: () -> Unit = {}) {
        val call = synchronized(this) {
            if (activeRingId != ringId || ringId == 0L) {
                completion()
                return
            }
            val pending = sharedCall
            sharedCall = null
            dismissRing(context, DisconnectCause.REJECTED)
            pending
        }
        call?.finish(completion) ?: completion()
    }

    private fun answeredElsewhere(context: Context, ringId: Long, name: String, active: Boolean) {
        val join = synchronized(this) {
            if (activeRingId != ringId) return
            val call = sharedCall
            dismissRing(context, DisconnectCause.REMOTE)
            call.takeIf { active }
        }
        showCallResult(context, name, null, elsewhere = true, join = join)
    }

    private fun dismissRing(context: Context, cause: Int) {
        val target = activeCallActivity?.get()
        activeCallActivity = null
        activeCallActivityRingId = 0L
        clearActiveRingLocked(cause)
        stopRingingUi(context, cancelPrewarm = true)
        target?.finishFromRingEnd()
    }

    private fun handleRingTimeout(context: Context, ringId: Long) {
        val doorbellName: String
        val snapshot: Bitmap?
        val activityToDismiss: CallActivity?
        synchronized(this) {
            if (activeRingId != ringId) return
            doorbellName = activeDoorbellName
            snapshot = activeSnapshot
            activityToDismiss = if (activeCallActivityRingId == ringId) activeCallActivity?.get() else null
            clearActiveRingLocked(DisconnectCause.MISSED)
            if (activeCallActivityRingId == ringId) {
                activeCallActivity = null
                activeCallActivityRingId = 0L
            }
        }
        Log.i("DoorbellCompanion", "Doorbell ring timed out unanswered")
        stopRingingUi(context, cancelPrewarm = true)
        activityToDismiss?.finishFromRingEnd()
        showCallResult(context, doorbellName, snapshot)
    }

    internal fun showCallResult(
        context: Context, doorbellName: String, snapshot: Bitmap?,
        elsewhere: Boolean = false, join: SharedCall? = null,
    ) {
        createChannel(context)
        val openApp = Intent(context, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        val contentIntent = PendingIntent.getActivity(context, 3, openApp, flags)
        val now = System.currentTimeMillis()
        val notificationId = missedNotificationId.incrementAndGet()
        val joinIntent = join?.let { call ->
            val intent = Intent(context, CallActivity::class.java)
                .setAction("join.${call.ringId}")
                .putExtra(EXTRA_JOIN_RING, call.ringId)
                .putExtra(EXTRA_JOIN_NOTIFICATION, notificationId)
                .putExtra("camera_entity_id", call.camera)
                .putExtra("doorbell_name", doorbellName)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            PendingIntent.getActivity(context, notificationId, intent, flags or PendingIntent.FLAG_ONE_SHOT)
        }

        fun baseBuilder() = Notification.Builder(context, MISSED_CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_doorbell)
            .setColor(0xFF2F6BFF.toInt())
            .setContentTitle(doorbellName)
            .setContentText(if (elsewhere) "Answered elsewhere" else "Missed doorbell")
            .setCategory(if (elsewhere) Notification.CATEGORY_STATUS else Notification.CATEGORY_MISSED_CALL)
            .setWhen(now)
            .setShowWhen(true)
            .setAutoCancel(true)
            .setContentIntent(contentIntent)
            .apply {
                if (joinIntent != null) {
                    val icon = Icon.createWithResource(context, R.drawable.ic_call)
                    addAction(Notification.Action.Builder(icon, "Join call", joinIntent).build())
                }
            }

        val nm = context.getSystemService(NotificationManager::class.java)
        if (snapshot != null) {
            val publicVersion = baseBuilder()
                .setVisibility(Notification.VISIBILITY_PUBLIC)
                .build()
            val thumbnail = ThumbnailUtils.extractThumbnail(snapshot, THUMBNAIL_SIZE_PX, THUMBNAIL_SIZE_PX)
            val rich = baseBuilder()
                .setVisibility(Notification.VISIBILITY_PRIVATE)
                .setPublicVersion(publicVersion)
                .setLargeIcon(thumbnail)
                .setStyle(
                    Notification.BigPictureStyle()
                        .bigPicture(snapshot)
                        .bigLargeIcon(null as Bitmap?)
                )
                .build()
            try {
                nm.notify(notificationId, rich)
                return
            } catch (e: RuntimeException) {
                Log.w("DoorbellCompanion", "Unable to post missed doorbell snapshot: ${e.message}")
            }
        }
        nm.notify(
            notificationId,
            baseBuilder().setVisibility(Notification.VISIBILITY_PUBLIC).build(),
        )
    }

    private fun scaleForNotification(bitmap: Bitmap, maxDimensionPx: Int): Bitmap {
        val largest = max(bitmap.width, bitmap.height)
        val scaled = if (largest > maxDimensionPx && largest > 0) {
            val scale = maxDimensionPx.toFloat() / largest
            val targetWidth = max(1, (bitmap.width * scale).roundToInt())
            val targetHeight = max(1, (bitmap.height * scale).roundToInt())
            Bitmap.createScaledBitmap(bitmap, targetWidth, targetHeight, true)
        } else {
            bitmap
        }
        if (scaled.config == Bitmap.Config.RGB_565) return scaled
        val compact = scaled.copy(Bitmap.Config.RGB_565, false)
        if (compact != null) {
            if (scaled !== bitmap) scaled.recycle()
            return compact
        }
        return scaled
    }

    /**
     * Sound chosen for the Doorbell ringtone channel. Defaults to the phone's ringtone.
     * Null when the user picked None, or Silent (which lowers the channel's importance
     * and leaves its sound set). Some sound pickers store an empty URI for None.
     */
    fun ringtoneUri(context: Context): Uri? {
        createChannel(context)
        val channel = context.getSystemService(NotificationManager::class.java).getNotificationChannel(CHANNEL)
            ?: return RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
        if (channel.importance < NotificationManager.IMPORTANCE_DEFAULT) return null
        return channel.sound?.takeIf { it.toString().isNotEmpty() }
    }

    /**
     * Name of the doorbell ringtone for the app's settings screen. Reads the title from the
     * URI or MediaStore rather than through RingtoneManager.getRingtone, which prepares a
     * MediaPlayer on the calling thread.
     */
    fun ringtoneTitle(context: Context): String {
        val uri = ringtoneUri(context) ?: return "Silent"
        if (uri == Settings.System.DEFAULT_RINGTONE_URI) {
            val phoneRingtone = RingtoneManager.getActualDefaultRingtoneUri(context, RingtoneManager.TYPE_RINGTONE)
                ?.let { soundTitle(context, it) }
            return if (phoneRingtone != null) "Phone ringtone ($phoneRingtone)" else "Phone ringtone"
        }
        return soundTitle(context, uri) ?: "Custom sound"
    }

    private fun soundTitle(context: Context, uri: Uri): String? {
        uri.getQueryParameter("title")?.takeIf { it.isNotBlank() }?.let { return it }
        return try {
            context.contentResolver.query(uri, arrayOf(MediaStore.MediaColumns.TITLE), null, null, null)?.use {
                if (it.moveToFirst()) it.getString(0)?.takeIf(String::isNotBlank) else null
            }
        } catch (e: Exception) {
            null
        }
    }

    /**
     * True when Do Not Disturb is in priority mode and the user turned on Override Do Not Disturb
     * for Doorbell calls (directly, or by allowing the app under Do Not Disturb → Apps). Android
     * then shows the call screen. Total silence and alarms-only modes are always respected, and so
     * are modes that block every app's override (see [dndAllowsOverrides]).
     */
    fun ringsThroughDnd(context: Context): Boolean {
        val nm = context.getSystemService(NotificationManager::class.java)
        if (nm.currentInterruptionFilter != NotificationManager.INTERRUPTION_FILTER_PRIORITY) return false
        createChannel(context)
        if (nm.getNotificationChannel(LOOP_CHANNEL)?.canBypassDnd() != true) return false
        return dndAllowsOverrides(nm)
    }

    /**
     * From Android 15, a Do Not Disturb mode can set "Apps that can interrupt" to None. Channels then
     * keep their override flag, but Android blocks them. The SDK has no public accessor for this
     * (Policy.allowPriorityChannels() is hidden and blocked for reflection), so read it from the
     * active policy's description. If it is missing, assume the override is blocked.
     */
    private fun dndAllowsOverrides(nm: NotificationManager): Boolean {
        if (Build.VERSION.SDK_INT < 35) return true
        return "allowPriorityChannels=true" in nm.consolidatedNotificationPolicy.toString()
    }

    // Priority DND masks the ringer mode. Even with the channel override,
    // respect the phone's actual Silent/Vibrate setting.
    fun effectiveRingerMode(context: Context, throughDnd: Boolean): Int {
        val mode = context.getSystemService(AudioManager::class.java).ringerMode
        return if (throughDnd) Settings.Global.getInt(context.contentResolver, Settings.Global.MODE_RINGER, mode)
        else mode
    }

    /** Opens the system settings for the Doorbell ringtone channel, where its sound is chosen. */
    fun ringtoneSettingsIntent(context: Context): Intent {
        createChannel(context)
        return Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
            .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
            .putExtra(Settings.EXTRA_CHANNEL_ID, CHANNEL)
    }

    private fun callIntent(context: Context, doorbellName: String, cameraEntityId: String?, ringId: Long) =
        Intent(context, CallActivity::class.java)
            .putExtra("doorbell_name", doorbellName)
            .putExtra("camera_entity_id", cameraEntityId)
            .putExtra(EXTRA_RING_ID, ringId)
            .setAction("ring.$ringId")
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)

    fun build(
        context: Context,
        looping: Boolean,
        doorbellName: String = "Doorbell",
        cameraEntityId: String? = null,
        thumbnail: Bitmap? = null,
        publicVersion: Notification? = null,
        ringId: Long = 0L,
    ): Notification {
        createChannel(context)
        val intent = callIntent(context, doorbellName, cameraEntityId, ringId)
        val options = if (Build.VERSION.SDK_INT >= 35) ActivityOptions.makeBasic().apply {
            pendingIntentCreatorBackgroundActivityStartMode = ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOWED
        }.toBundle() else null
        val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        val pending = PendingIntent.getActivity(context, 0, Intent(intent).putExtra("answer", false), flags, options)
        val answer = PendingIntent.getActivity(context, 1, Intent(intent).putExtra("answer", true), flags, options)
        val declineIntent = Intent(context, DeclineReceiver::class.java)
            .setAction("decline.$ringId").putExtra(EXTRA_RING_ID, ringId)
        val decline = PendingIntent.getBroadcast(context, 2, declineIntent, flags)
        val builder = Notification.Builder(context, if (looping) LOOP_CHANNEL else CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_doorbell)
            .setColor(0xFF2F6BFF.toInt())
            .setContentTitle("$doorbellName ringing")
            .setContentText("Someone is at the door")
            .setCategory(Notification.CATEGORY_CALL)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setContentIntent(pending)
            .setFullScreenIntent(pending, true)
            .setOngoing(true)
            .setTimeoutAfter(RING_TIMEOUT_MS)
        if (thumbnail != null) {
            builder.setVisibility(Notification.VISIBILITY_PRIVATE)
                .setPublicVersion(publicVersion)
                .setOnlyAlertOnce(true)
        }
        if (Build.VERSION.SDK_INT >= 31) {
            val caller = Person.Builder().setName(doorbellName).setImportant(true)
            thumbnail?.let { caller.setIcon(Icon.createWithBitmap(it)) }
            builder.setStyle(Notification.CallStyle.forIncomingCall(caller.build(), decline, answer))
        } else {
            thumbnail?.let { builder.setLargeIcon(it) }
            builder.addAction(R.drawable.ic_call_end, "Decline", decline)
            builder.addAction(R.drawable.ic_call, "Answer", answer)
        }
        return builder.build()
    }
}

class RingtoneService : Service() {
    private val main = Handler(Looper.getMainLooper())
    private var player: MediaPlayer? = null
    private var vibrating = false
    private var ringingStartId: Int? = null

    override fun onBind(intent: Intent?): IBinder? = null

    private fun vibrator(): Vibrator =
        if (Build.VERSION.SDK_INT >= 31) {
            getSystemService(VibratorManager::class.java).defaultVibrator
        } else {
            @Suppress("DEPRECATION")
            getSystemService(Vibrator::class.java)
        }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val doorbellName = intent?.getStringExtra("doorbell_name")?.takeIf { it.isNotBlank() } ?: "Doorbell"
        val cameraEntityId = intent?.getStringExtra("camera_entity_id")?.takeIf { it.isNotBlank() }
        val ringId = intent?.getLongExtra(RingNotification.EXTRA_RING_ID, 0L) ?: 0L
        val notification = RingNotification.build(this, true, doorbellName, cameraEntityId, ringId = ringId)
        ringingStartId = startId
        if (cameraEntityId != null && !RingNotification.hasAttachedActivityFor(cameraEntityId)) {
            HomeAssistantPrewarm.start(this, cameraEntityId) { snapshot ->
                RingNotification.recordSnapshot(ringId, snapshot)
                val thumbnail = ThumbnailUtils.extractThumbnail(
                    snapshot,
                    RingNotification.THUMBNAIL_SIZE_PX,
                    RingNotification.THUMBNAIL_SIZE_PX,
                )
                main.post {
                    if (
                        ringingStartId != startId ||
                        !RingNotification.isRingActive(ringId) ||
                        getSystemService(KeyguardManager::class.java).isKeyguardLocked
                    ) {
                        return@post
                    }
                    val manager = getSystemService(NotificationManager::class.java)
                    if (manager.activeNotifications.none { it.id == RingNotification.ID }) return@post
                    val updated = RingNotification.build(
                        this, true, doorbellName, cameraEntityId, thumbnail, publicVersion = notification, ringId = ringId,
                    )
                    manager.notify(RingNotification.ID, updated)
                }
            }
        }
        startForeground(RingNotification.ID, notification)

        val throughDnd = RingNotification.ringsThroughDnd(this)
        val ringerMode = RingNotification.effectiveRingerMode(this, throughDnd)
        val usage = if (throughDnd) AudioAttributes.USAGE_ALARM else AudioAttributes.USAGE_NOTIFICATION_RINGTONE
        if (throughDnd) Log.i("DoorbellCompanion", "Ringing through Do Not Disturb (ringer mode $ringerMode)")
        if (player == null && ringerMode == AudioManager.RINGER_MODE_NORMAL) {
            RingNotification.ringtoneUri(this)?.let { playRingtone(it, usage) }
        }
        if (!vibrating && ringerMode != AudioManager.RINGER_MODE_SILENT) {
            val vib = vibrator()
            val effect = VibrationEffect.createWaveform(longArrayOf(0, 700, 800), 0)
            if (Build.VERSION.SDK_INT >= 33) {
                val vibrationUsage = if (throughDnd) VibrationAttributes.USAGE_ALARM else VibrationAttributes.USAGE_RINGTONE
                vib.vibrate(effect, VibrationAttributes.createForUsage(vibrationUsage))
            } else {
                @Suppress("DEPRECATION")
                vib.vibrate(effect, AudioAttributes.Builder().setUsage(usage).build())
            }
            vibrating = true
        }
        return START_NOT_STICKY
    }

    /** Loops [uri], falling back to the phone's ringtone if the chosen sound cannot be played. */
    private fun playRingtone(uri: Uri, usage: Int) {
        val defaultUri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
        val fallback = {
            if (uri != defaultUri && defaultUri != null && ringingStartId != null) playRingtone(defaultUri, usage)
        }
        val mp = MediaPlayer()
        try {
            player = mp
            mp.apply {
                setAudioAttributes(AudioAttributes.Builder().setUsage(usage).build())
                setDataSource(this@RingtoneService, uri)
                isLooping = true
                setOnPreparedListener { prepared ->
                    if (player !== prepared) return@setOnPreparedListener
                    Log.i("DoorbellCompanion", "Playing ringtone $uri")
                    prepared.start()
                }
                setOnErrorListener { failed, what, extra ->
                    failed.release()
                    if (player === failed) {
                        player = null
                        Log.w("DoorbellCompanion", "Ringtone playback failed for $uri (what=$what, extra=$extra)")
                        fallback()
                    }
                    true
                }
                prepareAsync()
            }
        } catch (e: Exception) {
            Log.w("DoorbellCompanion", "Unable to start ringtone $uri: ${e.message}")
            mp.release()
            if (player === mp) player = null
            fallback()
        }
    }

    override fun onDestroy() {
        ringingStartId = null
        player?.release()
        player = null
        vibrator().cancel()
        super.onDestroy()
    }
}

class DeclineReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val result = goAsync()
        RingNotification.decline(context, intent.getLongExtra(RingNotification.EXTRA_RING_ID, 0L)) {
            result.finish()
        }
    }
}
