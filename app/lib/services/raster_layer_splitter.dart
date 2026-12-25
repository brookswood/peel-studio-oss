import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show Offset, Rect;

import 'package:flutter/foundation.dart' show compute, kIsWeb, visibleForTesting;
import 'package:image/image.dart' as img;

enum SplitOutcome {
  split,
  singleSolidSubject,
  tooManyComponents,
  invalidImage,
  oversizedImage,
  emptySelection,
}

class ExtractedRasterPart {
  const ExtractedRasterPart({
    required this.pngBytes,
    required this.pngBase64,
    required this.suggestedName,
    required this.pixelX,
    required this.pixelY,
    required this.pixelWidth,
    required this.pixelHeight,
    required this.opaquePixelCount,
    required this.normalizedBounds,
    this.isResidual = false,
  });

  final Uint8List pngBytes;
  final String pngBase64;
  final String suggestedName;
  final int pixelX;
  final int pixelY;
  final int pixelWidth;
  final int pixelHeight;
  final int opaquePixelCount;

  /// Bounds in normalized [0..1] source-image coordinates.
  final Rect normalizedBounds;
  final bool isResidual;
}

class RasterSplitResult {
  const RasterSplitResult({
    required this.outcome,
    required this.parts,
    required this.sourceWidth,
    required this.sourceHeight,
    required this.message,
  });

  final SplitOutcome outcome;
  final List<ExtractedRasterPart> parts;
  final int sourceWidth;
  final int sourceHeight;
  final String message;

  bool get didSplit => outcome == SplitOutcome.split && parts.length >= 2;
}

class ManualCutoutResult {
  const ManualCutoutResult({
    required this.outcome,
    required this.liftedPart,
    required this.remainderPart,
    required this.sourceWidth,
    required this.sourceHeight,
    required this.message,
  });

  final SplitOutcome outcome;
  final ExtractedRasterPart? liftedPart;
  final ExtractedRasterPart? remainderPart;
  final int sourceWidth;
  final int sourceHeight;
  final String message;

  bool get didCutout => outcome == SplitOutcome.split && liftedPart != null;
}

class RasterLayerSplitter {
  static const int maxInputPngBytes = 8 * 1024 * 1024;
  static const int maxDecodedWidth = 2048;
  static const int maxDecodedHeight = 2048;
  static const int maxDecodedPixels = 2048 * 2048;
  static const int maxExtractedLayers = 10;
  static const int alphaThreshold = 16;
  static const double minComponentAreaFraction = 0.004;

  static const int _maxPngChunks = 4096;
  static const int _webMaxSafeStoredBlockBytes = 8192;
  static const int _normalizedStoredBlockBytes = 4096;
  static const int _maxNormalizedOutputBytes = maxInputPngBytes + 65536;
  static const int _tagIhdr = 0x49484452; // 'IHDR'
  static const int _tagIdat = 0x49444154; // 'IDAT'
  static const int _tagIend = 0x49454E44; // 'IEND'

  static final Uint32List _crc32Table = _buildCrc32Table();

  static const List<int> _pngSignature = <int>[
    0x89,
    0x50,
    0x4E,
    0x47,
    0x0D,
    0x0A,
    0x1A,
    0x0A,
  ];

  static bool shouldAutoSplitImportedLayer({
    required int layerIndex,
    required int totalLayers,
    required bool isBackdropCandidate,
    required Uint8List pngBytes,
  }) {
    if (isBackdropCandidate || layerIndex <= 0 || totalLayers <= 0) {
      return false;
    }
    final _DecodedRgbaResult decoded = _validateAndDecodePng(pngBytes);
    if (!decoded.ok) {
      return false;
    }
    final int totalPixels = decoded.width * decoded.height;
    if (totalPixels <= 0) {
      return false;
    }
    final Uint8List rgba = decoded.rgba!;
    int opaqueCount = 0;
    for (int i = 3; i < rgba.length; i += 4) {
      if (rgba[i] > alphaThreshold) {
        opaqueCount++;
      }
    }
    if (opaqueCount == 0) {
      return false;
    }
    final double opaqueRatio = opaqueCount / totalPixels;
    return opaqueRatio < 0.85;
  }

  static RasterSplitResult splitDisconnectedSync(
    Uint8List pngBytes, {
    int maxParts = maxExtractedLayers,
    int bridgeRadius = 2,
    String baseName = 'Object',
  }) {
    final _DecodedRgbaResult decoded = _validateAndDecodePng(pngBytes);
    if (!decoded.ok) {
      return RasterSplitResult(
        outcome: decoded.errorOutcome!,
        parts: const <ExtractedRasterPart>[],
        sourceWidth: decoded.width,
        sourceHeight: decoded.height,
        message: decoded.errorMessage!,
      );
    }

    final int width = decoded.width;
    final int height = decoded.height;
    final int totalPixels = width * height;
    final Uint8List rgba = decoded.rgba!;

    final Uint8List coreMask = Uint8List(totalPixels);
    int visibleCount = 0;
    int totalOpaque = 0;
    for (int i = 0; i < totalPixels; i++) {
      final int alpha = rgba[i * 4 + 3];
      if (alpha > 0) {
        visibleCount++;
        if (alpha > alphaThreshold) {
          coreMask[i] = 1;
          totalOpaque++;
        }
      }
    }

    if (visibleCount == 0) {
      return RasterSplitResult(
        outcome: SplitOutcome.emptySelection,
        parts: const <ExtractedRasterPart>[],
        sourceWidth: width,
        sourceHeight: height,
        message: 'No visible pixels found to separate.',
      );
    }

    if (totalOpaque == 0) {
      return RasterSplitResult(
        outcome: SplitOutcome.singleSolidSubject,
        parts: const <ExtractedRasterPart>[],
        sourceWidth: width,
        sourceHeight: height,
        message:
            'Only a single faint subject was found. Use Manual Cutout to lift a custom area.',
      );
    }

    final int effectiveMaxParts =
        maxParts.clamp(2, maxExtractedLayers).toInt();
    final int effectiveBridge =
        bridgeRadius < 0 ? 0 : (bridgeRadius > 16 ? 16 : bridgeRadius);

    final Uint8List bridgedMask = effectiveBridge > 0
        ? _dilateMaskSeparable(coreMask, width, height, effectiveBridge)
        : coreMask;

    // 8-connected component labeling on bridgedMask using iterative BFS.
    final Int32List compLabels = Int32List(totalPixels);
    final Int32List queue = Int32List(totalPixels);
    int numComps = 0;

    for (int start = 0; start < totalPixels; start++) {
      if (bridgedMask[start] == 0 || compLabels[start] != 0) {
        continue;
      }
      numComps++;
      compLabels[start] = numComps;
      int head = 0;
      int tail = 0;
      queue[tail++] = start;

      while (head < tail) {
        final int idx = queue[head++];
        final int cx = idx % width;
        final int cy = idx ~/ width;

        final int yMin = cy > 0 ? cy - 1 : 0;
        final int yMax = cy + 1 < height ? cy + 1 : height - 1;
        final int xMin = cx > 0 ? cx - 1 : 0;
        final int xMax = cx + 1 < width ? cx + 1 : width - 1;

        for (int ny = yMin; ny <= yMax; ny++) {
          final int rowOffset = ny * width;
          for (int nx = xMin; nx <= xMax; nx++) {
            final int nIdx = rowOffset + nx;
            if (bridgedMask[nIdx] != 0 && compLabels[nIdx] == 0) {
              compLabels[nIdx] = numComps;
              queue[tail++] = nIdx;
            }
          }
        }
      }
    }

    // Count core opaque pixels per component.
    final Int32List compOpaqueCounts = Int32List(numComps + 1);
    for (int i = 0; i < totalPixels; i++) {
      if (coreMask[i] != 0) {
        compOpaqueCounts[compLabels[i]]++;
      }
    }

    final int minSignificantPixels = math.max(
      64,
      (totalOpaque * minComponentAreaFraction).round(),
    );

    final List<int> significantComps = <int>[];
    final List<int> tinyComps = <int>[];
    for (int c = 1; c <= numComps; c++) {
      final int count = compOpaqueCounts[c];
      if (count <= 0) {
        continue;
      }
      if (count >= minSignificantPixels) {
        significantComps.add(c);
      } else {
        tinyComps.add(c);
      }
    }

    if (significantComps.length <= 1) {
      return RasterSplitResult(
        outcome: SplitOutcome.singleSolidSubject,
        parts: const <ExtractedRasterPart>[],
        sourceWidth: width,
        sourceHeight: height,
        message:
            'Only one connected subject was detected. Use Manual Cutout to isolate a region.',
      );
    }

    // Cap kept significant components to maxParts (or maxParts - 1 if overflow).
    bool capped = significantComps.length > effectiveMaxParts;
    final List<int> keptSignificant;
    final List<int> overflowSignificant;

    if (capped) {
      significantComps.sort(
        (int a, int b) => compOpaqueCounts[b].compareTo(compOpaqueCounts[a]),
      );
      final int keepCount = effectiveMaxParts - 1;
      keptSignificant = significantComps.sublist(0, keepCount);
      overflowSignificant = significantComps.sublist(keepCount);
    } else {
      keptSignificant = significantComps;
      overflowSignificant = const <int>[];
    }

    final int keptCount = keptSignificant.length;
    final int residualGroupId = keptCount + 1;

    // Map component ID -> final group ID (1..keptCount for kept, residualGroupId for residual).
    final Int32List compToGroup = Int32List(numComps + 1);
    for (int i = 0; i < keptCount; i++) {
      compToGroup[keptSignificant[i]] = i + 1;
    }
    for (final int c in overflowSignificant) {
      compToGroup[c] = residualGroupId;
    }

    // Merge tiny specks into nearest kept significant component if within bridgeRadius * 4 px,
    // otherwise preserve them in the single residual group.
    if (tinyComps.isNotEmpty) {
      final int speckMergeDist = effectiveBridge * 4;
      if (speckMergeDist > 0) {
        final Int32List nearestKept = Int32List(totalPixels);
        final Int16List dist = Int16List(totalPixels);
        dist.fillRange(0, totalPixels, -1);

        int head = 0;
        int tail = 0;
        for (int i = 0; i < totalPixels; i++) {
          if (coreMask[i] != 0) {
            final int g = compToGroup[compLabels[i]];
            if (g >= 1 && g <= keptCount) {
              nearestKept[i] = g;
              dist[i] = 0;
              queue[tail++] = i;
            }
          }
        }

        while (head < tail) {
          final int idx = queue[head++];
          final int d = dist[idx];
          if (d >= speckMergeDist) {
            continue;
          }
          final int nextDist = d + 1;
          final int group = nearestKept[idx];
          final int cx = idx % width;
          final int cy = idx ~/ width;

          final int yMin = cy > 0 ? cy - 1 : 0;
          final int yMax = cy + 1 < height ? cy + 1 : height - 1;
          final int xMin = cx > 0 ? cx - 1 : 0;
          final int xMax = cx + 1 < width ? cx + 1 : width - 1;

          for (int ny = yMin; ny <= yMax; ny++) {
            final int rowOffset = ny * width;
            for (int nx = xMin; nx <= xMax; nx++) {
              final int nIdx = rowOffset + nx;
              if (dist[nIdx] == -1) {
                dist[nIdx] = nextDist;
                nearestKept[nIdx] = group;
                queue[tail++] = nIdx;
              }
            }
          }
        }

        final Int32List speckBestGroup = Int32List(numComps + 1);
        final Int32List speckBestDist = Int32List(numComps + 1);
        speckBestDist.fillRange(0, numComps + 1, speckMergeDist + 1);

        for (int i = 0; i < totalPixels; i++) {
          if (coreMask[i] != 0) {
            final int c = compLabels[i];
            if (compToGroup[c] == 0) {
              final int d = dist[i];
              if (d >= 0 && d < speckBestDist[c]) {
                speckBestDist[c] = d;
                speckBestGroup[c] = nearestKept[i];
              }
            }
          }
        }

        for (final int c in tinyComps) {
          final int target = speckBestGroup[c];
          compToGroup[c] = target > 0 ? target : residualGroupId;
        }
      } else {
        for (final int c in tinyComps) {
          compToGroup[c] = residualGroupId;
        }
      }
    }

    // Assign every visible pixel (alpha > 0) ONCE to its final group.
    final Int32List pixelOwner = Int32List(totalPixels);
    int head = 0;
    int tail = 0;

    for (int i = 0; i < totalPixels; i++) {
      if (coreMask[i] != 0) {
        final int g = compToGroup[compLabels[i]];
        pixelOwner[i] = g > 0 ? g : residualGroupId;
        queue[tail++] = i;
      }
    }

    // Expand via 8-connected BFS across anti-aliased fringe pixels (0 < alpha <= alphaThreshold).
    while (head < tail) {
      final int idx = queue[head++];
      final int group = pixelOwner[idx];
      final int cx = idx % width;
      final int cy = idx ~/ width;

      final int yMin = cy > 0 ? cy - 1 : 0;
      final int yMax = cy + 1 < height ? cy + 1 : height - 1;
      final int xMin = cx > 0 ? cx - 1 : 0;
      final int xMax = cx + 1 < width ? cx + 1 : width - 1;

      for (int ny = yMin; ny <= yMax; ny++) {
        final int rowOffset = ny * width;
        for (int nx = xMin; nx <= xMax; nx++) {
          final int nIdx = rowOffset + nx;
          if (pixelOwner[nIdx] == 0 && rgba[nIdx * 4 + 3] > 0) {
            pixelOwner[nIdx] = group;
            queue[tail++] = nIdx;
          }
        }
      }
    }

    // Preserve any isolated faint pixels (0 < alpha <= alphaThreshold) in residual group.
    for (int i = 0; i < totalPixels; i++) {
      if (pixelOwner[i] == 0 && rgba[i * 4 + 3] > 0) {
        pixelOwner[i] = residualGroupId;
      }
    }

    // Compute tight bounding boxes and visible pixel counts per group.
    final int maxGroupId = residualGroupId;
    final Int32List minXs = Int32List(maxGroupId + 1);
    final Int32List minYs = Int32List(maxGroupId + 1);
    final Int32List maxXs = Int32List(maxGroupId + 1);
    final Int32List maxYs = Int32List(maxGroupId + 1);
    final Int32List counts = Int32List(maxGroupId + 1);

    minXs.fillRange(0, maxGroupId + 1, width);
    minYs.fillRange(0, maxGroupId + 1, height);
    maxXs.fillRange(0, maxGroupId + 1, -1);
    maxYs.fillRange(0, maxGroupId + 1, -1);

    for (int y = 0; y < height; y++) {
      final int rowOffset = y * width;
      for (int x = 0; x < width; x++) {
        final int g = pixelOwner[rowOffset + x];
        if (g == 0) {
          continue;
        }
        counts[g]++;
        if (x < minXs[g]) minXs[g] = x;
        if (x > maxXs[g]) maxXs[g] = x;
        if (y < minYs[g]) minYs[g] = y;
        if (y > maxYs[g]) maxYs[g] = y;
      }
    }

    final List<int> activeRegularGroups = <int>[];
    for (int g = 1; g <= keptCount; g++) {
      if (counts[g] > 0) {
        activeRegularGroups.add(g);
      }
    }
    bool hasResidual = counts[residualGroupId] > 0;

    // Guarantee total parts never exceeds effectiveMaxParts even when tiny specks
    // create a residual layer alongside exactly effectiveMaxParts significant objects.
    while (hasResidual && activeRegularGroups.length + 1 > effectiveMaxParts) {
      int smallestIdx = 0;
      for (int i = 1; i < activeRegularGroups.length; i++) {
        if (counts[activeRegularGroups[i]] <
            counts[activeRegularGroups[smallestIdx]]) {
          smallestIdx = i;
        }
      }
      final int demotedGroup = activeRegularGroups.removeAt(smallestIdx);
      for (int y = minYs[demotedGroup]; y <= maxYs[demotedGroup]; y++) {
        final int rowOffset = y * width;
        for (int x = minXs[demotedGroup]; x <= maxXs[demotedGroup]; x++) {
          final int idx = rowOffset + x;
          if (pixelOwner[idx] == demotedGroup) {
            pixelOwner[idx] = residualGroupId;
          }
        }
      }
      counts[residualGroupId] += counts[demotedGroup];
      if (minXs[demotedGroup] < minXs[residualGroupId]) {
        minXs[residualGroupId] = minXs[demotedGroup];
      }
      if (maxXs[demotedGroup] > maxXs[residualGroupId]) {
        maxXs[residualGroupId] = maxXs[demotedGroup];
      }
      if (minYs[demotedGroup] < minYs[residualGroupId]) {
        minYs[residualGroupId] = minYs[demotedGroup];
      }
      if (maxYs[demotedGroup] > maxYs[residualGroupId]) {
        maxYs[residualGroupId] = maxYs[demotedGroup];
      }
      counts[demotedGroup] = 0;
      capped = true;
      hasResidual = counts[residualGroupId] > 0;
    }

    final int totalPartCount =
        activeRegularGroups.length + (hasResidual ? 1 : 0);
    if (totalPartCount < 2) {
      return RasterSplitResult(
        outcome: SplitOutcome.singleSolidSubject,
        parts: const <ExtractedRasterPart>[],
        sourceWidth: width,
        sourceHeight: height,
        message:
            'Only one connected subject was detected. Use Manual Cutout to isolate a region.',
      );
    }

    // Sort regular groups deterministically: top-to-bottom, left-to-right.
    activeRegularGroups.sort((int a, int b) {
      final int byY = minYs[a].compareTo(minYs[b]);
      if (byY != 0) return byY;
      final int byX = minXs[a].compareTo(minXs[b]);
      if (byX != 0) return byX;
      final int byH = (maxYs[b] - minYs[b]).compareTo(maxYs[a] - minYs[a]);
      if (byH != 0) return byH;
      return (maxXs[b] - minXs[b]).compareTo(maxXs[a] - minXs[a]);
    });

    final String trimmedBase =
        baseName.trim().isEmpty ? 'Object' : baseName.trim();
    final List<ExtractedRasterPart> parts = <ExtractedRasterPart>[];

    for (int i = 0; i < activeRegularGroups.length; i++) {
      final int g = activeRegularGroups[i];
      parts.add(
        _buildExtractedPart(
          rgba: rgba,
          width: width,
          height: height,
          pixelOwner: pixelOwner,
          targetGroup: g,
          minX: minXs[g],
          minY: minYs[g],
          maxX: maxXs[g],
          maxY: maxYs[g],
          visibleCount: counts[g],
          suggestedName: '$trimmedBase ${i + 1}',
          isResidual: false,
        ),
      );
    }

    if (hasResidual) {
      parts.add(
        _buildExtractedPart(
          rgba: rgba,
          width: width,
          height: height,
          pixelOwner: pixelOwner,
          targetGroup: residualGroupId,
          minX: minXs[residualGroupId],
          minY: minYs[residualGroupId],
          maxX: maxXs[residualGroupId],
          maxY: maxYs[residualGroupId],
          visibleCount: counts[residualGroupId],
          suggestedName: 'Details',
          isResidual: true,
        ),
      );
    }

    final String summary = capped
        ? 'Separated into ${parts.length} layers (smaller elements grouped into Details).'
        : 'Separated into ${parts.length} layers.';

    return RasterSplitResult(
      outcome: SplitOutcome.split,
      parts: List<ExtractedRasterPart>.unmodifiable(parts),
      sourceWidth: width,
      sourceHeight: height,
      message: summary,
    );
  }

  static Future<RasterSplitResult> splitDisconnectedAsync(
    Uint8List pngBytes, {
    int maxParts = maxExtractedLayers,
    int bridgeRadius = 2,
    String baseName = 'Object',
  }) {
    return compute<_SplitRequest, RasterSplitResult>(
      _splitDisconnectedWorker,
      _SplitRequest(
        pngBytes: pngBytes,
        maxParts: maxParts,
        bridgeRadius: bridgeRadius,
        baseName: baseName,
      ),
    );
  }

  static ManualCutoutResult cutoutRectSync(
    Uint8List pngBytes,
    Rect normalizedRect, {
    String liftedName = 'Cutout',
    String remainderName = 'Remainder',
  }) {
    final _DecodedRgbaResult decoded = _validateAndDecodePng(pngBytes);
    if (!decoded.ok) {
      return ManualCutoutResult(
        outcome: decoded.errorOutcome!,
        liftedPart: null,
        remainderPart: null,
        sourceWidth: decoded.width,
        sourceHeight: decoded.height,
        message: decoded.errorMessage!,
      );
    }

    final int width = decoded.width;
    final int height = decoded.height;
    final Uint8List rgba = decoded.rgba!;

    if (!normalizedRect.left.isFinite ||
        !normalizedRect.top.isFinite ||
        !normalizedRect.right.isFinite ||
        !normalizedRect.bottom.isFinite) {
      return ManualCutoutResult(
        outcome: SplitOutcome.emptySelection,
        liftedPart: null,
        remainderPart: null,
        sourceWidth: width,
        sourceHeight: height,
        message: 'Selection rectangle is invalid.',
      );
    }

    final double left = math
        .min(normalizedRect.left, normalizedRect.right)
        .clamp(0.0, 1.0)
        .toDouble();
    final double right = math
        .max(normalizedRect.left, normalizedRect.right)
        .clamp(0.0, 1.0)
        .toDouble();
    final double top = math
        .min(normalizedRect.top, normalizedRect.bottom)
        .clamp(0.0, 1.0)
        .toDouble();
    final double bottom = math
        .max(normalizedRect.top, normalizedRect.bottom)
        .clamp(0.0, 1.0)
        .toDouble();

    if (right <= left || bottom <= top) {
      return ManualCutoutResult(
        outcome: SplitOutcome.emptySelection,
        liftedPart: null,
        remainderPart: null,
        sourceWidth: width,
        sourceHeight: height,
        message: 'Draw a rectangle selection before applying cutout.',
      );
    }

    final double pxLeft = left * width;
    final double pxRight = right * width;
    final double pxTop = top * height;
    final double pxBottom = bottom * height;

    final int totalPixels = width * height;
    final Int32List pixelOwner = Int32List(totalPixels);

    int liftedMinX = width;
    int liftedMinY = height;
    int liftedMaxX = -1;
    int liftedMaxY = -1;
    int liftedCount = 0;

    int remMinX = width;
    int remMinY = height;
    int remMaxX = -1;
    int remMaxY = -1;
    int remCount = 0;

    for (int y = 0; y < height; y++) {
      final double py = y + 0.5;
      final bool yInside = py >= pxTop && py <= pxBottom;
      final int rowOffset = y * width;
      for (int x = 0; x < width; x++) {
        final int idx = rowOffset + x;
        if (rgba[idx * 4 + 3] == 0) {
          continue;
        }
        final double px = x + 0.5;
        if (yInside && px >= pxLeft && px <= pxRight) {
          pixelOwner[idx] = 1;
          liftedCount++;
          if (x < liftedMinX) liftedMinX = x;
          if (x > liftedMaxX) liftedMaxX = x;
          if (y < liftedMinY) liftedMinY = y;
          if (y > liftedMaxY) liftedMaxY = y;
        } else {
          pixelOwner[idx] = 2;
          remCount++;
          if (x < remMinX) remMinX = x;
          if (x > remMaxX) remMaxX = x;
          if (y < remMinY) remMinY = y;
          if (y > remMaxY) remMaxY = y;
        }
      }
    }

    if (liftedCount == 0) {
      return ManualCutoutResult(
        outcome: SplitOutcome.emptySelection,
        liftedPart: null,
        remainderPart: null,
        sourceWidth: width,
        sourceHeight: height,
        message: 'No visible pixels were found inside the selection.',
      );
    }

    final ExtractedRasterPart liftedPart = _buildExtractedPart(
      rgba: rgba,
      width: width,
      height: height,
      pixelOwner: pixelOwner,
      targetGroup: 1,
      minX: liftedMinX,
      minY: liftedMinY,
      maxX: liftedMaxX,
      maxY: liftedMaxY,
      visibleCount: liftedCount,
      suggestedName: liftedName.trim().isEmpty ? 'Cutout' : liftedName.trim(),
      isResidual: false,
    );

    final ExtractedRasterPart? remainderPart = remCount > 0
        ? _buildExtractedPart(
            rgba: rgba,
            width: width,
            height: height,
            pixelOwner: pixelOwner,
            targetGroup: 2,
            minX: remMinX,
            minY: remMinY,
            maxX: remMaxX,
            maxY: remMaxY,
            visibleCount: remCount,
            suggestedName: remainderName.trim().isEmpty
                ? 'Remainder'
                : remainderName.trim(),
            isResidual: false,
          )
        : null;

    return ManualCutoutResult(
      outcome: SplitOutcome.split,
      liftedPart: liftedPart,
      remainderPart: remainderPart,
      sourceWidth: width,
      sourceHeight: height,
      message: remainderPart != null
          ? 'Cutout lifted into a new layer with remainder preserved.'
          : 'All visible pixels were lifted into the cutout layer.',
    );
  }

  static Future<ManualCutoutResult> cutoutRectAsync(
    Uint8List pngBytes,
    Rect normalizedRect, {
    String liftedName = 'Cutout',
    String remainderName = 'Remainder',
  }) {
    return compute<_RectCutoutRequest, ManualCutoutResult>(
      _cutoutRectWorker,
      _RectCutoutRequest(
        pngBytes: pngBytes,
        normalizedRect: normalizedRect,
        liftedName: liftedName,
        remainderName: remainderName,
      ),
    );
  }

  static ManualCutoutResult cutoutLassoSync(
    Uint8List pngBytes,
    List<Offset> normalizedPolygon, {
    String liftedName = 'Cutout',
    String remainderName = 'Remainder',
  }) {
    final _DecodedRgbaResult decoded = _validateAndDecodePng(pngBytes);
    if (!decoded.ok) {
      return ManualCutoutResult(
        outcome: decoded.errorOutcome!,
        liftedPart: null,
        remainderPart: null,
        sourceWidth: decoded.width,
        sourceHeight: decoded.height,
        message: decoded.errorMessage!,
      );
    }

    final int width = decoded.width;
    final int height = decoded.height;
    final Uint8List rgba = decoded.rgba!;

    if (normalizedPolygon.length < 3) {
      return ManualCutoutResult(
        outcome: SplitOutcome.emptySelection,
        liftedPart: null,
        remainderPart: null,
        sourceWidth: width,
        sourceHeight: height,
        message: 'Lasso selection requires at least 3 points.',
      );
    }

    final int vertexCount = normalizedPolygon.length;
    final Float64List vx = Float64List(vertexCount);
    final Float64List vy = Float64List(vertexCount);

    double polyMinX = width.toDouble();
    double polyMaxX = 0.0;
    double polyMinY = height.toDouble();
    double polyMaxY = 0.0;

    for (int i = 0; i < vertexCount; i++) {
      final Offset pt = normalizedPolygon[i];
      if (!pt.dx.isFinite || !pt.dy.isFinite) {
        return ManualCutoutResult(
          outcome: SplitOutcome.emptySelection,
          liftedPart: null,
          remainderPart: null,
          sourceWidth: width,
          sourceHeight: height,
          message: 'Lasso selection contains invalid coordinates.',
        );
      }
      final double x = pt.dx.clamp(0.0, 1.0).toDouble() * width;
      final double y = pt.dy.clamp(0.0, 1.0).toDouble() * height;
      vx[i] = x;
      vy[i] = y;
      if (x < polyMinX) polyMinX = x;
      if (x > polyMaxX) polyMaxX = x;
      if (y < polyMinY) polyMinY = y;
      if (y > polyMaxY) polyMaxY = y;
    }

    if (polyMaxX <= polyMinX || polyMaxY <= polyMinY) {
      return ManualCutoutResult(
        outcome: SplitOutcome.emptySelection,
        liftedPart: null,
        remainderPart: null,
        sourceWidth: width,
        sourceHeight: height,
        message: 'Lasso selection area is empty.',
      );
    }

    final int totalPixels = width * height;
    final Int32List pixelOwner = Int32List(totalPixels);

    int liftedMinX = width;
    int liftedMinY = height;
    int liftedMaxX = -1;
    int liftedMaxY = -1;
    int liftedCount = 0;

    int remMinX = width;
    int remMinY = height;
    int remMaxX = -1;
    int remMaxY = -1;
    int remCount = 0;

    for (int y = 0; y < height; y++) {
      final double py = y + 0.5;
      final bool yInBbox = py >= polyMinY && py <= polyMaxY;
      final int rowOffset = y * width;
      for (int x = 0; x < width; x++) {
        final int idx = rowOffset + x;
        if (rgba[idx * 4 + 3] == 0) {
          continue;
        }
        final double px = x + 0.5;
        final bool inside = yInBbox &&
            px >= polyMinX &&
            px <= polyMaxX &&
            _pointInPolygon(px, py, vx, vy, vertexCount);

        if (inside) {
          pixelOwner[idx] = 1;
          liftedCount++;
          if (x < liftedMinX) liftedMinX = x;
          if (x > liftedMaxX) liftedMaxX = x;
          if (y < liftedMinY) liftedMinY = y;
          if (y > liftedMaxY) liftedMaxY = y;
        } else {
          pixelOwner[idx] = 2;
          remCount++;
          if (x < remMinX) remMinX = x;
          if (x > remMaxX) remMaxX = x;
          if (y < remMinY) remMinY = y;
          if (y > remMaxY) remMaxY = y;
        }
      }
    }

    if (liftedCount == 0) {
      return ManualCutoutResult(
        outcome: SplitOutcome.emptySelection,
        liftedPart: null,
        remainderPart: null,
        sourceWidth: width,
        sourceHeight: height,
        message: 'No visible pixels were found inside the lasso selection.',
      );
    }

    final ExtractedRasterPart liftedPart = _buildExtractedPart(
      rgba: rgba,
      width: width,
      height: height,
      pixelOwner: pixelOwner,
      targetGroup: 1,
      minX: liftedMinX,
      minY: liftedMinY,
      maxX: liftedMaxX,
      maxY: liftedMaxY,
      visibleCount: liftedCount,
      suggestedName: liftedName.trim().isEmpty ? 'Cutout' : liftedName.trim(),
      isResidual: false,
    );

    final ExtractedRasterPart? remainderPart = remCount > 0
        ? _buildExtractedPart(
            rgba: rgba,
            width: width,
            height: height,
            pixelOwner: pixelOwner,
            targetGroup: 2,
            minX: remMinX,
            minY: remMinY,
            maxX: remMaxX,
            maxY: remMaxY,
            visibleCount: remCount,
            suggestedName: remainderName.trim().isEmpty
                ? 'Remainder'
                : remainderName.trim(),
            isResidual: false,
          )
        : null;

    return ManualCutoutResult(
      outcome: SplitOutcome.split,
      liftedPart: liftedPart,
      remainderPart: remainderPart,
      sourceWidth: width,
      sourceHeight: height,
      message: remainderPart != null
          ? 'Lasso cutout lifted into a new layer with remainder preserved.'
          : 'All visible pixels were lifted into the lasso cutout layer.',
    );
  }

  static Future<ManualCutoutResult> cutoutLassoAsync(
    Uint8List pngBytes,
    List<Offset> normalizedPolygon, {
    String liftedName = 'Cutout',
    String remainderName = 'Remainder',
  }) {
    return compute<_LassoCutoutRequest, ManualCutoutResult>(
      _cutoutLassoWorker,
      _LassoCutoutRequest(
        pngBytes: pngBytes,
        normalizedPolygon: normalizedPolygon,
        liftedName: liftedName,
        remainderName: remainderName,
      ),
    );
  }

  static _DecodedRgbaResult _validateAndDecodePng(Uint8List pngBytes) {
    if (pngBytes.length < 24) {
      return const _DecodedRgbaResult.error(
        outcome: SplitOutcome.invalidImage,
        message: 'Image data is too small to be a valid PNG.',
      );
    }

    for (int i = 0; i < _pngSignature.length; i++) {
      if (pngBytes[i] != _pngSignature[i]) {
        return const _DecodedRgbaResult.error(
          outcome: SplitOutcome.invalidImage,
          message:
              'Local layer splitting supports PNG layers. Use a PNG image to split objects or cut out regions.',
        );
      }
    }

    if (pngBytes.length > maxInputPngBytes) {
      return const _DecodedRgbaResult.error(
        outcome: SplitOutcome.oversizedImage,
        message: 'PNG exceeds the 8 MiB maximum size for local splitting.',
      );
    }

    // Verify IHDR chunk header at bytes 12..15 ('I', 'H', 'D', 'R').
    if (pngBytes[12] != 0x49 ||
        pngBytes[13] != 0x48 ||
        pngBytes[14] != 0x44 ||
        pngBytes[15] != 0x52) {
      return const _DecodedRgbaResult.error(
        outcome: SplitOutcome.invalidImage,
        message: 'PNG header is malformed (missing IHDR chunk).',
      );
    }

    // Inspect IHDR dimensions BEFORE full decode to prevent decompression bombs.
    final ByteData ihdrData = ByteData.sublistView(pngBytes, 16, 24);
    final int headerWidth = ihdrData.getUint32(0, Endian.big);
    final int headerHeight = ihdrData.getUint32(4, Endian.big);

    if (headerWidth == 0 || headerHeight == 0) {
      return const _DecodedRgbaResult.error(
        outcome: SplitOutcome.invalidImage,
        message: 'PNG has zero width or height.',
      );
    }

    if (headerWidth > maxDecodedWidth ||
        headerHeight > maxDecodedHeight ||
        headerWidth * headerHeight > maxDecodedPixels) {
      return _DecodedRgbaResult.error(
        outcome: SplitOutcome.oversizedImage,
        width: headerWidth,
        height: headerHeight,
        message:
            'Image dimensions (${headerWidth}x$headerHeight) exceed the ${maxDecodedWidth}x$maxDecodedHeight limit.',
      );
    }

    img.Image? decoded = _tryDecodePng(pngBytes);
    if ((decoded == null || decoded.width <= 0 || decoded.height <= 0) &&
        kIsWeb) {
      final Uint8List? normalized = normalizeStoredBlockPngForWeb(pngBytes);
      if (normalized != null) {
        decoded = _tryDecodePng(normalized);
      }
    }

    if (decoded == null || decoded.width <= 0 || decoded.height <= 0) {
      return const _DecodedRgbaResult.error(
        outcome: SplitOutcome.invalidImage,
        message: 'Unable to decode PNG image data.',
      );
    }

    final int width = decoded.width;
    final int height = decoded.height;
    if (width > maxDecodedWidth ||
        height > maxDecodedHeight ||
        width * height > maxDecodedPixels) {
      return _DecodedRgbaResult.error(
        outcome: SplitOutcome.oversizedImage,
        width: width,
        height: height,
        message:
            'Decoded image (${width}x$height) exceeds the ${maxDecodedWidth}x$maxDecodedHeight limit.',
      );
    }

    final Uint8List rgba = Uint8List(width * height * 4);
    final bool isUint8 = decoded.format == img.Format.uint8;
    int offset = 0;

    for (int y = 0; y < height; y++) {
      for (int x = 0; x < width; x++) {
        final img.Pixel pixel = decoded.getPixel(x, y);
        if (isUint8) {
          rgba[offset] = pixel.r.toInt().clamp(0, 255).toInt();
          rgba[offset + 1] = pixel.g.toInt().clamp(0, 255).toInt();
          rgba[offset + 2] = pixel.b.toInt().clamp(0, 255).toInt();
          rgba[offset + 3] = pixel.a.toInt().clamp(0, 255).toInt();
        } else {
          rgba[offset] =
              (pixel.rNormalized * 255).round().clamp(0, 255).toInt();
          rgba[offset + 1] =
              (pixel.gNormalized * 255).round().clamp(0, 255).toInt();
          rgba[offset + 2] =
              (pixel.bNormalized * 255).round().clamp(0, 255).toInt();
          rgba[offset + 3] =
              (pixel.aNormalized * 255).round().clamp(0, 255).toInt();
        }
        offset += 4;
      }
    }

    return _DecodedRgbaResult.success(
      width: width,
      height: height,
      rgba: rgba,
    );
  }

  static img.Image? _tryDecodePng(Uint8List pngBytes) {
    try {
      return img.decodePng(pngBytes);
    } catch (_) {
      return null;
    }
  }

  /// Rechunks valid store-only DEFLATE PNGs containing uncompressed stored
  /// blocks larger than 8192 bytes into <= 4096-byte stored blocks.
  ///
  /// On Flutter Web, `image` + `archive` can truncate uncompressed DEFLATE
  /// stored blocks exceeding 8192 bytes. Returns `null` when normalization is
  /// unnecessary (no stored block > 8192 bytes, or compressed DEFLATE blocks)
  /// or when any PNG/Zlib/DEFLATE/CRC-32/Adler-32 validation check fails.
  @visibleForTesting
  static Uint8List? normalizeStoredBlockPngForWeb(Uint8List pngBytes) {
    if (pngBytes.length < 33 || pngBytes.length > maxInputPngBytes) {
      return null;
    }

    for (int i = 0; i < _pngSignature.length; i++) {
      if (pngBytes[i] != _pngSignature[i]) {
        return null;
      }
    }

    final ByteData view = ByteData.sublistView(pngBytes);
    final List<_PngChunkSlice> beforeIdatChunks = <_PngChunkSlice>[];
    final List<_PngChunkSlice> afterIdatChunks = <_PngChunkSlice>[];
    final BytesBuilder idatBuilder = BytesBuilder(copy: false);

    int pos = _pngSignature.length;
    int chunkCount = 0;
    bool seenIhdr = false;
    bool seenIdat = false;
    bool idatClosed = false;
    bool seenIend = false;
    int width = 0;
    int height = 0;
    int totalIdatBytes = 0;

    while (pos < pngBytes.length) {
      if (seenIend) {
        return null;
      }
      chunkCount++;
      if (chunkCount > _maxPngChunks) {
        return null;
      }
      if (pngBytes.length - pos < 12) {
        return null;
      }

      final int chunkLength = view.getUint32(pos, Endian.big);
      if (chunkLength > 0x7FFFFFFF ||
          chunkLength > pngBytes.length - pos - 12) {
        return null;
      }

      final int typeStart = pos + 4;
      final int dataStart = pos + 8;
      final int dataEnd = dataStart + chunkLength;
      final int crcOffset = dataEnd;
      final int chunkEnd = crcOffset + 4;

      final int storedCrc = view.getUint32(crcOffset, Endian.big);
      final int computedCrc = _computeCrc32(pngBytes, typeStart, dataEnd);
      if (computedCrc != storedCrc) {
        return null;
      }

      final int chunkTag = view.getUint32(typeStart, Endian.big);
      if (chunkCount == 1) {
        if (chunkTag != _tagIhdr || chunkLength != 13) {
          return null;
        }
        width = view.getUint32(dataStart, Endian.big);
        height = view.getUint32(dataStart + 4, Endian.big);
        if (width <= 0 ||
            height <= 0 ||
            width > maxDecodedWidth ||
            height > maxDecodedHeight ||
            width * height > maxDecodedPixels) {
          return null;
        }
        final int bitDepth = pngBytes[dataStart + 8];
        final int colorType = pngBytes[dataStart + 9];
        final int compression = pngBytes[dataStart + 10];
        final int filter = pngBytes[dataStart + 11];
        final int interlace = pngBytes[dataStart + 12];
        if (!_isValidPngColorAndBitDepth(colorType, bitDepth) ||
            compression != 0 ||
            filter != 0 ||
            (interlace != 0 && interlace != 1)) {
          return null;
        }
        seenIhdr = true;
        beforeIdatChunks.add(_PngChunkSlice(pos, chunkEnd));
      } else {
        if (chunkTag == _tagIhdr) {
          return null;
        }
        if (chunkTag == _tagIdat) {
          if (idatClosed) {
            return null;
          }
          seenIdat = true;
          totalIdatBytes += chunkLength;
          if (totalIdatBytes > maxInputPngBytes) {
            return null;
          }
          if (chunkLength > 0) {
            idatBuilder.add(Uint8List.sublistView(pngBytes, dataStart, dataEnd));
          }
        } else {
          if (seenIdat) {
            idatClosed = true;
          }
          if (chunkTag == _tagIend) {
            if (chunkLength != 0) {
              return null;
            }
            seenIend = true;
          }
          final _PngChunkSlice slice = _PngChunkSlice(pos, chunkEnd);
          if (seenIdat) {
            afterIdatChunks.add(slice);
          } else {
            beforeIdatChunks.add(slice);
          }
        }
      }

      pos = chunkEnd;
    }

    if (!seenIhdr || !seenIdat || !seenIend || pos != pngBytes.length) {
      return null;
    }

    final Uint8List idat = idatBuilder.takeBytes();
    if (idat.length < 6 || idat.length > maxInputPngBytes) {
      return null;
    }

    // Validate Zlib header (RFC 1950).
    final int cmf = idat[0];
    final int flg = idat[1];
    if ((cmf & 0x0F) != 8) {
      return null;
    }
    if ((cmf >> 4) > 7) {
      return null;
    }
    if (((cmf << 8) | flg) % 31 != 0) {
      return null;
    }
    if ((flg & 0x20) != 0) {
      return null;
    }

    final ByteData idatView = ByteData.sublistView(idat);
    final int deflateEnd = idat.length - 4;
    final int expectedAdler = idatView.getUint32(deflateEnd, Endian.big);

    // Upper bound on raw stored scanline bytes (up to 16-bit RGBA + Adam7).
    final int maxRawBytes = math.min(
      maxInputPngBytes,
      width * height * 8 + height * 7,
    );

    final BytesBuilder rechunked = BytesBuilder();
    rechunked.addByte(cmf);
    rechunked.addByte(flg);

    int dPos = 2;
    bool seenFinalBlock = false;
    bool hasOversizedStoredBlock = false;
    int totalRawBytes = 0;
    int s1 = 1;
    int s2 = 0;

    while (dPos < deflateEnd) {
      if (seenFinalBlock) {
        return null;
      }
      final int header = idat[dPos];
      final bool isFinal = (header & 0x01) != 0;
      final int bType = (header >> 1) & 0x03;
      if (bType != 0 || (header >> 3) != 0) {
        return null;
      }
      if (deflateEnd - dPos < 5) {
        return null;
      }

      final int len = idat[dPos + 1] | (idat[dPos + 2] << 8);
      final int nlen = idat[dPos + 3] | (idat[dPos + 4] << 8);
      if ((len ^ 0xFFFF) != nlen) {
        return null;
      }

      final int payloadStart = dPos + 5;
      final int payloadEnd = payloadStart + len;
      if (payloadEnd > deflateEnd) {
        return null;
      }

      totalRawBytes += len;
      if (totalRawBytes > maxRawBytes) {
        return null;
      }
      if (len > _webMaxSafeStoredBlockBytes) {
        hasOversizedStoredBlock = true;
      }

      for (int i = payloadStart; i < payloadEnd; i++) {
        s1 += idat[i];
        if (s1 >= 65521) {
          s1 -= 65521;
        }
        s2 += s1;
        if (s2 >= 65521) {
          s2 -= 65521;
        }
      }

      if (len == 0) {
        rechunked.addByte(isFinal ? 0x01 : 0x00);
        rechunked.add(const <int>[0x00, 0x00, 0xFF, 0xFF]);
      } else {
        int sliceOffset = payloadStart;
        while (sliceOffset < payloadEnd) {
          final int remaining = payloadEnd - sliceOffset;
          final int sliceLen = remaining > _normalizedStoredBlockBytes
              ? _normalizedStoredBlockBytes
              : remaining;
          final bool isLastSlice = (sliceOffset + sliceLen) == payloadEnd;
          final bool subFinal = isFinal && isLastSlice;
          final int subNlen = sliceLen ^ 0xFFFF;

          rechunked.addByte(subFinal ? 0x01 : 0x00);
          rechunked.addByte(sliceLen & 0xFF);
          rechunked.addByte((sliceLen >> 8) & 0xFF);
          rechunked.addByte(subNlen & 0xFF);
          rechunked.addByte((subNlen >> 8) & 0xFF);
          rechunked.add(
            Uint8List.sublistView(idat, sliceOffset, sliceOffset + sliceLen),
          );
          sliceOffset += sliceLen;
        }
      }

      if (isFinal) {
        seenFinalBlock = true;
      }
      dPos = payloadEnd;
    }

    if (!seenFinalBlock || dPos != deflateEnd) {
      return null;
    }

    final int computedAdler = ((s2 << 16) | s1) & 0xFFFFFFFF;
    if (computedAdler != expectedAdler) {
      return null;
    }

    if (!hasOversizedStoredBlock) {
      return null;
    }

    rechunked.add(Uint8List.sublistView(idat, deflateEnd, idat.length));
    final Uint8List newIdatPayload = rechunked.takeBytes();

    int totalOutBytes = _pngSignature.length + 12 + newIdatPayload.length;
    for (final _PngChunkSlice slice in beforeIdatChunks) {
      totalOutBytes += slice.length;
    }
    for (final _PngChunkSlice slice in afterIdatChunks) {
      totalOutBytes += slice.length;
    }
    if (totalOutBytes > _maxNormalizedOutputBytes) {
      return null;
    }

    final Uint8List out = Uint8List(totalOutBytes);
    final ByteData outView = ByteData.sublistView(out);
    int outPos = 0;

    out.setRange(0, _pngSignature.length, _pngSignature);
    outPos += _pngSignature.length;

    for (final _PngChunkSlice slice in beforeIdatChunks) {
      out.setRange(outPos, outPos + slice.length, pngBytes, slice.start);
      outPos += slice.length;
    }

    outView.setUint32(outPos, newIdatPayload.length, Endian.big);
    final int newTypeStart = outPos + 4;
    out[newTypeStart] = 0x49; // 'I'
    out[newTypeStart + 1] = 0x44; // 'D'
    out[newTypeStart + 2] = 0x41; // 'A'
    out[newTypeStart + 3] = 0x54; // 'T'
    final int newDataStart = outPos + 8;
    final int newDataEnd = newDataStart + newIdatPayload.length;
    out.setRange(newDataStart, newDataEnd, newIdatPayload);
    final int newIdatCrc = _computeCrc32(out, newTypeStart, newDataEnd);
    outView.setUint32(newDataEnd, newIdatCrc, Endian.big);
    outPos = newDataEnd + 4;

    for (final _PngChunkSlice slice in afterIdatChunks) {
      out.setRange(outPos, outPos + slice.length, pngBytes, slice.start);
      outPos += slice.length;
    }

    return out;
  }

  static bool _isValidPngColorAndBitDepth(int colorType, int bitDepth) {
    switch (colorType) {
      case 0:
        return bitDepth == 1 ||
            bitDepth == 2 ||
            bitDepth == 4 ||
            bitDepth == 8 ||
            bitDepth == 16;
      case 2:
      case 4:
      case 6:
        return bitDepth == 8 || bitDepth == 16;
      case 3:
        return bitDepth == 1 ||
            bitDepth == 2 ||
            bitDepth == 4 ||
            bitDepth == 8;
      default:
        return false;
    }
  }

  static Uint32List _buildCrc32Table() {
    final Uint32List table = Uint32List(256);
    for (int n = 0; n < 256; n++) {
      int c = n;
      for (int k = 0; k < 8; k++) {
        c = (c & 1) != 0 ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
      }
      table[n] = c & 0xFFFFFFFF;
    }
    return table;
  }

  static int _computeCrc32(Uint8List bytes, int start, int end) {
    int crc = 0xFFFFFFFF;
    for (int i = start; i < end; i++) {
      crc = _crc32Table[(crc ^ bytes[i]) & 0xFF] ^ (crc >>> 8);
    }
    return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
  }

  static Uint8List _dilateMaskSeparable(
    Uint8List mask,
    int width,
    int height,
    int radius,
  ) {
    final int total = width * height;
    final Uint8List horiz = Uint8List(total);
    final Uint8List out = Uint8List(total);

    // Horizontal pass.
    for (int y = 0; y < height; y++) {
      final int row = y * width;
      int sum = 0;
      final int initEnd = math.min(width - 1, radius);
      for (int x = 0; x <= initEnd; x++) {
        sum += mask[row + x];
      }
      for (int x = 0; x < width; x++) {
        if (sum > 0) {
          horiz[row + x] = 1;
        }
        final int removeIdx = x - radius;
        if (removeIdx >= 0) {
          sum -= mask[row + removeIdx];
        }
        final int addIdx = x + radius + 1;
        if (addIdx < width) {
          sum += mask[row + addIdx];
        }
      }
    }

    // Vertical pass.
    for (int x = 0; x < width; x++) {
      int sum = 0;
      final int initEnd = math.min(height - 1, radius);
      for (int y = 0; y <= initEnd; y++) {
        sum += horiz[y * width + x];
      }
      for (int y = 0; y < height; y++) {
        if (sum > 0) {
          out[y * width + x] = 1;
        }
        final int removeRow = y - radius;
        if (removeRow >= 0) {
          sum -= horiz[removeRow * width + x];
        }
        final int addRow = y + radius + 1;
        if (addRow < height) {
          sum += horiz[addRow * width + x];
        }
      }
    }

    return out;
  }

  static ExtractedRasterPart _buildExtractedPart({
    required Uint8List rgba,
    required int width,
    required int height,
    required Int32List pixelOwner,
    required int targetGroup,
    required int minX,
    required int minY,
    required int maxX,
    required int maxY,
    required int visibleCount,
    required String suggestedName,
    required bool isResidual,
  }) {
    final int partWidth = maxX - minX + 1;
    final int partHeight = maxY - minY + 1;
    final img.Image partImage = img.Image(
      width: partWidth,
      height: partHeight,
      numChannels: 4,
    );

    for (int y = minY; y <= maxY; y++) {
      final int rowOffset = y * width;
      final int dstY = y - minY;
      for (int x = minX; x <= maxX; x++) {
        final int idx = rowOffset + x;
        if (pixelOwner[idx] != targetGroup) {
          continue;
        }
        final int p = idx * 4;
        partImage.setPixelRgba(
          x - minX,
          dstY,
          rgba[p],
          rgba[p + 1],
          rgba[p + 2],
          rgba[p + 3],
        );
      }
    }

    final Uint8List encoded = img.encodePng(partImage);
    return ExtractedRasterPart(
      pngBytes: encoded,
      pngBase64: base64Encode(encoded),
      suggestedName: suggestedName,
      pixelX: minX,
      pixelY: minY,
      pixelWidth: partWidth,
      pixelHeight: partHeight,
      opaquePixelCount: visibleCount,
      normalizedBounds: Rect.fromLTWH(
        minX / width,
        minY / height,
        partWidth / width,
        partHeight / height,
      ),
      isResidual: isResidual,
    );
  }

  static bool _pointInPolygon(
    double px,
    double py,
    Float64List vx,
    Float64List vy,
    int count,
  ) {
    bool inside = false;
    int j = count - 1;
    for (int i = 0; i < count; i++) {
      final double xi = vx[i];
      final double yi = vy[i];
      final double xj = vx[j];
      final double yj = vy[j];
      final bool intersects = ((yi > py) != (yj > py)) &&
          (px < (xj - xi) * (py - yi) / (yj - yi) + xi);
      if (intersects) {
        inside = !inside;
      }
      j = i;
    }
    return inside;
  }
}

class _PngChunkSlice {
  const _PngChunkSlice(this.start, this.end);

  final int start;
  final int end;

  int get length => end - start;
}

class _DecodedRgbaResult {
  const _DecodedRgbaResult.success({
    required this.width,
    required this.height,
    required this.rgba,
  })  : ok = true,
        errorOutcome = null,
        errorMessage = null;

  const _DecodedRgbaResult.error({
    required SplitOutcome outcome,
    required String message,
    this.width = 0,
    this.height = 0,
  })  : ok = false,
        rgba = null,
        errorOutcome = outcome,
        errorMessage = message;

  final bool ok;
  final int width;
  final int height;
  final Uint8List? rgba;
  final SplitOutcome? errorOutcome;
  final String? errorMessage;
}

class _SplitRequest {
  const _SplitRequest({
    required this.pngBytes,
    required this.maxParts,
    required this.bridgeRadius,
    required this.baseName,
  });

  final Uint8List pngBytes;
  final int maxParts;
  final int bridgeRadius;
  final String baseName;
}

class _RectCutoutRequest {
  const _RectCutoutRequest({
    required this.pngBytes,
    required this.normalizedRect,
    required this.liftedName,
    required this.remainderName,
  });

  final Uint8List pngBytes;
  final Rect normalizedRect;
  final String liftedName;
  final String remainderName;
}

class _LassoCutoutRequest {
  const _LassoCutoutRequest({
    required this.pngBytes,
    required this.normalizedPolygon,
    required this.liftedName,
    required this.remainderName,
  });

  final Uint8List pngBytes;
  final List<Offset> normalizedPolygon;
  final String liftedName;
  final String remainderName;
}

RasterSplitResult _splitDisconnectedWorker(_SplitRequest request) {
  return RasterLayerSplitter.splitDisconnectedSync(
    request.pngBytes,
    maxParts: request.maxParts,
    bridgeRadius: request.bridgeRadius,
    baseName: request.baseName,
  );
}

ManualCutoutResult _cutoutRectWorker(_RectCutoutRequest request) {
  return RasterLayerSplitter.cutoutRectSync(
    request.pngBytes,
    request.normalizedRect,
    liftedName: request.liftedName,
    remainderName: request.remainderName,
  );
}

ManualCutoutResult _cutoutLassoWorker(_LassoCutoutRequest request) {
  return RasterLayerSplitter.cutoutLassoSync(
    request.pngBytes,
    request.normalizedPolygon,
    liftedName: request.liftedName,
    remainderName: request.remainderName,
  );
}
