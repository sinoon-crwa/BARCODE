import 'dart:io';
import 'dart:math' as math;

import 'package:image/image.dart' as img;

import 'ocr_service.dart';

/// "자세히 읽기"용 도우미.
///
/// 한 번 읽어서 바코드가 정확히 맞지 않으면, 찍은 고해상도 사진에서
/// 코드가 있을 만한 부분만 잘라내 크게 키우고(작은 글자를 크게), 흑백으로
/// 바꿔 대비를 높인 뒤(흐린 인쇄를 진하게) 다시 읽습니다. 구겨지거나 둥근
/// 라벨에서 글자가 작고 찌그러져 틀리는 경우에 효과가 있습니다.

/// 처음 읽은 결과에서 "코드처럼 보이는" 줄의 위치를 고릅니다.
/// 영문과 숫자가 섞인 5글자 이상 덩어리가 있는 줄만 고르고(전화번호, 날짜,
/// 세탁 표시 같은 줄은 제외), 가장 긴 덩어리가 있는 줄부터 [maxLines]개.
/// 반환값: 각 줄의 [left, top, width, height] (사진 픽셀 단위).
List<List<double>> pickCodeLineRects(List<OcrLine> lines, {int maxLines = 2}) {
  final runPattern = RegExp(r'[A-Za-z0-9\-]{5,}');
  final digit = RegExp(r'[0-9]');
  final letter = RegExp(r'[A-Za-z]');

  final scored = <MapEntry<OcrLine, int>>[];
  for (final line in lines) {
    if (line.width <= 0 || line.height <= 0) continue;
    var best = 0;
    for (final m in runPattern.allMatches(line.text)) {
      final run = m.group(0)!;
      if (digit.hasMatch(run) && letter.hasMatch(run) && run.length > best) {
        best = run.length;
      }
    }
    if (best > 0) scored.add(MapEntry(line, best));
  }
  scored.sort((a, b) => b.value.compareTo(a.value));
  return scored
      .take(maxLines)
      .map((e) => <double>[e.key.left, e.key.top, e.key.width, e.key.height])
      .toList();
}

/// 사진 한 장에서 다시 읽을 조각 이미지들을 만들어 파일로 저장하고, 그 경로들을
/// 반환합니다. 사진을 푸는 작업이 무거워서 화면이 멈추지 않도록 별도
/// 작업(isolate)에서 돌리는 것을 전제로 합니다(`compute`로 호출).
///
/// [args]:
/// - `path`: 찍은 사진 파일 경로
/// - `outDir`: 조각 이미지를 저장할 폴더
/// - `rects`: [pickCodeLineRects]로 고른 줄 위치들
/// - `rotate`: true면 사진 전체를 90도/270도 돌린 것도 만듭니다(옆으로 누운 라벨)
Future<List<String>> makeRecognitionCrops(Map<String, dynamic> args) async {
  final path = args['path'] as String;
  final outDir = args['outDir'] as String;
  final rects = (args['rects'] as List)
      .map((e) => (e as List).map((v) => (v as num).toDouble()).toList())
      .toList();

  final bytes = await File(path).readAsBytes();
  final decoded = img.decodeJpg(bytes);
  if (decoded == null) return const <String>[];

  // 사진 방향 정보(EXIF)가 있으면 실제로 돌려서, 글자 인식기가 본 방향과 맞춥니다.
  final orientation = decoded.exif.imageIfd.orientation;
  final photo = (orientation == null || orientation == 1)
      ? decoded
      : img.bakeOrientation(decoded);
  final w = photo.width;
  final h = photo.height;

  final outputs = <String>[];
  var index = 0;

  Future<void> save(img.Image image) async {
    final out =
        '$outDir/sinoon_crop_${DateTime.now().microsecondsSinceEpoch}_${index++}.jpg';
    await File(out).writeAsBytes(img.encodeJpg(image, quality: 95));
    outputs.add(out);
  }

  // 흑백 + 대비 늘리기(흐리거나 번진 인쇄를 또렷하게)
  img.Image enhance(img.Image src) =>
      img.normalize(img.grayscale(img.Image.from(src)), min: 0, max: 255);

  // 1) 코드가 있던 줄: 위아래·좌우로 여유를 두고 잘라서, 글자 높이가
  //    충분히 커지도록(줄 높이 약 90픽셀) 키웁니다.
  for (final r in rects) {
    final left = r[0], top = r[1], rw = r[2], rh = r[3];
    // 위치가 사진 크기와 맞지 않으면(기기별 좌표 차이) 건너뜁니다.
    if (rw <= 0 || rh <= 0 || left + rw > w * 1.05 || top + rh > h * 1.05) {
      continue;
    }
    final marginX = math.max(rh * 1.2, w * 0.03);
    final marginY = rh * 0.9;
    final x0 = math.max(0.0, left - marginX);
    final y0 = math.max(0.0, top - marginY);
    final x1 = math.min(w.toDouble(), left + rw + marginX);
    final y1 = math.min(h.toDouble(), top + rh + marginY);
    final cropW = (x1 - x0).round();
    final cropH = (y1 - y0).round();
    if (cropW < 8 || cropH < 8) continue;

    var crop = img.copyCrop(
      photo,
      x: x0.round(),
      y: y0.round(),
      width: cropW,
      height: cropH,
    );
    var scale = (90 / rh).clamp(1.0, 3.0).toDouble();
    if (cropW * scale > 2400) scale = 2400 / cropW;
    if (scale > 1.05) {
      crop = img.copyResize(
        crop,
        width: (cropW * scale).round(),
        interpolation: img.Interpolation.cubic,
      );
    }
    await save(crop);
    await save(enhance(crop));
  }

  // 2) 화면 가운데 띠: 코드 줄을 못 찾았거나 줄 위치가 틀렸을 때를 대비해,
  //    사용자가 코드를 두는 화면 가운데 부분도 잘라서 한 번 더 읽습니다.
  {
    final x0 = (w * 0.06).round();
    final y0 = (h * 0.28).round();
    final cropW = (w * 0.88).round();
    final cropH = (h * 0.44).round();
    if (cropW >= 8 && cropH >= 8) {
      var crop = img.copyCrop(photo, x: x0, y: y0, width: cropW, height: cropH);
      var scale = 1.6;
      if (cropW * scale > 2600) scale = 2600 / cropW;
      if (scale > 1.05) {
        crop = img.copyResize(
          crop,
          width: (cropW * scale).round(),
          interpolation: img.Interpolation.cubic,
        );
      }
      await save(enhance(crop));
    }
  }

  // 3) 옆으로 누운 라벨: 품번 같은 글자를 전혀 못 찾았을 때만, 사진 전체를
  //    90도/270도 돌려서도 읽어봅니다(라벨을 가로로 들고 찍은 경우).
  if (args['rotate'] == true) {
    var small = photo;
    if (math.max(w, h) > 2400) {
      small = w >= h
          ? img.copyResize(photo, width: 2400)
          : img.copyResize(photo, height: 2400);
    }
    for (final angle in const [90, 270]) {
      await save(img.copyRotate(small, angle: angle));
    }
  }

  return outputs;
}

/// 촬영 가이드 사각형 부분만 잘라서 파일로 저장하고 그 경로를 돌려줍니다
/// (못 자르면 빈 문자열). 사각형 밖의 세탁 표시·주소·옆 라벨 글자가 섞이지
/// 않고, 작은 글자는 키워서 읽기 쉽게 합니다. `compute`로 호출합니다.
///
/// [args]:
/// - `path`: 찍은 사진 파일 경로
/// - `outDir`: 잘라낸 사진을 저장할 폴더
/// - `rect`: 가이드 사각형 [left, top, width, height] (화면 대비 0~1 비율)
/// - `margin`: 사각형 바깥으로 더 잘라둘 여유(비율, 화면과 사진의 비율 차이 대비)
Future<String> cropToGuide(Map<String, dynamic> args) async {
  final path = args['path'] as String;
  final outDir = args['outDir'] as String;
  final r = (args['rect'] as List).map((v) => (v as num).toDouble()).toList();
  final margin = ((args['margin'] ?? 0.04) as num).toDouble();

  final bytes = await File(path).readAsBytes();
  final decoded = img.decodeJpg(bytes);
  if (decoded == null) return '';
  final orientation = decoded.exif.imageIfd.orientation;
  final photo = (orientation == null || orientation == 1)
      ? decoded
      : img.bakeOrientation(decoded);
  final w = photo.width;
  final h = photo.height;

  final x0 = (math.max(0.0, r[0] - margin) * w).round();
  final y0 = (math.max(0.0, r[1] - margin) * h).round();
  final x1 = (math.min(1.0, r[0] + r[2] + margin) * w).round();
  final y1 = (math.min(1.0, r[1] + r[3] + margin) * h).round();
  final cropW = x1 - x0;
  final cropH = y1 - y0;
  if (cropW < 16 || cropH < 16) return '';

  var crop = img.copyCrop(photo, x: x0, y: y0, width: cropW, height: cropH);
  // 잘라낸 부분이 작으면 긴 변이 약 1600픽셀이 되도록 키웁니다(최대 2배).
  final longSide = math.max(cropW, cropH);
  if (longSide < 1400) {
    final scale = math.min(2.0, 1600 / longSide);
    crop = img.copyResize(
      crop,
      width: (cropW * scale).round(),
      interpolation: img.Interpolation.cubic,
    );
  }
  final out = '$outDir/sinoon_guide_${DateTime.now().microsecondsSinceEpoch}.jpg';
  await File(out).writeAsBytes(img.encodeJpg(crop, quality: 95));
  return out;
}
