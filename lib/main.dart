import 'dart:async';
import 'dart:isolate';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart' hide TextDirection; 
import 'package:shared_preferences/shared_preferences.dart';
import 'package:just_audio/just_audio.dart';
import 'package:audio_session/audio_session.dart';
import 'package:android_alarm_manager_plus/android_alarm_manager_plus.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:home_widget/home_widget.dart';
import 'location_service.dart';
import 'prayer_time_service.dart';
import 'alarm_manager_service.dart';
import 'hijri_calendar_helper.dart';
import 'widget_service.dart';
import 'audio_state_manager.dart'; // Centralized static audio manager cockpit
// 🌟 Import your new update manager file here
import 'app_update_manager.dart';

@pragma('vm:entry-point')
Future<void> homeWidgetBackgroundCallback(Uri? uri) async {
	try {
		WidgetsFlutterBinding.ensureInitialized();
		await WidgetService.refreshWidgetData();
	} catch (e) {
		print("!!! Widget background callback error: $e");
	}
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 🌟 Register background callback so PrayerWidgetProvider can refresh data without launching the app
  await HomeWidget.registerInteractivityCallback(homeWidgetBackgroundCallback);
  // 🌟 Step 2: Intercept boot sequence to handle version migrations immediately
  try {
    print(">>> Checking app version and executing necessary migrations...");
    await AppUpdateManager.handleAppUpdateMigration();
  } catch (migrationError) {
    print("!!! Critical warning: Migration engine failed to run: $migrationError");
  }
  await AlarmManagerService.initializeEngine();
  await AlarmManagerService.primeAudioCache();
  runApp(const HayyaAlaKhairilAmalApp());
}

// GLOBAL HELPER METHOD: Safely terminates any application-wide audio streams
Future<void> globallyStopAzanPlayback(AudioPlayer? activeUiTestPlayer) async {
  await AudioStateManager.stopEverything();
}

class HayyaAlaKhairilAmalApp extends StatelessWidget {
  const HayyaAlaKhairilAmalApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'أَوْقَاتُ الصَّلَاةِ الْجَعْفَرِيَّة',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        primarySwatch: Colors.teal,
        useMaterial3: true,
      ),
      home: const PrayerDashboardScreen(),
    );
  }
}

class PrayerDashboardScreen extends StatefulWidget {
  const PrayerDashboardScreen({super.key});

  @override
  State<PrayerDashboardScreen> createState() => _PrayerDashboardScreenState();
}

// 🌟 FIXED: Added WidgetsBindingObserver mixin to seamlessly track background-to-foreground wake-ups
class _PrayerDashboardScreenState extends State<PrayerDashboardScreen> with WidgetsBindingObserver {
  bool _isLoading = true;
  bool _isLocationRefreshing = false; // Track inline GPS loading spin-wheels
  bool _isFajrAlarm = true; 
  bool _isLightMode = false; //Tracks dynamic Fajr-to-Maghrib daytime theme
  int _hijriOffset = 0; 
  String _cityName = "جاري تحديد الموقع..."; 
  Map<String, DateTime> _prayerTimes = {};
  double? _lat;
  double? _lng;

  Timer? _countdownTimer;
  String _nextPrayerKey = "imsak";
  String _countdownText = "00:00:00";
  int _calculatedDay = DateTime.now().day;

  String _hijriDateStr = "";
  String _shiaEventStr = "";
  
  final ReceivePort _port = ReceivePort();
  final ValueNotifier<bool> _isAzanPlayingNow = ValueNotifier<bool>(false);

  final Map<String, String> _prayerArabicNames = {
    'imsak': 'الْإِمْسَاك',
    'fajr': 'الْفَجْر',
    'sunrise': 'الشُّروق',
    'dhuhr': 'الظُّهْر',
    'asr': 'الْعَصْر',
    'maghrib': 'الْمَغْرِب',
    'isha': 'الْعِشَاء',
    'midnight': 'مُنْتَصَفُ اللَّيْل',
  };

  final Map<String, IconData> _prayerIcons = {
    'imsak': Icons.timer_outlined,
    'fajr': Icons.wb_twilight,
    'sunrise': Icons.wb_sunny_outlined,
    'dhuhr': Icons.wb_sunny,
    'asr': Icons.sunny,
    'maghrib': Icons.nightlight_round,
    'isha': Icons.nights_stay,
    'midnight': Icons.gavel,
  };

  final Map<String, int> _taqeebatTabsMap = {
    'fajr': 0,
    'dhuhr': 1,
    'asr': 2,
    'maghrib': 3,
    'isha': 4,
  };

  bool _evaluateDaytimeMode(DateTime now) {
    if (!_prayerTimes.containsKey('fajr') || !_prayerTimes.containsKey('maghrib')) {
      return false; // Default to dark mode before times are calculated
    }
    return now.isAfter(_prayerTimes['fajr']!) && now.isBefore(_prayerTimes['maghrib']!);
  }
  
  
  @override
  void initState() {
    super.initState();
    // 🌟 FIXED: Register app state lifecycle listener to detect traveler relocations automatically
    WidgetsBinding.instance.addObserver(this); 
    _loadPreferencesAndTimes();
    
    // Bind the cross-isolate pipeline channel
    IsolateNameServer.removePortNameMapping('azan_playback_port');
    IsolateNameServer.registerPortWithName(_port.sendPort, 'azan_playback_port');

    _port.listen((message) {
      if (message is bool) {
        _isAzanPlayingNow.value = message;
      }
    });
	_syncAzanPlaybackState(); // Catch Azan that started before the UI opened
  }

  @override
  void dispose() {
    // 🌟 FIXED: Unregister app state lifecycle listener cleanly
    WidgetsBinding.instance.removeObserver(this); 
    _countdownTimer?.cancel();
    _isAzanPlayingNow.dispose();
    IsolateNameServer.removePortNameMapping('azan_playback_port');
    super.dispose();
  }

  // 🌟 FIXED: Automatic Location Recalculation loop whenever the application wakes up
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      print(">>> App brought to foreground. Executing auto location & time recalculation synchronization map.");
      _syncAzanPlaybackState(); // Re-sync Stop button visibility on wake-up
	  _loadAndCalculateTimes();
    }
  }

  Future<void> _loadPreferencesAndTimes() async {
    final FlutterLocalNotificationsPlugin notifPlugin = FlutterLocalNotificationsPlugin();
    await notifPlugin
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
        ?.requestNotificationsPermission();

    final SharedPreferences prefs = await SharedPreferences.getInstance();
    if (mounted) {
      setState(() {
        _isFajrAlarm = prefs.getBool('is_fajr_alarm_on') ?? true;
        _hijriOffset = prefs.getInt('hijri_offset') ?? 0; 
      });
    }
    await _loadAndCalculateTimes();
  }

  Future<void> _toggleFajrAlarm(bool value) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setBool('is_fajr_alarm_on', value);
    setState(() {
      _isFajrAlarm = value;
    });
    
    if (!value) {
      await AndroidAlarmManager.cancel(1001); 
	  await prefs.remove('scheduled_alarm_fajr'); // 🌟 Clear saved timestamp so re-enabling works
    
    }
    await _loadAndCalculateTimes();
  }
  
  Future<void> _syncAzanPlaybackState() async {
	final bool isCurrentlyPlaying = await AudioStateManager.checkPersistedPlaybackState();
		if (mounted) {
			_isAzanPlayingNow.value = isCurrentlyPlaying;
		}
  }
  Future<void> _loadAndCalculateTimes() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
	final double fajrAngle = prefs.getDouble('fajr_angle') ?? 18.0; // 🌟 Add this line
	final Map<String, dynamic> coordinates = await LocationService.getSavedOrLiveLocation();
    final double targetLat = coordinates['latitude'] as double;
    final double targetLng = coordinates['longitude'] as double;
    final String locationStatus = coordinates['status'] as String;
    final String resolvedCity = await LocationService.getCityName(targetLat, targetLng, locationStatus);
    final today = DateTime.now();

    final Map<String, DateTime> calculatedTimes = Map<String, DateTime>.from(
      PrayerTimeService.calculateJafariTimes(
        latitude: targetLat,
        longitude: targetLng,
        date: today,
		fajrAngle: fajrAngle, // Pass fajrAngle here
      )
    );

    if (calculatedTimes.containsKey('fajr')) {
      calculatedTimes['imsak'] = calculatedTimes['fajr']!.subtract(const Duration(minutes: 10));
    }

    if (calculatedTimes.containsKey('maghrib') && calculatedTimes.containsKey('fajr')) {
      final DateTime maghribTime = calculatedTimes['maghrib']!;
      DateTime nextFajrTime = calculatedTimes['fajr']!;
      
      if (nextFajrTime.isBefore(maghribTime)) {
        nextFajrTime = nextFajrTime.add(const Duration(days: 1));
      }
      
      final Duration nightTotalDuration = nextFajrTime.difference(maghribTime);
      final DateTime shariMidnight = maghribTime.add(nightTotalDuration ~/ 2);
      
      calculatedTimes['midnight'] = shariMidnight;
    }

    final List<MapEntry<String, DateTime>> sortedEntriesList = calculatedTimes.entries.toList()
      ..sort((a, b) => a.value.compareTo(b.value));
    final Map<String, DateTime> structuredChronologicalTimes = {for (var e in sortedEntriesList) e.key: e.value};

    bool isCurrentlyAfterMaghrib = false;
    if (structuredChronologicalTimes.containsKey('maghrib')) {
      isCurrentlyAfterMaghrib = today.isAfter(structuredChronologicalTimes['maghrib']!);
    }
    
    final DateTime activeCalendarTarget = isCurrentlyAfterMaghrib 
        ? today.add(Duration(days: 1 + _hijriOffset)) 
        : today.add(Duration(days: _hijriOffset));
        
    final calendarData = HijriCalendarHelper.getHijriDateAndEvent(activeCalendarTarget);

    final Map<String, int> prayerAlarmIds = {
      'fajr': 1001,
      'dhuhr': 1002,
      'asr': 1003,
      'maghrib': 1004,
      'isha': 1005,
    };

    final now = DateTime.now();
    
    // 🌟 FIXED: Rolling 24-hour scheduling cushion matrix to guarantee tomorrow morning's alarms are pre-buffered
    final tomorrow = today.add(const Duration(days: 1));
    final Map<String, DateTime> tomorrowTimes = Map<String, DateTime>.from(
      PrayerTimeService.calculateJafariTimes(
        latitude: targetLat,
        longitude: targetLng,
        date: tomorrow,
		fajrAngle: fajrAngle, // Pass fajrAngle here too
      )
    );

    for (var prayerName in prayerAlarmIds.keys) {
      if (prayerName == 'fajr' && !_isFajrAlarm) continue;

      DateTime? todayTime = calculatedTimes[prayerName];
      DateTime targetTriggerTime;

      if (todayTime != null && todayTime.isAfter(now)) {
        // Today's prayer time is still ahead in the future
        targetTriggerTime = todayTime;
      } else {
        // Today's prayer time has passed; look ahead and book tomorrow's slot immediately
        targetTriggerTime = tomorrowTimes[prayerName]!;
      }
	  // 🌟 DEDUPLICATION CHECK: Only wake the OS AlarmManager if the scheduled timestamp changed
      final String prefKey = 'scheduled_alarm_$prayerName';
      final int? lastScheduledMillis = prefs.getInt(prefKey);
      final int newTargetMillis = targetTriggerTime.millisecondsSinceEpoch;
	  
      if (lastScheduledMillis != newTargetMillis) {
        await AlarmManagerService.scheduleAzanAlarm(
          alarmId: prayerAlarmIds[prayerName]!,
          targetTime: targetTriggerTime,
        );
        await prefs.setInt(prefKey, newTargetMillis);
      }
    }

    if (mounted) {
      setState(() {
        _lat = targetLat;
        _lng = targetLng;
		_cityName = resolvedCity;
        _prayerTimes = structuredChronologicalTimes; 
        _hijriDateStr = calendarData['formatted']!;
        _shiaEventStr = calendarData['event']!;
        _calculatedDay = today.day;
		_isLightMode = _evaluateDaytimeMode(today);
        _isLoading = false;
      });

      _startCountdownEngine();
      // 🌟 FIXED: Pass the computed parameters directly to the Widget Service securely
      await WidgetService.refreshWidgetData(
        preCalculatedTimes: structuredChronologicalTimes,
        preCalculatedHijriDate: calendarData['formatted']!,
        preCalculatedShiaEvent: calendarData['event']!,
      ); 
    }
  }

  void _startCountdownEngine() {
    _countdownTimer?.cancel();

    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (_prayerTimes.isEmpty) return;

      final now = DateTime.now();
      
      if (now.day != _calculatedDay) {
        _loadAndCalculateTimes();
        return; 
      }

      if (_prayerTimes.containsKey('maghrib')) {
        final bool checkAfterMaghrib = now.isAfter(_prayerTimes['maghrib']!);
        final DateTime liveTarget = checkAfterMaghrib 
            ? now.add(Duration(days: 1 + _hijriOffset)) 
            : now.add(Duration(days: _hijriOffset));
            
        final liveCalendar = HijriCalendarHelper.getHijriDateAndEvent(liveTarget);
        
        if (_hijriDateStr != liveCalendar['formatted'] || _shiaEventStr != liveCalendar['event']) {
          setState(() {
            _hijriDateStr = liveCalendar['formatted']!;
            _shiaEventStr = liveCalendar['event']!;
          });
        }
      }

      String? nextName;
      DateTime? nextTime;

      final targetPrayers = Map<String, DateTime>.from(_prayerTimes)..remove('sunrise');

      for (var entry in targetPrayers.entries) {
        if (entry.value.isAfter(now)) {
          if (nextTime == null || entry.value.isBefore(nextTime)) {
            nextTime = entry.value;
            nextName = entry.key;
          }
        }
      }

      if (nextTime == null) {
        nextName = _prayerTimes.containsKey('imsak') ? 'imsak' : 'fajr';
        nextTime = _prayerTimes[nextName]!.add(const Duration(days: 1));
      }

      final difference = nextTime.difference(now);
      final hours = difference.inHours.toString().padLeft(2, '0');
      final minutes = (difference.inMinutes % 60).toString().padLeft(2, '0');
      final seconds = (difference.inSeconds % 60).toString().padLeft(2, '0');

      if (mounted) {
        final bool shouldBeLight = _evaluateDaytimeMode(now);
		setState(() {
          _nextPrayerKey = nextName!;
		  _isLightMode = shouldBeLight;
		  _countdownText = "$hours:$minutes:$seconds";
        });
      }
    });
  }

 @override
  Widget build(BuildContext context) {
    final listTimeFormat = DateFormat('hh:mm a'); 
    final String currentArabicNextName = _prayerArabicNames[_nextPrayerKey] ?? "";
    
    final String countdownHeader = _nextPrayerKey == 'midnight' 
        ? 'مُنْتَصَفُ اللَّيْل (قَضَاء الْعِشَاء)' 
        : 'الْأَذَان التَّالِي: $currentArabicNextName';

    // 🌟 Adaptive Fajr-to-Maghrib Color Palette
    final Color overlayScrim = _isLightMode ? Colors.white.withOpacity(0.78) : Colors.black.withOpacity(0.48);
    final Color appBarBg = _isLightMode ? Colors.white.withOpacity(0.85) : Colors.black.withOpacity(0.5);
    final Color cardBg = _isLightMode ? Colors.white.withOpacity(0.88) : Colors.black.withOpacity(0.35);
    final Color highlightCardBg = _isLightMode ? Colors.teal.shade50.withOpacity(0.95) : Colors.teal.shade900.withOpacity(0.6);
    final Color primaryAccent = _isLightMode ? Colors.teal.shade800 : Colors.tealAccent;
    final Color primaryText = _isLightMode ? Colors.black87 : Colors.white;
    final Color secondaryText = _isLightMode ? Colors.black54 : Colors.white60;
    final Color cardBorder = _isLightMode ? Colors.teal.shade200 : Colors.white10;

    return Scaffold(
      appBar: AppBar(
        title: Text(
          'أَوْقَاتُ الصَّلَاةِ الْجَعْفَرِيَّة',
          style: TextStyle(
            fontWeight: FontWeight.w600, 
            fontSize: 18, 
            color: _isLightMode ? Colors.black87 : Colors.white70, 
            letterSpacing: 0.5,
          ),
        ),
        centerTitle: true,
        backgroundColor: appBarBg,
        elevation: 0,
        actions: [
          IconButton(
            icon: Icon(Icons.settings, color: primaryAccent),
            tooltip: "Settings",
            onPressed: () async {
              await Navigator.push(
                context,
                MaterialPageRoute(builder: (context) => SettingsScreen(isLightMode: _isLightMode)),
              );
              _loadPreferencesAndTimes();
            },
          ),
        ],
      ),
      extendBodyBehindAppBar: true,
      body: Stack(
        children: [
          Image.asset(
            'assets/images/karbala.jpg',
            fit: BoxFit.cover,
            width: double.infinity,
            height: double.infinity,
          ),
          Container(color: overlayScrim),
          
          _isLoading
              ? Center(child: CircularProgressIndicator(color: primaryAccent))
              : SafeArea(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 4.0),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Card(
                          color: cardBg,
                          shape: RoundedRectangleBorder(side: BorderSide(color: cardBorder, width: 0.5), borderRadius: BorderRadius.circular(8)),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 14.0, vertical: 10.0),
                            child: Row(
                              children: [
                                Icon(Icons.location_on, color: primaryAccent, size: 20),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(_cityName, style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: primaryText)),
                                      const SizedBox(height: 2),
                                      Text('Lat: ${_lat?.toStringAsFixed(4)} | Lng: ${_lng?.toStringAsFixed(4)}', style: TextStyle(color: secondaryText, fontSize: 11)),
                                    ],
                                  ),
                                ),
                                _isLocationRefreshing
                                    ? SizedBox(
                                        width: 22,
                                        height: 22,
                                        child: CircularProgressIndicator(strokeWidth: 2.5, color: primaryAccent),
                                      )
                                    : IconButton(
                                        icon: Icon(Icons.refresh, color: primaryAccent, size: 22),
                                        tooltip: "Refresh Location Coordinates",
                                        onPressed: () async {
                                          setState(() => _isLocationRefreshing = true);
                                          await _loadAndCalculateTimes();
                                          setState(() => _isLocationRefreshing = false);
                                          if (mounted) {
                                            ScaffoldMessenger.of(context).showSnackBar(
                                              const SnackBar(
                                                content: Text('الموقع محدث (Location Updated Successfully)'),
                                                backgroundColor: Colors.teal,
                                                duration: Duration(seconds: 2),
                                              ),
                                            );
                                          }
                                        },
                                      ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 4),

                        Card(
                          color: _isLightMode ? Colors.teal.shade50.withOpacity(0.92) : Colors.teal.shade900.withOpacity(0.25),
                          shape: RoundedRectangleBorder(side: BorderSide(color: _isLightMode ? Colors.teal.shade300 : Colors.teal.shade700, width: 0.5), borderRadius: BorderRadius.circular(8)),
                          child: Padding(
                            padding: const EdgeInsets.all(12.0),
                            child: Column(
                              children: [
                                Text(
                                  _hijriDateStr,
                                  textAlign: TextAlign.center,
                                  textDirection: TextDirection.rtl,
                                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: primaryAccent),
                                ),
                                if (_shiaEventStr.isNotEmpty) ...[
                                  const SizedBox(height: 4),
                                  Text(
                                    _shiaEventStr,
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 13, 
                                      fontWeight: FontWeight.w600, 
                                      color: _isLightMode ? Colors.deepOrange.shade800 : Colors.orangeAccent,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 4),

                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4.0),
                          child: Text(
                            'حَيَّ عَلَى خَيْرِ الْعَمَلِ',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 30, fontWeight: FontWeight.bold, color: primaryAccent),
                          ),
                        ),
                        const SizedBox(height: 4),

                        Card(
                          color: cardBg,
                          shape: RoundedRectangleBorder(side: BorderSide(color: cardBorder, width: 0.5), borderRadius: BorderRadius.circular(8)),
                          child: SwitchListTile(
                            title: Text('أذان الفجر', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: primaryText)),
                            subtitle: Text('Fajr Alarm Notification', style: TextStyle(fontSize: 12, color: secondaryText)),
                            secondary: Icon(Icons.alarm, color: _isFajrAlarm ? primaryAccent : (_isLightMode ? Colors.black26 : Colors.white30)),
                            value: _isFajrAlarm,
                            activeColor: primaryAccent,
                            onChanged: _toggleFajrAlarm,
                          ),
                        ),
                        const SizedBox(height: 4),

                        Card(
                          elevation: 4,
                          color: _isLightMode ? Colors.white.withOpacity(0.92) : Colors.black.withOpacity(0.55),
                          shape: RoundedRectangleBorder(side: BorderSide(color: _isLightMode ? Colors.teal.shade600 : Colors.teal, width: 1.0), borderRadius: BorderRadius.circular(10)),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 10.0),
                            child: Column(
                              children: [
                                Text(countdownHeader, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: _isLightMode ? Colors.black87 : Colors.white70)),
                                const SizedBox(height: 4),
                                Text(_countdownText, style: TextStyle(fontSize: 38, fontWeight: FontWeight.bold, fontFamily: 'monospace', color: primaryAccent)),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 4),

                        ValueListenableBuilder<bool>(
                          valueListenable: _isAzanPlayingNow,
                          builder: (context, isPlaying, child) {
                            if (!isPlaying) return const SizedBox.shrink();

                            return Padding(
                              padding: const EdgeInsets.symmetric(vertical: 4.0),
                              child: ElevatedButton.icon(
                                style: ElevatedButton.styleFrom(
                                  backgroundColor: Colors.red.shade900.withOpacity(0.9),
                                  foregroundColor: Colors.white,
                                  side: const BorderSide(color: Colors.redAccent, width: 1.0),
                                  padding: const EdgeInsets.symmetric(vertical: 14),
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                ),
                                icon: const Icon(Icons.stop_circle, color: Colors.white, size: 22),
                                label: const Text('إيقاف الأذان (Stop Azan Playback)', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
                                onPressed: () async {
                                  await AudioStateManager.stopEverything(); 
                                  _isAzanPlayingNow.value = false; 
                                },
                              ),
                            );
                          },
                        ),
                        const SizedBox(height: 2),
                        
                        Expanded(
                          child: ListView(
                            padding: EdgeInsets.zero,
                            children: _prayerTimes.entries.map((entry) {
                              final String key = entry.key;
                              final String arabicTitle = _prayerArabicNames[key] ?? key.toUpperCase();
                              final String formattedTime = listTimeFormat.format(entry.value);
                              final bool isNext = (key == _nextPrayerKey);
                              final bool isMidnightRow = (key == 'midnight');
                              final IconData rowIcon = _prayerIcons[key] ?? Icons.access_time;

                              final bool hasTaqeebatLink = _taqeebatTabsMap.containsKey(key);

                              return Card(
                                margin: const EdgeInsets.symmetric(vertical: 4),
                                color: isNext 
                                    ? highlightCardBg 
                                    : (isMidnightRow 
                                        ? (_isLightMode ? Colors.red.shade50.withOpacity(0.9) : Colors.red.shade900.withOpacity(0.2)) 
                                        : cardBg),
                                shape: RoundedRectangleBorder(
                                  side: BorderSide(
                                    color: isNext 
                                        ? primaryAccent 
                                        : (isMidnightRow ? Colors.redAccent.withOpacity(0.3) : cardBorder), 
                                    width: isNext ? 1.2 : 0.5
                                  ),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: ListTile(
                                  contentPadding: const EdgeInsets.only(left: 16, right: 4, top: 2, bottom: 2),
                                  leading: Icon(
                                    rowIcon, 
                                    color: isNext 
                                        ? primaryAccent 
                                        : (isMidnightRow 
                                            ? Colors.redAccent.withOpacity(0.8) 
                                            : (_isLightMode ? Colors.teal.shade700 : Colors.teal.shade400)),
                                    size: 20,
                                  ),
                                  title: Text(
                                    arabicTitle, 
                                    style: TextStyle(
                                      fontSize: 16, 
                                      fontWeight: isNext ? FontWeight.bold : FontWeight.w500, 
                                      color: isNext ? primaryAccent : (isMidnightRow ? (_isLightMode ? Colors.black54 : Colors.white70) : primaryText),
                                    ),
                                  ),
                                  
                                  trailing: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        formattedTime, 
                                        style: TextStyle(
                                          fontSize: 15, 
                                          fontWeight: isNext ? FontWeight.bold : FontWeight.w500, 
                                          color: isNext ? primaryAccent : primaryText,
                                        ),
                                      ),
                                      if (hasTaqeebatLink) ...[
                                        const SizedBox(width: 4),
                                        IconButton(
                                          icon: Icon(Icons.auto_stories, size: 18, color: isNext ? primaryAccent : secondaryText),
                                          tooltip: "View Taqeebat",
                                          onPressed: () {
                                            Navigator.push(
                                              context,
                                              MaterialPageRoute(
                                                builder: (context) => TaqeebatScreen(initialIndex: _taqeebatTabsMap[key]!,
												isLightMode: _isLightMode,
											   ),	
                                              ),
                                            );
                                          },
                                        ),
                                      ] else ...[
                                        const SizedBox(width: 44), 
                                      ],
                                    ],
                                  ),
                                ),
                              );
                            }).toList(),
                          ),
                        ),

                        Padding(
                          padding: const EdgeInsets.only(top: 6.0, bottom: 4.0),
                          child: Column(
                            children: [
                              Text(
                                'Developed by Zain Ally & Google Gemini',
                                textAlign: TextAlign.center,
                                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w400, color: _isLightMode ? Colors.black54 : Colors.white.withOpacity(0.4), letterSpacing: 0.8),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                'Version 3.0.1',
                                textAlign: TextAlign.center,
                                style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: primaryAccent.withOpacity(0.7), letterSpacing: 1.0),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
        ],
      ),
    );
  }
}

class TaqeebatScreen extends StatelessWidget {
  final int initialIndex;
  final bool isLightMode;

  const TaqeebatScreen({
    super.key,
    this.initialIndex = 0,
    this.isLightMode = false,
  });

  Widget _buildCommonTasbihSection() {
    final Color primaryAccent = isLightMode ? Colors.teal.shade800 : Colors.tealAccent;
    final Color primaryText = isLightMode ? Colors.black87 : Colors.white;

    return Card(
      color: isLightMode ? Colors.teal.shade50.withOpacity(0.92) : Colors.teal.shade900.withOpacity(0.15),
      shape: RoundedRectangleBorder(
        side: BorderSide(color: isLightMode ? Colors.teal.shade300 : Colors.teal.shade700, width: 0.5),
        borderRadius: BorderRadius.circular(8),
      ),
      margin: const EdgeInsets.only(bottom: 16),
      child: Padding(
        padding: const EdgeInsets.all(12.0),
        child: Column(
          children: [
            Text(
              'تَسْبِيح فَاطِمَةَ الزَّهْرَاءِ (عليها السلام)',
              style: TextStyle(color: primaryAccent, fontWeight: FontWeight.bold, fontSize: 14),
            ),
            const SizedBox(height: 6),
            Text(
              '٣٤ مرّة: اللَّهُ أَكْبَرُ\n٣٣ مرّة: الْحَمْدُ لِلَّهِ\n٣٣ مرّة: سُبْحَانَ اللَّهِ',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 15, height: 1.5, color: primaryText),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildScrollablePrayerText(List<Widget> children) {
    return ListView(
      padding: const EdgeInsets.all(14.0),
      children: [
        _buildCommonTasbihSection(),
        ...children,
      ],
    );
  }

  Widget _buildDuaCard({
    required String titleEnglish,
    required String arabicText,
    required String transliterationText,
    required String translationText,
  }) {
    final Color cardBg = isLightMode ? Colors.white.withOpacity(0.90) : Colors.black.withOpacity(0.35);
    final Color cardBorder = isLightMode ? Colors.teal.shade200 : Colors.white10;
    final Color primaryAccent = isLightMode ? Colors.teal.shade800 : Colors.tealAccent;
    final Color primaryText = isLightMode ? Colors.black87 : Colors.white;
    final Color translitText = isLightMode ? Colors.teal.shade900 : Colors.teal.shade200;
    final Color bodyText = isLightMode ? Colors.black54 : Colors.white70;

    return Card(
      color: cardBg,
      shape: RoundedRectangleBorder(side: BorderSide(color: cardBorder), borderRadius: BorderRadius.circular(8)),
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(14.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              titleEnglish,
              style: TextStyle(fontSize: 12, color: primaryAccent, fontWeight: FontWeight.w600, letterSpacing: 0.5),
            ),
            Divider(color: cardBorder, height: 16),
            Text(
              arabicText,
              textDirection: TextDirection.rtl,
              style: TextStyle(fontSize: 18, height: 1.8, color: primaryText, fontFamily: 'serif', letterSpacing: 0.2),
            ),
            const SizedBox(height: 12),
            Text(
              transliterationText,
              style: TextStyle(fontSize: 13, height: 1.5, color: translitText, fontStyle: FontStyle.italic),
            ),
            const SizedBox(height: 12),
            Text(
              translationText,
              style: TextStyle(fontSize: 13, height: 1.5, color: bodyText),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final Color overlayScrim = isLightMode ? Colors.white.withOpacity(0.84) : Colors.black.withOpacity(0.55);
    final Color appBarBg = isLightMode ? Colors.white.withOpacity(0.90) : Colors.black.withOpacity(0.75);
    final Color primaryAccent = isLightMode ? Colors.teal.shade800 : Colors.tealAccent;
    final Color headerText = isLightMode ? Colors.black87 : Colors.white70;
    final Color unselectedTabColor = isLightMode ? Colors.black45 : Colors.white38;

    return DefaultTabController(
      length: 5,
      initialIndex: initialIndex,
      child: Scaffold(
        appBar: AppBar(
          title: Text('تعقيبات الصلوات العامة', style: TextStyle(fontSize: 16, color: headerText)),
          backgroundColor: appBarBg,
          elevation: 0,
          leading: IconButton(
            icon: Icon(Icons.arrow_back, color: primaryAccent),
            onPressed: () => Navigator.pop(context),
          ),
          bottom: TabBar(
            isScrollable: true,
            indicatorColor: primaryAccent,
            labelColor: primaryAccent,
            unselectedLabelColor: unselectedTabColor,
            labelStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
            tabs: const [
              Tab(text: "Fajr"),
              Tab(text: "Dhuhr"),
              Tab(text: "Asr"),
              Tab(text: "Maghrib"),
              Tab(text: "Isha"),
            ],
          ),
        ),
        extendBodyBehindAppBar: true,
        body: Stack(
          children: [
            Image.asset(
              'assets/images/karbala.jpg',
              fit: BoxFit.cover,
              width: double.infinity,
              height: double.infinity,
            ),
            Container(color: overlayScrim),
            SafeArea(
              child: TabBarView(
                children: [
                  _buildScrollablePrayerText([
                    _buildDuaCard(
                      titleEnglish: "Post-Fajr Supplication",
                      arabicText: "اَللَّهُمَّ إِنِّي أَسْأَلُكَ بِحَقِّ مُحَمَّدٍ وَآلِ مُحَمَّدٍ عَلَيْكَ\n"
                          "صَلِّ عَلَىٰ مُحَمَّدٍ وَآلِ مُحَمَّدٍ\n"
                          "وَٱجْعَلِ ٱلنُّورَ فِي بَصَرِي\n"
                          "وَٱلْبَصِيرَةَ فِي دِينِي\n"
                          "وَٱلْيَقِينَ فِي قَلْبِي\n"
                          "وَٱلإِخْلاَصَ فِي عَمَلِي\n"
                          "وَٱالسَّلَامَةَ فِي نَفْسِي\n"
                          "وَٱالسَّعَةَ فِي رِزْقِي\n"
                          "وَٱلشُّكْرَ لَكَ أَبَداً مَا أَبْقَيْتَنِي",
                      transliterationText: "allahumma inni as'aluka bihaqqi muhammadin wa ali muhammadin `alayka\n"
                          "salli `ala muhammadin wa ali muhammadin\n"
                          "waj`al alnnura fi basari\n"
                          "walbasirata fi dini\n"
                          "wal-yaqina fi qalbi\n"
                          "wal-ikhlasa fi `amali\n"
                          "walssalamata fi nafsi\n"
                          "walssa`ata fi rizqi\n"
                          "walshshukra laka abadan ma abqaytani",
                      translationText: "O Allah, I do beseech You, in the name of the right of Muhammad and the Household of Muhammad that is incumbent upon You\n"
                          "to send blessings to Muhammad and the Household of Muhammad\n"
                          "and to give light to my insight,\n"
                          "make me discerning in my religion,\n"
                          "have conviction in my heart,\n"
                          "sincerity in my deeds,\n"
                          "safety in my self,\n"
                          "vastness in my sustenance,\n"
                          "and perpetual thankfulness for You as long as you keep me alive.",
                    ),
                  ]),
                  _buildScrollablePrayerText([
                    _buildDuaCard(
                      titleEnglish: "Post-Dhuhr Protection Supplication",
                      arabicText: "لاَ إِلٰهَ إِلاَّ ٱللَّهُ ٱلْعَظِيمُ ٱلْحَلِيمُ\n"
                          "لاَ إِلٰهَ إِلاَّ ٱللَّهُ رَبُّ ٱلْعَرْشِ ٱلْكَرِي-مِ\n"
                          "اَلْحَمْدُ لِلَّهِ رَبِّ ٱلْعَالَمينَ\n"
                          "اَللَّهُمَّ إِنِّي أَسْأَلُكَ مُوجِبَاتِ رَحْمَتِكَ\n"
                          "وَعَزَائِمَ مَغْفِرَتِكَ\n"
                          "وَٱلْغَنيمَةَ مِنْ كُلِّ بِرِّ\n"
                          "وَٱالسَّلَامَةَ مِنْ كُلِّ إِثْمٍ\n"
                          "اَللَّهُمَّ لاَ تَدَعْ لِي ذَنْباً إِلاَّ غَفَرْتَهُ\n"
                          "وَلاَ هَمّاً إِلاَّ فَرَّجْتَهُ\n"
                          "وَلاَ سُقْماً إِلاَّ شَفَيْتَهُ\n"
                          "وَلاَ عَيْباً إِلاَّ سَتَرْتَهُ\n"
                          "وَلاَ رِزْقاً إِلاَّ بَسَطْتَهُ\n"
                          "وَلاَ خَوْفاً إِلاَّ آمَنْتَهُ\n"
                          "وَلاَ سُوءاً إِلاَّ صَرَفْتَهُ\n"
                          "وَلاَ حَاجَةً هِيَ لَكَ رِضاً وَلِيَ فيهَا صَلاَحٌ إِلاَّ قَضَيْتَهَا\n"
                          "يَا أَرْحَمَ ٱلرَّاحِمينَ\n"
                          "آمينَ رَبَّ ٱلْعَالَمينَ",
                      transliterationText: "la ilaha illa allahu al`azimu alhalimu\n"
                          "la ilaha illa allahu rabbu al`arshi alkarimu\n"
                          "alhamdu lillahi rabbi al`alamina\n"
                          "allahumma inni as'aluka mujibati rahmatika\n"
                          "wa `aza'ima maghfiratika\n"
                          "walghanimata min kulli birrin\n"
                          "walssalamata min kulli ithmin\n"
                          "allahumma la tada` li dhanban illa ghafartahu\n"
                          "wa la hamman illa farrajtahu\n"
                          "wa la suqman illa shafaytahu\n"
                          "wa la `ayban illa satartahu\n"
                          "wa la rizqan illa basattahu\n"
                          "wa la khawfan illa amantahu\n"
                          "wa la su'an illa saraftahu\n"
                          "wa la hajatan hiya laka ridan wa liya fiha salahun illa qadaytaha\n"
                          "ya arhama alrrahimina\n"
                          "amina rabba al`alamina",
                      translationText: "There is no god save Allah, the All-great and Most Forbearing.\n"
                          "There is no god save Allah, the Lord of the Throne of Honor.\n"
                          "All praise be to Allah, the Lord of the worlds.\n"
                          "O Allah, I ask You for the motives of Your mercy,\n"
                          "the determining causes of Your forgiveness,\n"
                          "the advantage of each act of kindness,\n"
                          "and the safeguarding against each and every sin.\n"
                          "O Allah, (please) do not leave any of my offenses unforgiven,\n"
                          "any of my misfortunes unrelieved,\n"
                          "any of my ailments unhealed,\n"
                          "any of my defects uncovered,\n"
                          "any (item of my) sustenance not including (me),\n"
                          "any fear (that I experience) unsecured,\n"
                          "any evil (that comes upon me) uncontrollable,\n"
                          "and any need that achieves Your satisfaction and my benefit unanswered.\n"
                          "O most Merciful of all those who show mercy.\n"
                          "(please) Respond, O Lord of the worlds.",
                    ),
                  ]),
                  _buildScrollablePrayerText([
                    _buildDuaCard(
                      titleEnglish: "Post-Asr Submission Supplication",
                      arabicText: "أَسْتَغْفِرُ ٱللَّهَ ٱلَّذِي لاَ إِلٰهَ إِلاَّ هُوَ\n"
                          "ٱلْحَيُّ ٱلْقَيُّومُ\n"
                          "ٱلرَّحْمٰنُ ٱلرَّحِيمُ\n"
                          "ذُو ٱلْجَلاَلِ وَٱلإِكْرَامِ\n"
                          "وَ أَسْأَلُهُ أَنْ يَتُوبَ عَلَيَّ\n"
                          "تَوْبَةَ عَبْدٍ ذَلِيلٍ خَاضِعٍ\n"
                          "فَقِيرٍ بَائِسٍ\n"
                          "مِسْكِينٍ مُسْتَكِينٍ مُسْتَجِيرٍ\n"
                          "لاَ يَمْلِكُ لِنَفْسِهِ نَفْعَاً وَلاَ ضَرّاً\n"
                          "وَلاَ مَوْتاً وَلاَ حَيَاةً وَلاَ نُشُوراً",
                      transliterationText: "astaghfiru allaha alladhi la ilaha illa huwa\n"
                          "alhayyu alqayyumu\n"
                          "alrrahmani alrrahimu\n"
                          "dhu aljalali wal-ikrami\n"
                          "wa as'aluhu an yatuba `alayya\n"
                          "tawbata `abdin dhalilin khadi`in\n"
                          "faqirin ba'isin\n"
                          "miskinin mustakinin mustajirin\n"
                          "la yamliku linafsihi naf`an wa la darran\n"
                          "wa la mawtan wa la hayatan wa la nushuran",
                      translationText: "I pray the forgiveness of Allah; there is no god save Him,\n"
                          "the Ever-living, the Self-Subsisting,\n"
                          "the All-compassionate, the All-merciful,\n"
                          "and the Lord of Majesty and Honor.\n"
                          "And I ask Him to accept my repentance,\n"
                          "like His acceptance of the repentance of a slave who is submissive, acquiescent,\n"
                          "poor, miserable,\n"
                          "despondent, dejected, seeking refuge (with Him),\n"
                          "not controlling for himself any harm or profit,\n"
                          "and not controlling death nor life nor raising (the dead) to life.",
                    ),
                  ]),
                  _buildScrollablePrayerText([
                    _buildDuaCard(
                      titleEnglish: "Post-Maghrib Supplication",
                      arabicText: "اللَّهُمَّ إِنِّي أَسْأَلُكَ مُوجِبَاتِ رَحْمَتِكَ\n"
                          "وَعَزَائِمِ مَغْفِرَتِكَ\n"
                          "وَٱالنَّجَاةَ مِنَ ٱلنَّارِ وَمِنْ كُلِّ بَلِيَّةٍ\n"
                          "وَٱلْفَوْزَ بِٱلْجَنَّةِ وَٱلرِّضْوَانَ في دَارِ ٱلسَّلاَمِ\n"
                          "وَجَوَارِ نَبِيِّكَ مُحَمَّدٍ عَلَيْهِ وَآلِهِ ٱلسَّلاَمُ\n"
                          "اَللَّهُمَّ مَا بِنَا مِنْ نِعْمَةٍ فَمِنْكَ\n"
                          "لاَ إِلٰهَ إِلاَّ أَنْتَ\n"
                          "أَسْتَغْفِرُكَ وَ أَتُوبُ إِلَيْكَ",
                      transliterationText: "allahumma inni as'aluka mujibati rahmatika\n"
                          "wa `aza'ima maghfiratika\n"
                          "walnnajata mina alnnari wa min kulli baliyyatin\n"
                          "walfawza biljannati walrridwani fi dari alssalami\n"
                          "wa jiwari nabiyyika muhammadin `alayhi wa alihi alssalamu\n"
                          "allahumma ma bina min ni`matin faminka\n"
                          "la ilaha illa anta\n"
                          "astaghfiruka wa atubu ilayka",
                      translationText: "O Allah! I beseech You for the motives of Your mercy,\n"
                          "the determining causes of Your forgiveness,\n"
                          "deliverance from Hellfire and all misfortunes,\n"
                          "winning Paradise,Divine Contentment in the Abode of Peace,\n"
                          "and the vicinity of Your Prophet Muhammad—peace be upon him and his Household.\n"
                          "O Allah, You are certainly the source of each and every favor that covers us.\n"
                          "There is no god save You.\n"
                          "I pray Your forgiveness and I repent before You.",
                    ),
                  ]),
                  _buildScrollablePrayerText([
                    _buildDuaCard(
                      titleEnglish: "Sustenance Expansion Supplication (Rizq)",
                      arabicText: "اَللَّهُمَّ إِنَّهُ لَيْسَ لِي عِلْمٌ بِمَوَاضِعِ رِزْقِي\n"
                          "وَإِنَّمَا أَطْلُبُهُ بِخَطَرَاتٍ تَخْطُرُ عَلَىٰ قَلْبِي\n"
                          "فَأَنَا فِي طَلَبِهِ ٱلْبُلْدَانَ\n"
                          "فَأَنَا فِيمَا أَنَا طَالِبٌ كَٱلْحَيْرَانِ\n"
                          "لاَ إِدْرِي أَفِي سَهْلٍ هُوَ أَمْ فِي جَبَلٍ\n"
                          "أَمْ فِي أَرْضٍ أَمْ فِي سَمَاءٍ\n"
                          "أَمْ فِي بَرٍّ أَمْ فِي بَحْرٍ\n"
                          "وَعَلَىٰ يَدَيْ مَنْ وَمِنْ قِبَلِ مَنْ\n"
                          "وَقَدْ عَلِمْتُ أَنَّ عِلْمَهُ عِنْدَكَ\n"
                          "وَأَسْبَابَهُ بِيَدِكَ\n"
                          "وَأَنْتَ ٱلَّذِي تَقْسِمُهُ بِلطْفِكَ\n"
                          "وَتُسَبِّبُهُ بِرَحْمَتِكَ\n"
                          "اَللَّهُمَّ فَصَلِّ عَلَىٰ مُحَمَّدٍ وَآلِهِ\n"
                          "وَٱجْعَلْ يَا رَبِّ رِزْقَكَ لِي وَاسِعاً\n"
                          "وَمَطْلَبَهُ سَهْلاً\n"
                          "وَمَأْخَذَهُ قَرِيباً\n"
                          "وَلاَ تُعَنِّني بِطَلَبِ مَا لَمْ تُقَدِّر| لِي فِيهِ رِزْقاً\n"
                          "فَإِنَّكَ غَنِيٌّ عَنْ عَذَابِي\n"
                          "وَأَنَا فَقِيرٌ إِلَىٰ رَحْمَتِكَ\n"
                          "فَصَلِّ عَلَىٰ مُحَمَّدٍ وَآلِهِ\n"
                          "وَجُدْ عَلَىٰ عَبْدِكَ بِفَضْلِكَ\n"
                          "إِنَّكَ ذُو فَضْلٍ عَظِيمٍ",
                      transliterationText: "allahumma innahu laysa li `ilmun bimawadi`i rizqi\n"
                          "wa innma atlubuhu bikhataratin takhturu `ala qalbi\n"
                          "fa-ajulu fi talabihu albuldana\n"
                          "fa-ana fima ana talibun kalhayrani\n"
                          "la adri afi sahlin huwa am fi jabalin\n"
                          "am fi ardin am fi sama'in\n"
                          "am fi barrin am fi bahrin\n"
                          "wa `ala yaday man\n"
                          "wa min qibali man\n"
                          "wa qad `alimtu anna `ilmahu `indaka\n"
                          "wa asbabahu biyadika\n"
                          "wa anta alladhi taqsimuhu bilutfika\n"
                          "wa tusabbibuhu birahmatika\n"
                          "allahumma fasalli `ala muhammadin wa alihi\n"
                          "waj`al ya rabbi rizqaka li wasi`an\n"
                          "wa matlabahu sahlan\n"
                          "wa ma'khadhahu qariban\n"
                          "wa la tu`annini bitalbi ma lam tuqaddiru li fihi rizqan\n"
                          "fa'innaka ghaniyyun `an `adhabi\n"
                          "wa ana faqirun ila rahmatika\n"
                          "fasalli `ala muhammadin wa alihi\n"
                          "wa jud `ala `abdika bifadlika\n"
                          "innaka dhu fadlin `azimin",
                      translationText: "O Allah! verily, I lack acquaintance with the place of my sustenance;\n"
                          "rather, I am seeking it owing to ideas that come upon my mind.\n"
                          "I consequently wander in countries searching for it.\n"
                          "By doing such, I am as confused as the confounded,\n"
                          "since I do not know whether my sustenance lies in a plain, on a mountain,\n"
                          "on the ground, in the air,\n"
                          "on lands, in seas,\n"
                          "at whose hands,\n"
                          "or who the source of it is.\n"
                          "I have full knowledge that You know all these,\n"
                          "the causes of them are in Your Hands,\n"
                          "and it is You Who distribute it out of Your compassion\n"
                          "and cause it out of Your mercy.\n"
                          "O Allah, please send blessings to Muhammad and his Household\n"
                          "and make, O Lord, Your sustenance that is provided (by You) to me expansive,\n"
                          "my seeking for it easy for me,\n"
                          "and its source close to me.\n"
                          "Please, do not fatigue me by seeking that which You have not decided for me to take,\n"
                          "because You are certainly in no need for tormenting me\n"
                          "while I am in full need for Your mercy.\n"
                          "(Please) Send blessings upon Muhammad and his Household\n"
                          "and confer liberally upon me, Your slave, out of Your graciousness.\n"
                          "You are surely the Lord of great favor.",
                    ),
                  ]),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class SettingsScreen extends StatefulWidget {
  final bool isLightMode;
  const SettingsScreen({super.key, this.isLightMode = false});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> with WidgetsBindingObserver {
  String _selectedVoice = "zadeh";
  int _hijriOffset = 0;
  double _fajrAngle = 18.0; // 🌟 18.0 = Standard Jafari (Qom), 15.0 = North America
  bool _isTestingAudio = false;

  bool _useManualLocation = false;
  String _selectedCityKey = "karachi";

  int _testDelaySeconds = 30; 
  // 🌟 State tracking for device hardware location authorizations
  bool _isLocationPermissionGranted = true;

  final Map<String, String> _voiceLabels = {
    'zadeh': 'Moazenzadeh Ardabili',
    'ghalwash': 'Raghib Mustafa Ghalwash',
    'ridhayan': 'Hussein Ridhayan',
    'alhalawaji': 'Abaather Al-Halawaji',
    'ardabili': 'Shaikh Ardabili',
    'tammar': 'Maytham Al Tammar',
  };

  final Map<String, Map<String, dynamic>> _presetCities = {
    'abu_dhabi': {'name': 'Abu Dhabi (أبو ظبي)', 'lat': 24.4539, 'lng': 54.3773},
    'abuja': {'name': 'Abuja (أبوجا)', 'lat': 9.0765, 'lng': 7.3986},
    'amman': {'name': 'Amman (عمان)', 'lat': 31.9454, 'lng': 35.9284},
    'ankara': {'name': 'Ankara (أنقرة)', 'lat': 39.9334, 'lng': 32.8597},
    'ashgabat': {'name': 'Ashgabat (عشق آباد)', 'lat': 37.9601, 'lng': 58.3260},
    'astana': {'name': 'Astana (أستانا)', 'lat': 51.1605, 'lng': 71.4704},
    'baghdad': {'name': 'Baghdad (بغداد)', 'lat': 33.3152, 'lng': 44.3661},
    'baku': {'name': 'Baku (باكو)', 'lat': 40.4093, 'lng': 49.8671},
    'bamako': {'name': 'Bamako (باماكو)', 'lat': 12.6392, 'lng': -8.0029},
    'bandar_seri_begawan': {'name': 'Bandar Seri Begawan (بندر سري بكاوان)', 'lat': 4.9031, 'lng': 114.9398},
    'beirut': {'name': 'Beirut (بيروت)', 'lat': 33.8938, 'lng': 35.5018},
    'bishkek': {'name': 'Bishkek (بشكيك)', 'lat': 42.8746, 'lng': 74.5698},
    'cairo': {'name': 'Cairo (القاهرة)', 'lat': 30.0444, 'lng': 31.2357},
    'chicago': {'name': 'Chicago (شيكاغو)', 'lat': 41.8781, 'lng': -87.6298},
    'conakry': {'name': 'Conakry (كوناكري)', 'lat': 9.6412, 'lng': -13.5784},
    'daakar': {'name': 'Dakar (داكار)', 'lat': 14.7167, 'lng': -17.4677},
    'damascus': {'name': 'Damascus (دمشق)', 'lat': 33.5138, 'lng': 36.2765},
    'dhaka': {'name': 'Dhaka (دكا)', 'lat': 23.8103, 'lng': 90.4125},
    'djibouti': {'name': 'Djibouti (جيبوتي)', 'lat': 11.5884, 'lng': 43.1450},
    'doha': {'name': 'Doha (الدوحة)', 'lat': 25.2854, 'lng': 51.5310},
    'dhuashanbe': {'name': 'Dushanbe (دوشانبي)', 'lat': 38.5598, 'lng': 68.7870},
    'dubai': {'name': 'Dubai (دبي)', 'lat': 25.2048, 'lng': 55.2708},
    'freetown': {'name': 'Freetown (فريتاون)', 'lat': 8.4844, 'lng': -13.2344},
    'houston': {'name': 'Houston (هيوسطن)', 'lat': 29.7604, 'lng': -95.3698},
    'islamabad': {'name': 'Islamabad (إسلام آباد)', 'lat': 33.6844, 'lng': 73.0479},
    'jakarta': {'name': 'Jakarta (جاكرتا)', 'lat': -6.2088, 'lng': 106.8456},
    'jiddah': {'name': 'Jeddah (جدة)', 'lat': 21.5433, 'lng': 39.1728},
    'kabul': {'name': 'Kabul (كابل)', 'lat': 34.5553, 'lng': 69.1779},
    'kampala': {'name': 'Kampala (كامبالا)', 'lat': 0.3476, 'lng': 32.5825},
    'karachi': {'name': 'Karachi (كراتشي)', 'lat': 24.8607, 'lng': 67.0011},
    'karbala': {'name': 'Karbala (كربلاء المقدسة)', 'lat': 32.6160, 'lng': 44.0248},
    'khartoum': {'name': 'Khartoum (الخرطوم)', 'lat': 15.5007, 'lng': 32.5599},
    'kuala_lumpur': {'name': 'Kuala Lumpur (كوالالمبور)', 'lat': 3.1390, 'lng': 101.6869},
    'kuwait_city': {'name': 'Kuwait City (مدينة الكويت)', 'lat': 29.3759, 'lng': 47.9774},
    'london': {'name': 'London (لندن)', 'lat': 51.5074, 'lng': -0.1278},
    'los_angeles': {'name': 'Los Angeles (لوس أنجلوس)', 'lat': 34.0522, 'lng': -118.2437},
    'male': {'name': 'Malé (ماليه)', 'lat': 4.1755, 'lng': 73.5093},
    'manama': {'name': 'Manama (المنامة)', 'lat': 26.2285, 'lng': 50.5860},
    'mogadishu': {'name': 'Mogadishu (مقديشو)', 'lat': 2.0408, 'lng': 45.3426},
    'moroni': {'name': 'Moroni (موروني)', 'lat': -11.7022, 'lng': 43.2551},
    'muscat': {'name': 'Muscat (مسقط)', 'lat': 23.5859, 'lng': 58.4059},
    'najaf': {'name': 'Najaf (النجف الأشرَف)', 'lat': 31.9959, 'lng': 44.3516},
    'ndjamena': {'name': 'N\'Djamena (انجامينا)', 'lat': 12.1348, 'lng': 15.0557},
    'new_york': {'name': 'New York (نيويورك)', 'lat': 40.7128, 'lng': -74.0060},
    'niamey': {'name': 'Niamey (نيامي)', 'lat': 13.5116, 'lng': 2.1254},
    'nouakchott': {'name': 'Nouakchott (نواكشوط)', 'lat': 18.0835, 'lng': -15.9785},
    'ouagadougou': {'name': 'Ouagadougou (واغادوغو)', 'lat': 12.3714, 'lng': -1.5197},
    'phoenix': {'name': 'Phoenix (فينيكس)', 'lat': 33.4484, 'lng': -112.0740},
    'rabat': {'name': 'Rabat (الرباط)', 'lat': 34.0209, 'lng': -6.8416},
    'riyadh': {'name': 'Riyadh (الرياض)', 'lat': 24.7136, 'lng': 46.6753},
    'sanaa': {'name': 'Sana\'a (صنعاء)', 'lat': 15.3694, 'lng': 44.1910},
    'sarajevo': {'name': 'Sarajevo (سراييفو)', 'lat': 43.8563, 'lng': 18.4131},
    'tashkent': {'name': 'Tashkent (طشقند)', 'lat': 41.2995, 'lng': 69.2401},
    'tehran': {'name': 'Tehran (طهران)', 'lat': 35.6892, 'lng': 51.3890},
    'toronto': {'name': 'Toronto (تورونتو)', 'lat': 43.6532, 'lng': -79.3832},
    'tripoli': {'name': 'Tripoli (طرابلس)', 'lat': 32.8872, 'lng': 13.1913},
    'tunis': {'name': 'Tunis (تونس)', 'lat': 36.8065, 'lng': 10.1815},
    'washington_dc': {'name': 'Washington D.C. (واشنطن)', 'lat': 38.9072, 'lng': -77.0369},
  };

  @override
  void initState() {
    super.initState();
	WidgetsBinding.instance.addObserver(this);
    _loadSettings();
	_evaluateDevicePermissions(); // Trigger verification loop on startup
  }
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
	super.dispose();
  }
  
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
	   _evaluateDevicePermissions();
	}   
  }
  Future<void> _loadSettings() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
	final double savedAngle = prefs.getDouble('fajr_angle') ?? 18.0;
    setState(() {
      _selectedVoice = prefs.getString('selected_azan_voice') ?? 'zadeh';
      _hijriOffset = prefs.getInt('hijri_offset') ?? 0;
	  _fajrAngle = (savedAngle == 15.0 || savedAngle == 18.0) ? savedAngle: 18.0; // Safe Guard
      _useManualLocation = prefs.getBool('use_manual_location') ?? false;
      
      String savedCity = prefs.getString('selected_city_key') ?? 'karachi';
      _selectedCityKey = _presetCities.containsKey(savedCity) ? savedCity : 'karachi';
    });
  }
  /// Queries hardware channels to confirm system level clearance status
  Future<void> _evaluateDevicePermissions() async {
    final bool status = await LocationService.isPermissionGranted();
    if (mounted) {
      setState(() {
        _isLocationPermissionGranted = status;
      });
    }
  }
  Future<void> _updateVoicePreference(String? newVoice) async {
    if (newVoice == null) return;
    if (_isTestingAudio) await _toggleAzanTest();
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setString('selected_azan_voice', newVoice);
    setState(() => _selectedVoice = newVoice);
  }

  Future<void> _updateHijriOffset(int shiftAmount) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setInt('hijri_offset', shiftAmount);
    setState(() => _hijriOffset = shiftAmount);
  }

  Future<void> _toggleManualLocation(bool targetValue) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setBool('use_manual_location', targetValue);
    setState(() {
      _useManualLocation = targetValue;
    });
    await _saveSelectedCityCoordinates(_selectedCityKey);
  }
  
  Future<void> _updateFajrAngle(double? newAngle) async {
    if (newAngle == null) return;
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setDouble('fajr_angle', newAngle);
    setState(() => _fajrAngle = newAngle);
  }

  Future<void> _updateSelectedCity(String? cityKey) async {
    if (cityKey == null) return;
    setState(() => _selectedCityKey = cityKey);
    await _saveSelectedCityCoordinates(cityKey);
  }

  Future<void> _saveSelectedCityCoordinates(String cityKey) async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final cityData = _presetCities[cityKey]!;
    await prefs.setString('selected_city_key', cityKey);
    await prefs.setString('manual_city_name', cityData['name']);
    await prefs.setDouble('manual_lat', cityData['lat']);
    await prefs.setDouble('manual_lng', cityData['lng']);
  }

  Future<void> _executeIsolateBackgroundTest() async {
    final DateTime targetTriggerTime = DateTime.now().add(Duration(seconds: _testDelaySeconds));
    
    await AlarmManagerService.scheduleAzanAlarm(
      alarmId: 1001, 
      targetTime: targetTriggerTime,
    );

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          backgroundColor: Colors.teal.shade800,
          content: Text(
            'Test Scheduled in $_testDelaySeconds seconds. Please lock your device now.',
            style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
          ),
          duration: const Duration(seconds: 4),
        ),
      );
    }
  }

  Future<void> _toggleAzanTest() async {
    final player = AudioStateManager.globalPlayer;

    if (_isTestingAudio) {
      await AudioStateManager.stopEverything();
      if (mounted) setState(() => _isTestingAudio = false);
    } else {
      if (mounted) setState(() => _isTestingAudio = true);

      String assetPath;
      switch (_selectedVoice) {
        case 'ghalwash': assetPath = 'assets/audio/adhan_ghalwash.mp3'; break;
        case 'ridhayan': assetPath = 'assets/audio/adhan_ridhayan.mp3'; break;
        case 'alhalawaji': assetPath = 'assets/audio/adhan_alhalawaji.mp3'; break;
        case 'tammar': assetPath = 'assets/audio/adhan_maytham.mp3'; break;
        case 'ardabili': assetPath = 'assets/audio/adhan_ardabili.m4a'; break;  
        case 'zadeh':
        default: assetPath = 'assets/audio/adhan_zadeh.mp3'; break;
      }

      try {
        await player.setAndroidAudioAttributes(const AndroidAudioAttributes(
          usage: AndroidAudioUsage.alarm, 
          contentType: AndroidAudioContentType.music,
        ));

        final session = await AudioSession.instance;
        await session.configure(const AudioSessionConfiguration(
          androidAudioAttributes: AndroidAudioAttributes(
            usage: AndroidAudioUsage.alarm,
            contentType: AndroidAudioContentType.music,
          ),
        ));
        await session.setActive(true);

        await player.setAudioSource(AudioSource.asset(assetPath));
        
        AudioStateManager.notifyDashboard(true);
        await player.play();
        
        player.playerStateStream.listen((state) {
          if (state.processingState == ProcessingState.completed && mounted) {
            AudioStateManager.notifyDashboard(false);
            setState(() => _isTestingAudio = false);
          }
        });
      } catch (e) {
        print("!!! Error initiating local test audio pipeline: $e");
        AudioStateManager.notifyDashboard(false);
        if (mounted) setState(() => _isTestingAudio = false);
      }
    }
  }
  
  // 🌟 Permanent notices helper layout view generator 
  Widget _buildPermanentPermissionWarningBar() {
    return Card(
      margin: EdgeInsets.zero,
      color: Colors.red.shade900.withOpacity(0.85),
      shape: RoundedRectangleBorder(
        side: const BorderSide(color: Colors.redAccent, width: 1.0),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12.0, vertical: 10.0),
        child: Row(
          children: [
            const Icon(Icons.location_off, color: Colors.white, size: 24),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'صلاحية الموقع معطلة',
                    textDirection: TextDirection.rtl,
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Colors.white),
                  ),
                  Text(
                    _useManualLocation 
                      ? 'Location permissions are denied. The widget background sync requires manual configuration adjustments.'
                      : 'Location permissions are denied. Live tracking calculations will fail until enabled.',
                    style: const TextStyle(fontSize: 11, color: Colors.white70, height: 1.3),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            TextButton(
              style: TextButton.styleFrom(
                backgroundColor: Colors.white12,
                foregroundColor: Colors.white,
                side: const BorderSide(color: Colors.white30, width: 0.5),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              ),
              onPressed: () async {
                await LocationService.openAppSettingsMenu();
                // Re-evaluate automatically when the user switches back into the app thread
                await Future.delayed(const Duration(milliseconds: 800));
                _evaluateDevicePermissions();
              },
              child: const Text('Fix Now', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      ),
    );
  }
@override
  Widget build(BuildContext context) {
    final bool isLight = widget.isLightMode;
    final String currentReciterLabel = _voiceLabels[_selectedVoice] ?? "Moazenzadeh Ardabili";

    // 🌟 Adaptive Fajr-to-Maghrib Color Palette (matching PrayerDashboardScreen)
    final Color overlayScrim = isLight ? Colors.white.withOpacity(0.82) : Colors.black.withOpacity(0.55);
    final Color appBarBg = isLight ? Colors.white.withOpacity(0.88) : Colors.black.withOpacity(0.65);
    final Color cardBg = isLight ? Colors.white.withOpacity(0.90) : Colors.black.withOpacity(0.45);
    final Color primaryAccent = isLight ? Colors.teal.shade800 : Colors.tealAccent;
    final Color primaryText = isLight ? Colors.black87 : Colors.white;
    final Color headerText = isLight ? Colors.black87 : Colors.white70;
    final Color secondaryText = isLight ? Colors.black54 : Colors.white38;
    final Color cardBorder = isLight ? Colors.teal.shade200 : Colors.white10;
    final Color inputBorder = isLight ? Colors.teal.shade300 : Colors.white24;
    final Color dropdownBg = isLight ? Colors.white : const Color(0xFF1E1E1E);

    return Scaffold(
      appBar: AppBar(
        title: Text(
          'الإعدادات (Settings)',
          style: TextStyle(fontWeight: FontWeight.w600, fontSize: 18, color: headerText),
        ),
        centerTitle: true,
        backgroundColor: appBarBg,
        elevation: 0,
        leading: IconButton(
          icon: Icon(Icons.arrow_back, color: primaryAccent),
          onPressed: () => Navigator.pop(context),
        ),
      ),
      extendBodyBehindAppBar: true,
      body: Stack(
        children: [
          Image.asset(
            'assets/images/karbala.jpg',
            fit: BoxFit.cover,
            width: double.infinity,
            height: double.infinity,
          ),
          Container(color: overlayScrim),
          SafeArea(
            child: ListView(
              padding: const EdgeInsets.all(16.0),
              children: [
                if (!_isLocationPermissionGranted) ...[
                  _buildPermanentPermissionWarningBar(),
                  const SizedBox(height: 12),
                ],

                // 1. Isolate Background Test Card
                Card(
                  color: cardBg,
                  shape: RoundedRectangleBorder(
                    side: BorderSide(color: isLight ? Colors.red.shade300 : Colors.redAccent, width: 0.6),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(14.0),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.science, color: isLight ? Colors.red.shade700 : Colors.redAccent, size: 20),
                            const SizedBox(width: 8),
                            Text('فحص المنظومة (Isolate Background Test)', style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: headerText)),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          'Verifies if your device processes alarm intents and runs native files successfully while hidden. Set a delay, tap schedule, and turn off your screen instantly.',
                          style: TextStyle(fontSize: 11, color: secondaryText),
                        ),
                        const SizedBox(height: 14),
                        Row(
                          children: [
                            Expanded(
                              child: DropdownButtonFormField<int>(
                                value: _testDelaySeconds,
                                dropdownColor: dropdownBg,
                                style: TextStyle(color: primaryText, fontSize: 14),
                                decoration: InputDecoration(
                                  labelText: "Execution Delay",
                                  labelStyle: TextStyle(color: secondaryText, fontSize: 12),
                                  contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                  enabledBorder: OutlineInputBorder(borderSide: BorderSide(color: inputBorder), borderRadius: BorderRadius.circular(8)),
                                  focusedBorder: OutlineInputBorder(borderSide: BorderSide(color: primaryAccent), borderRadius: BorderRadius.circular(8)),
                                ),
                                items: [
                                  DropdownMenuItem(value: 30, child: Text("30 Seconds", style: TextStyle(fontSize: 14, color: primaryText))),
                                  DropdownMenuItem(value: 60, child: Text("1 Minute", style: TextStyle(fontSize: 14, color: primaryText))),
                                  DropdownMenuItem(value: 120, child: Text("2 Minutes", style: TextStyle(fontSize: 14, color: primaryText))),
                                ],
                                onChanged: (val) {
                                  if (val != null) setState(() => _testDelaySeconds = val);
                                },
                              ),
                            ),
                            const SizedBox(width: 12),
                            ElevatedButton(
                              onPressed: _executeIsolateBackgroundTest,
                              style: ElevatedButton.styleFrom(
                                backgroundColor: isLight ? Colors.red.shade700 : Colors.red.shade900.withOpacity(0.4),
                                foregroundColor: Colors.white,
                                side: BorderSide(color: isLight ? Colors.red.shade800 : Colors.redAccent, width: 0.8),
                                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                              ),
                              child: const Text('Schedule', style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),

                // 2. Manual Location Card
                Card(
                  color: cardBg,
                  shape: RoundedRectangleBorder(side: BorderSide(color: cardBorder, width: 0.5), borderRadius: BorderRadius.circular(10)),
                  child: Padding(
                    padding: const EdgeInsets.all(14.0),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.map_outlined, color: primaryAccent, size: 20),
                            const SizedBox(width: 8),
                            Text('موقع يدوي (Manual Location Profile)', style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: headerText)),
                          ],
                        ),
                        const SizedBox(height: 6),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text('Enable Fixed City Override', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: primaryText)),
                          subtitle: Text('Bypasses the phone\'s live GPS tracking entirely.', style: TextStyle(fontSize: 11, color: secondaryText)),
                          value: _useManualLocation,
                          activeColor: primaryAccent,
                          onChanged: _toggleManualLocation,
                        ),
                        if (_useManualLocation) ...[
                          const SizedBox(height: 10),
                          DropdownButtonFormField<String>(
                            value: _selectedCityKey,
                            dropdownColor: dropdownBg,
                            style: TextStyle(color: primaryText, fontSize: 14),
                            isExpanded: true,
                            decoration: InputDecoration(
                              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                              enabledBorder: OutlineInputBorder(borderSide: BorderSide(color: inputBorder), borderRadius: BorderRadius.circular(8)),
                              focusedBorder: OutlineInputBorder(borderSide: BorderSide(color: primaryAccent), borderRadius: BorderRadius.circular(8)),
                            ),
                            items: _presetCities.entries.map((entry) {
                              return DropdownMenuItem<String>(
                                value: entry.key,
                                child: Text(entry.value['name'], style: TextStyle(fontSize: 14, color: primaryText), overflow: TextOverflow.ellipsis),
                              );
                            }).toList(),
                            onChanged: _updateSelectedCity,
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),

                // 3. Azan Voice Selection Card
                Card(
                  color: cardBg,
                  shape: RoundedRectangleBorder(side: BorderSide(color: cardBorder, width: 0.5), borderRadius: BorderRadius.circular(10)),
                  child: Padding(
                    padding: const EdgeInsets.all(14.0),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.record_voice_over, color: primaryAccent, size: 20),
                            const SizedBox(width: 8),
                            Text('صوت الأذان (Azan Voice Selection)', style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: headerText)),
                          ],
                        ),
                        const SizedBox(height: 12),
                        DropdownButtonFormField<String>(
                          value: _selectedVoice,
                          dropdownColor: dropdownBg,
                          style: TextStyle(color: primaryText, fontSize: 14),
                          decoration: InputDecoration(
                            contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                            enabledBorder: OutlineInputBorder(borderSide: BorderSide(color: inputBorder), borderRadius: BorderRadius.circular(8)),
                            focusedBorder: OutlineInputBorder(borderSide: BorderSide(color: primaryAccent), borderRadius: BorderRadius.circular(8)),
                          ),
                          items: _voiceLabels.entries.map((entry) {
                            return DropdownMenuItem<String>(
                              value: entry.key,
                              child: Text(entry.value, style: TextStyle(fontSize: 14, color: primaryText)),
                            );
                          }).toList(),
                          onChanged: _updateVoicePreference,
                        ),
                        const SizedBox(height: 14),
                        SizedBox(
                          width: double.infinity,
                          child: ElevatedButton.icon(
                            onPressed: _toggleAzanTest,
                            icon: Icon(
                              _isTestingAudio ? Icons.stop_circle : Icons.play_circle_filled,
                              color: _isTestingAudio ? Colors.redAccent : primaryAccent,
                              size: 20,
                            ),
                            label: Text(
                              _isTestingAudio ? 'Stop Preview' : 'Test: $currentReciterLabel',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: primaryText),
                            ),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: isLight ? Colors.teal.shade50 : Colors.white.withOpacity(0.05),
                              foregroundColor: primaryText,
                              padding: const EdgeInsets.symmetric(vertical: 12),
                              shape: RoundedRectangleBorder(
                                side: BorderSide(
                                  color: _isTestingAudio ? Colors.redAccent.withOpacity(0.5) : (isLight ? Colors.teal.shade400 : Colors.teal.shade700),
                                  width: 1,
                                ),
                                borderRadius: BorderRadius.circular(8),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),

                // 4. Hijri Adjustment Card
                Card(
                  color: cardBg,
                  shape: RoundedRectangleBorder(side: BorderSide(color: cardBorder, width: 0.5), borderRadius: BorderRadius.circular(10)),
                  child: Padding(
                    padding: const EdgeInsets.all(14.0),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.calendar_month, color: primaryAccent, size: 20),
                            const SizedBox(width: 8),
                            Text('تعديل التاريخ الهجري (Hijri Adjustment)', style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: headerText)),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Adjust this value if local moon sightings differ from standard mathematical calculations.',
                          style: TextStyle(fontSize: 11, color: secondaryText),
                        ),
                        const SizedBox(height: 14),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            IconButton(
                              icon: Icon(Icons.remove_circle_outline, color: primaryAccent, size: 24),
                              onPressed: () => _updateHijriOffset(_hijriOffset - 1),
                            ),
                            Text(
                              _hijriOffset == 0
                                  ? "Standard Day (0)"
                                  : (_hijriOffset > 0 ? "+$_hijriOffset Days" : "$_hijriOffset Days"),
                              style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: primaryAccent),
                            ),
                            IconButton(
                              icon: Icon(Icons.add_circle_outline, color: primaryAccent, size: 24),
                              onPressed: () => _updateHijriOffset(_hijriOffset + 1),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),

                // 5. Fajr Twilight Angle Card
                Card(
                  color: cardBg,
                  shape: RoundedRectangleBorder(side: BorderSide(color: cardBorder, width: 0.5), borderRadius: BorderRadius.circular(10)),
                  child: Padding(
                    padding: const EdgeInsets.all(14.0),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.wb_twilight, color: primaryAccent, size: 20),
                            const SizedBox(width: 8),
                            Text('زاوية الفجر (Fajr Twilight Angle)', style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: headerText)),
                          ],
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Select 18.0° for standard Jafari community alignment or 15.0° to match North American Shia centers.',
                          style: TextStyle(fontSize: 11, color: secondaryText),
                        ),
                        const SizedBox(height: 12),
                        DropdownButtonFormField<double>(
                          value: _fajrAngle,
                          dropdownColor: dropdownBg,
                          style: TextStyle(color: primaryText, fontSize: 14),
                          isExpanded: true,
                          decoration: InputDecoration(
                            contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                            enabledBorder: OutlineInputBorder(borderSide: BorderSide(color: inputBorder), borderRadius: BorderRadius.circular(8)),
                            focusedBorder: OutlineInputBorder(borderSide: BorderSide(color: primaryAccent), borderRadius: BorderRadius.circular(8)),
                          ),
                          items: [
                            DropdownMenuItem<double>(
                              value: 18.0,
                              child: Text('18.0° — Jafari Standard (Default)', style: TextStyle(fontSize: 14, color: primaryText)),
                            ),
                            DropdownMenuItem<double>(
                              value: 15.0,
                              child: Text('15.0° — North America / Toronto', style: TextStyle(fontSize: 14, color: primaryText)),
                            ),
                          ],
                          onChanged: _updateFajrAngle,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}  