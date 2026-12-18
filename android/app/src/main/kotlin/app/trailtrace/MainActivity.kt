package app.trailtrace

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.hardware.GeomagneticField
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.widget.Toast
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.android.FlutterActivity
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.util.concurrent.Executors

private const val UPDATE_CHANNEL = "app.trailtrace/updates"
private const val COMPASS_EVENTS_CHANNEL = "app.trailtrace/compass/events"
private const val COMPASS_LOCATION_CHANNEL = "app.trailtrace/compass/location"

class MainActivity : FlutterActivity(), EventChannel.StreamHandler, SensorEventListener {
    private val installerExecutor = Executors.newSingleThreadExecutor()
    private var compassEventSink: EventChannel.EventSink? = null
    private var compassSensorManager: SensorManager? = null
    private var compassLocation: Triple<Double, Double, Double>? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, UPDATE_CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method != "installApk") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }

                val apk = call.argument<String>("path")?.let(::File)
                if (apk == null || !apk.isFile) {
                    result.error("apk_missing", "The downloaded update file is missing.", null)
                    return@setMethodCallHandler
                }

                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                    !packageManager.canRequestPackageInstalls()
                ) {
                    try {
                        startActivity(
                            Intent(
                                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                Uri.parse("package:$packageName")
                            )
                        )
                        result.error(
                            "install_permission_required",
                            "Allow TrailTrace to install updates, then return and tap Update again.",
                            null
                        )
                    } catch (error: Exception) {
                        result.error("install_settings_unavailable", error.message, null)
                    }
                    return@setMethodCallHandler
                }

                installerExecutor.execute {
                    try {
                        val installer = packageManager.packageInstaller
                        val params = PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL)
                        params.setAppPackageName(packageName)
                        params.setSize(apk.length())
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                            params.setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_REQUIRED)
                        }

                        val sessionId = installer.createSession(params)
                        try {
                            installer.openSession(sessionId).use { session ->
                                FileInputStream(apk).use { input ->
                                    session.openWrite(apk.name, 0, apk.length()).use { output ->
                                        input.copyTo(output)
                                        session.fsync(output)
                                    }
                                }

                                val statusIntent = Intent(this, PackageInstallStatusReceiver::class.java)
                                val statusPendingIntent = PendingIntent.getBroadcast(
                                    this,
                                    sessionId,
                                    statusIntent,
                                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE
                                )
                                session.commit(statusPendingIntent.intentSender)
                            }
                            runOnUiThread { result.success(null) }
                        } catch (error: Exception) {
                            installer.abandonSession(sessionId)
                            throw error
                        }
                    } catch (error: Exception) {
                        runOnUiThread {
                            result.error("install_failed", error.message ?: "Android could not start the installer.", null)
                        }
                    }
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, COMPASS_LOCATION_CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method == "setCompassLocation") {
                    val latitude = call.argument<Double>("latitude")
                    val longitude = call.argument<Double>("longitude")
                    val altitude = call.argument<Double>("altitude") ?: 0.0
                    if (latitude == null || longitude == null) {
                        result.error("invalid_location", "A GPS location is required for compass correction.", null)
                    } else {
                        compassLocation = Triple(latitude, longitude, altitude)
                        result.success(null)
                    }
                } else {
                    result.notImplemented()
                }
            }
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, COMPASS_EVENTS_CHANNEL)
            .setStreamHandler(this)
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        compassEventSink = events
        val manager = getSystemService(SENSOR_SERVICE) as SensorManager
        compassSensorManager = manager
        val sensor = manager.getDefaultSensor(Sensor.TYPE_ROTATION_VECTOR)
        if (sensor == null) {
            events?.error("compass_unavailable", "This phone does not provide a compass sensor.", null)
            return
        }
        manager.registerListener(this, sensor, SensorManager.SENSOR_DELAY_UI)
    }

    override fun onCancel(arguments: Any?) {
        compassSensorManager?.unregisterListener(this)
        compassEventSink = null
    }

    override fun onSensorChanged(event: SensorEvent?) {
        if (event == null || event.sensor.type != Sensor.TYPE_ROTATION_VECTOR) return
        val rotationMatrix = FloatArray(9)
        SensorManager.getRotationMatrixFromVector(rotationMatrix, event.values)
        val orientation = FloatArray(3)
        SensorManager.getOrientation(rotationMatrix, orientation)
        var heading = Math.toDegrees(orientation[0].toDouble())
        val location = compassLocation
        if (location != null) {
            heading += GeomagneticField(
                location.first.toFloat(),
                location.second.toFloat(),
                location.third.toFloat(),
                System.currentTimeMillis()
            ).declination.toDouble()
        }
        compassEventSink?.success((heading % 360.0 + 360.0) % 360.0)
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {
        // Android reports compass accuracy through calibration prompts at system level.
    }
}

class PackageInstallStatusReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)) {
            PackageInstaller.STATUS_PENDING_USER_ACTION -> {
                @Suppress("DEPRECATION")
                val confirmationIntent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)
                } else {
                    intent.getParcelableExtra(Intent.EXTRA_INTENT)
                }
                confirmationIntent?.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                if (confirmationIntent != null) context.startActivity(confirmationIntent)
            }
            PackageInstaller.STATUS_FAILURE,
            PackageInstaller.STATUS_FAILURE_ABORTED,
            PackageInstaller.STATUS_FAILURE_BLOCKED,
            PackageInstaller.STATUS_FAILURE_CONFLICT,
            PackageInstaller.STATUS_FAILURE_INCOMPATIBLE,
            PackageInstaller.STATUS_FAILURE_INVALID,
            PackageInstaller.STATUS_FAILURE_STORAGE -> {
                Toast.makeText(context, "TrailTrace update could not be installed.", Toast.LENGTH_LONG).show()
            }
        }
    }
}
