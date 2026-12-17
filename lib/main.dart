import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'update_service.dart';

const _ink = Color(0xFF102021);
const _forest = Color(0xFF234E46);
const _mint = Color(0xFFCBE6D5);
const _cream = Color(0xFFF7F6F1);
const _styleUrl = 'https://tiles.openfreemap.org/styles/liberty';
const _maxDownloadBytes = 50 * 1024 * 1024;
const _maxEstimatedTiles = 900;
const _offlineTileLimit = 900;

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const TrailTraceApp());
}

class TrailTraceApp extends StatelessWidget {
  const TrailTraceApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'TrailTrace',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      useMaterial3: true,
      scaffoldBackgroundColor: _cream,
      colorScheme: ColorScheme.fromSeed(seedColor: _forest, primary: _forest),
      fontFamily: 'sans-serif',
      appBarTheme: const AppBarTheme(
        backgroundColor: _ink,
        foregroundColor: Colors.white,
        centerTitle: false,
      ),
    ),
    home: const FieldMapScreen(),
  );
}

class TrackPoint {
  const TrackPoint({
    required this.lat,
    required this.lon,
    required this.time,
    this.altitude,
  });

  final double lat;
  final double lon;
  final DateTime time;
  final double? altitude;

  Map<String, Object?> toJson() => {
    'lat': lat,
    'lon': lon,
    'time': time.toIso8601String(),
    'altitude': altitude,
  };

  factory TrackPoint.fromJson(Map<String, dynamic> json) => TrackPoint(
    lat: (json['lat'] as num).toDouble(),
    lon: (json['lon'] as num).toDouble(),
    time: DateTime.parse(json['time'] as String),
    altitude: (json['altitude'] as num?)?.toDouble(),
  );
}

class FieldMapScreen extends StatefulWidget {
  const FieldMapScreen({super.key});

  @override
  State<FieldMapScreen> createState() => _FieldMapScreenState();
}

class _FieldMapScreenState extends State<FieldMapScreen> {
  MapLibreMapController? _mapController;
  Circle? _locationCircle;
  Line? _trackLine;
  bool _mapStyleLoaded = false;
  StreamSubscription<Position>? _gpsSubscription;
  SharedPreferences? _preferences;
  Position? _position;
  final List<TrackPoint> _track = [];
  List<OfflineRegion> _regions = [];
  bool _recording = false;
  bool _follow = false;
  bool _offlineOnly = false;
  bool _busy = false;
  double _radiusKm = 2;
  double _downloadProgress = 0;
  int _downloadBytes = 0;
  String? _downloadMessage;
  String? _statusMessage;
  DateTime? _trackStarted;
  int? _activeRegionId;
  Completer<void>? _downloadDone;
  bool _cancelRequested = false;
  bool _downloadTooLarge = false;
  AppUpdateInfo? _availableUpdate;
  bool _checkingForUpdate = false;
  bool _installingUpdate = false;
  double? _updateProgress;

  @override
  void initState() {
    super.initState();
    _initialize();
    unawaited(_checkForUpdates(silent: true));
  }

  Future<void> _initialize() async {
    try {
      _preferences = await SharedPreferences.getInstance();
      final savedTrack = _preferences?.getString('track.points');
      if (savedTrack != null) {
        final points = (jsonDecode(savedTrack) as List<dynamic>)
            .map(
              (item) =>
                  TrackPoint.fromJson(Map<String, dynamic>.from(item as Map)),
            )
            .toList();
        _track.addAll(points);
        final started = _preferences?.getString('track.started');
        if (started != null) _trackStarted = DateTime.tryParse(started);
      }
      await setHttpHeaders(const {
        'User-Agent': 'TrailTrace/1.2 (Android offline field map)',
      });
      await setOfflineMaxConcurrentRequests(
        maxRequests: 3,
        maxRequestsPerHost: 3,
      );
      await setOfflineTileCountLimit(_offlineTileLimit);
      await setMaximumAmbientCacheSize(20 * 1024 * 1024);
      await _refreshRegions();
    } catch (error) {
      _statusMessage =
          'TrailTrace could not open its local map storage: $error';
    }
    if (mounted) setState(() {});
  }

  Future<void> _refreshRegions() async {
    try {
      _regions = await getListOfRegions();
      if (mounted) setState(() {});
    } catch (error) {
      _showMessage('Could not list saved map areas: $error');
    }
  }

  Future<void> _checkForUpdates({bool silent = false}) async {
    if (_checkingForUpdate || _installingUpdate) return;
    if (mounted) setState(() => _checkingForUpdate = true);
    try {
      final update = await UpdateService.checkForUpdate();
      if (!mounted) return;
      setState(() => _availableUpdate = update);
      if (!silent) {
        _showMessage(
          update == null
              ? 'TrailTrace is up to date.'
              : 'TrailTrace ${update.versionName} is ready to download.',
        );
      }
    } catch (_) {
      if (!silent)
        _showMessage(
          'Could not check for updates. Connect to the internet and try again.',
        );
    } finally {
      if (mounted) setState(() => _checkingForUpdate = false);
    }
  }

  Future<void> _downloadAndInstallUpdate() async {
    final update = _availableUpdate;
    if (update == null || _installingUpdate) return;
    final sizeMb = update.sizeBytes / (1024 * 1024);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Update TrailTrace?'),
        content: Text(
          'Download version ${update.versionName} (${sizeMb.toStringAsFixed(1)} MB)? '
          'You need an internet connection. Android will ask you to confirm the installation.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('CANCEL'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('DOWNLOAD'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() {
      _installingUpdate = true;
      _updateProgress = 0;
    });
    try {
      await UpdateService.downloadAndInstall(
        update,
        onProgress: (received, total) {
          if (!mounted) return;
          setState(
            () => _updateProgress = total > 0
                ? (received / total).clamp(0.0, 1.0).toDouble()
                : null,
          );
        },
      );
      if (mounted)
        _showMessage(
          'Android installer opened. Confirm the update there to finish.',
        );
    } on PlatformException catch (error) {
      if (!mounted) return;
      if (error.code == 'install_permission_required') {
        _showMessage(
          'Allow TrailTrace to install updates in Android settings, then return and tap Update again.',
        );
      } else {
        _showMessage(
          'Could not start the Android installer. Please try again.',
        );
      }
    } catch (_) {
      if (mounted)
        _showMessage(
          'Update download or verification failed. Check your internet connection and try again.',
        );
    } finally {
      if (mounted) {
        setState(() {
          _installingUpdate = false;
          _updateProgress = null;
        });
      }
    }
  }

  Future<bool> _ensureLocationPermission() async {
    if (!await Geolocator.isLocationServiceEnabled()) {
      _showMessage(
        'Turn on Location in your Android settings, then try again.',
      );
      return false;
    }
    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }
    if (permission == LocationPermission.denied ||
        permission == LocationPermission.deniedForever) {
      _showMessage(
        'Allow TrailTrace to use your location to show your position and record a route.',
      );
      return false;
    }
    return true;
  }

  Future<void> _locate() async {
    if (!await _ensureLocationPermission()) return;
    try {
      final current = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.best,
        ),
      );
      if (!mounted) return;
      setState(() => _position = current);
      await _mapController?.animateCamera(
        CameraUpdate.newLatLngZoom(
          LatLng(current.latitude, current.longitude),
          14,
        ),
      );
      await _refreshAnnotations();
      _showMessage(
        'GPS fix ready. ${_coordinate(current.latitude)}, ${_coordinate(current.longitude)}',
      );
    } catch (error) {
      _showMessage('Could not get a GPS fix yet. Try again outside: $error');
    }
  }

  Future<void> _toggleRecording() async {
    if (_recording) {
      await _gpsSubscription?.cancel();
      _gpsSubscription = null;
      if (mounted)
        setState(() {
          _recording = false;
          _follow = false;
        });
      await _saveTrack();
      _showMessage(
        _track.isEmpty
            ? 'No GPS points were recorded.'
            : 'Route saved on this phone. Export it as a GPX file.',
      );
      return;
    }
    if (!await _ensureLocationPermission()) return;
    setState(() {
      _recording = true;
      _follow = true;
      _track.clear();
      _trackStarted = DateTime.now();
      _statusMessage =
          'Recording locally. Keep TrailTrace open for continuous GPS updates.';
    });
    await _preferences?.setString(
      'track.started',
      _trackStarted!.toIso8601String(),
    );
    _gpsSubscription =
        Geolocator.getPositionStream(
          locationSettings: const LocationSettings(
            accuracy: LocationAccuracy.bestForNavigation,
            distanceFilter: 5,
          ),
        ).listen(
          (position) {
            if (!mounted) return;
            final point = TrackPoint(
              lat: position.latitude,
              lon: position.longitude,
              time: position.timestamp,
              altitude: position.altitude,
            );
            setState(() {
              _position = position;
              if (_track.isEmpty ||
                  _distance(
                        _track.last.lat,
                        _track.last.lon,
                        point.lat,
                        point.lon,
                      ) >=
                      3) {
                _track.add(point);
              }
            });
            unawaited(_refreshAnnotations());
            unawaited(_saveTrack());
            if (_follow) {
              unawaited(_followTo(position.latitude, position.longitude));
            }
          },
          onError: (Object error) {
            if (mounted) _showMessage('GPS tracking stopped: $error');
          },
        );
    _showMessage('Recording this route on your phone.');
  }

  Future<void> _saveTrack() async {
    await _preferences?.setString(
      'track.points',
      jsonEncode(_track.map((point) => point.toJson()).toList()),
    );
  }

  Future<void> _followTo(double lat, double lon) async {
    await _mapController?.animateCamera(
      CameraUpdate.newLatLngZoom(LatLng(lat, lon), 16),
    );
  }

  Future<void> _onStyleLoaded() async {
    _mapStyleLoaded = true;
    await _refreshAnnotations();
  }

  Future<void> _refreshAnnotations() async {
    final controller = _mapController;
    if (!_mapStyleLoaded || controller == null || !mounted) return;
    try {
      final position = _position;
      if (position != null) {
        final options = CircleOptions(
          geometry: LatLng(position.latitude, position.longitude),
          circleColor: '#1677F2',
          circleRadius: 8,
          circleStrokeColor: '#FFFFFF',
          circleStrokeWidth: 3,
        );
        if (_locationCircle == null) {
          _locationCircle = await controller.addCircle(options);
        } else {
          await controller.updateCircle(_locationCircle!, options);
        }
      }
      if (_track.length > 1) {
        final options = LineOptions(
          geometry: _track
              .map((point) => LatLng(point.lat, point.lon))
              .toList(),
          lineColor: '#D96C3B',
          lineWidth: 4,
        );
        if (_trackLine == null) {
          _trackLine = await controller.addLine(options);
        } else {
          await controller.updateLine(_trackLine!, options);
        }
      }
    } catch (error) {
      _statusMessage = 'Map overlay could not update: $error';
    }
  }

  Future<void> _exportGpx() async {
    if (_track.isEmpty) {
      _showMessage('Record a route first.');
      return;
    }
    final points = _track.map((point) {
      final elevation = point.altitude == null
          ? ''
          : '<ele>${point.altitude!.toStringAsFixed(1)}</ele>';
      return '<trkpt lat="${point.lat.toStringAsFixed(7)}" lon="${point.lon.toStringAsFixed(7)}">$elevation<time>${point.time.toUtc().toIso8601String()}</time></trkpt>';
    }).join();
    final gpx =
        '<?xml version="1.0" encoding="UTF-8"?><gpx version="1.1" creator="TrailTrace" xmlns="http://www.topografix.com/GPX/1/1"><trk><name>TrailTrace route</name><trkseg>$points</trkseg></trk></gpx>';
    await SharePlus.instance.share(
      ShareParams(
        files: [
          XFile.fromData(
            Uint8List.fromList(utf8.encode(gpx)),
            mimeType: 'application/gpx+xml',
          ),
        ],
        fileNameOverrides: ['trailtrace-route.gpx'],
        title: 'Export TrailTrace route',
      ),
    );
  }

  Future<void> _downloadMap() async {
    final position = _position;
    if (position == null) {
      _showMessage(
        'Tap Find my location first, then download the map area around you.',
      );
      return;
    }
    if (_busy || _offlineOnly) return;
    final bounds = _boundsAround(
      position.latitude,
      position.longitude,
      _radiusKm,
    );
    final estimate = _estimateTiles(bounds);
    if (estimate > _maxEstimatedTiles) {
      _showMessage(
        'That area may be too large. Choose a smaller radius before downloading.',
      );
      return;
    }
    setState(() {
      _busy = true;
      _downloadProgress = 0;
      _downloadBytes = 0;
      _activeRegionId = null;
      _cancelRequested = false;
      _downloadTooLarge = false;
      _downloadMessage = 'Preparing about $estimate map tiles…';
    });
    final done = Completer<void>();
    _downloadDone = done;
    try {
      final definition = OfflineRegionDefinition(
        bounds: bounds,
        mapStyleUrl: _styleUrl,
        minZoom: 8,
        maxZoom: 16,
      );
      final regionFuture = downloadOfflineRegion(
        definition,
        metadata: {
          'name':
              'Near ${position.latitude.toStringAsFixed(3)}, ${position.longitude.toStringAsFixed(3)} · ${_radiusKm.toStringAsFixed(0)} km',
          'created': DateTime.now().toIso8601String(),
        },
        onEvent: (event) {
          if (!mounted) return;
          if (event is InProgress) {
            if (event.completedResourceSize > _maxDownloadBytes) {
              _downloadTooLarge = true;
              if (!done.isCompleted) done.complete();
              return;
            }
            setState(() {
              _downloadBytes = event.completedResourceSize;
              _downloadProgress = event.progress;
              _downloadMessage =
                  'Downloading ${_formatBytes(event.completedResourceSize)} · ${event.completedResourceCount} items';
            });
          } else if (event is Success) {
            _downloadProgress = 1;
            if (!done.isCompleted) done.complete();
          } else if (event is Error) {
            _statusMessage = 'Map download stopped: ${event.cause.message}';
            if (!done.isCompleted) done.complete();
          }
        },
      );
      final region = await regionFuture;
      _activeRegionId = region.id;
      if (_cancelRequested || _downloadTooLarge) {
        await deleteOfflineRegion(region.id);
        _activeRegionId = null;
        if (_downloadTooLarge) {
          _showMessage(
            'This area would exceed the 50 MB download limit, so it was removed. Choose a smaller area.',
          );
        } else {
          _showMessage('Download cancelled and partial map removed.');
        }
      } else {
        await done.future;
        if (_cancelRequested || _downloadTooLarge) {
          if (_activeRegionId != null)
            await deleteOfflineRegion(_activeRegionId!);
          _activeRegionId = null;
          _showMessage(
            _downloadTooLarge
                ? 'This area would exceed the 50 MB download limit, so it was removed. Choose a smaller area.'
                : 'Download cancelled and partial map removed.',
          );
          return;
        }
        final status = await getOfflineRegionStatus(region.id);
        if (status.isComplete) {
          await _refreshRegions();
          _showMessage(
            'Map area saved on this phone. It is ready for offline use.',
          );
        } else if (_downloadTooLarge || _cancelRequested) {
          await deleteOfflineRegion(region.id);
          _activeRegionId = null;
        } else {
          await _refreshRegions();
          _showMessage(
            _statusMessage ?? 'Map download did not finish. Check the saved map list and try again.',
          );
        }
      }
    } catch (error) {
      _showMessage('Could not download this map area: $error');
    } finally {
      _downloadDone = null;
      _activeRegionId = null;
      if (mounted)
        setState(() {
          _busy = false;
          _downloadMessage = null;
          _downloadProgress = 0;
        });
    }
  }

  Future<void> _cancelDownload() async {
    final id = _activeRegionId;
    _cancelRequested = true;
    if (id != null) {
      await pauseOfflineRegionDownload(id);
      await deleteOfflineRegion(id);
    }
    if (!(_downloadDone?.isCompleted ?? true)) _downloadDone!.complete();
    _activeRegionId = null;
    if (mounted) {
      _showMessage('Cancelling download…');
    }
  }

  Future<void> _deleteRegion(OfflineRegion region) async {
    final label = _regionName(region);
    final confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Remove saved map?'),
        content: Text('“$label” will be deleted from this phone.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Keep it'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirm != true) return;
    try {
      await deleteOfflineRegion(region.id);
      await _refreshRegions();
      _showMessage('Saved map removed from this phone.');
    } catch (error) {
      _showMessage('Could not remove saved map: $error');
    }
  }

  Future<void> _setOfflineOnly(bool value) async {
    await setOffline(value);
    setState(() => _offlineOnly = value);
    _showMessage(
      value
          ? 'Offline-only mode on. Maps use saved areas and local cache.'
          : 'Map connection restored.',
    );
  }

  void _showSavedMaps() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: _cream,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.black26,
                    borderRadius: BorderRadius.circular(5),
                  ),
                ),
              ),
              const SizedBox(height: 18),
              Text(
                'SAVED MAP AREAS',
                style: Theme.of(context).textTheme.labelLarge?.copyWith(
                  letterSpacing: 1.5,
                  color: _forest,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 8),
              if (_regions.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 20),
                  child: Text(
                    'No maps saved yet. Find your location and download an area before you leave.',
                  ),
                )
              else
                Flexible(
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: _regions.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (context, index) {
                      final region = _regions[index];
                      return FutureBuilder<OfflineRegionStatus>(
                        future: getOfflineRegionStatus(region.id),
                        builder: (context, snapshot) {
                          final status = snapshot.data;
                          final subtitle = status == null
                              ? 'Checking this phone…'
                              : status.isComplete
                              ? 'Ready offline · ${_formatBytes(status.completedResourceSize)}'
                              : 'Incomplete download · ${status.completedResourceCount} items saved';
                          return ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: CircleAvatar(
                              backgroundColor: status?.isComplete == true
                                  ? _mint
                                  : const Color(0xFFFFE9C6),
                              child: Icon(
                                status?.isComplete == true
                                    ? Icons.map_outlined
                                    : Icons.downloading_outlined,
                                color: _forest,
                              ),
                            ),
                            title: Text(
                              _regionName(region),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(subtitle),
                            trailing: IconButton(
                              icon: const Icon(Icons.delete_outline),
                              onPressed: () => _deleteRegion(region),
                              tooltip: 'Remove saved map',
                            ),
                          );
                        },
                      );
                    },
                  ),
                ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: _refreshRegions,
                icon: const Icon(Icons.refresh),
                label: const Text('Refresh saved maps'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _gpsSubscription?.cancel();
    unawaited(setOffline(false));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final position = _position;
    final elapsed = _trackStarted == null
        ? Duration.zero
        : DateTime.now().difference(_trackStarted!);
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 18,
        title: const Row(
          children: [
            Icon(Icons.terrain, size: 26),
            SizedBox(width: 9),
            Text(
              'trailtrace',
              style: TextStyle(
                fontWeight: FontWeight.w800,
                letterSpacing: -0.3,
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            onPressed: _showSavedMaps,
            tooltip: 'Saved offline maps',
            icon: Badge(
              label: Text('${_regions.length}'),
              child: const Icon(Icons.download_done_outlined),
            ),
          ),
          PopupMenuButton<String>(
            tooltip: 'Map options',
            onSelected: (value) {
              if (value == 'saved') _showSavedMaps();
              if (value == 'offline') _setOfflineOnly(!_offlineOnly);
              if (value == 'about') _showAbout();
              if (value == 'updates') unawaited(_checkForUpdates());
            },
            itemBuilder: (context) => [
              PopupMenuItem(
                value: 'saved',
                child: Text('Saved map areas (${_regions.length})'),
              ),
              PopupMenuItem(
                value: 'offline',
                child: Text(
                  _offlineOnly
                      ? 'Turn off offline-only mode'
                      : 'Turn on offline-only mode',
                ),
              ),
              PopupMenuItem(
                value: 'updates',
                enabled: !_checkingForUpdate && !_installingUpdate,
                child: Text(
                  _checkingForUpdate
                      ? 'Checking for updates…'
                      : _availableUpdate == null
                      ? 'Check for updates'
                      : 'Update available · v${_availableUpdate!.versionName}',
                ),
              ),
              const PopupMenuItem(
                value: 'about',
                child: Text('About TrailTrace'),
              ),
            ],
          ),
          const SizedBox(width: 6),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: Stack(
              children: [
                MapLibreMap(
                  initialCameraPosition: CameraPosition(
                    target: LatLng(
                      position?.latitude ?? 20,
                      position?.longitude ?? 0,
                    ),
                    zoom: position == null ? 3 : 14,
                  ),
                  styleString: _styleUrl,
                  onMapCreated: (controller) => _mapController = controller,
                  onStyleLoadedCallback: _onStyleLoaded,
                  minMaxZoomPreference: const MinMaxZoomPreference(2, 16),
                  compassEnabled: true,
                  logoEnabled: true,
                  attributionEnabled: true,
                  rotateGesturesEnabled: false,
                  tiltGesturesEnabled: false,
                ),
                Positioned(
                  left: 14,
                  top: 14,
                  child: _MapStatusBadge(
                    offline: _offlineOnly,
                    saved: _regions.isNotEmpty,
                  ),
                ),
                Positioned(
                  right: 14,
                  top: 14,
                  child: FloatingActionButton.small(
                    heroTag: 'locate',
                    onPressed: _locate,
                    backgroundColor: Colors.white,
                    foregroundColor: _forest,
                    child: const Icon(Icons.my_location),
                  ),
                ),
                if (position == null)
                  Positioned(
                    left: 18,
                    right: 18,
                    bottom: 20,
                    child: Card(
                      elevation: 4,
                      color: Colors.white.withValues(alpha: .96),
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Row(
                          children: [
                            const Icon(Icons.gps_fixed, color: _forest),
                            const SizedBox(width: 10),
                            const Expanded(
                              child: Text(
                                'Tap Find my location to center the map and prepare an offline download.',
                              ),
                            ),
                            TextButton(
                              onPressed: _locate,
                              child: const Text('LOCATE'),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          _buildInfoPanel(position, elapsed),
        ],
      ),
    );
  }

  Widget _buildInfoPanel(Position? position, Duration elapsed) {
    final dist = _trackDistance();
    return Container(
      color: Colors.white,
      padding: const EdgeInsets.fromLTRB(16, 13, 16, 18),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                _Readout(
                  label: 'LATITUDE',
                  value: position == null
                      ? '—'
                      : '${position.latitude.abs().toStringAsFixed(5)}° ${position.latitude >= 0 ? 'N' : 'S'}',
                ),
                const SizedBox(width: 8),
                _Readout(
                  label: 'LONGITUDE',
                  value: position == null
                      ? '—'
                      : '${position.longitude.abs().toStringAsFixed(5)}° ${position.longitude >= 0 ? 'E' : 'W'}',
                ),
                const SizedBox(width: 8),
                _Readout(
                  label: 'ELEVATION',
                  value: position?.altitude.isFinite == true
                      ? '${position!.altitude.round()} m'
                      : '—',
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Icon(
                  Icons.gps_not_fixed,
                  size: 15,
                  color: _forest.withValues(alpha: .75),
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    position == null
                        ? 'GPS LOCATION OFF'
                        : 'GPS ±${position.accuracy.round()} m',
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      letterSpacing: .8,
                      color: _forest,
                    ),
                  ),
                ),
                Text(
                  '${_track.length} FIXES',
                  style: const TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: Colors.black54,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (_statusMessage != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  _statusMessage!,
                  style: const TextStyle(fontSize: 12, color: _forest),
                ),
              ),
            if (_availableUpdate != null) ...[
              FilledButton.icon(
                onPressed: _installingUpdate ? null : _downloadAndInstallUpdate,
                icon: Icon(
                  _installingUpdate
                      ? Icons.downloading_outlined
                      : Icons.system_update_alt,
                ),
                label: Text(
                  _installingUpdate
                      ? 'Downloading update · ${((_updateProgress ?? 0) * 100).round()}%'
                      : 'Update available · v${_availableUpdate!.versionName}',
                ),
              ),
              if (_installingUpdate) ...[
                const SizedBox(height: 5),
                LinearProgressIndicator(value: _updateProgress),
                const SizedBox(height: 6),
              ],
            ],
            if (_downloadMessage != null) ...[
              Row(
                children: [
                  Expanded(
                    child: Text(
                      _downloadMessage!,
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Text('${(_downloadProgress * 100).round()}%'),
                ],
              ),
              const SizedBox(height: 4),
              LinearProgressIndicator(
                value: _downloadProgress == 0 ? null : _downloadProgress,
                minHeight: 4,
              ),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: _cancelDownload,
                  child: const Text('CANCEL'),
                ),
              ),
            ] else ...[
              Text(
                'OFFLINE MAP · ${_regions.length} SAVED',
                style: const TextStyle(
                  fontSize: 10,
                  color: Colors.black54,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 1.1,
                ),
              ),
              const SizedBox(height: 7),
              Row(
                children: [
                  Expanded(
                    child: DropdownButtonFormField<double>(
                      initialValue: _radiusKm,
                      decoration: const InputDecoration(
                        labelText: 'Area around me',
                        isDense: true,
                        border: OutlineInputBorder(),
                      ),
                      items: const [1.0, 2.0, 3.0]
                          .map(
                            (km) => DropdownMenuItem(
                              value: km,
                              child: Text('${km.toStringAsFixed(0)} km radius'),
                            ),
                          )
                          .toList(),
                      onChanged: _busy || _offlineOnly
                          ? null
                          : (value) => setState(() => _radiusKm = value ?? 2),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _busy || _offlineOnly ? null : _downloadMap,
                      icon: const Icon(Icons.download_for_offline_outlined),
                      label: Text(
                        _offlineOnly ? 'Offline mode' : 'Download map',
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 3),
              Text(
                _offlineOnly
                    ? 'Offline only: no map data will use mobile data.'
                    : 'Choose a small area, then download before you lose signal.',
                style: const TextStyle(fontSize: 11, color: Colors.black54),
              ),
            ],
            const SizedBox(height: 11),
            const Divider(height: 1),
            const SizedBox(height: 9),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _toggleRecording,
                    icon: Icon(
                      _recording
                          ? Icons.stop_circle_outlined
                          : Icons.radio_button_checked,
                    ),
                    label: Text(
                      _recording
                          ? 'Stop · ${_formatDuration(elapsed)} · ${dist.toStringAsFixed(2)} km'
                          : 'Record route',
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.filledTonal(
                  onPressed: _track.isNotEmpty ? _exportGpx : null,
                  tooltip: 'Export GPX',
                  icon: const Icon(Icons.ios_share),
                ),
                IconButton(
                  onPressed: _showSavedMaps,
                  tooltip: 'Manage saved maps',
                  icon: const Icon(Icons.folder_open_outlined),
                ),
              ],
            ),
            if (_recording)
              const Padding(
                padding: EdgeInsets.only(top: 4),
                child: Text(
                  'Keep TrailTrace open while recording. Your route stays on this phone.',
                  style: TextStyle(fontSize: 11, color: Colors.black54),
                ),
              ),
          ],
        ),
      ),
    );
  }

  void _showAbout() {
    showAboutDialog(
      context: context,
      applicationName: 'TrailTrace',
      applicationVersion: '1.2.0',
      applicationIcon: const Icon(Icons.terrain, color: _forest),
      children: const [
        Text(
          'Offline GPS map and route recorder. GPS location and recorded tracks stay on this phone.',
        ),
        SizedBox(height: 12),
        Text(
          'Map data © OpenStreetMap contributors · Map styles by OpenFreeMap and OpenMapTiles.',
        ),
      ],
    );
  }

  void _showMessage(String message) {
    if (!mounted) return;
    setState(() => _statusMessage = message);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 4),
        ),
      );
  }

  double _trackDistance() {
    var total = 0.0;
    for (var index = 1; index < _track.length; index++) {
      total += _distance(
        _track[index - 1].lat,
        _track[index - 1].lon,
        _track[index].lat,
        _track[index].lon,
      );
    }
    return total / 1000;
  }
}

class _Readout extends StatelessWidget {
  const _Readout({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Expanded(
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
      decoration: BoxDecoration(
        color: _cream,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: const TextStyle(
              fontSize: 9,
              color: Colors.black54,
              fontWeight: FontWeight.w800,
              letterSpacing: .7,
            ),
          ),
          const SizedBox(height: 3),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              value,
              style: const TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w800,
                color: _ink,
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

class _MapStatusBadge extends StatelessWidget {
  const _MapStatusBadge({required this.offline, required this.saved});
  final bool offline;
  final bool saved;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: Colors.white.withValues(alpha: .95),
      borderRadius: BorderRadius.circular(20),
      boxShadow: const [BoxShadow(color: Colors.black12, blurRadius: 8)],
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            offline ? Icons.signal_wifi_off : Icons.map_outlined,
            size: 15,
            color: offline ? _forest : Colors.black54,
          ),
          const SizedBox(width: 5),
          Text(
            offline
                ? 'OFFLINE ONLY'
                : saved
                ? 'MAP READY'
                : 'ONLINE MAP',
            style: const TextStyle(
              fontSize: 10,
              letterSpacing: .8,
              fontWeight: FontWeight.w800,
            ),
          ),
        ],
      ),
    ),
  );
}

LatLngBounds _boundsAround(double lat, double lon, double radiusKm) {
  final latDelta = radiusKm / 110.574;
  final cosLat = math.max(.2, math.cos(lat * math.pi / 180));
  final lonDelta = radiusKm / (111.320 * cosLat);
  return LatLngBounds(
    southwest: LatLng(
      (lat - latDelta).clamp(-85, 85),
      (lon - lonDelta).clamp(-180, 180),
    ),
    northeast: LatLng(
      (lat + latDelta).clamp(-85, 85),
      (lon + lonDelta).clamp(-180, 180),
    ),
  );
}

int _estimateTiles(LatLngBounds bounds) {
  var total = 0;
  for (var zoom = 8; zoom <= 16; zoom++) {
    final count = 1 << zoom;
    int x(double lon) =>
        (((lon + 180) / 360) * count).floor().clamp(0, count - 1);
    int y(double lat) {
      final radians = lat.clamp(-85.0511, 85.0511) * math.pi / 180;
      return ((1 -
                  math.log(math.tan(radians) + 1 / math.cos(radians)) /
                      math.pi) /
              2 *
              count)
          .floor()
          .clamp(0, count - 1);
    }

    total +=
        (x(bounds.northeast.longitude) - x(bounds.southwest.longitude) + 1) *
        (y(bounds.southwest.latitude) - y(bounds.northeast.latitude) + 1);
  }
  return total;
}

double _distance(double lat1, double lon1, double lat2, double lon2) {
  const earth = 6371000.0;
  final dLat = (lat2 - lat1) * math.pi / 180;
  final dLon = (lon2 - lon1) * math.pi / 180;
  final a =
      math.sin(dLat / 2) * math.sin(dLat / 2) +
      math.cos(lat1 * math.pi / 180) *
          math.cos(lat2 * math.pi / 180) *
          math.sin(dLon / 2) *
          math.sin(dLon / 2);
  return earth * 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a));
}

String _formatDuration(Duration duration) {
  final h = duration.inHours;
  final m = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
  final s = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
  return h > 0 ? '$h:$m:$s' : '$m:$s';
}

String _formatBytes(int bytes) => bytes < 1024 * 1024
    ? '${(bytes / 1024).toStringAsFixed(0)} KB'
    : '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';

String _coordinate(double value) => value.toStringAsFixed(5);

String _regionName(OfflineRegion region) =>
    (region.metadata['name'] as String?) ?? 'Saved map area ${region.id}';
