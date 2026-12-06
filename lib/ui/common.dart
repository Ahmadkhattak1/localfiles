import 'package:material_ui/material_ui.dart';

IconData platformIcon(String platform) => switch (platform) {
  'macos' => Icons.laptop_mac,
  'windows' => Icons.desktop_windows,
  'ios' => Icons.phone_iphone,
  'android' => Icons.phone_android,
  'linux' => Icons.computer,
  _ => Icons.devices_other,
};

String platformLabel(String platform) => switch (platform) {
  'macos' => 'Mac',
  'windows' => 'Windows',
  'ios' => 'iPhone / iPad',
  'android' => 'Android',
  'linux' => 'Linux',
  _ => 'Device',
};

IconData fileIcon(String name, bool isDir) {
  if (isDir) return Icons.folder;
  final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
  return switch (ext) {
    'jpg' || 'jpeg' || 'png' || 'gif' || 'heic' || 'webp' || 'bmp' => Icons.image_outlined,
    'mp4' || 'mov' || 'mkv' || 'avi' || 'webm' => Icons.movie_outlined,
    'mp3' || 'wav' || 'm4a' || 'flac' || 'aac' => Icons.audiotrack_outlined,
    'pdf' => Icons.picture_as_pdf_outlined,
    'zip' || 'rar' || '7z' || 'tar' || 'gz' || 'dmg' || 'iso' => Icons.archive_outlined,
    'doc' || 'docx' || 'txt' || 'md' || 'rtf' || 'pages' => Icons.description_outlined,
    'xls' || 'xlsx' || 'csv' || 'numbers' => Icons.table_chart_outlined,
    'ppt' || 'pptx' || 'key' => Icons.slideshow_outlined,
    'exe' || 'msi' || 'app' || 'pkg' || 'apk' => Icons.apps_outlined,
    _ => Icons.insert_drive_file_outlined,
  };
}

String formatDate(DateTime? d) {
  if (d == null) return '';
  final now = DateTime.now();
  String two(int n) => n.toString().padLeft(2, '0');
  if (d.year == now.year && d.month == now.month && d.day == now.day) {
    return 'Today ${two(d.hour)}:${two(d.minute)}';
  }
  return '${d.year}-${two(d.month)}-${two(d.day)}';
}

void showSnack(BuildContext context, String text, {SnackBarAction? action}) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text), action: action, behavior: SnackBarBehavior.floating));
}
