import 'dart:isolate';
import 'dart:ui';
import 'package:just_audio/just_audio.dart';
import 'package:shared_preferences/shared_preferences.dart';

class AudioStateManager {
  static final AudioPlayer globalPlayer = AudioPlayer();

  /// Broadcasts playback state to any active UI isolate AND persists it for cold starts
  static Future<void> notifyDashboard(bool isPlaying) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('is_azan_playing_now', isPlaying);
    } catch (_) {}

    final SendPort? uiPort = IsolateNameServer.lookupPortByName('azan_playback_port');
    uiPort?.send(isPlaying);
  }

  /// Reads the cross-isolate playback state fresh from disk
  static Future<bool> checkPersistedPlaybackState() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload(); // Force fresh read across background/foreground isolates
      return prefs.getBool('is_azan_playing_now') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Terminates local and background audio playback cleanly
  static Future<void> stopEverything() async {
    try {
      await globalPlayer.stop();
    } catch (_) {}

    final SendPort? bgPort = IsolateNameServer.lookupPortByName('azan_commands_port');
    bgPort?.send('STOP');

    await notifyDashboard(false);
  }
}