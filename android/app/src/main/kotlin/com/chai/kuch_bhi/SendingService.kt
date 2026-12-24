package com.chai.kuch_bhi

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.StatFs
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * Round 2 D8: keeps the app running while something is being sent and nobody
 * looks. Runs only then: the Dart side says what is left to send, and leaving
 * the app with something left starts it. Everything is on the main thread.
 *
 * The notification never names a chat or shows a picture.
 */
class SendingService : Service() {
    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        running = this
        Sending.onStarted()
        // Always first: Android kills an app that starts a service and doesn't.
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(NOTIFICATION, Sending.notification(this), ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(NOTIFICATION, Sending.notification(this))
        }
        if (!Sending.wanted) finish() else stayAwake()
        return START_NOT_STICKY
    }

    fun refresh() {
        getSystemService(NotificationManager::class.java).notify(NOTIFICATION, Sending.notification(this))
        stayAwake()
    }

    // Timed, so a hang can't keep the phone awake; every step renews it.
    private fun stayAwake() {
        val lock = wakeLock ?: getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "kuch_bhi:sending")
            .apply { setReferenceCounted(false) }
            .also { wakeLock = it }
        lock.acquire(10 * 60 * 1000L)
    }

    fun finish() {
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
        running = null
    }

    // Android 15 and up: a day's six hours in the background are used up.
    override fun onTimeout(startId: Int, fgsType: Int) {
        Sending.stop(applicationContext, early = true)
    }

    override fun onDestroy() {
        if (running === this) running = null
        wakeLock?.takeIf { it.isHeld }?.release()
        super.onDestroy()
    }

    companion object {
        const val NOTIFICATION = 7301
        var running: SendingService? = null
    }
}

/** What is being sent, as the Dart side last said it, and who keeps it going. */
object Sending {
    private const val TAG = "KuchBhi"
    private const val QUIET = "kb_sending"
    private const val FAILED = "kb_send_failed"
    private const val LATER_NOTE = 7302
    private const val FAILED_NOTE = 7303

    private val main = Handler(Looper.getMainLooper())
    private var active = false
    private var visible = false
    private var starting = false // asked for, onStartCommand not reached yet
    private var title = ""
    private var text: String? = null
    private var percent: Int? = null

    /** Title and text for when it stops before everything is sent. */
    private var later: Pair<String, String>? = null
    private var quietName = "Sending"

    /** The app was swiped away mid-send: its engine lives on until done. */
    private var kept: FlutterEngine? = null

    val wanted get() = active && !visible

    fun register(context: Context, messenger: BinaryMessenger) {
        MethodChannel(messenger, "kuch_bhi/sending").setMethodCallHandler { call, result ->
            fun arg(name: String) = call.argument<String>(name) ?: ""
            when (call.method) {
                "freeBytes" -> return@setMethodCallHandler result.success(
                    StatFs(context.filesDir.path).availableBytes,
                )
                "update" -> {
                    active = true
                    title = arg("title")
                    text = call.argument<String>("text")
                    percent = call.argument<Int>("percent")
                    later = arg("laterTitle") to arg("laterText")
                    quietName = arg("channel")
                    SendingService.running?.refresh() ?: start(context)
                }
                "stop" -> stop(context, early = call.argument<Boolean>("early") == true)
                "failed" -> if (!visible) {
                    note(context, FAILED_NOTE, FAILED, arg("channel"), arg("title"), arg("text"))
                }
                else -> return@setMethodCallHandler result.notImplemented()
            }
            result.success(null)
        }
    }

    fun onStarted() {
        starting = false
    }

    fun onAppVisible(context: Context) {
        visible = true
        SendingService.running?.finish()
        val notes = context.getSystemService(NotificationManager::class.java)
        notes.cancel(LATER_NOTE)
        notes.cancel(FAILED_NOTE)
    }

    fun onAppLeft(context: Context) {
        visible = false
        start(context)
    }

    /** True = the engine must outlive its screen. */
    fun keep(engine: FlutterEngine?): Boolean {
        if (!active || engine == null || !(starting || SendingService.running != null)) return false
        kept = engine
        return true
    }

    /** A new screen starts its own engine and picks up what is left. */
    fun dropKept() {
        kept?.destroy()
        kept = null
        active = false
    }

    private fun start(context: Context) {
        if (!wanted || starting || SendingService.running != null) return
        try {
            ContextCompat.startForegroundService(context, Intent(context, SendingService::class.java))
            starting = true
        } catch (e: IllegalStateException) {
            // Too long after the app was left. It goes on as far as Android
            // lets it; opening the app sends the rest.
            Log.w(TAG, "[Sending] not started: ${e.javaClass.simpleName}")
        }
    }

    /** [early] = something is still unsent: the person is told. */
    fun stop(context: Context, early: Boolean) {
        val note = later
        active = false
        SendingService.running?.finish()
        if (early && !visible && note != null) {
            note(context, LATER_NOTE, QUIET, quietName, note.first, note.second)
        }
        val engine = kept ?: return
        // A moment for the last database writes.
        main.postDelayed({
            if (kept === engine && !active) {
                kept = null
                engine.destroy()
            }
        }, 2000)
    }

    fun notification(context: Context): Notification = builder(context, QUIET, quietName)
        .setSmallIcon(android.R.drawable.stat_sys_upload)
        .setContentTitle(title)
        .setContentText(text)
        .setOngoing(true)
        .setOnlyAlertOnce(true)
        .apply { percent?.let { setProgress(100, it, false) } }
        .setCategory(NotificationCompat.CATEGORY_PROGRESS)
        .build()

    private fun note(context: Context, id: Int, channel: String, name: String, title: String, text: String) {
        context.getSystemService(NotificationManager::class.java).notify(
            id,
            builder(context, channel, name)
                .setSmallIcon(android.R.drawable.stat_notify_error)
                .setContentTitle(title)
                .setContentText(text)
                .setAutoCancel(true)
                .build(),
        )
    }

    private fun builder(context: Context, channel: String, name: String): NotificationCompat.Builder {
        if (Build.VERSION.SDK_INT >= 26) {
            val quiet = channel == QUIET
            context.getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(
                    channel,
                    name,
                    if (quiet) NotificationManager.IMPORTANCE_LOW else NotificationManager.IMPORTANCE_DEFAULT,
                ).apply { setShowBadge(!quiet) },
            )
        }
        val open = context.packageManager.getLaunchIntentForPackage(context.packageName)
        return NotificationCompat.Builder(context, channel)
            .setContentIntent(
                PendingIntent.getActivity(context, 0, open, PendingIntent.FLAG_IMMUTABLE),
            )
    }
}
