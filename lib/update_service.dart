import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

const _updateManifestUri =
    'https://raw.githubusercontent.com/PrsntBht05/trailtrace/main/version.json';
const _installChannel = MethodChannel('app.trailtrace/updates');

class AppUpdateInfo {
  const AppUpdateInfo({
    required this.versionName,
    required this.versionCode,
    required this.apkUri,
    required this.sha256,
    required this.sizeBytes,
  });

  final String versionName;
  final int versionCode;
  final Uri apkUri;
  final String sha256;
  final int sizeBytes;
}

class UpdateService {
  static Future<AppUpdateInfo?> checkForUpdate() async {
    final installed = await PackageInfo.fromPlatform();
    final installedCode = int.tryParse(installed.buildNumber) ?? 0;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12);

    try {
      final request = await client
          .getUrl(Uri.parse(_updateManifestUri))
          .timeout(const Duration(seconds: 15));
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      request.headers.set(
        HttpHeaders.userAgentHeader,
        'TrailTrace Android updater',
      );

      final response = await request.close().timeout(
        const Duration(seconds: 20),
      );
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        throw HttpException(
          'Update information was unavailable.',
          uri: request.uri,
        );
      }

      final text = await utf8.decoder
          .bind(response)
          .join()
          .timeout(const Duration(seconds: 20));
      final manifest = Map<String, dynamic>.from(jsonDecode(text) as Map);
      final versionName = manifest['versionName'] as String?;
      final versionCode = manifest['versionCode'] as int?;
      final apkUri = Uri.tryParse(manifest['apkUrl'] as String? ?? '');
      final checksum = (manifest['sha256'] as String? ?? '').toLowerCase();
      final sizeBytes = (manifest['sizeBytes'] as num?)?.toInt() ?? 0;

      if (versionName == null ||
          versionName.isEmpty ||
          versionCode == null ||
          versionCode < 1) {
        throw const FormatException('The update information is incomplete.');
      }
      if (apkUri == null ||
          apkUri.scheme != 'https' ||
          apkUri.host != 'github.com' ||
          !apkUri.path.startsWith(
            '/PrsntBht05/trailtrace/releases/download/',
          ) ||
          !apkUri.path.endsWith('.apk')) {
        throw const FormatException('The update download address is invalid.');
      }
      if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(checksum) || sizeBytes < 1) {
        throw const FormatException('The update file details are invalid.');
      }
      if (versionCode <= installedCode) return null;

      return AppUpdateInfo(
        versionName: versionName,
        versionCode: versionCode,
        apkUri: apkUri,
        sha256: checksum,
        sizeBytes: sizeBytes,
      );
    } finally {
      client.close(force: true);
    }
  }

  static Future<void> downloadAndInstall(
    AppUpdateInfo update, {
    required void Function(int received, int total) onProgress,
  }) async {
    final tempDirectory = await getTemporaryDirectory();
    final apkFile = File(
      '${tempDirectory.path}${Platform.pathSeparator}TrailTrace-${update.versionCode}.apk',
    );

    if (!await _fileMatchesChecksum(apkFile, update.sha256)) {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 15);
      try {
        final request = await client
            .getUrl(update.apkUri)
            .timeout(const Duration(seconds: 20));
        request.headers.set(
          HttpHeaders.userAgentHeader,
          'TrailTrace Android updater',
        );
        final response = await request.close().timeout(
          const Duration(seconds: 30),
        );
        if (response.statusCode != HttpStatus.ok) {
          await response.drain<void>();
          throw HttpException('The APK download failed.', uri: update.apkUri);
        }

        final sink = apkFile.openWrite();
        var received = 0;
        var lastProgress = DateTime.fromMillisecondsSinceEpoch(0);
        try {
          await for (final chunk in response.timeout(
            const Duration(seconds: 45),
          )) {
            sink.add(chunk);
            received += chunk.length;
            final now = DateTime.now();
            if (now.difference(lastProgress) >=
                    const Duration(milliseconds: 150) ||
                received >= update.sizeBytes) {
              onProgress(received, update.sizeBytes);
              lastProgress = now;
            }
          }
          await sink.flush();
        } catch (_) {
          await sink.close();
          if (await apkFile.exists()) await apkFile.delete();
          rethrow;
        }
        await sink.close();

        final downloadedLength = await apkFile.length();
        if (downloadedLength != update.sizeBytes ||
            !await _fileMatchesChecksum(apkFile, update.sha256)) {
          await apkFile.delete();
          throw const FormatException(
            'The downloaded update could not be verified.',
          );
        }
      } finally {
        client.close(force: true);
      }
    }

    onProgress(update.sizeBytes, update.sizeBytes);
    await _installChannel.invokeMethod<void>('installApk', {
      'path': apkFile.path,
    });
  }

  static Future<bool> _fileMatchesChecksum(File file, String expected) async {
    if (!await file.exists()) return false;
    final digest = await sha256.bind(file.openRead()).first;
    return digest.toString() == expected;
  }
}
