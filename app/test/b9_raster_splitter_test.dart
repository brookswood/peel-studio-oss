import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' show Offset, Rect;

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:peel_studio/services/raster_layer_splitter.dart';

void _fillRectRgba(
  img.Image canvas, {
  required int x,
  required int y,
  required int width,
  required int height,
  required int r,
  required int g,
  required int b,
  required int a,
}) {
  for (int py = y; py < y + height; py++) {
    for (int px = x; px < x + width; px++) {
      canvas.setPixelRgba(px, py, r, g, b, a);
    }
  }
}

void _drawAntiAliasedBox(
  img.Image canvas, {
  required int x,
  required int y,
  required int width,
  required int height,
  required int r,
  required int g,
  required int b,
}) {
  // Outer faint anti-aliased fringe (alpha <= 16)
  for (int px = x - 2; px < x + width + 2; px++) {
    canvas.setPixelRgba(px, y - 2, r, g, b, 8);
    canvas.setPixelRgba(px, y + height + 1, r, g, b, 8);
  }
  for (int py = y - 1; py < y + height + 1; py++) {
    canvas.setPixelRgba(x - 2, py, r, g, b, 8);
    canvas.setPixelRgba(x + width + 1, py, r, g, b, 8);
  }
  // Inner semi-transparent edge (alpha = 128)
  for (int px = x - 1; px < x + width + 1; px++) {
    canvas.setPixelRgba(px, y - 1, r, g, b, 128);
    canvas.setPixelRgba(px, y + height, r, g, b, 128);
  }
  for (int py = y; py < y + height; py++) {
    canvas.setPixelRgba(x - 1, py, r, g, b, 128);
    canvas.setPixelRgba(x + width, py, r, g, b, 128);
  }
  // Solid interior
  _fillRectRgba(
    canvas,
    x: x,
    y: y,
    width: width,
    height: height,
    r: r,
    g: g,
    b: b,
    a: 255,
  );
}

/// Verifies that reassembling [parts] onto a blank canvas reproduces [source]
/// 100% pixel-for-pixel, with every visible pixel (alpha > 0) appearing in
/// EXACTLY one part at its exact source coordinate with identical RGBA values.
void _expectExactPixelReassembly(
  img.Image source,
  List<ExtractedRasterPart> parts,
) {
  final int w = source.width;
  final int h = source.height;
  final Int32List hitCount = Int32List(w * h);
  final img.Image reassembled = img.Image(width: w, height: h, numChannels: 4);

  for (final ExtractedRasterPart part in parts) {
    final img.Image? decodedPart = img.decodePng(part.pngBytes);
    expect(decodedPart, isNotNull);
    expect(decodedPart!.width, part.pixelWidth);
    expect(decodedPart.height, part.pixelHeight);
    expect(base64Decode(part.pngBase64), equals(part.pngBytes));

    expect(part.normalizedBounds.left, closeTo(part.pixelX / w, 1e-6));
    expect(part.normalizedBounds.top, closeTo(part.pixelY / h, 1e-6));
    expect(part.normalizedBounds.width, closeTo(part.pixelWidth / w, 1e-6));
    expect(part.normalizedBounds.height, closeTo(part.pixelHeight / h, 1e-6));

    int visibleInPart = 0;
    for (int ly = 0; ly < decodedPart.height; ly++) {
      for (int lx = 0; lx < decodedPart.width; lx++) {
        final img.Pixel p = decodedPart.getPixel(lx, ly);
        final int a = p.a.toInt();
        if (a == 0) {
          continue;
        }
        visibleInPart++;
        final int gx = part.pixelX + lx;
        final int gy = part.pixelY + ly;
        expect(gx, inInclusiveRange(0, w - 1));
        expect(gy, inInclusiveRange(0, h - 1));

        final int idx = gy * w + gx;
        hitCount[idx]++;
        expect(
          hitCount[idx],
          1,
          reason: 'Pixel ($gx, $gy) was assigned to more than one part.',
        );

        reassembled.setPixelRgba(
          gx,
          gy,
          p.r.toInt(),
          p.g.toInt(),
          p.b.toInt(),
          a,
        );
      }
    }
    expect(visibleInPart, part.opaquePixelCount);
  }

  for (int y = 0; y < h; y++) {
    for (int x = 0; x < w; x++) {
      final img.Pixel srcP = source.getPixel(x, y);
      final img.Pixel outP = reassembled.getPixel(x, y);
      final int srcA = srcP.a.toInt();
      if (srcA > 0) {
        expect(
          hitCount[y * w + x],
          1,
          reason: 'Visible source pixel ($x, $y) was dropped.',
        );
        expect(outP.r.toInt(), srcP.r.toInt());
        expect(outP.g.toInt(), srcP.g.toInt());
        expect(outP.b.toInt(), srcP.b.toInt());
        expect(outP.a.toInt(), srcA);
      } else {
        expect(hitCount[y * w + x], 0);
        expect(outP.a.toInt(), 0);
      }
    }
  }
}

Uint8List _buildFakeOversizedPngHeader(int width, int height) {
  final Uint8List bytes = Uint8List(33);
  // PNG magic signature
  bytes.setRange(0, 8, const <int>[
    0x89,
    0x50,
    0x4E,
    0x47,
    0x0D,
    0x0A,
    0x1A,
    0x0A,
  ]);
  final ByteData bd = ByteData.sublistView(bytes);
  // IHDR chunk length = 13
  bd.setUint32(8, 13, Endian.big);
  // Chunk type = 'IHDR'
  bytes[12] = 0x49;
  bytes[13] = 0x48;
  bytes[14] = 0x44;
  bytes[15] = 0x52;
  // Width & height
  bd.setUint32(16, width, Endian.big);
  bd.setUint32(20, height, Endian.big);
  return bytes;
}

int _testCrc32(Uint8List bytes, int start, int end) {
  int crc = 0xFFFFFFFF;
  for (int i = start; i < end; i++) {
    int c = (crc ^ bytes[i]) & 0xFF;
    for (int k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
    }
    crc = c ^ (crc >>> 8);
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

void _writeTestPngChunk(BytesBuilder out, String type, Uint8List data) {
  final ByteData lenBytes = ByteData(4)..setUint32(0, data.length, Endian.big);
  out.add(lenBytes.buffer.asUint8List());
  final Uint8List chunkBody = Uint8List(4 + data.length);
  for (int i = 0; i < 4; i++) {
    chunkBody[i] = type.codeUnitAt(i);
  }
  chunkBody.setRange(4, 4 + data.length, data);
  out.add(chunkBody);
  final int crc = _testCrc32(chunkBody, 0, chunkBody.length);
  final ByteData crcBytes = ByteData(4)..setUint32(0, crc, Endian.big);
  out.add(crcBytes.buffer.asUint8List());
}

Uint8List _encodeStoreOnlyRgbaPng(
  img.Image source, {
  int maxStoredBlockSize = 65535,
  int? splitIdatChunkSize,
}) {
  final int width = source.width;
  final int height = source.height;
  final int rowBytes = 1 + width * 4;
  final Uint8List raw = Uint8List(height * rowBytes);
  for (int y = 0; y < height; y++) {
    final int dstRow = y * rowBytes;
    raw[dstRow] = 0; // Filter type 0 (None)
    for (int x = 0; x < width; x++) {
      final img.Pixel p = source.getPixel(x, y);
      final int pxOffset = dstRow + 1 + x * 4;
      raw[pxOffset] = p.r.toInt();
      raw[pxOffset + 1] = p.g.toInt();
      raw[pxOffset + 2] = p.b.toInt();
      raw[pxOffset + 3] = p.a.toInt();
    }
  }

  final BytesBuilder zlib = BytesBuilder();
  zlib.add(const <int>[0x78, 0x01]);
  int offset = 0;
  while (offset < raw.length) {
    final int remaining = raw.length - offset;
    final int chunkLen =
        remaining > maxStoredBlockSize ? maxStoredBlockSize : remaining;
    final bool isFinal = offset + chunkLen >= raw.length;
    final int nlen = chunkLen ^ 0xFFFF;
    zlib.addByte(isFinal ? 0x01 : 0x00);
    zlib.addByte(chunkLen & 0xFF);
    zlib.addByte((chunkLen >> 8) & 0xFF);
    zlib.addByte(nlen & 0xFF);
    zlib.addByte((nlen >> 8) & 0xFF);
    zlib.add(Uint8List.sublistView(raw, offset, offset + chunkLen));
    offset += chunkLen;
  }

  int s1 = 1;
  int s2 = 0;
  for (int i = 0; i < raw.length; i++) {
    s1 = (s1 + raw[i]) % 65521;
    s2 = (s2 + s1) % 65521;
  }
  final int adler = ((s2 << 16) | s1) & 0xFFFFFFFF;
  zlib.add(<int>[
    (adler >> 24) & 0xFF,
    (adler >> 16) & 0xFF,
    (adler >> 8) & 0xFF,
    adler & 0xFF,
  ]);
  final Uint8List idatPayload = zlib.takeBytes();

  final ByteData ihdr = ByteData(13)
    ..setUint32(0, width, Endian.big)
    ..setUint32(4, height, Endian.big)
    ..setUint8(8, 8) // bit depth 8
    ..setUint8(9, 6) // color type 6 (RGBA)
    ..setUint8(10, 0)
    ..setUint8(11, 0)
    ..setUint8(12, 0);

  final BytesBuilder png = BytesBuilder();
  png.add(const <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
  _writeTestPngChunk(png, 'IHDR', ihdr.buffer.asUint8List());

  if (splitIdatChunkSize == null || splitIdatChunkSize <= 0) {
    _writeTestPngChunk(png, 'IDAT', idatPayload);
  } else {
    int idatOffset = 0;
    while (idatOffset < idatPayload.length) {
      final int rem = idatPayload.length - idatOffset;
      final int partLen = rem > splitIdatChunkSize ? splitIdatChunkSize : rem;
      _writeTestPngChunk(
        png,
        'IDAT',
        Uint8List.sublistView(idatPayload, idatOffset, idatOffset + partLen),
      );
      idatOffset += partLen;
    }
  }

  _writeTestPngChunk(png, 'IEND', Uint8List(0));
  return png.takeBytes();
}

void _recomputeFirstIdatCrc(Uint8List pngBytes) {
  final ByteData bd = ByteData.sublistView(pngBytes);
  int pos = 8;
  while (pos + 12 <= pngBytes.length) {
    final int len = bd.getUint32(pos, Endian.big);
    final int typeStart = pos + 4;
    final int dataEnd = pos + 8 + len;
    if (pngBytes[typeStart] == 0x49 &&
        pngBytes[typeStart + 1] == 0x44 &&
        pngBytes[typeStart + 2] == 0x41 &&
        pngBytes[typeStart + 3] == 0x54) {
      final int crc = _testCrc32(pngBytes, typeStart, dataEnd);
      bd.setUint32(dataEnd, crc, Endian.big);
      return;
    }
    pos = dataEnd + 4;
  }
  fail('No IDAT chunk found in PNG fixture.');
}

List<int> _assertValidNormalizedStoredBlockPng(Uint8List pngBytes) {
  expect(
    pngBytes.sublist(0, 8),
    equals(const <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
  );

  final ByteData bd = ByteData.sublistView(pngBytes);
  final BytesBuilder idatBuilder = BytesBuilder();
  int pos = 8;
  bool seenIend = false;
  while (pos < pngBytes.length) {
    expect(pos + 12, lessThanOrEqualTo(pngBytes.length));
    final int len = bd.getUint32(pos, Endian.big);
    final int typeStart = pos + 4;
    final int dataStart = pos + 8;
    final int dataEnd = dataStart + len;
    expect(dataEnd + 4, lessThanOrEqualTo(pngBytes.length));

    final int storedCrc = bd.getUint32(dataEnd, Endian.big);
    final int computedCrc = _testCrc32(pngBytes, typeStart, dataEnd);
    expect(computedCrc, equals(storedCrc));

    final String type = String.fromCharCodes(
      pngBytes.sublist(typeStart, typeStart + 4),
    );
    if (type == 'IDAT') {
      idatBuilder.add(Uint8List.sublistView(pngBytes, dataStart, dataEnd));
    } else if (type == 'IEND') {
      seenIend = true;
    }
    pos = dataEnd + 4;
  }
  expect(seenIend, isTrue);

  final Uint8List idat = idatBuilder.takeBytes();
  expect(idat.length, greaterThanOrEqualTo(6));
  final int cmf = idat[0];
  final int flg = idat[1];
  expect(cmf & 0x0F, equals(8));
  expect(cmf >> 4, lessThanOrEqualTo(7));
  expect(((cmf << 8) | flg) % 31, equals(0));
  expect(flg & 0x20, equals(0));

  final int deflateEnd = idat.length - 4;
  final int expectedAdler =
      ByteData.sublistView(idat).getUint32(deflateEnd, Endian.big);
  final List<int> blockLengths = <int>[];
  int dPos = 2;
  bool seenFinal = false;
  int s1 = 1;
  int s2 = 0;

  while (dPos < deflateEnd) {
    expect(seenFinal, isFalse);
    final int header = idat[dPos];
    final bool isFinal = (header & 0x01) != 0;
    final int bType = (header >> 1) & 0x03;
    expect(bType, equals(0));
    expect(header >> 3, equals(0));
    final int len = idat[dPos + 1] | (idat[dPos + 2] << 8);
    final int nlen = idat[dPos + 3] | (idat[dPos + 4] << 8);
    expect(len ^ 0xFFFF, equals(nlen));
    expect(len, lessThanOrEqualTo(8192));
    blockLengths.add(len);

    final int pStart = dPos + 5;
    final int pEnd = pStart + len;
    expect(pEnd, lessThanOrEqualTo(deflateEnd));
    for (int i = pStart; i < pEnd; i++) {
      s1 = (s1 + idat[i]) % 65521;
      s2 = (s2 + s1) % 65521;
    }
    if (isFinal) {
      seenFinal = true;
    }
    dPos = pEnd;
  }

  expect(seenFinal, isTrue);
  expect(dPos, equals(deflateEnd));
  final int computedAdler = ((s2 << 16) | s1) & 0xFFFFFFFF;
  expect(computedAdler, equals(expectedAdler));
  expect(blockLengths, isNotEmpty);
  return blockLengths;
}

void _expectImagesIdentical(img.Image actual, img.Image expected) {
  expect(actual.width, equals(expected.width));
  expect(actual.height, equals(expected.height));
  for (int y = 0; y < expected.height; y++) {
    for (int x = 0; x < expected.width; x++) {
      final img.Pixel a = actual.getPixel(x, y);
      final img.Pixel e = expected.getPixel(x, y);
      expect(a.r.toInt(), equals(e.r.toInt()));
      expect(a.g.toInt(), equals(e.g.toInt()));
      expect(a.b.toInt(), equals(e.b.toInt()));
      expect(a.a.toInt(), equals(e.a.toInt()));
    }
  }
}

img.Image _buildTwoBlock64x64Canvas() {
  final img.Image canvas = img.Image(width: 64, height: 64, numChannels: 4);
  _fillRectRgba(
    canvas,
    x: 4,
    y: 12,
    width: 16,
    height: 40,
    r: 245,
    g: 184,
    b: 0,
    a: 255,
  );
  _fillRectRgba(
    canvas,
    x: 44,
    y: 12,
    width: 16,
    height: 40,
    r: 79,
    g: 70,
    b: 229,
    a: 255,
  );
  return canvas;
}

void main() {
  group('RasterLayerSplitter.splitDisconnectedSync', () {
    test(
      'splits 3 disconnected anti-aliased objects with exact pixel-for-pixel reassembly',
      () {
        final img.Image canvas = img.Image(
          width: 160,
          height: 120,
          numChannels: 4,
        );
        // Object 1 (top-right): sign
        _drawAntiAliasedBox(
          canvas,
          x: 110,
          y: 10,
          width: 24,
          height: 20,
          r: 230,
          g: 180,
          b: 30,
        );
        // Object 2 (middle-left): driver
        _drawAntiAliasedBox(
          canvas,
          x: 16,
          y: 36,
          width: 20,
          height: 24,
          r: 40,
          g: 140,
          b: 220,
        );
        // Object 3 (bottom-center): car
        _drawAntiAliasedBox(
          canvas,
          x: 56,
          y: 78,
          width: 48,
          height: 24,
          r: 210,
          g: 50,
          b: 60,
        );

        final Uint8List pngBytes = img.encodePng(canvas);
        final RasterSplitResult result =
            RasterLayerSplitter.splitDisconnectedSync(pngBytes);

        expect(result.outcome, SplitOutcome.split);
        expect(result.didSplit, isTrue);
        expect(result.sourceWidth, 160);
        expect(result.sourceHeight, 120);
        expect(result.parts.length, 3);

        // Deterministic top-to-bottom, left-to-right ordering.
        expect(result.parts[0].suggestedName, 'Object 1');
        expect(result.parts[0].pixelY, 8);
        expect(result.parts[1].suggestedName, 'Object 2');
        expect(result.parts[1].pixelY, 34);
        expect(result.parts[2].suggestedName, 'Object 3');
        expect(result.parts[2].pixelY, 76);

        for (final ExtractedRasterPart part in result.parts) {
          expect(part.isResidual, isFalse);
        }

        _expectExactPixelReassembly(canvas, result.parts);
      },
    );

    test(
      'absorbs near specks and preserves far specks in a single Details residual without speck explosion',
      () {
        final img.Image canvas = img.Image(
          width: 140,
          height: 100,
          numChannels: 4,
        );
        // Real object 1
        _fillRectRgba(
          canvas,
          x: 10,
          y: 10,
          width: 30,
          height: 30,
          r: 20,
          g: 180,
          b: 90,
          a: 255,
        );
        // Real object 2
        _fillRectRgba(
          canvas,
          x: 90,
          y: 50,
          width: 30,
          height: 30,
          r: 180,
          g: 60,
          b: 200,
          a: 255,
        );
        // Near tiny speck within bridgeRadius * 4 (8 px) of Object 1 -> merges into Object 1
        _fillRectRgba(
          canvas,
          x: 45,
          y: 20,
          width: 2,
          height: 2,
          r: 255,
          g: 255,
          b: 0,
          a: 255,
        );
        // Far tiny specks -> grouped into a single residual layer ('Details')
        _fillRectRgba(
          canvas,
          x: 125,
          y: 6,
          width: 2,
          height: 2,
          r: 255,
          g: 0,
          b: 0,
          a: 255,
        );
        _fillRectRgba(
          canvas,
          x: 6,
          y: 90,
          width: 2,
          height: 2,
          r: 0,
          g: 255,
          b: 255,
          a: 255,
        );

        final Uint8List pngBytes = img.encodePng(canvas);
        final RasterSplitResult result =
            RasterLayerSplitter.splitDisconnectedSync(pngBytes);

        expect(result.outcome, SplitOutcome.split);
        expect(result.didSplit, isTrue);
        expect(result.parts.length, 3);
        expect(result.parts[0].isResidual, isFalse);
        expect(result.parts[1].isResidual, isFalse);
        expect(result.parts[2].isResidual, isTrue);
        expect(result.parts[2].suggestedName, 'Details');

        _expectExactPixelReassembly(canvas, result.parts);
      },
    );

    test(
      'caps output at maxParts and preserves overflow components in Details residual',
      () {
        final img.Image canvas = img.Image(
          width: 220,
          height: 120,
          numChannels: 4,
        );
        // Create 6 well-separated 16x16 objects.
        for (int i = 0; i < 6; i++) {
          final int col = i % 3;
          final int row = i ~/ 3;
          _fillRectRgba(
            canvas,
            x: 10 + col * 70,
            y: 10 + row * 60,
            width: 16 + i,
            height: 16,
            r: 40 + i * 30,
            g: 100,
            b: 200 - i * 20,
            a: 255,
          );
        }

        final Uint8List pngBytes = img.encodePng(canvas);
        final RasterSplitResult result =
            RasterLayerSplitter.splitDisconnectedSync(pngBytes, maxParts: 4);

        expect(result.outcome, SplitOutcome.split);
        expect(result.didSplit, isTrue);
        expect(result.parts.length, 4);
        expect(result.parts.last.isResidual, isTrue);
        expect(result.parts.last.suggestedName, 'Details');

        _expectExactPixelReassembly(canvas, result.parts);
      },
    );

    test(
      'returns singleSolidSubject for a full opaque photo without fake slices',
      () {
        final img.Image photo = img.Image(
          width: 80,
          height: 60,
          numChannels: 4,
        );
        _fillRectRgba(
          photo,
          x: 0,
          y: 0,
          width: 80,
          height: 60,
          r: 120,
          g: 140,
          b: 160,
          a: 255,
        );

        final Uint8List pngBytes = img.encodePng(photo);
        final RasterSplitResult result =
            RasterLayerSplitter.splitDisconnectedSync(pngBytes);

        expect(result.outcome, SplitOutcome.singleSolidSubject);
        expect(result.didSplit, isFalse);
        expect(result.parts, isEmpty);
        expect(result.message.toLowerCase(), contains('manual cutout'));
      },
    );

    test('gracefully rejects invalid bytes and oversized PNG IHDR headers', () {
      // Non-PNG bytes (e.g. JPEG magic bytes)
      final Uint8List jpegHeader = Uint8List.fromList(const <int>[
        0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46,
        0x49, 0x46, 0x00, 0x01, 0x01, 0x00, 0x00, 0x01,
        0x00, 0x01, 0x00, 0x00, 0xFF, 0xD9, 0x00, 0x00,
      ]);
      final RasterSplitResult invalidResult =
          RasterLayerSplitter.splitDisconnectedSync(jpegHeader);
      expect(invalidResult.outcome, SplitOutcome.invalidImage);
      expect(invalidResult.didSplit, isFalse);
      expect(invalidResult.parts, isEmpty);
      expect(
        invalidResult.message,
        'Local layer splitting supports PNG layers. Use a PNG image to split objects or cut out regions.',
      );

      // Too short bytes
      final RasterSplitResult shortResult =
          RasterLayerSplitter.splitDisconnectedSync(Uint8List(8));
      expect(shortResult.outcome, SplitOutcome.invalidImage);

      // Oversized IHDR dimensions (4096x4096) rejected before decode
      final Uint8List bombHeader = _buildFakeOversizedPngHeader(4096, 4096);
      final RasterSplitResult oversizedResult =
          RasterLayerSplitter.splitDisconnectedSync(bombHeader);
      expect(oversizedResult.outcome, SplitOutcome.oversizedImage);
      expect(oversizedResult.didSplit, isFalse);
      expect(oversizedResult.sourceWidth, 4096);
      expect(oversizedResult.sourceHeight, 4096);
    });
  });

  group('RasterLayerSplitter manual cutout', () {
    test(
      'cutoutRectSync lifts exact rectangle and leaves clean transparent hole in remainder',
      () {
        final img.Image canvas = img.Image(
          width: 100,
          height: 80,
          numChannels: 4,
        );
        // Solid touching subject spanning [10..90) x [10..70)
        _fillRectRgba(
          canvas,
          x: 10,
          y: 10,
          width: 80,
          height: 60,
          r: 70,
          g: 130,
          b: 180,
          a: 255,
        );

        final Uint8List pngBytes = img.encodePng(canvas);
        final ManualCutoutResult result = RasterLayerSplitter.cutoutRectSync(
          pngBytes,
          const Rect.fromLTWH(0.3, 0.25, 0.4, 0.5),
          liftedName: 'Center Piece',
          remainderName: 'Frame',
        );

        expect(result.outcome, SplitOutcome.split);
        expect(result.didCutout, isTrue);
        expect(result.liftedPart, isNotNull);
        expect(result.remainderPart, isNotNull);
        expect(result.liftedPart!.suggestedName, 'Center Piece');
        expect(result.remainderPart!.suggestedName, 'Frame');

        // Remainder must have a clean transparent hole in the lifted region.
        final img.Image? remImg = img.decodePng(result.remainderPart!.pngBytes);
        expect(remImg, isNotNull);
        final int holeLocalX = 50 - result.remainderPart!.pixelX;
        final int holeLocalY = 40 - result.remainderPart!.pixelY;
        expect(remImg!.getPixel(holeLocalX, holeLocalY).a.toInt(), 0);

        _expectExactPixelReassembly(
          canvas,
          <ExtractedRasterPart>[result.liftedPart!, result.remainderPart!],
        );
      },
    );

    test(
      'cutoutRectSync returns emptySelection when no visible pixels fall inside rect',
      () {
        final img.Image canvas = img.Image(
          width: 100,
          height: 100,
          numChannels: 4,
        );
        _fillRectRgba(
          canvas,
          x: 10,
          y: 10,
          width: 20,
          height: 20,
          r: 255,
          g: 0,
          b: 0,
          a: 255,
        );

        final Uint8List pngBytes = img.encodePng(canvas);
        final ManualCutoutResult result = RasterLayerSplitter.cutoutRectSync(
          pngBytes,
          const Rect.fromLTWH(0.6, 0.6, 0.3, 0.3),
        );

        expect(result.outcome, SplitOutcome.emptySelection);
        expect(result.didCutout, isFalse);
        expect(result.liftedPart, isNull);
        expect(result.remainderPart, isNull);
      },
    );

    test(
      'cutoutLassoSync lifts polygon region from touching objects with exact pixel reassembly',
      () {
        final img.Image canvas = img.Image(
          width: 100,
          height: 100,
          numChannels: 4,
        );
        // Two touching colored blocks forming a single connected component
        _fillRectRgba(
          canvas,
          x: 10,
          y: 10,
          width: 40,
          height: 80,
          r: 220,
          g: 60,
          b: 60,
          a: 255,
        );
        _fillRectRgba(
          canvas,
          x: 50,
          y: 10,
          width: 40,
          height: 80,
          r: 60,
          g: 60,
          b: 220,
          a: 255,
        );

        final Uint8List pngBytes = img.encodePng(canvas);
        // Diamond polygon centered at (0.5, 0.5)
        const List<Offset> diamond = <Offset>[
          Offset(0.5, 0.2),
          Offset(0.8, 0.5),
          Offset(0.5, 0.8),
          Offset(0.2, 0.5),
        ];

        final ManualCutoutResult result = RasterLayerSplitter.cutoutLassoSync(
          pngBytes,
          diamond,
        );

        expect(result.outcome, SplitOutcome.split);
        expect(result.didCutout, isTrue);
        expect(result.liftedPart, isNotNull);
        expect(result.remainderPart, isNotNull);

        _expectExactPixelReassembly(
          canvas,
          <ExtractedRasterPart>[result.liftedPart!, result.remainderPart!],
        );
      },
    );

    test(
      'cutoutLassoSync returns emptySelection for fewer than 3 points or empty region',
      () {
        final img.Image canvas = img.Image(
          width: 60,
          height: 60,
          numChannels: 4,
        );
        _fillRectRgba(
          canvas,
          x: 5,
          y: 5,
          width: 15,
          height: 15,
          r: 10,
          g: 20,
          b: 30,
          a: 255,
        );
        final Uint8List pngBytes = img.encodePng(canvas);

        final ManualCutoutResult tooFew = RasterLayerSplitter.cutoutLassoSync(
          pngBytes,
          const <Offset>[Offset(0.1, 0.1), Offset(0.5, 0.5)],
        );
        expect(tooFew.outcome, SplitOutcome.emptySelection);
        expect(tooFew.didCutout, isFalse);

        final ManualCutoutResult emptyArea =
            RasterLayerSplitter.cutoutLassoSync(
          pngBytes,
          const <Offset>[
            Offset(0.7, 0.7),
            Offset(0.9, 0.7),
            Offset(0.8, 0.9),
          ],
        );
        expect(emptyArea.outcome, SplitOutcome.emptySelection);
        expect(emptyArea.didCutout, isFalse);
      },
    );
  });

  group('RasterLayerSplitter.shouldAutoSplitImportedLayer', () {
    test('returns false for layerIndex 0, backdrop candidate, solid, or invalid PNG', () {
      final img.Image fg = img.Image(width: 100, height: 100, numChannels: 4);
      _fillRectRgba(
        fg,
        x: 10,
        y: 10,
        width: 20,
        height: 20,
        r: 255,
        g: 0,
        b: 0,
        a: 255,
      );
      _fillRectRgba(
        fg,
        x: 60,
        y: 60,
        width: 20,
        height: 20,
        r: 0,
        g: 0,
        b: 255,
        a: 255,
      );
      final Uint8List fgBytes = img.encodePng(fg);

      // Layer 0 (backdrop slot) -> false
      expect(
        RasterLayerSplitter.shouldAutoSplitImportedLayer(
          layerIndex: 0,
          totalLayers: 3,
          isBackdropCandidate: false,
          pngBytes: fgBytes,
        ),
        isFalse,
      );

      // Explicit backdrop candidate -> false
      expect(
        RasterLayerSplitter.shouldAutoSplitImportedLayer(
          layerIndex: 1,
          totalLayers: 3,
          isBackdropCandidate: true,
          pngBytes: fgBytes,
        ),
        isFalse,
      );

      // Valid disconnected foreground PNG -> true
      expect(
        RasterLayerSplitter.shouldAutoSplitImportedLayer(
          layerIndex: 1,
          totalLayers: 3,
          isBackdropCandidate: false,
          pngBytes: fgBytes,
        ),
        isTrue,
      );

      // Full-bleed opaque image (>= 0.85 opaque) -> false
      final img.Image solid = img.Image(width: 60, height: 60, numChannels: 4);
      _fillRectRgba(
        solid,
        x: 0,
        y: 0,
        width: 60,
        height: 60,
        r: 100,
        g: 100,
        b: 100,
        a: 255,
      );
      expect(
        RasterLayerSplitter.shouldAutoSplitImportedLayer(
          layerIndex: 1,
          totalLayers: 2,
          isBackdropCandidate: false,
          pngBytes: img.encodePng(solid),
        ),
        isFalse,
      );

      // Invalid / oversized PNG -> false
      expect(
        RasterLayerSplitter.shouldAutoSplitImportedLayer(
          layerIndex: 1,
          totalLayers: 2,
          isBackdropCandidate: false,
          pngBytes: _buildFakeOversizedPngHeader(3000, 3000),
        ),
        isFalse,
      );
    });
  });

  group('RasterLayerSplitter async compute wrappers', () {
    test('splitDisconnectedAsync, cutoutRectAsync, cutoutLassoAsync match sync', () async {
      final img.Image canvas = img.Image(
        width: 100,
        height: 80,
        numChannels: 4,
      );
      _fillRectRgba(
        canvas,
        x: 10,
        y: 10,
        width: 24,
        height: 24,
        r: 200,
        g: 40,
        b: 40,
        a: 255,
      );
      _fillRectRgba(
        canvas,
        x: 64,
        y: 44,
        width: 24,
        height: 24,
        r: 40,
        g: 200,
        b: 40,
        a: 255,
      );
      final Uint8List pngBytes = img.encodePng(canvas);

      final RasterSplitResult splitRes =
          await RasterLayerSplitter.splitDisconnectedAsync(pngBytes);
      expect(splitRes.didSplit, isTrue);
      expect(splitRes.parts.length, 2);

      final ManualCutoutResult rectRes =
          await RasterLayerSplitter.cutoutRectAsync(
        pngBytes,
        const Rect.fromLTWH(0.0, 0.0, 0.5, 1.0),
      );
      expect(rectRes.didCutout, isTrue);
      expect(rectRes.liftedPart, isNotNull);
      expect(rectRes.remainderPart, isNotNull);

      final ManualCutoutResult lassoRes =
          await RasterLayerSplitter.cutoutLassoAsync(
        pngBytes,
        const <Offset>[
          Offset(0.05, 0.05),
          Offset(0.45, 0.05),
          Offset(0.45, 0.45),
          Offset(0.05, 0.45),
        ],
      );
      expect(lassoRes.didCutout, isTrue);
      expect(lassoRes.liftedPart, isNotNull);
      expect(lassoRes.remainderPart, isNotNull);
    });
  });

  group('RasterLayerSplitter.normalizeStoredBlockPngForWeb', () {
    test(
      'normalizes large single stored-block PNG (> 8192 bytes) and splits with exact pixel conservation',
      () async {
        final img.Image canvas = _buildTwoBlock64x64Canvas();
        // 64x64 RGBA = 64 * (1 + 256) = 16448 bytes in a single DEFLATE stored block.
        final Uint8List largeStoredPng = _encodeStoreOnlyRgbaPng(canvas);

        final Uint8List? normalized =
            RasterLayerSplitter.normalizeStoredBlockPngForWeb(largeStoredPng);
        expect(normalized, isNotNull);

        final List<int> blockLengths =
            _assertValidNormalizedStoredBlockPng(normalized!);
        expect(blockLengths.length, greaterThan(1));
        for (final int len in blockLengths) {
          expect(len, lessThanOrEqualTo(8192));
        }

        final img.Image? decoded = img.decodePng(normalized);
        expect(decoded, isNotNull);
        _expectImagesIdentical(decoded!, canvas);

        final RasterSplitResult syncResult =
            RasterLayerSplitter.splitDisconnectedSync(largeStoredPng);
        expect(syncResult.outcome, SplitOutcome.split);
        expect(syncResult.didSplit, isTrue);
        expect(syncResult.parts.length, 2);
        _expectExactPixelReassembly(canvas, syncResult.parts);

        final RasterSplitResult asyncResult =
            await RasterLayerSplitter.splitDisconnectedAsync(largeStoredPng);
        expect(asyncResult.outcome, SplitOutcome.split);
        expect(asyncResult.didSplit, isTrue);
        expect(asyncResult.parts.length, 2);
        _expectExactPixelReassembly(canvas, asyncResult.parts);
      },
    );

    test(
      'normalizes multi-IDAT large stored-block PNG and decodes identically',
      () {
        final img.Image canvas = _buildTwoBlock64x64Canvas();
        // Split the 16448-byte single stored block across 4 IDAT chunks.
        final Uint8List multiIdatPng = _encodeStoreOnlyRgbaPng(
          canvas,
          splitIdatChunkSize: 4500,
        );

        final Uint8List? normalized =
            RasterLayerSplitter.normalizeStoredBlockPngForWeb(multiIdatPng);
        expect(normalized, isNotNull);

        final List<int> blockLengths =
            _assertValidNormalizedStoredBlockPng(normalized!);
        expect(blockLengths.length, greaterThan(1));

        final img.Image? decoded = img.decodePng(normalized);
        expect(decoded, isNotNull);
        _expectImagesIdentical(decoded!, canvas);
      },
    );

    test('returns null when original IDAT CRC-32 is tampered', () {
      final img.Image canvas = _buildTwoBlock64x64Canvas();
      final Uint8List tampered = Uint8List.fromList(
        _encodeStoreOnlyRgbaPng(canvas),
      );
      // IHDR is at [8..33), IDAT starts at 33.
      final int idatLen = ByteData.sublistView(tampered).getUint32(
        33,
        Endian.big,
      );
      final int idatCrcOffset = 33 + 8 + idatLen;
      tampered[idatCrcOffset] ^= 0x01;

      expect(
        RasterLayerSplitter.normalizeStoredBlockPngForWeb(tampered),
        isNull,
      );
    });

    test('returns null when DEFLATE NLEN or Zlib Adler-32 is tampered', () {
      final img.Image canvas = _buildTwoBlock64x64Canvas();
      final Uint8List basePng = _encodeStoreOnlyRgbaPng(canvas);
      // IDAT payload starts at byte 41 (8 sig + 25 IHDR + 8 IDAT len/type).
      const int idatDataStart = 41;
      final int idatLen = ByteData.sublistView(basePng).getUint32(
        33,
        Endian.big,
      );

      // Tamper NLEN (bytes 3..4 after 2-byte Zlib header + 1-byte DEFLATE header)
      // and recompute IDAT CRC-32 so the test specifically exercises the NLEN check.
      final Uint8List badNlen = Uint8List.fromList(basePng);
      badNlen[idatDataStart + 2 + 3] ^= 0x04;
      _recomputeFirstIdatCrc(badNlen);
      expect(
        RasterLayerSplitter.normalizeStoredBlockPngForWeb(badNlen),
        isNull,
      );

      // Tamper Adler-32 trailer (last 4 bytes of IDAT payload) and recompute
      // IDAT CRC-32 so the test specifically exercises the Adler-32 check.
      final Uint8List badAdler = Uint8List.fromList(basePng);
      badAdler[idatDataStart + idatLen - 1] ^= 0x01;
      _recomputeFirstIdatCrc(badAdler);
      expect(
        RasterLayerSplitter.normalizeStoredBlockPngForWeb(badAdler),
        isNull,
      );
    });

    test(
      'returns null cleanly for standard compressed PNG or small stored-block PNG (<= 8192 bytes)',
      () {
        final img.Image canvas = _buildTwoBlock64x64Canvas();

        // Standard zlib-compressed PNG produced by image package.
        final Uint8List compressedPng = img.encodePng(canvas);
        expect(
          RasterLayerSplitter.normalizeStoredBlockPngForWeb(compressedPng),
          isNull,
        );

        // Store-only PNG whose stored blocks are already <= 8192 bytes (4096 bytes).
        final Uint8List smallBlockPng = _encodeStoreOnlyRgbaPng(
          canvas,
          maxStoredBlockSize: 4096,
        );
        expect(
          RasterLayerSplitter.normalizeStoredBlockPngForWeb(smallBlockPng),
          isNull,
        );

        // Small image (32x32 RGBA = 4128 bytes <= 8192) in a single stored block.
        final img.Image smallCanvas = img.Image(
          width: 32,
          height: 32,
          numChannels: 4,
        );
        _fillRectRgba(
          smallCanvas,
          x: 4,
          y: 4,
          width: 10,
          height: 10,
          r: 20,
          g: 120,
          b: 220,
          a: 255,
        );
        final Uint8List smallImageStoredPng = _encodeStoreOnlyRgbaPng(
          smallCanvas,
        );
        expect(
          RasterLayerSplitter.normalizeStoredBlockPngForWeb(
            smallImageStoredPng,
          ),
          isNull,
        );
      },
    );

    test(
      'returns null for truncated bytes, malformed chunk lengths, or oversized IHDR (> 2048)',
      () {
        final img.Image canvas = _buildTwoBlock64x64Canvas();
        final Uint8List basePng = _encodeStoreOnlyRgbaPng(canvas);

        // Truncated PNG bytes.
        final Uint8List truncated = Uint8List.sublistView(
          basePng,
          0,
          basePng.length - 10,
        );
        expect(
          RasterLayerSplitter.normalizeStoredBlockPngForWeb(truncated),
          isNull,
        );

        // Malformed oversized chunk length in IDAT header.
        final Uint8List badChunkLen = Uint8List.fromList(basePng);
        ByteData.sublistView(badChunkLen).setUint32(33, 0x7FFFFFF0, Endian.big);
        expect(
          RasterLayerSplitter.normalizeStoredBlockPngForWeb(badChunkLen),
          isNull,
        );

        // Oversized IHDR dimensions (> 2048) via fake header.
        expect(
          RasterLayerSplitter.normalizeStoredBlockPngForWeb(
            _buildFakeOversizedPngHeader(4096, 4096),
          ),
          isNull,
        );

        // Valid-CRC IHDR with width 2049 (> 2048).
        final BytesBuilder oversizedIhdrPng = BytesBuilder();
        oversizedIhdrPng.add(
          const <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A],
        );
        final ByteData badIhdr = ByteData(13)
          ..setUint32(0, 2049, Endian.big)
          ..setUint32(4, 16, Endian.big)
          ..setUint8(8, 8)
          ..setUint8(9, 6)
          ..setUint8(10, 0)
          ..setUint8(11, 0)
          ..setUint8(12, 0);
        _writeTestPngChunk(
          oversizedIhdrPng,
          'IHDR',
          badIhdr.buffer.asUint8List(),
        );
        _writeTestPngChunk(oversizedIhdrPng, 'IDAT', Uint8List(6));
        _writeTestPngChunk(oversizedIhdrPng, 'IEND', Uint8List(0));
        expect(
          RasterLayerSplitter.normalizeStoredBlockPngForWeb(
            oversizedIhdrPng.takeBytes(),
          ),
          isNull,
        );
      },
    );
  });
}
