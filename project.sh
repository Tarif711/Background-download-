#!/bin/bash
set -e
mkdir -p "app"
cat > "app/build.gradle.kts" <<'FASTDL_EOF'
plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.example.fastdl"
    compileSdk = 35
    defaultConfig {
        applicationId = "com.example.fastdl"
        minSdk = 24
        targetSdk = 35
        versionCode = 1
        versionName = "1.0"
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
}

dependencies {
    implementation("androidx.core:core-ktx:1.15.0")
    implementation("androidx.appcompat:appcompat:1.7.0")
    implementation("androidx.lifecycle:lifecycle-runtime-ktx:2.8.7")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.9.0")
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
}

FASTDL_EOF
mkdir -p "app/src/main"
cat > "app/src/main/AndroidManifest.xml" <<'FASTDL_EOF'
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android">

    <uses-permission android:name="android.permission.INTERNET" />
    <uses-permission android:name="android.permission.ACCESS_NETWORK_STATE" />
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE" />
    <uses-permission android:name="android.permission.FOREGROUND_SERVICE_DATA_SYNC" />
    <uses-permission android:name="android.permission.POST_NOTIFICATIONS" />
    <uses-permission android:name="android.permission.WAKE_LOCK" />

    <application
        android:allowBackup="true"
        android:icon="@android:drawable/sym_def_app_icon"
        android:label="FastDL"
        android:theme="@style/Theme.AppCompat.DayNight.DarkActionBar">

        <activity
            android:name=".MainActivity"
            android:exported="true"
            android:launchMode="singleTop">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
            </intent-filter>
        </activity>

        <service
            android:name=".DownloadService"
            android:exported="false"
            android:foregroundServiceType="dataSync" />
    </application>
</manifest>

FASTDL_EOF
mkdir -p "app/src/main/java/com/example/fastdl"
cat > "app/src/main/java/com/example/fastdl/DownloadService.kt" <<'FASTDL_EOF'
package com.example.fastdl

import android.app.*
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import okhttp3.Dispatcher
import okhttp3.OkHttpClient
import java.io.File
import java.util.concurrent.TimeUnit

enum class Status { IDLE, DOWNLOADING, WAITING_FOR_NETWORK, PAUSED, COMPLETED, ERROR }

data class UiState(
    val status: Status = Status.IDLE,
    val done: Long = 0,
    val total: Long = -1,
    val speed: Long = 0,
    val fileName: String = "",
    val message: String = "",
)

class DownloadService : Service() {

    companion object {
        const val ACTION_START = "fastdl.START"
        const val ACTION_PAUSE = "fastdl.PAUSE"
        const val ACTION_RESUME = "fastdl.RESUME"
        const val ACTION_CANCEL = "fastdl.CANCEL"
        const val EXTRA_URL = "url"
        private const val CHANNEL = "downloads"
        private const val NOTIF_ID = 1

        /** Observed by the UI. */
        val state = MutableStateFlow(UiState())
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val online = MutableStateFlow(false)
    private lateinit var client: OkHttpClient
    private lateinit var cm: ConnectivityManager
    private lateinit var nm: NotificationManager
    private lateinit var prefs: SharedPreferences
    private var wakeLock: PowerManager.WakeLock? = null
    private var job: Job? = null
    private var url = ""
    private var currentNet: Network? = null
    @Volatile private var ui = UiState()

    // ---------- lifecycle ----------

    override fun onCreate() {
        super.onCreate()
        nm = getSystemService(NotificationManager::class.java)
        cm = getSystemService(ConnectivityManager::class.java)
        prefs = getSharedPreferences("fastdl", Context.MODE_PRIVATE)
        if (Build.VERSION.SDK_INT >= 26) {
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL, "Downloads", NotificationManager.IMPORTANCE_LOW)
            )
        }
        client = OkHttpClient.Builder()
            .dispatcher(Dispatcher().apply { maxRequests = 64; maxRequestsPerHost = 16 })
            .connectTimeout(10, TimeUnit.SECONDS)
            .readTimeout(15, TimeUnit.SECONDS)          // dead sockets surface quickly
            .retryOnConnectionFailure(true)
            .build()
        online.value = cm.getNetworkCapabilities(cm.activeNetwork)?.isUsable() == true
        cm.registerDefaultNetworkCallback(networkCallback)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        goForeground()                                   // must run on every start
        when (intent?.action) {
            ACTION_START -> {
                url = intent.getStringExtra(EXTRA_URL).orEmpty().trim()
                if (url.isEmpty()) { stopSelf(); return START_NOT_STICKY }
                prefs.edit().putString("active_url", url).apply()
                startDownload()
            }
            ACTION_PAUSE -> pause()
            ACTION_RESUME -> if (url.isNotEmpty()) startDownload()
            ACTION_CANCEL -> cancel()
            null -> {                                    // restarted by the system after process death
                url = prefs.getString("active_url", null) ?: run { stopSelf(); return START_NOT_STICKY }
                startDownload()
            }
        }
        return START_STICKY
    }

    /** Android 15+: dataSync services get a ~6h/day budget. Stop cleanly; progress is saved. */
    override fun onTimeout(startId: Int, fgsType: Int) {
        pause()
        stopForeground(STOP_FOREGROUND_DETACH)
        stopSelf()
    }

    override fun onDestroy() {
        runCatching { cm.unregisterNetworkCallback(networkCallback) }
        releaseWakeLock()
        scope.cancel()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    // ---------- network monitoring ----------

    private fun NetworkCapabilities.isUsable() =
        hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
            hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)

    private val networkCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            if (currentNet != null && currentNet != network) dropStaleConnections() // Wi-Fi <-> mobile
            currentNet = network
        }

        override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
            currentNet = network
            online.value = caps.isUsable()
            refresh()
        }

        override fun onLost(network: Network) {
            if (network == currentNet) {                 // ignore late "lost" of the old network
                currentNet = null
                online.value = false
                dropStaleConnections()
                refresh()
            }
        }
    }

    /** Kill sockets bound to the dead network; segments reconnect on the new one. */
    private fun dropStaleConnections() {
        client.dispatcher.cancelAll()
        client.connectionPool.evictAll()
    }

    // ---------- download control ----------

    private fun startDownload() {
        job?.cancel()
        acquireWakeLock()
        val dest = File(getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS), fileNameFor(url))
        ui = UiState(Status.DOWNLOADING, fileName = dest.name)
        refresh()
        job = scope.launch {
            try {
                Downloader(client, online, prefs) { p ->
                    ui = ui.copy(done = p.done, total = p.total, speed = p.bytesPerSec)
                    refresh()
                }.download(url, dest)
                ui = ui.copy(status = Status.COMPLETED, speed = 0)
                prefs.edit().remove("active_url").apply()
                releaseWakeLock()
                refresh()
                stopForeground(STOP_FOREGROUND_DETACH)
                stopSelf()
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {                     // only truly unrecoverable errors land here
                ui = ui.copy(status = Status.ERROR, speed = 0, message = e.message.orEmpty())
                releaseWakeLock()
                refresh()
            }
        }
    }

    private fun pause() {
        job?.cancel()
        releaseWakeLock()
        ui = ui.copy(status = Status.PAUSED, speed = 0)
        refresh()
    }

    private fun cancel() {
        job?.cancel()
        releaseWakeLock()
        File(getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS), fileNameFor(url)).delete()
        prefs.edit().remove("active_url").remove("state_" + url.hashCode()).apply()
        ui = UiState()
        state.value = ui
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    private fun fileNameFor(u: String): String =
        (Uri.parse(u).lastPathSegment ?: "download.bin")
            .replace(Regex("[\\\\/:*?\"<>|]"), "_").ifBlank { "download.bin" }

    // ---------- wake lock ----------

    private fun acquireWakeLock() {
        if (wakeLock?.isHeld == true) return
        wakeLock = getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "fastdl:download")
            .apply { setReferenceCounted(false); acquire(4 * 60 * 60 * 1000L) }
    }

    private fun releaseWakeLock() {
        wakeLock?.takeIf { it.isHeld }?.release()
        wakeLock = null
    }

    // ---------- state + notification ----------

    private fun refresh() {
        val offline = !online.value && ui.status == Status.DOWNLOADING
        val s = if (offline) ui.copy(status = Status.WAITING_FOR_NETWORK, speed = 0) else ui
        state.value = s
        if (s.status != Status.IDLE) nm.notify(NOTIF_ID, buildNotification(s))
    }

    private fun goForeground() {
        val type = if (Build.VERSION.SDK_INT >= 29) ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC else 0
        ServiceCompat.startForeground(this, NOTIF_ID, buildNotification(state.value), type)
    }

    private fun action(label: String, act: String, code: Int): NotificationCompat.Action {
        val i = Intent(this, DownloadService::class.java).setAction(act)
        val flags = PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        val pi = if (Build.VERSION.SDK_INT >= 26) PendingIntent.getForegroundService(this, code, i, flags)
        else PendingIntent.getService(this, code, i, flags)
        return NotificationCompat.Action(0, label, pi)
    }

    private fun buildNotification(s: UiState): Notification {
        val pct = if (s.total > 0) (s.done * 100 / s.total).toInt() else 0
        val text = when (s.status) {
            Status.DOWNLOADING -> "$pct% • ${android.text.format.Formatter.formatFileSize(this, s.speed)}/s"
            Status.WAITING_FOR_NETWORK -> "Waiting for network… $pct%"
            Status.PAUSED -> "Paused at $pct%"
            Status.COMPLETED -> "Download complete"
            Status.ERROR -> "Stopped: ${s.message}"
            Status.IDLE -> "Starting…"
        }
        val open = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE
        )
        val b = NotificationCompat.Builder(this, CHANNEL)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setContentTitle(s.fileName.ifEmpty { "FastDL" })
            .setContentText(text)
            .setContentIntent(open)
            .setOnlyAlertOnce(true)
            .setOngoing(s.status != Status.COMPLETED && s.status != Status.ERROR)
        val active = s.status == Status.DOWNLOADING || s.status == Status.WAITING_FOR_NETWORK
        if (active) b.setProgress(100, pct, s.total <= 0).addAction(action("Pause", ACTION_PAUSE, 1))
        if (s.status == Status.PAUSED || s.status == Status.ERROR) b.addAction(action("Resume", ACTION_RESUME, 2))
        if (s.status != Status.COMPLETED) b.addAction(action("Cancel", ACTION_CANCEL, 3))
        return b.build()
    }
}

FASTDL_EOF
mkdir -p "app/src/main/java/com/example/fastdl"
cat > "app/src/main/java/com/example/fastdl/Downloader.kt" <<'FASTDL_EOF'
package com.example.fastdl

import android.content.SharedPreferences
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.first
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.util.concurrent.atomic.AtomicLong

/** Errors retrying can never fix (404, 403, disk full...). Everything else is retried forever. */
class FatalDownloadException(msg: String) : RuntimeException(msg)

data class Progress(val done: Long, val total: Long, val bytesPerSec: Long)

class Segment(val start: Long, val end: Long) {          // end is inclusive
    val done = AtomicLong(0)
    @Volatile var finished = false
    val length get() = end - start + 1
}

class Downloader(
    private val client: OkHttpClient,
    private val online: StateFlow<Boolean>,
    private val prefs: SharedPreferences,
    private val onProgress: (Progress) -> Unit,
) {
    companion object {
        private const val MAX_SEGMENTS = 8
        private const val MIN_SEGMENT_BYTES = 2L * 1024 * 1024
        private const val MAX_BACKOFF = 10_000L
    }

    suspend fun download(url: String, dest: File) = withContext(Dispatchers.IO) {
        val (total, rangeOk) = probe(url)
        val canSplit = rangeOk && total > 0
        val n = if (canSplit) (total / MIN_SEGMENT_BYTES).toInt().coerceIn(1, MAX_SEGMENTS) else 1
        val segs = if (canSplit) {
            val size = total / n
            List(n) { i -> Segment(i * size, if (i == n - 1) total - 1 else (i + 1) * size - 1) }
        } else listOf(Segment(0, total - 1))             // unknown length => length <= 0

        // Resume from a previous run (pause, crash or process death) if the file matches.
        val key = "state_" + url.hashCode()
        val saved = prefs.getString(key, null)?.split(":")
        val savedDone = saved?.getOrNull(1)?.split(",")?.mapNotNull { it.toLongOrNull() }
        if (canSplit && dest.exists() && saved?.get(0)?.toLongOrNull() == total && savedDone?.size == n) {
            segs.forEachIndexed { i, s ->
                s.done.set(savedDone[i].coerceAtMost(s.length))
                s.finished = s.done.get() >= s.length
            }
        } else {
            dest.delete()
            if (canSplit) RandomAccessFile(dest, "rw").use { it.setLength(total) }
        }

        fun sum() = segs.sumOf { it.done.get() }
        fun save() = prefs.edit().putString(key, "$total:" + segs.joinToString(",") { it.done.get().toString() }).apply()

        coroutineScope {
            val ticker = launch {
                var last = sum(); var speed = 0L
                while (isActive) {
                    delay(500)
                    val now = sum()
                    speed = (speed * 0.6 + (now - last) * 2 * 0.4).toLong()   // smoothed bytes/s
                    last = now
                    save(); onProgress(Progress(now, total, speed))
                }
            }
            try {
                segs.map { s -> async { runSegment(url, dest, s, canSplit) } }.awaitAll()
            } finally {
                ticker.cancel(); save()
            }
        }
        prefs.edit().remove(key).apply()
        onProgress(Progress(segs.sumOf { it.done.get() }, total, 0))
    }

    /** Learns file size and whether the server supports Range requests. Retries until online. */
    private suspend fun probe(url: String): Pair<Long, Boolean> {
        var backoff = 1000L
        while (true) {
            online.first { it }
            try {
                val req = Request.Builder().url(url).header("Range", "bytes=0-0").build()
                client.newCall(req).execute().use { r ->
                    return when {
                        r.code == 206 ->
                            (r.header("Content-Range")?.substringAfter('/')?.toLongOrNull() ?: -1L) to true
                        r.isSuccessful -> (r.header("Content-Length")?.toLongOrNull() ?: -1L) to false
                        r.code in 500..599 || r.code == 429 -> throw IOException("HTTP ${r.code}")
                        else -> throw FatalDownloadException("Server returned HTTP ${r.code}")
                    }
                }
            } catch (e: IOException) {
                currentCoroutineContext().ensureActive()
                delay(backoff); backoff = minOf(backoff * 2, MAX_BACKOFF)
            }
        }
    }

    private suspend fun runSegment(url: String, dest: File, seg: Segment, ranged: Boolean) {
        var backoff = 1000L
        while (!seg.finished) {
            online.first { it }                           // pause here while offline
            val rb = Request.Builder().url(url)
            if (ranged) rb.header("Range", "bytes=${seg.start + seg.done.get()}-${seg.end}")
            val call = client.newCall(rb.build())
            val h = currentCoroutineContext().job.invokeOnCompletion { call.cancel() }
            try {
                call.execute().use { resp ->
                    when {
                        resp.code in 500..599 || resp.code == 429 -> throw IOException("HTTP ${resp.code}")
                        ranged && resp.code != 206 -> throw FatalDownloadException("Range not honoured (HTTP ${resp.code})")
                        !resp.isSuccessful -> throw FatalDownloadException("Server returned HTTP ${resp.code}")
                    }
                    if (!ranged) seg.done.set(0)          // no Range support: must restart from 0
                    RandomAccessFile(dest, "rw").use { raf ->
                        if (ranged) raf.seek(seg.start + seg.done.get()) else raf.setLength(0)
                        val src = resp.body!!.byteStream()
                        val buf = ByteArray(64 * 1024)
                        while (true) {
                            val r = src.read(buf)
                            if (r < 0) break
                            raf.write(buf, 0, r)
                            seg.done.addAndGet(r.toLong())
                            backoff = 1000L
                        }
                    }
                    if (seg.length <= 0 || seg.done.get() >= seg.length) seg.finished = true
                }
            } catch (e: IOException) {
                currentCoroutineContext().ensureActive()  // rethrows if paused/cancelled
                if (e.message?.contains("ENOSPC") == true) throw FatalDownloadException("Not enough storage space")
                delay(backoff); backoff = minOf(backoff * 2, MAX_BACKOFF)
            } finally {
                h.dispose()
            }
        }
    }
}

FASTDL_EOF
mkdir -p "app/src/main/java/com/example/fastdl"
cat > "app/src/main/java/com/example/fastdl/MainActivity.kt" <<'FASTDL_EOF'
package com.example.fastdl

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.text.format.Formatter
import android.widget.Button
import android.widget.EditText
import android.widget.ProgressBar
import android.widget.TextView
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.launch

class MainActivity : AppCompatActivity() {

    private lateinit var btnPause: Button

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContentView(R.layout.activity_main)

        val url = findViewById<EditText>(R.id.url)
        val btnStart = findViewById<Button>(R.id.start)
        btnPause = findViewById(R.id.pause)
        val btnCancel = findViewById<Button>(R.id.cancel)
        val bar = findViewById<ProgressBar>(R.id.bar)
        val percent = findViewById<TextView>(R.id.percent)
        val speed = findViewById<TextView>(R.id.speed)
        val status = findViewById<TextView>(R.id.status)

        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)

        btnStart.setOnClickListener { send(DownloadService.ACTION_START, url.text.toString()) }
        btnPause.setOnClickListener {
            val s = DownloadService.state.value.status
            send(if (s == Status.PAUSED || s == Status.ERROR) DownloadService.ACTION_RESUME
                 else DownloadService.ACTION_PAUSE)
        }
        btnCancel.setOnClickListener { send(DownloadService.ACTION_CANCEL) }

        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                DownloadService.state.collect { s ->
                    val known = s.total > 0
                    bar.isIndeterminate = !known && s.status == Status.DOWNLOADING
                    bar.max = 1000
                    if (known) bar.progress = (s.done * 1000 / s.total).toInt()
                    percent.text = if (known) "${s.done * 100 / s.total}%  (" +
                        "${Formatter.formatFileSize(this@MainActivity, s.done)} / " +
                        "${Formatter.formatFileSize(this@MainActivity, s.total)})" else "—"
                    speed.text = "${Formatter.formatFileSize(this@MainActivity, s.speed)}/s"
                    status.text = when (s.status) {
                        Status.IDLE -> "Idle"
                        Status.DOWNLOADING -> "Downloading"
                        Status.WAITING_FOR_NETWORK -> "Waiting for network — will resume automatically"
                        Status.PAUSED -> "Paused"
                        Status.COMPLETED -> "Completed: ${s.fileName}"
                        Status.ERROR -> "Stopped: ${s.message}"
                    }
                    btnPause.text =
                        if (s.status == Status.PAUSED || s.status == Status.ERROR) "Resume" else "Pause"
                }
            }
        }
    }

    private fun send(action: String, url: String? = null) {
        val i = Intent(this, DownloadService::class.java).setAction(action)
        if (url != null) i.putExtra(DownloadService.EXTRA_URL, url)
        ContextCompat.startForegroundService(this, i)
    }
}

FASTDL_EOF
mkdir -p "app/src/main/res/layout"
cat > "app/src/main/res/layout/activity_main.xml" <<'FASTDL_EOF'
<?xml version="1.0" encoding="utf-8"?>
<LinearLayout xmlns:android="http://schemas.android.com/apk/res/android"
    android:layout_width="match_parent"
    android:layout_height="match_parent"
    android:orientation="vertical"
    android:padding="16dp">

    <EditText
        android:id="@+id/url"
        android:layout_width="match_parent"
        android:layout_height="wrap_content"
        android:hint="https://example.com/file.zip"
        android:inputType="textUri" />

    <LinearLayout
        android:layout_width="match_parent"
        android:layout_height="wrap_content"
        android:layout_marginTop="8dp"
        android:orientation="horizontal">

        <Button android:id="@+id/start" android:layout_width="0dp" android:layout_height="wrap_content"
            android:layout_weight="1" android:text="Start" />
        <Button android:id="@+id/pause" android:layout_width="0dp" android:layout_height="wrap_content"
            android:layout_weight="1" android:text="Pause" />
        <Button android:id="@+id/cancel" android:layout_width="0dp" android:layout_height="wrap_content"
            android:layout_weight="1" android:text="Cancel" />
    </LinearLayout>

    <ProgressBar
        android:id="@+id/bar"
        style="?android:attr/progressBarStyleHorizontal"
        android:layout_width="match_parent"
        android:layout_height="wrap_content"
        android:layout_marginTop="24dp" />

    <TextView android:id="@+id/percent" android:layout_width="wrap_content"
        android:layout_height="wrap_content" android:layout_marginTop="8dp" android:textSize="18sp" />
    <TextView android:id="@+id/speed" android:layout_width="wrap_content"
        android:layout_height="wrap_content" android:layout_marginTop="4dp" />
    <TextView android:id="@+id/status" android:layout_width="wrap_content"
        android:layout_height="wrap_content" android:layout_marginTop="4dp" />
</LinearLayout>

FASTDL_EOF
mkdir -p "."
cat > "build.gradle.kts" <<'FASTDL_EOF'
plugins {
    id("com.android.application") version "8.7.3" apply false
    id("org.jetbrains.kotlin.android") version "2.0.21" apply false
}

FASTDL_EOF
mkdir -p "."
cat > "gradle.properties" <<'FASTDL_EOF'
org.gradle.jvmargs=-Xmx3g -Dfile.encoding=UTF-8
android.useAndroidX=true
kotlin.code.style=official

FASTDL_EOF
mkdir -p "."
cat > "settings.gradle.kts" <<'FASTDL_EOF'
pluginManagement {
    repositories { google(); mavenCentral(); gradlePluginPortal() }
}
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories { google(); mavenCentral() }
}
rootProject.name = "FastDL"
include(":app")

FASTDL_EOF
