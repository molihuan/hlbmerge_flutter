import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../../log/log.dart';
import 'merge/model/cache_item.dart';

/// MP4 封面缩略图嵌入器（参考 `yt-dlp --embed-thumbnail` 的主方案 `mutagen.mp4`）。
///
/// 通过在 MP4 容器的 `moov -> udta -> meta -> ilst -> covr -> data` 路径中写入
/// iTunes/ISO BMFF 标准封面原子（JPEG=13 / PNG=14 / BMP=27），使 Windows 资源管理器、
/// macOS Finder、Android 相册/MediaStore、iOS 文件及 VLC/mpv 等播放器直接显示视频封面。
///
/// 相比重新封装整个视频：
/// - 无需重新编译各平台原生 `ffmpeg_core` 动态库；
/// - 当 `moov` 位于文件末尾（FFmpeg 默认输出）时，仅重写末尾 `moov`，毫秒级完成；
/// - 当 `moov` 位于 `mdat` 之前（如 `faststart` 或单视频 m4s 导出）时，优先利用相邻
///   `free` box 原地写入，否则自动修正 `stco`/`co64` 块偏移并流式重写。
class Mp4ThumbnailEmbedder {
  Mp4ThumbnailEmbedder._();

  static const int _coverTypeJpeg = 13; // 0x0000000D
  static const int _coverTypePng = 14; // 0x0000000E
  static const int _coverTypeBmp = 27; // 0x0000001B

  static const int _streamCopyChunkSize = 4 * 1024 * 1024; // 4 MiB
  static const Duration _coverDownloadTimeout = Duration(seconds: 5);

  static const Set<String> _offsetContainerTypes = {
    'moov',
    'trak',
    'mdia',
    'minf',
    'stbl',
  };

  /// 为导出的 MP4 文件嵌入 [CacheItem] 对应的视频封面。
  ///
  /// 封面获取优先级：
  /// 1. 本地单集封面 [CacheItem.coverPath]
  /// 2. 本地合集封面 [CacheItem.groupCoverPath]
  /// 3. 在线封面 [CacheItem.coverUrl] / [CacheItem.groupCoverUrl]（离线或超时时静默跳过）
  ///
  /// 任何异常均只记录日志，不影响 MP4 文件本身的导出成功状态。
  static Future<bool> embedCoverForCacheItem({
    required String outputPath,
    required CacheItem item,
  }) async {
    try {
      if (!outputPath.toLowerCase().endsWith('.mp4')) {
        return false;
      }
      final outFile = File(outputPath);
      if (!await outFile.exists()) {
        return false;
      }

      final coverBytes = await _resolveCoverBytes(item);
      if (coverBytes == null || coverBytes.isEmpty) {
        Log.d('Mp4ThumbnailEmbedder: 未找到可用封面，跳过嵌入 ($outputPath)');
        return false;
      }

      final success = await embedThumbnailBytes(outputPath, coverBytes);
      if (success) {
        Log.d('Mp4ThumbnailEmbedder: 封面缩略图嵌入成功 ($outputPath)');
      }
      return success;
    } catch (e, st) {
      Log.w('Mp4ThumbnailEmbedder: 嵌入封面失败，已忽略以保持视频导出成功: $e\n$st');
      return false;
    }
  }

  /// 将原始图片字节（JPEG / PNG / BMP）嵌入到指定 MP4 文件的 `covr` 原子中。
  static Future<bool> embedThumbnailBytes(
    String mp4Path,
    Uint8List imageBytes,
  ) async {
    final dataType = _detectCoverDataType(imageBytes);
    if (dataType == null) {
      Log.w('Mp4ThumbnailEmbedder: 不支持的封面图片格式（仅支持 JPEG/PNG/BMP）');
      return false;
    }

    return Isolate.run(
      () => _embedThumbnailSync(mp4Path, imageBytes, dataType),
    );
  }

  /// 解析封面图片字节：优先本地缓存文件，缺失时可选回退到封面 URL。
  static Future<Uint8List?> _resolveCoverBytes(CacheItem item) async {
    final localCandidates = <String?>[
      item.coverPath,
      item.groupCoverPath,
    ];

    for (final candidate in localCandidates) {
      if (candidate == null || candidate.trim().isEmpty) continue;
      final file = File(candidate);
      if (!await file.exists()) continue;
      try {
        final bytes = await file.readAsBytes();
        if (_detectCoverDataType(bytes) != null) {
          return bytes;
        }
      } catch (e) {
        Log.w('Mp4ThumbnailEmbedder: 读取本地封面失败 ($candidate): $e');
      }
    }

    final urlCandidates = <String?>[
      item.coverUrl,
      item.groupCoverUrl,
    ];
    for (final rawUrl in urlCandidates) {
      final normalized = _normalizeCoverUrl(rawUrl);
      if (normalized == null) continue;
      try {
        final response = await http
            .get(
              Uri.parse(normalized),
              headers: const {
                'Accept': 'image/jpeg,image/png,*/*;q=0.5',
              },
            )
            .timeout(_coverDownloadTimeout);
        if (response.statusCode == 200 &&
            _detectCoverDataType(response.bodyBytes) != null) {
          return response.bodyBytes;
        }
      } catch (e) {
        Log.d('Mp4ThumbnailEmbedder: 下载封面跳过 ($normalized): $e');
      }
    }

    return null;
  }

  static String? _normalizeCoverUrl(String? rawUrl) {
    if (rawUrl == null) return null;
    var url = rawUrl.trim();
    if (url.isEmpty) return null;
    if (url.startsWith('//')) {
      url = 'https:$url';
    }
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      return null;
    }
    // 去除 B 站 CDN 末尾的 @...webp 缩略参数，尽量直接获取原始 jpg/png
    final atIdx = url.lastIndexOf('@');
    if (atIdx != -1 && url.substring(atIdx).toLowerCase().contains('webp')) {
      url = url.substring(0, atIdx);
    }
    return url;
  }

  /// 通过文件魔数判断图片类型（与 yt-dlp / mutagen 一致，不依赖扩展名）。
  static int? _detectCoverDataType(Uint8List bytes) {
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return _coverTypeJpeg;
    }
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47 &&
        bytes[4] == 0x0D &&
        bytes[5] == 0x0A &&
        bytes[6] == 0x1A &&
        bytes[7] == 0x0A) {
      return _coverTypePng;
    }
    if (bytes.length >= 2 && bytes[0] == 0x42 && bytes[1] == 0x4D) {
      return _coverTypeBmp;
    }
    return null;
  }

  /// 在独立 Isolate 中执行 MP4 盒解析与写回。
  static bool _embedThumbnailSync(
    String mp4Path,
    Uint8List imageBytes,
    int dataType,
  ) {
    final file = File(mp4Path);
    if (!file.existsSync()) return false;

    final raf = file.openSync(mode: FileMode.append);
    try {
      final fileLength = raf.lengthSync();
      if (fileLength < 16) return false;

      final topBoxes = _scanTopLevelBoxes(raf, fileLength);
      final moovIndex = topBoxes.indexWhere((b) => b.type == 'moov');
      if (moovIndex == -1) return false;

      final moovBox = topBoxes[moovIndex];
      if (moovBox.size > 256 * 1024 * 1024) {
        // 保护：异常巨大的 moov 不加载进内存
        return false;
      }

      raf.setPositionSync(moovBox.offset);
      final oldMoovBytes = raf.readSync(moovBox.size);
      if (oldMoovBytes.length != moovBox.size) return false;

      final moovWithCover = _injectCoverIntoMoov(
        oldMoovBytes,
        imageBytes,
        dataType,
      );
      if (moovWithCover == null) return false;

      final oldMoovSize = moovBox.size;
      final moovEnd = moovBox.offset + oldMoovSize;
      final isMoovAtEnd = moovEnd == fileLength;

      // 情况 1：moov 在文件末尾（FFmpeg 默认输出布局），mdat 未移动，直接原地覆盖末尾
      if (isMoovAtEnd) {
        raf.setPositionSync(moovBox.offset);
        raf.writeFromSync(moovWithCover);
        raf.truncateSync(moovBox.offset + moovWithCover.length);
        raf.flushSync();
        return true;
      }

      final delta = moovWithCover.length - oldMoovSize;

      // 情况 2a：大小恰好不变，直接原地覆盖
      if (delta == 0) {
        raf.setPositionSync(moovBox.offset);
        raf.writeFromSync(moovWithCover);
        raf.flushSync();
        return true;
      }

      // 情况 2b：新 moov 更小且差值 >= 8 字节，用 free box 补齐，无需移动 mdat
      if (delta < 0 && -delta >= 8) {
        raf.setPositionSync(moovBox.offset);
        raf.writeFromSync(moovWithCover);
        raf.writeFromSync(_buildFreeBox(-delta));
        raf.flushSync();
        return true;
      }

      // 情况 2c：新 moov 变大，但紧随其后的 free/skip box 空间足够吸收增量
      if (delta > 0 && moovIndex + 1 < topBoxes.length) {
        final nextBox = topBoxes[moovIndex + 1];
        if ((nextBox.type == 'free' || nextBox.type == 'skip') &&
            nextBox.offset == moovEnd &&
            (nextBox.size == delta || nextBox.size >= delta + 8)) {
          raf.setPositionSync(moovBox.offset);
          raf.writeFromSync(moovWithCover);
          final remainingFree = nextBox.size - delta;
          if (remainingFree >= 8) {
            raf.writeFromSync(_buildFreeBox(remainingFree));
          }
          raf.flushSync();
          return true;
        }
      }

      // 情况 3：moov 在 mdat 之前且需要改变偏移 -> 修正 stco/co64 后流式写临时文件并原子替换
      var adjustedMoov = moovWithCover;
      var currentDelta = delta;
      for (var pass = 0; pass < 4; pass++) {
        final shifted = _shiftChunkOffsets(
          moovWithCover,
          moovEnd,
          currentDelta,
        );
        final newDelta = shifted.length - oldMoovSize;
        adjustedMoov = shifted;
        if (newDelta == currentDelta) {
          break;
        }
        currentDelta = newDelta;
      }

      raf.closeSync();
      return _rewriteFileWithNewMoov(
        mp4Path: mp4Path,
        moovOffset: moovBox.offset,
        moovEnd: moovEnd,
        fileLength: fileLength,
        newMoovBytes: adjustedMoov,
      );
    } finally {
      try {
        raf.closeSync();
      } catch (_) {}
    }
  }

  /// 扫描顶层 MP4 box（支持 32-bit size、64-bit largesize 以及 size==0 到文件尾）。
  static List<_TopLevelBox> _scanTopLevelBoxes(
    RandomAccessFile raf,
    int fileLength,
  ) {
    final boxes = <_TopLevelBox>[];
    var offset = 0;
    final headerBuf = Uint8List(16);

    while (offset + 8 <= fileLength) {
      raf.setPositionSync(offset);
      final readLen = raf.readIntoSync(headerBuf, 0, 8);
      if (readLen < 8) break;

      final bd = ByteData.view(headerBuf.buffer, 0, 16);
      final size32 = bd.getUint32(0, Endian.big);
      final type = ascii.decode(headerBuf.sublist(4, 8), allowInvalid: true);

      int boxSize;
      int headerSize;
      if (size32 == 1) {
        if (offset + 16 > fileLength) break;
        final extRead = raf.readIntoSync(headerBuf, 8, 16);
        if (extRead < 8) break;
        boxSize = _readUint64(bd, 8);
        headerSize = 16;
      } else if (size32 == 0) {
        boxSize = fileLength - offset;
        headerSize = 8;
      } else {
        boxSize = size32;
        headerSize = 8;
      }

      if (boxSize < headerSize || offset + boxSize > fileLength) {
        break;
      }

      boxes.add(_TopLevelBox(
        type: type,
        offset: offset,
        size: boxSize,
        headerSize: headerSize,
      ));
      offset += boxSize;
    }
    return boxes;
  }

  /// 在 `moov` 字节中注入/替换 `udta -> meta -> (hdlr + ilst -> covr -> data)`。
  static Uint8List? _injectCoverIntoMoov(
    Uint8List moovBytes,
    Uint8List imageBytes,
    int dataType,
  ) {
    final moovHeaderSize = _boxHeaderSize(moovBytes, 0, moovBytes.length);
    if (moovHeaderSize == null) return null;

    final moovChildren = _parseChildBoxes(
      moovBytes,
      moovHeaderSize,
      moovBytes.length,
    );
    final covrBox = _buildCovrBox(imageBytes, dataType);

    final rebuiltMoovChildren = <Uint8List>[];
    var udtaUpdated = false;

    for (final child in moovChildren) {
      if (child.type == 'udta' && !udtaUpdated) {
        rebuiltMoovChildren.add(_updateUdtaBox(child.rawBytes, covrBox));
        udtaUpdated = true;
      } else {
        rebuiltMoovChildren.add(child.rawBytes);
      }
    }

    if (!udtaUpdated) {
      rebuiltMoovChildren.add(_buildBox('udta', [_buildMetaBox(null, covrBox)]));
    }

    return _buildBox('moov', rebuiltMoovChildren);
  }

  static Uint8List _updateUdtaBox(Uint8List udtaBytes, Uint8List covrBox) {
    final headerSize = _boxHeaderSize(udtaBytes, 0, udtaBytes.length);
    if (headerSize == null) {
      return _buildBox('udta', [_buildMetaBox(null, covrBox)]);
    }
    final children = _parseChildBoxes(udtaBytes, headerSize, udtaBytes.length);
    final rebuilt = <Uint8List>[];
    var metaUpdated = false;

    for (final child in children) {
      if (child.type == 'meta' && !metaUpdated) {
        rebuilt.add(_buildMetaBox(child.rawBytes, covrBox));
        metaUpdated = true;
      } else {
        rebuilt.add(child.rawBytes);
      }
    }

    if (!metaUpdated) {
      rebuilt.add(_buildMetaBox(null, covrBox));
    }
    return _buildBox('udta', rebuilt);
  }

  /// 构建标准 ISO BMFF FullBox `meta`（含 `hdlr` 与更新后的 `ilst`）。
  static Uint8List _buildMetaBox(Uint8List? existingMeta, Uint8List covrBox) {
    Uint8List? hdlrBox;
    Uint8List? existingIlst;
    final otherChildren = <Uint8List>[];

    if (existingMeta != null) {
      final baseHeader = _boxHeaderSize(existingMeta, 0, existingMeta.length);
      if (baseHeader != null) {
        // 兼容标准 FullBox meta（+4 字节 version/flags）与 QuickTime 无 version/flags 的 meta
        var payloadStart = baseHeader + 4;
        if (baseHeader + 8 <= existingMeta.length) {
          final maybeType = ascii.decode(
            existingMeta.sublist(baseHeader + 4, baseHeader + 8),
            allowInvalid: true,
          );
          if (maybeType == 'hdlr' || maybeType == 'ilst' || maybeType == 'keys') {
            payloadStart = baseHeader;
          }
        }

        if (payloadStart <= existingMeta.length) {
          final children = _parseChildBoxes(
            existingMeta,
            payloadStart,
            existingMeta.length,
          );
          for (final child in children) {
            if (child.type == 'hdlr' && hdlrBox == null) {
              hdlrBox = child.rawBytes;
            } else if (child.type == 'ilst' && existingIlst == null) {
              existingIlst = child.rawBytes;
            } else {
              otherChildren.add(child.rawBytes);
            }
          }
        }
      }
    }

    final finalHdlr = hdlrBox ?? _buildMdirHdlrBox();
    final finalIlst = _updateIlstBox(existingIlst, covrBox);

    final builder = BytesBuilder(copy: false);
    // 占位 12 字节：size(4) + 'meta'(4) + version/flags(4)
    final header = Uint8List(12);
    header[4] = 0x6D; // 'm'
    header[5] = 0x65; // 'e'
    header[6] = 0x74; // 't'
    header[7] = 0x61; // 'a'
    // version/flags = 0x00000000
    builder.add(header);
    builder.add(finalHdlr);
    builder.add(finalIlst);
    for (final other in otherChildren) {
      builder.add(other);
    }

    final result = builder.takeBytes();
    ByteData.view(result.buffer, result.offsetInBytes, result.lengthInBytes)
        .setUint32(0, result.length, Endian.big);
    return result;
  }

  static Uint8List _updateIlstBox(Uint8List? existingIlst, Uint8List covrBox) {
    final children = <Uint8List>[];
    if (existingIlst != null) {
      final headerSize = _boxHeaderSize(existingIlst, 0, existingIlst.length);
      if (headerSize != null) {
        final parsed = _parseChildBoxes(
          existingIlst,
          headerSize,
          existingIlst.length,
        );
        for (final child in parsed) {
          // 替换已有 covr，避免重复写入
          if (child.type != 'covr') {
            children.add(child.rawBytes);
          }
        }
      }
    }
    children.add(covrBox);
    return _buildBox('ilst', children);
  }

  /// 构建标准 33 字节 iTunes `hdlr` box (`mdir` / `appl`)。
  static Uint8List _buildMdirHdlrBox() {
    final buf = Uint8List(33);
    final bd = ByteData.view(buf.buffer);
    bd.setUint32(0, 33, Endian.big);
    buf.setRange(4, 8, ascii.encode('hdlr'));
    // version/flags = 0 (8..12), pre_defined = 0 (12..16)
    buf.setRange(16, 20, ascii.encode('mdir'));
    buf.setRange(20, 24, ascii.encode('appl'));
    // reserved[1..2] = 0 (24..32), name = '\0' (32)
    return buf;
  }

  /// 构建 `covr -> data` 原子（与 mutagen.mp4.MP4Cover / ffmpeg movenc.c 完全一致）。
  static Uint8List _buildCovrBox(Uint8List imageBytes, int dataType) {
    final dataSize = 16 + imageBytes.length;
    final dataBox = Uint8List(dataSize);
    final bd = ByteData.view(dataBox.buffer);
    bd.setUint32(0, dataSize, Endian.big);
    dataBox.setRange(4, 8, ascii.encode('data'));
    bd.setUint32(8, dataType, Endian.big); // 13=JPEG, 14=PNG, 27=BMP
    bd.setUint32(12, 0, Endian.big); // locale = 0
    dataBox.setRange(16, dataSize, imageBytes);

    return _buildBox('covr', [dataBox]);
  }

  static Uint8List _buildFreeBox(int size) {
    final buf = Uint8List(size);
    final bd = ByteData.view(buf.buffer);
    bd.setUint32(0, size, Endian.big);
    buf.setRange(4, 8, ascii.encode('free'));
    return buf;
  }

  static Uint8List _buildBox(String type, List<Uint8List> children) {
    var total = 8;
    for (final c in children) {
      total += c.length;
    }
    final builder = BytesBuilder(copy: false);
    final header = Uint8List(8);
    ByteData.view(header.buffer).setUint32(0, total, Endian.big);
    header.setRange(4, 8, ascii.encode(type));
    builder.add(header);
    for (final c in children) {
      builder.add(c);
    }
    return builder.takeBytes();
  }

  /// 递归修正 `moov` 内所有 `stco` / `co64` 中位于 [shiftThreshold] 之后的块偏移量。
  /// 当 32 位 `stco` 偏移溢出时自动升级为 64 位 `co64`。
  static Uint8List _shiftChunkOffsets(
    Uint8List boxBytes,
    int shiftThreshold,
    int delta,
  ) {
    if (delta == 0 || boxBytes.length < 8) return boxBytes;

    final headerSize = _boxHeaderSize(boxBytes, 0, boxBytes.length);
    if (headerSize == null) return boxBytes;

    final type = ascii.decode(boxBytes.sublist(4, 8), allowInvalid: true);

    if (type == 'stco') {
      return _shiftStcoBox(boxBytes, headerSize, shiftThreshold, delta);
    }
    if (type == 'co64') {
      return _shiftCo64Box(boxBytes, headerSize, shiftThreshold, delta);
    }
    if (!_offsetContainerTypes.contains(type)) {
      return boxBytes;
    }

    final children = _parseChildBoxes(boxBytes, headerSize, boxBytes.length);
    final rebuilt = <Uint8List>[];
    for (final child in children) {
      rebuilt.add(_shiftChunkOffsets(child.rawBytes, shiftThreshold, delta));
    }
    return _buildBox(type, rebuilt);
  }

  static Uint8List _shiftStcoBox(
    Uint8List boxBytes,
    int headerSize,
    int shiftThreshold,
    int delta,
  ) {
    if (boxBytes.length < headerSize + 8) return boxBytes;
    final bd = ByteData.view(
      boxBytes.buffer,
      boxBytes.offsetInBytes,
      boxBytes.lengthInBytes,
    );
    final versionFlags = bd.getUint32(headerSize, Endian.big);
    final entryCount = bd.getUint32(headerSize + 4, Endian.big);
    final tableStart = headerSize + 8;
    if (tableStart + entryCount * 4 > boxBytes.length) return boxBytes;

    final newOffsets = List<int>.filled(entryCount, 0);
    var needsCo64 = false;
    for (var i = 0; i < entryCount; i++) {
      final oldOff = bd.getUint32(tableStart + i * 4, Endian.big);
      final updated = oldOff >= shiftThreshold ? oldOff + delta : oldOff;
      if (updated > 0xFFFFFFFF) {
        needsCo64 = true;
      }
      newOffsets[i] = updated;
    }

    if (needsCo64) {
      final outSize = 16 + entryCount * 8;
      final out = Uint8List(outSize);
      final outBd = ByteData.view(out.buffer);
      outBd.setUint32(0, outSize, Endian.big);
      out.setRange(4, 8, ascii.encode('co64'));
      outBd.setUint32(8, versionFlags, Endian.big);
      outBd.setUint32(12, entryCount, Endian.big);
      for (var i = 0; i < entryCount; i++) {
        _writeUint64(outBd, 16 + i * 8, newOffsets[i]);
      }
      return out;
    }

    final out = Uint8List.fromList(boxBytes);
    final outBd = ByteData.view(out.buffer);
    for (var i = 0; i < entryCount; i++) {
      outBd.setUint32(tableStart + i * 4, newOffsets[i], Endian.big);
    }
    return out;
  }

  static Uint8List _shiftCo64Box(
    Uint8List boxBytes,
    int headerSize,
    int shiftThreshold,
    int delta,
  ) {
    if (boxBytes.length < headerSize + 8) return boxBytes;
    final bd = ByteData.view(
      boxBytes.buffer,
      boxBytes.offsetInBytes,
      boxBytes.lengthInBytes,
    );
    final entryCount = bd.getUint32(headerSize + 4, Endian.big);
    final tableStart = headerSize + 8;
    if (tableStart + entryCount * 8 > boxBytes.length) return boxBytes;

    final out = Uint8List.fromList(boxBytes);
    final outBd = ByteData.view(out.buffer);
    for (var i = 0; i < entryCount; i++) {
      final oldOff = _readUint64(bd, tableStart + i * 8);
      final updated = oldOff >= shiftThreshold ? oldOff + delta : oldOff;
      _writeUint64(outBd, tableStart + i * 8, updated);
    }
    return out;
  }

  /// 将新 `moov` 与原有前/后段流式写入临时文件，再安全替换目标文件。
  static bool _rewriteFileWithNewMoov({
    required String mp4Path,
    required int moovOffset,
    required int moovEnd,
    required int fileLength,
    required Uint8List newMoovBytes,
  }) {
    final tmpPath = '$mp4Path.hlb_thumb.tmp';
    final srcFile = File(mp4Path);
    final tmpFile = File(tmpPath);

    RandomAccessFile? src;
    RandomAccessFile? dst;
    try {
      src = srcFile.openSync(mode: FileMode.read);
      dst = tmpFile.openSync(mode: FileMode.write);

      // 1. 拷贝 moov 之前的内容（如 ftyp）
      _copyRange(src, dst, 0, moovOffset);
      // 2. 写入新 moov
      dst.writeFromSync(newMoovBytes);
      // 3. 流式拷贝 moov 之后的内容（如 mdat）
      _copyRange(src, dst, moovEnd, fileLength - moovEnd);

      dst.flushSync();
      dst.closeSync();
      dst = null;
      src.closeSync();
      src = null;

      // Windows 上 rename 不能直接覆盖已存在文件，先尝试 rename，失败则删除后替换
      try {
        tmpFile.renameSync(mp4Path);
      } on FileSystemException {
        if (srcFile.existsSync()) {
          srcFile.deleteSync();
        }
        tmpFile.renameSync(mp4Path);
      }
      return true;
    } catch (_) {
      try {
        dst?.closeSync();
      } catch (_) {}
      try {
        src?.closeSync();
      } catch (_) {}
      try {
        if (tmpFile.existsSync()) {
          tmpFile.deleteSync();
        }
      } catch (_) {}
      return false;
    }
  }

  static void _copyRange(
    RandomAccessFile src,
    RandomAccessFile dst,
    int startOffset,
    int length,
  ) {
    if (length <= 0) return;
    src.setPositionSync(startOffset);
    final buffer = Uint8List(_streamCopyChunkSize);
    var remaining = length;
    while (remaining > 0) {
      final toRead =
          remaining < buffer.length ? remaining : buffer.length;
      final read = src.readIntoSync(buffer, 0, toRead);
      if (read <= 0) {
        throw const FileSystemException('Unexpected EOF while copying MP4');
      }
      dst.writeFromSync(buffer, 0, read);
      remaining -= read;
    }
  }

  static int? _boxHeaderSize(Uint8List bytes, int offset, int end) {
    if (offset + 8 > end) return null;
    final bd = ByteData.view(
      bytes.buffer,
      bytes.offsetInBytes + offset,
      end - offset,
    );
    final size32 = bd.getUint32(0, Endian.big);
    if (size32 == 1) {
      return offset + 16 <= end ? 16 : null;
    }
    return 8;
  }

  static List<_MemoryBox> _parseChildBoxes(
    Uint8List parentBytes,
    int start,
    int end,
  ) {
    final result = <_MemoryBox>[];
    var pos = start;
    while (pos + 8 <= end) {
      final bd = ByteData.view(
        parentBytes.buffer,
        parentBytes.offsetInBytes + pos,
        end - pos,
      );
      final size32 = bd.getUint32(0, Endian.big);
      final type = ascii.decode(
        parentBytes.sublist(pos + 4, pos + 8),
        allowInvalid: true,
      );

      int boxSize;
      int headerSize;
      if (size32 == 1) {
        if (pos + 16 > end) break;
        boxSize = _readUint64(bd, 8);
        headerSize = 16;
      } else if (size32 == 0) {
        boxSize = end - pos;
        headerSize = 8;
      } else {
        boxSize = size32;
        headerSize = 8;
      }

      if (boxSize < headerSize || pos + boxSize > end) break;

      result.add(_MemoryBox(
        type: type,
        rawBytes: Uint8List.sublistView(parentBytes, pos, pos + boxSize),
      ));
      pos += boxSize;
    }
    return result;
  }

  static int _readUint64(ByteData bd, int offset) {
    final hi = bd.getUint32(offset, Endian.big);
    final lo = bd.getUint32(offset + 4, Endian.big);
    return (hi << 32) | lo;
  }

  static void _writeUint64(ByteData bd, int offset, int value) {
    final hi = (value >> 32) & 0xFFFFFFFF;
    final lo = value & 0xFFFFFFFF;
    bd.setUint32(offset, hi, Endian.big);
    bd.setUint32(offset + 4, lo, Endian.big);
  }
}

class _TopLevelBox {
  final String type;
  final int offset;
  final int size;
  final int headerSize;

  const _TopLevelBox({
    required this.type,
    required this.offset,
    required this.size,
    required this.headerSize,
  });
}

class _MemoryBox {
  final String type;
  final Uint8List rawBytes;

  const _MemoryBox({
    required this.type,
    required this.rawBytes,
  });
}
