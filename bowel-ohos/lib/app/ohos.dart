import 'dart:io' show Platform;

/// Android and HarmonyOS share the phone-shaped parts of the UI: the Material
/// tab bar, device options, and the Android-style VPN setup copy. iOS keeps
/// its own shell and its own branches.
bool get isPhoneOs => Platform.isAndroid || Platform.isOhos;

/// HarmonyOS copies come as a HAP built here, not as a release of the
/// Android app: its update check would offer a file this system can't use.
bool get isOhos => Platform.isOhos;
