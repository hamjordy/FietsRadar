#!/usr/bin/env bash
set -euo pipefail

if ! command -v flutter >/dev/null 2>&1; then
  echo "Flutter SDK is not installed or is not on PATH." >&2
  exit 1
fi

if [[ ! -d android ]]; then
  flutter create . --no-pub --platforms=android --project-name=fietsradar --org=nl.fietsradar
fi

manifest="android/app/src/main/AndroidManifest.xml"
if [[ ! -f "$manifest" ]]; then
  echo "Expected Android manifest was not generated: $manifest" >&2
  exit 1
fi

python3 - "$manifest" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
content = path.read_text(encoding="utf-8")
permissions = [
    "android.permission.INTERNET",
    "android.permission.ACCESS_COARSE_LOCATION",
    "android.permission.ACCESS_FINE_LOCATION",
    "android.permission.FOREGROUND_SERVICE",
    "android.permission.FOREGROUND_SERVICE_LOCATION",
    "android.permission.POST_NOTIFICATIONS",
]
missing = [
    f'    <uses-permission android:name="{permission}" />'
    for permission in permissions
    if f'android:name="{permission}"' not in content
]
if missing:
    marker = "    <application"
    if marker not in content:
        raise SystemExit("Could not locate <application> in AndroidManifest.xml")
    content = content.replace(marker, "\n".join(missing) + "\n" + marker, 1)
    path.write_text(content, encoding="utf-8")
PY

# Ask for Android 13+ notification permission before starting foreground navigation.
kotlin_dir="android/app/src/main/kotlin/nl/fietsradar/fietsradar"
mkdir -p "$kotlin_dir"
main_activity="$kotlin_dir/MainActivity.kt"
if [[ ! -f "$main_activity" ]]; then
  cat > "$main_activity" <<'KOTLIN'
package nl.fietsradar.fietsradar

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val channelName = "nl.fietsradar/permissions"
    private val notificationRequestCode = 4107
    private var pendingNotificationResult: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                if (call.method != "requestNotificationPermission") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }

                if (Build.VERSION.SDK_INT < 33 ||
                    ContextCompat.checkSelfPermission(
                        this,
                        Manifest.permission.POST_NOTIFICATIONS
                    ) == PackageManager.PERMISSION_GRANTED
                ) {
                    result.success(true)
                    return@setMethodCallHandler
                }

                if (pendingNotificationResult != null) {
                    result.error("REQUEST_IN_PROGRESS", "Notification permission request is already active.", null)
                    return@setMethodCallHandler
                }

                pendingNotificationResult = result
                requestPermissions(
                    arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                    notificationRequestCode
                )
            }
    }

    @Deprecated("Deprecated in Android API; retained for FlutterActivity permission callback compatibility.")
    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == notificationRequestCode) {
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            pendingNotificationResult?.success(granted)
            pendingNotificationResult = null
        }
    }
}
KOTLIN
fi

# flutter create generates a sample widget test for a demo MyApp. This app has its own focused tests.
rm -f test/widget_test.dart

echo "Android platform files and GPS permissions are ready."
