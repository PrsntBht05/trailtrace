package app.trailtrace

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInstaller
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.widget.Toast
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.android.FlutterActivity
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.util.concurrent.Executors

private const val UPDATE_CHANNEL = "app.trailtrace/updates"

class MainActivity : FlutterActivity() {
    private val installerExecutor = Executors.newSingleThreadExecutor()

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
