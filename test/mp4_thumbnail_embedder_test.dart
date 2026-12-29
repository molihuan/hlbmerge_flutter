import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hlbmerge/features/export/mp4_thumbnail_embedder.dart';

Uint8List _box(String type, Uint8List payload) {
  final out = Uint8List(8 + payload.length);
  ByteData.view(out.buffer).setUint32(0, out.length, Endian.big);
  out.setRange(4, 8, ascii.encode(type));
  out.setRange(8, out.length, payload);
  return out;
}

Uint8List _concat(List<Uint8List> parts) {
  final builder = BytesBuilder(copy: false);
  for (final p in parts) {
    builder.add(p);
  }
  return builder.takeBytes();
}

Uint8List _stcoBox(List<int> offsets) {
  final payload = Uint8List(8 + offsets.length * 4);
  final bd = ByteData.view(payload.buffer);
  bd.setUint32(0, 0, Endian.big); // version + flags
  bd.setUint32(4, offsets.length, Endian.big);
  for (var i = 0; i < offsets.length; i++) {
    bd.setUint32(8 + i * 4, offsets[i], Endian.big);
  }
  return _box('stco', payload);
}

void main() {
  final fakeJpeg = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]);
  final fakePng = Uint8List.fromList([
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01,
  ]);

  test('embeds JPEG cover when moov is at EOF without moving mdat', () async {
    final dir = await Directory.systemTemp.createTemp('hlb_thumb_eof_');
    addTearDown(() => dir.delete(recursive: true));

    final ftyp = _box('ftyp', Uint8List(16));
    final mdat = _box('mdat', Uint8List(64));
    final stco = _stcoBox([ftyp.length + 8]);
    final moov = _box('moov', _box('trak', _box('mdia', _box('minf', _box('stbl', stco)))));

    final mp4 = File('${dir.path}/eof.mp4');
    await mp4.writeAsBytes(_concat([ftyp, mdat, moov]));

    final ok = await Mp4ThumbnailEmbedder.embedThumbnailBytes(mp4.path, fakeJpeg);
    expect(ok, isTrue);

    final bytes = await mp4.readAsBytes();
    final content = latin1.decode(bytes);
    expect(content, contains('covr'));
    expect(content, contains('mdirappl'));
    // mdat offset unchanged
    expect(bytes.sublist(0, ftyp.length + mdat.length), equals(_concat([ftyp, mdat])));
  });

  test('embeds PNG cover when moov is before mdat and shifts stco offsets', () async {
    final dir = await Directory.systemTemp.createTemp('hlb_thumb_faststart_');
    addTearDown(() => dir.delete(recursive: true));

    final ftyp = _box('ftyp', Uint8List(16));
    final placeholderStco = _stcoBox([0]);
    final emptyMoov = _box('moov', _box('trak', _box('mdia', _box('minf', _box('stbl', placeholderStco)))));
    final origMdatDataOffset = ftyp.length + emptyMoov.length + 8;

    final stco = _stcoBox([origMdatDataOffset]);
    final moov = _box('moov', _box('trak', _box('mdia', _box('minf', _box('stbl', stco)))));
    final mdat = _box('mdat', Uint8List.fromList(List.generate(32, (i) => i)));

    final mp4 = File('${dir.path}/faststart.mp4');
    await mp4.writeAsBytes(_concat([ftyp, moov, mdat]));

    final ok = await Mp4ThumbnailEmbedder.embedThumbnailBytes(mp4.path, fakePng);
    expect(ok, isTrue);

    final updated = await mp4.readAsBytes();
    final delta = updated.length - (ftyp.length + moov.length + mdat.length);
    expect(delta, greaterThan(0));
    // Verify stco entry was shifted by exact delta
    final stcoIdx = latin1.decode(updated).indexOf('stco');
    expect(stcoIdx, greaterThan(0));
    final newOffset = ByteData.view(updated.buffer).getUint32(stcoIdx + 12, Endian.big);
    expect(newOffset, equals(origMdatDataOffset + delta));
  });
}
