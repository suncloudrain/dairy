import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;
import 'package:uuid/uuid.dart';

import '../../models/diary_entry.dart';

typedef DiaryTxtExportResult = ({String location, int written, int failed});

class DiaryTxtExporter {
  const DiaryTxtExporter({this.pickDirectory = getDirectoryPath});

  static const _android = MethodChannel('dairy/diary_export');
  final Future<String?> Function() pickDirectory;

  Future<DiaryTxtExportResult?> export(List<DiaryEntry> entries) async {
    if (entries.isEmpty) return null;

    final destination = Platform.isAndroid
        ? await _android.invokeMethod<String>('pickDirectory')
        : await pickDirectory();
    if (destination == null) return null;

    final stamp = DateTime.now()
        .toIso8601String()
        .substring(0, 19)
        .replaceFirst('T', '_')
        .replaceAll(':', '');
    final prefix = 'Dairy-$stamp-';
    final String location;
    final Future<void> Function(String, String) writeFile;
    if (Platform.isAndroid) {
      final suffix = const Uuid().v4().substring(0, 8);
      final folder = await _android.invokeMapMethod<String, String>(
        'createFolder',
        {'tree': destination, 'name': '$prefix$suffix'},
      );
      final uri = folder?['uri'];
      final label = folder?['location'];
      if (uri == null || label == null) {
        throw const FileSystemException('Could not create the export folder');
      }
      location = label;
      writeFile = (name, contents) => _android.invokeMethod<void>('writeFile', {
        'folder': uri,
        'name': name,
        'bytes': utf8.encode(contents),
      });
    } else {
      final folder = await Directory(destination).createTemp(prefix);
      location = folder.path;
      writeFile = (name, contents) async {
        final temporary = File(path.join(folder.path, '$name.part'));
        try {
          await temporary.writeAsString(contents, flush: true);
          await temporary.rename(path.join(folder.path, name));
        } on FileSystemException {
          try {
            await temporary.delete();
          } on FileSystemException {
            // Report the original write failure even if cleanup fails.
          }
          rethrow;
        }
      };
    }

    var written = 0;
    for (final entry in entries) {
      final title = entry.title;
      final header = title == null || title.isEmpty
          ? '${entry.date}'
          : '${entry.date}\n$title';
      try {
        await writeFile('${entry.date}.txt', '$header\n\n${entry.body}');
        written++;
      } on FileSystemException {
        continue;
      } on PlatformException {
        continue;
      }
    }
    return (
      location: location,
      written: written,
      failed: entries.length - written,
    );
  }
}
