# TrailTrace for Android

TrailTrace is a native Android field map. It shows GPS latitude, longitude and phone altitude, records a local breadcrumb route, and exports GPX. The map is interactive, and the app downloads map areas to the phone for offline use. There is no map-image import step.

## Use it in the field

1. Install and open TrailTrace while you have internet access.
2. Allow location when Android asks. Tap **Find my location** and wait for a GPS fix.
3. Choose a 1 km, 2 km or 3 km radius and tap **Download map**. You must start each download while online. Wait for the saved confirmation before leaving.
4. Open **Saved map areas** to confirm the area is ready. Remove saved areas there to free phone storage.
5. At the field site, turn on **Offline-only mode** in the top-right menu, or use airplane mode. GPS, a saved map area and route recording work without a data connection.
6. Tap **Record route** to follow and locally save your path. Stop when finished, then use the share button to export a GPX file.

Keep the app open while recording. Android can stop location updates if the app is backgrounded or the phone is locked. GPS altitude comes from the phone's location fix; it is not a terrain elevation model. A saved area covers a limited map region and zoom range, so download the places you expect to visit before going offline. Satellite imagery is not included.

## App updates

When TrailTrace is online, it checks the public GitHub update page for a newer version. If one is available, tap **Update available** in the app. TrailTrace downloads and verifies the APK, then opens Android's installer. Android may ask you once to allow installs from TrailTrace and will ask you to confirm each update. The first TrailTrace release does not include this updater, so people with version 1.1.0 must install version 1.2.0 manually from the [GitHub releases page](https://github.com/PrsntBht05/trailtrace/releases) to receive future in-app updates.

## Privacy and map data

Recorded GPS points and saved routes stay in app storage on the phone. When you download a map, map tile requests for that selected area go to OpenFreeMap. If the map is moved outside downloaded areas, the live map needs internet unless that place is already cached. OpenStreetMap data and required map credits are shown on the map.

TrailTrace limits each saved area to 900 tiles and stops and removes it if the received data exceeds 50 MB. Each download is started by you and uses at most three parallel requests, with a TrailTrace Android User-Agent and the Liberty map style. These limits follow OpenFreeMap's published offline download conditions. See its [Terms of Service](https://openfreemap.org/tos/) and [Quick Start Guide](https://openfreemap.org/quick_start/).

## Build the Android app

This folder contains the app source. The ready-to-install Android package is available separately as [latest TrailTrace Android APK](https://github.com/PrsntBht05/trailtrace/releases/latest).

To build a fresh APK on Windows:

1. Install Flutter 3.50 or newer, Android Studio, and a Java 17 or newer JDK.
2. In Android Studio's SDK Manager, install the Android SDK and build tools it recommends. Google requires accepting its [Android SDK terms](https://developer.android.com/studio/terms) before the SDK can be used.
3. Open this folder in Android Studio, or open a terminal here and run `flutter pub get` followed by `flutter build apk --release`.
4. The APK will be created at `build/app/outputs/flutter-apk/app-release.apk`. Copy it to your Android phone, open it, and allow Android to install apps from the app you used to open it.

For future updates, keep using the original signing key used for the published APK. This project keeps signing material out of GitHub. If the signing key is lost or replaced, Android will not install a rebuilt APK as an update over the existing app. Do not commit or share the key.

Minimum Android version: Android 7.0 (API 24).

## Map credits

- Basemap style: OpenFreeMap Liberty.
- Map data: © OpenStreetMap contributors; © OpenMapTiles.
- Map rendering and offline storage: MapLibre Flutter.
