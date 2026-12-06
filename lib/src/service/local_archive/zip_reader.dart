import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// One entry's metadata read from the zip central directory. Holds only the
/// offsets and sizes — no content is loaded until [ZipReader.readEntry].
class ZipEntry {
  /// File name as stored in the archive (decoded from the central directory).
  final String name;

  /// Compression method: 0 = stored, 8 = deflate.
  final int compressionMethod;

  final int compressedSize;
  final int uncompressedSize;

  /// Offset of the entry's local file header in the archive file.
  final int localHeaderOffset;

  const ZipEntry({
    required this.name,
    required this.compressionMethod,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.localHeaderOffset,
  });

  bool get isDirectory => name.endsWith('/') || name.endsWith('\\');
}

/// A minimal read-only zip reader built for random access: it parses the
/// archive's central directory once, then extracts a single entry at a time by
/// seeking to its local header. Peak memory is one entry's bytes, so archives
/// far larger than RAM can be read page by page.
///
/// Only the two compression methods used by comic archives are supported:
/// stored (0) and deflate (8). Encrypted (password) archives are rejected.
class ZipReader {
  static const int _eocdSignature = 0x06054b50;
  static const int _centralDirSignature = 0x02014b50;
  static const int _localHeaderSignature = 0x04034b50;

  /// ZIP64 end of central directory locator / record.
  static const int _zip64EocdLocatorSignature = 0x07064b50;
  static const int _zip64EocdSignature = 0x06064b50;

  static const int _methodStore = 0;
  static const int _methodDeflate = 8;

  final RandomAccessFile _file;
  final List<ZipEntry> entries;

  bool _closed = false;

  ZipReader._(this._file, this.entries);

  /// Opens [path] and parses its central directory.
  ///
  /// Throws [FormatException] when the file is not a readable zip archive.
  static Future<ZipReader> open(String path) async {
    final RandomAccessFile file = await File(path).open();
    try {
      final int length = await file.length();
      final List<ZipEntry> entries = await _readCentralDirectory(file, length);
      return ZipReader._(file, entries);
    } catch (e) {
      await file.close();
      rethrow;
    }
  }

  /// Returns the decompressed bytes of [entry].
  ///
  /// Only this entry's compressed bytes are read from disk, so memory usage is
  /// bounded by one page regardless of the archive's total size.
  Future<Uint8List> readEntry(ZipEntry entry) async {
    if (_closed) {
      throw StateError('ZipReader has been closed');
    }

    final int dataOffset = await _resolveDataOffset(entry);

    if (entry.compressedSize == 0) {
      return Uint8List(0);
    }

    await _file.setPosition(dataOffset);
    final Uint8List compressed = await _file.read(entry.compressedSize);

    if (entry.compressionMethod == _methodStore) {
      return compressed;
    }

    if (entry.compressionMethod == _methodDeflate) {
      return _inflate(compressed);
    }

    throw FormatException(
      'Unsupported zip compression method ${entry.compressionMethod} for ${entry.name}',
    );
  }

  /// Lists entries whose name looks like an image, sorted in natural reading
  /// order (so `2.jpg` sorts before `10.jpg`).
  List<ZipEntry> imageEntries() {
    final List<ZipEntry> images = entries
        .where((entry) => !entry.isDirectory && isImageName(entry.name))
        .toList()
      ..sort((a, b) => _naturalCompare(a.name, b.name));
    return images;
  }

  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;
    await _file.close();
  }

  // ---------------------------------------------------------------------------
  // Central directory parsing
  // ---------------------------------------------------------------------------

  static Future<List<ZipEntry>> _readCentralDirectory(RandomAccessFile file, int fileLength) async {
    final int eocdOffset = await _findEndOfCentralDirectory(file, fileLength);
    if (eocdOffset < 0) {
      throw const FormatException('Not a zip file: end of central directory not found');
    }

    /// Read from just after the 4-byte signature to the end of the fixed
    /// record. Absolute EOCD layout is:
    ///   sig(4) disk(2) cdDisk(2) diskEntries(2) totalEntries(2)
    ///   cdSize(4) cdOffset(4) commentLen(2)
    /// so when reading from `eocdOffset + 4` the total entry count sits at
    /// index 6 and the central directory offset at index 12.
    await file.setPosition(eocdOffset + 4);
    final Uint8List eocd = await file.read(18);
    final ByteData eocdData = ByteData.sublistView(eocd);

    int entryCount = eocdData.getUint16(6, Endian.little);
    int centralDirOffset = eocdData.getUint32(12, Endian.little);

    /// Zip64: the classic fields are saturated; the real values live in the
    /// Zip64 end of central directory record, located via the Zip64 locator
    /// that sits immediately before the classic EOCD.
    if (entryCount == 0xFFFF || centralDirOffset == 0xFFFFFFFF) {
      final int? zip64Offset = await _findZip64EndOfCentralDirectory(file, eocdOffset);
      if (zip64Offset != null && zip64Offset >= 0) {
        /// Zip64 EOCD absolute layout after its 4-byte signature:
        ///   size(8) versionMadeBy(2) versionNeeded(2) disk(4) cdDisk(4)
        ///   diskEntries(8) totalEntries(8) cdSize(8) cdOffset(8)
        /// Reading from `zip64Offset + 4` puts totalEntries at index 28 and
        /// cdOffset at index 44.
        await file.setPosition(zip64Offset + 4);
        final Uint8List zip64 = await file.read(52);
        final ByteData zip64Data = ByteData.sublistView(zip64);
        entryCount = zip64Data.getUint64(28, Endian.little);
        centralDirOffset = zip64Data.getUint64(44, Endian.little);
      }
    }

    if (centralDirOffset <= 0 || centralDirOffset >= fileLength) {
      throw const FormatException('Not a zip file: central directory offset out of range');
    }

    await file.setPosition(centralDirOffset);
    final Uint8List centralDir = await file.read(fileLength - centralDirOffset);
    final ByteData centralData = ByteData.sublistView(centralDir);

    final List<ZipEntry> entries = [];
    int offset = 0;

    for (int i = 0; i < entryCount; i++) {
      if (offset + 46 > centralDir.length) {
        break;
      }
      if (centralData.getUint32(offset, Endian.little) != _centralDirSignature) {
        break;
      }

      final int flags = centralData.getUint16(offset + 8, Endian.little);
      final int method = centralData.getUint16(offset + 10, Endian.little);
      final int compressedSize = centralData.getUint32(offset + 20, Endian.little);
      final int uncompressedSize = centralData.getUint32(offset + 24, Endian.little);
      final int nameLength = centralData.getUint16(offset + 28, Endian.little);
      final int extraLength = centralData.getUint16(offset + 30, Endian.little);
      final int commentLength = centralData.getUint16(offset + 32, Endian.little);
      int localHeaderOffset = centralData.getUint32(offset + 42, Endian.little);

      final int nameStart = offset + 46;
      if (nameStart + nameLength > centralDir.length) {
        break;
      }

      final Uint8List rawName = Uint8List.sublistView(centralDir, nameStart, nameStart + nameLength);
      final bool utf8Flag = (flags & 0x800) != 0;
      final String name = _decodeName(rawName, utf8Flag);

      /// Zip64 extended information extra field overrides the saturated values.
      if (compressedSize == 0xFFFFFFFF || uncompressedSize == 0xFFFFFFFF || localHeaderOffset == 0xFFFFFFFF) {
        final int extraStart = nameStart + nameLength;
        final int extraEnd = extraStart + extraLength;
        if (extraEnd <= centralDir.length) {
          final zip64Values = _readZip64Extra(centralDir, extraStart, extraEnd);
          localHeaderOffset = zip64Values.localHeaderOffset ?? localHeaderOffset;
        }
      }

      if ((flags & 0x1) != 0) {
        throw const FormatException('Encrypted zip archives are not supported');
      }

      entries.add(
        ZipEntry(
          name: name,
          compressionMethod: method,
          compressedSize: compressedSize,
          uncompressedSize: uncompressedSize,
          localHeaderOffset: localHeaderOffset,
        ),
      );

      offset = nameStart + nameLength + extraLength + commentLength;
    }

    return entries;
  }

  static Future<int> _findEndOfCentralDirectory(RandomAccessFile file, int fileLength) async {
    /// The EOCD record is at least 22 bytes and its comment can be up to 64 KiB.
    final int tailSize = fileLength < 65557 + 22 ? fileLength : 65557 + 22;
    final int start = fileLength - tailSize;

    await file.setPosition(start);
    final Uint8List tail = await file.read(tailSize);
    final ByteData data = ByteData.sublistView(tail);

    for (int i = tail.length - 22; i >= 0; i--) {
      if (data.getUint32(i, Endian.little) == _eocdSignature) {
        return start + i;
      }
    }
    return -1;
  }

  static Future<int?> _findZip64EndOfCentralDirectory(RandomAccessFile file, int eocdOffset) async {
    final int locatorOffset = eocdOffset - 20;
    if (locatorOffset < 0) {
      return null;
    }

    await file.setPosition(locatorOffset);
    final Uint8List locator = await file.read(20);
    final ByteData data = ByteData.sublistView(locator);
    if (data.getUint32(0, Endian.little) != _zip64EocdLocatorSignature) {
      return null;
    }

    final int zip64Offset = data.getUint64(8, Endian.little);

    await file.setPosition(zip64Offset);
    final Uint8List header = await file.read(4);
    if (ByteData.sublistView(header).getUint32(0, Endian.little) != _zip64EocdSignature) {
      return null;
    }

    return zip64Offset;
  }

  static _Zip64Values _readZip64Extra(Uint8List buffer, int start, int end) {
    int offset = start;
    while (offset + 4 <= end) {
      final ByteData data = ByteData.sublistView(buffer);
      final int id = data.getUint16(offset, Endian.little);
      final int size = data.getUint16(offset + 2, Endian.little);
      final int bodyStart = offset + 4;

      if (id == 0x0001) {
        /// Field order: uncompressed size, compressed size, local header
        /// offset — each present only when the corresponding classic field was
        /// saturated. Only the local header offset is needed here.
        int cursor = bodyStart;
        if (cursor + 8 <= end) {
          cursor += 8;
        }
        if (cursor + 8 <= end) {
          cursor += 8;
        }
        if (cursor + 8 <= end) {
          return _Zip64Values(localHeaderOffset: data.getUint64(cursor, Endian.little));
        }

        return const _Zip64Values();
      }

      offset = bodyStart + size;
    }
    return const _Zip64Values();
  }

  // ---------------------------------------------------------------------------
  // Per-entry reading
  // ---------------------------------------------------------------------------

  Future<int> _resolveDataOffset(ZipEntry entry) async {
    await _file.setPosition(entry.localHeaderOffset);
    final Uint8List header = await _file.read(30);
    if (header.length < 30) {
      throw FormatException('Truncated local header for ${entry.name}');
    }

    final ByteData data = ByteData.sublistView(header);
    if (data.getUint32(0, Endian.little) != _localHeaderSignature) {
      throw FormatException('Invalid local header signature for ${entry.name}');
    }

    final int nameLength = data.getUint16(26, Endian.little);
    final int extraLength = data.getUint16(28, Endian.little);
    return entry.localHeaderOffset + 30 + nameLength + extraLength;
  }

  static Uint8List _inflate(Uint8List compressed) {
    /// Zip entries store a raw DEFLATE stream with no zlib header/trailer, so
    /// the decoder must be created with `raw: true` (no Adler-32 verification).
    final List<int> inflated = ZLibDecoder(raw: true).convert(compressed);
    return Uint8List.fromList(inflated);
  }

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  static const Set<String> _imageExtensions = {
    '.jpg',
    '.jpeg',
    '.png',
    '.gif',
    '.webp',
    '.bmp',
    '.avif',
  };

  /// True when [name]'s extension is a supported image type.
  static bool isImageName(String name) {
    final String lower = name.toLowerCase();

    /// Ignore macOS metadata junk stored in some archives.
    if (lower.contains('__macosx/')) {
      return false;
    }
    return _imageExtensions.any(lower.endsWith);
  }

  static String _decodeName(Uint8List bytes, bool utf8Flag) {
    if (utf8Flag) {
      return utf8.decode(bytes, allowMalformed: true);
    }

    /// Without the UTF-8 flag, spec says CP437, but most comic archives in the
    /// wild store UTF-8 or the platform's ANSI code page (GBK on Chinese
    /// systems). Try strict UTF-8 first; fall back to latin1 (lossless
    /// byte-to-char mapping) and let the caller re-interpret raw bytes.
    try {
      return utf8.decode(bytes);
    } on FormatException {
      return latin1.decode(bytes);
    }
  }

  static int _naturalCompare(String a, String b) {
    final RegExp pattern = RegExp(r'(\d+|\D+)');
    final List<RegExpMatch> aParts = pattern.allMatches(a.toLowerCase()).toList();
    final List<RegExpMatch> bParts = pattern.allMatches(b.toLowerCase()).toList();

    final int minParts = aParts.length < bParts.length ? aParts.length : bParts.length;
    for (int i = 0; i < minParts; i++) {
      final String aPart = aParts[i].group(0)!;
      final String bPart = bParts[i].group(0)!;
      if (aPart == bPart) {
        continue;
      }
      final int? aNum = int.tryParse(aPart);
      final int? bNum = int.tryParse(bPart);
      if (aNum != null && bNum != null && aNum != bNum) {
        return aNum - bNum;
      }
      return aPart.compareTo(bPart);
    }
    return aParts.length - bParts.length;
  }
}

class _Zip64Values {
  final int? localHeaderOffset;

  const _Zip64Values({this.localHeaderOffset});
}
