import 'package:adhan_dart/adhan_dart.dart';

class PrayerTimeService {
  /// Computes high-precision Jafari prayer times.
  /// Defaults to 18.0° (+5m calibration) for standard community alignment,
  /// or 15.0° (0m offset) when North American / Toronto alignment is selected.
  static Map<String, DateTime> calculateJafariTimes({
    required double latitude,
    required double longitude,
    required DateTime date,
    double fajrAngle = 18.0,
  }) {
    final coordinates = Coordinates(latitude, longitude);
    
    final CalculationParameters params = CalculationParameters(
      method: CalculationMethod.other, 
      fajrAngle: fajrAngle, 
      ishaAngle: 14.0, // Standard Jafari Isha Angle
    );

    params.madhab = Madhab.hanafi; 
    params.highLatitudeRule = HighLatitudeRule.twilightAngle;

    final prayerTimes = PrayerTimes(
      coordinates: coordinates,
      date: date,
      calculationParameters: params,
      precision: true, 
    );

    final DateTime rawFajr = prayerTimes.fajr!.toLocal();
    final DateTime baseSunset = prayerTimes.sunset!.toLocal();

    // Apply the +5m calibration only for the default 18.0° angle;
    // 15.0° matches North American / Toronto Shia centers directly.
    final DateTime calibratedFajr = (fajrAngle == 18.0)
        ? rawFajr.add(const Duration(minutes: 5))
        : rawFajr;

    return {
      'fajr': calibratedFajr,
      'sunrise': prayerTimes.sunrise!.toLocal(),
      'dhuhr': prayerTimes.dhuhr!.toLocal(),
      'asr': prayerTimes.asr!.toLocal(),
      'maghrib': baseSunset.add(const Duration(minutes: 17)), 
      'isha': prayerTimes.isha!.toLocal(),
    };
  }
}