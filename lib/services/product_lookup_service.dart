import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/services.dart' show rootBundle;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/product_info.dart';

enum MatchConfidence {
  /// 인식된 문자열이 바코드와 완전히 일치
  exact,

  /// OCR 오인식을 감안한 근사(편집거리) 일치
  fuzzy,

  /// 품번+색상+사이즈가 라벨에 따로 표기되어 있어 조합으로 찾은 경우
  components,

  /// 예전에 이 라벨이 똑같이 틀리게 읽혔을 때 사용자가 바로잡아준 기록으로 찾은 경우
  learned,

  /// 라벨에 품번(10자리) / 색상 이름(WHITE, NAVY 등) / 사이즈(M, FREE 등)가
  /// 줄마다 따로 찍힌 케어라벨에서, 품번이 정확히 읽히고 색상·사이즈도
  /// 하나로 정해진 경우(바코드 일치만큼 확실하게 봅니다)
  label,

  /// 매칭 실패
  none,
}

class MatchResult {
  final ProductInfo? product;
  final MatchConfidence confidence;

  /// 어떤 원문 코드(또는 조합)로 매칭됐는지 - 화면에 참고용으로 표시
  final String matchedFrom;

  /// 품번은 확인됐지만 색상/사이즈를 정확히 특정하지 못해
  /// 후보 옵션이 여러 개 남은 경우(선택 UI로 넘길 때 사용)
  final List<ProductInfo> ambiguousVariants;

  /// 바코드가 정확히 일치하지 않았을 때, 읽힌 글자와 비슷한 상품 후보들
  /// (비슷한 순서). 라벨이 구겨지거나 둥글어서 일부 글자만 맞게 읽혀도
  /// 여기에 맞는 상품이 들어오는 경우가 많아서, 화면에 "이 상품인가요?"로
  /// 보여줍니다.
  final List<ProductSuggestion> suggestions;

  /// [MatchConfidence.learned]일 때, 같은 짝을 사용자가 몇 번 확인해줬는지
  final int learnedCount;

  const MatchResult({
    this.product,
    required this.confidence,
    this.matchedFrom = '',
    this.ambiguousVariants = const [],
    this.suggestions = const [],
    this.learnedCount = 0,
  });

  bool get isMatched => product != null;

  bool get isAmbiguous => product == null && ambiguousVariants.isNotEmpty;
}

/// 비슷한 상품 후보 1건. [score]는 0에 가까울수록 비슷합니다(0 = 완전히 같음).
class ProductSuggestion {
  final ProductInfo product;
  final double score;

  const ProductSuggestion(this.product, this.score);
}

/// 틀리게 읽힌 글자 -> 사용자가 바로잡아준 상품(바코드)과 확인 횟수
class LearnedCorrection {
  final String barcode;
  final int count;

  const LearnedCorrection(this.barcode, this.count);
}

/// `assets/product_barcodes.json`(엑셀 "상품바코드조회" 원본을 변환한 데이터)을
/// 로드하고, OCR로 인식된 코드를 상품 정보와 매칭하는 서비스.
///
/// 두 가지 라벨 형태를 모두 지원합니다.
/// 1) 라벨에 "바코드" 한 줄(품번+색상+사이즈 조합)이 그대로 인쇄된 경우
/// 2) 라벨에 품번/컬러/사이즈가 각각 따로 인쇄된 경우
class ProductLookupService {
  static const _assetPath = 'assets/product_barcodes.json';

  /// 새로 나온 상품만 따로 붙여넣는 작은 파일(큰 상품 파일을 고치지 않고 추가할 때)
  static const _extraAssetPath = 'assets/product_barcodes_extra.json';

  /// 추가 상품 파일을 읽습니다. 파일이 없거나 형식이 틀려도 앱은 그대로 동작합니다.
  static Future<List<dynamic>> loadExtraProducts() async {
    try {
      final raw = await rootBundle.loadString(_extraAssetPath);
      final decoded = json.decode(raw);
      return decoded is List ? decoded : const [];
    } catch (_) {
      return const [];
    }
  }

  final Map<String, ProductInfo> _byBarcode = {}; // normalize(바코드) -> 상품
  final Map<String, List<ProductInfo>> _byItemNo = {}; // 품번(대문자) -> 변형 목록
  final Map<String, List<String>> _itemNoByNormalized = {}; // 하이픈 제거형 -> 실제 품번 목록
  final Set<String> _knownColors = {};
  final Set<String> _knownSizes = {}; // 사이즈 코드 + 사이즈표기 모두 포함

  /// 케어라벨 형식(품번 10자리 / 색상 이름 / 사이즈가 줄마다 따로) 매칭용 색인.
  /// 정규화한 기본 품번(라벨에 찍힌 10자리) -> 그 품번의 모든 색상·사이즈.
  final List<_Variant> _variants = [];
  final Map<String, List<_Variant>> _byBase = {};
  final List<String> _baseKeys = [];

  /// 상품 데이터에 나오는 모든 색상 이름 단어(정규화, 3글자 이상)와 사이즈들.
  /// 라벨에 색상·사이즈가 찍혀 있는데 고른 품번에 그 색상·사이즈가 없을 때
  /// (= 품번이 한 글자 틀리게 읽혔을 가능성) 알아차리는 데 씁니다.
  final Set<String> _allColorWords = {};
  final Set<String> _allSizeKeys = {};

  /// 품번이 한두 글자 틀리게 읽혔을 때 허용하는 최대 차이(헷갈리는 글자는 0.4,
  /// 다른 글자는 1로 계산). 실제 상품 데이터로 오인식을 흉내 내 시험해 보고
  /// 1.2 → 1.6으로 늘렸습니다(못 찾는 경우가 줄고, 잘못 찾는 경우는 그대로).
  static const double _baseTolerance = 1.6;

  /// 비슷한 바코드를 빨리 찾기 위한 색인: 3글자 조각 -> 그 조각이 들어있는 바코드들
  final Map<String, List<String>> _gramIndex = {};

  /// 사용자가 바로잡아준 기록: 틀리게 읽힌 글자(정규화) -> 맞는 상품.
  /// 기기에 저장돼서 앱을 껐다 켜도 남고, 인터넷 없이 동작합니다.
  static const _learnedPrefKey = 'ocr_corrections_v1';
  static const _maxLearned = 3000;
  final Map<String, LearnedCorrection> _learned = {};

  int get learnedCount => _learned.length;

  /// 구겨지거나 둥근 라벨에서 OCR이 서로 헷갈리기 쉬운 글자 묶음
  /// (O/S/B/Z/G는 이미 0/5/8/2/6으로 통일된 뒤라서 숫자 쪽으로 적었습니다).
  /// 같은 묶음 안의 글자로 잘못 읽힌 건 "절반 이하의 실수"로 계산합니다.
  static const List<String> _similarGroups = [
    '0DQ', '1IL7T', 'UV', 'MNW', 'KX', 'EF', 'C6', 'PR', 'A4', 'HN', '83',
  ];
  static final Set<String> _similarPairs = () {
    final pairs = <String>{};
    for (final group in _similarGroups) {
      for (final a in group.split('')) {
        for (final b in group.split('')) {
          if (a != b) pairs.add('$a$b');
        }
      }
    }
    return pairs;
  }();

  bool _loaded = false;
  bool get isLoaded => _loaded;
  int get productCount => _byBarcode.length;

  Future<void> load() async {
    if (_loaded) return;
    final raw = await rootBundle.loadString(_assetPath);
    final List<dynamic> data = [...(json.decode(raw) as List<dynamic>)];
    // 추가 상품 파일(이미 있는 바코드는 건너뜀)
    final seenBarcodes = <String>{
      for (final e in data)
        if (e is Map) (e['barcode'] ?? '').toString().toUpperCase(),
    };
    for (final e in await loadExtraProducts()) {
      if (e is! Map) continue;
      final bc = (e['barcode'] ?? '').toString().toUpperCase();
      if (bc.isEmpty || !seenBarcodes.add(bc)) continue;
      data.add(Map<String, dynamic>.from(e));
    }
    // 색상 코드 -> (상품명 괄호 안 색상 이름 -> 개수)
    final colorNameCount = <String, Map<String, int>>{};

    for (final item in data) {
      final p = ProductInfo.fromJson(item as Map<String, dynamic>);
      if (p.barcode.isEmpty || p.itemNo.isEmpty) continue;

      _byBarcode[_normalizeBarcode(p.barcode)] = p;

      final itemKey = p.itemNo.toUpperCase();
      _byItemNo.putIfAbsent(itemKey, () => []).add(p);

      final normalizedItem = _normalizeBarcode(p.itemNo);
      _itemNoByNormalized.putIfAbsent(normalizedItem, () => []);
      if (!_itemNoByNormalized[normalizedItem]!.contains(itemKey)) {
        _itemNoByNormalized[normalizedItem]!.add(itemKey);
      }

      _addVariant(p, colorNameCount);

      if (p.hasColor) _knownColors.add(_normalizeBarcode(p.color));
      if (p.size.isNotEmpty) _knownSizes.add(_normalizeBarcode(p.size));
      if (p.sizeLabel.isNotEmpty) {
        _knownSizes.add(_normalizeBarcode(p.sizeLabel));
      }
    }

    _buildBaseIndex(colorNameCount);

    for (final key in _byBarcode.keys) {
      for (final g in _grams(key)) {
        _gramIndex.putIfAbsent(g, () => []).add(key);
      }
    }

    await _loadLearned();
    _loaded = true;
  }

  Future<void> _loadLearned() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_learnedPrefKey);
      if (raw == null || raw.isEmpty) return;
      final map = json.decode(raw) as Map<String, dynamic>;
      map.forEach((key, value) {
        final list = value as List<dynamic>;
        _learned[key] = LearnedCorrection(
          list[0] as String,
          (list[1] as num).toInt(),
        );
      });
    } catch (_) {
      // 기록을 못 읽어도 앱은 그대로 동작합니다.
    }
  }

  Future<void> _saveLearned() async {
    try {
      // 너무 많아지면 오래된 것(먼저 들어간 것)부터 지웁니다.
      while (_learned.length > _maxLearned) {
        _learned.remove(_learned.keys.first);
      }
      final prefs = await SharedPreferences.getInstance();
      final map = <String, dynamic>{
        for (final e in _learned.entries) e.key: [e.value.barcode, e.value.count],
      };
      await prefs.setString(_learnedPrefKey, json.encode(map));
    } catch (_) {}
  }

  /// 사용자가 이번 스캔의 상품을 [product]로 확정했을 때 호출합니다.
  /// 이번에 읽힌 글자 중 "그 상품의 바코드가 틀리게 읽힌 것"으로 보이는 것만
  /// 골라서 기억합니다. 안전하게 하기 위해:
  /// - 실제로 존재하는 다른 바코드와 똑같은 글자는 기억하지 않고,
  /// - 그 글자와 가장 비슷한 상품이 확정한 상품이고, 2등과 차이가 뚜렷할
  ///   때만 기억합니다(예: "F3TO002"처럼 같은 품번의 여러 색상에 똑같이
  ///   걸치는 글자는 기억하지 않음 → 다른 색상 옷을 잘못 연결하지 않도록).
  void learnCorrection(List<String> tokens, ProductInfo product) {
    if (tokens.isEmpty) return;
    final target = _normalizeBarcode(product.barcode);
    var changed = false;
    for (final cand in _matchCandidates(tokens)) {
      if (cand == target || _byBarcode.containsKey(cand)) continue;
      final ranked = _scoreKeysFor(cand).entries.toList()
        ..sort((a, b) => a.value.compareTo(b.value));
      if (ranked.isEmpty || ranked.first.key != target) continue;
      if (ranked.length > 1 && ranked[1].value - ranked.first.value < 0.05) continue;
      final prev = _learned.remove(cand);
      final count = (prev != null && prev.barcode == product.barcode) ? prev.count + 1 : 1;
      _learned[cand] = LearnedCorrection(product.barcode, count); // 최근 것이 뒤로
      changed = true;
    }
    if (changed) _saveLearned();
  }

  /// 바로잡아준 기록을 모두 지웁니다.
  Future<void> clearLearned() async {
    _learned.clear();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_learnedPrefKey);
    } catch (_) {}
  }

  Set<String> _grams(String s) {
    final t = '^$s\$';
    final out = <String>{};
    for (var i = 0; i + 3 <= t.length; i++) {
      out.add(t.substring(i, i + 3));
    }
    return out;
  }

  /// 읽힌 글자들과 비슷한 상품을 비슷한 순서로 찾습니다.
  ///
  /// - 일부만 읽힌 경우(예: "F3TO002"): 그 글자가 들어있는 바코드를 후보로
  /// - 몇 글자 틀리게 읽힌 경우: 헷갈리기 쉬운 글자(1/I/L 등)는 가볍게,
  ///   완전히 다른 글자는 무겁게 쳐서 가까운 바코드를 후보로
  /// 주소·전화번호·세탁 표시처럼 상품과 무관한 글자만 있으면 후보가 나오지 않습니다.
  List<ProductSuggestion> suggestProducts(List<String> tokens, {int limit = 6}) {
    final best = <String, double>{};
    for (final cand in _matchCandidates(tokens)) {
      _scoreKeysFor(cand).forEach((key, score) {
        final prev = best[key];
        if (prev == null || score < prev) best[key] = score;
      });
    }

    final ranked = best.entries.toList()
      ..sort((a, b) => a.value.compareTo(b.value));
    return ranked
        .take(limit)
        .map((e) => ProductSuggestion(_byBarcode[e.key]!, e.value))
        .toList();
  }

  /// 읽힌 글자들에서 비교해볼 후보 문자열(정규화)을 만듭니다: 5글자 이상인
  /// 조각들 + 이웃 조각 2~5개를 이어붙인 것(코드가 쪼개져 읽힌 경우 대비).
  Set<String> _matchCandidates(List<String> tokens) {
    final candidates = <String>{};
    for (final t in tokens) {
      final n = _normalizeBarcode(t);
      if (n.length >= 5) candidates.add(n);
    }
    for (var i = 0; i < tokens.length; i++) {
      var acc = tokens[i];
      for (var span = 2; span <= 5 && i + span <= tokens.length; span++) {
        acc += tokens[i + span - 1];
        final n = _normalizeBarcode(acc);
        if (n.length >= 5 && n.length <= 24) candidates.add(n);
      }
    }
    return candidates;
  }

  /// 후보 문자열 하나와 비슷한 바코드들의 점수(0에 가까울수록 비슷함).
  Map<String, double> _scoreKeysFor(String cand) {
    final scores = <String, double>{};
    if (cand.length < 5) return scores;

    // 1) 3글자 조각이 많이 겹치는 바코드만 추려서(빠르게)
    final counts = <String, int>{};
    for (final g in _grams(cand)) {
      final keys = _gramIndex[g];
      if (keys == null || keys.length > 1500) continue; // 너무 흔한 조각은 건너뜀
      for (final k in keys) {
        counts[k] = (counts[k] ?? 0) + 1;
      }
    }
    final shortlist = counts.entries.where((e) => e.value >= 2).toList()
      ..sort((a, b) => b.value.compareTo(a.value));

    // 2) 추린 후보들만 자세히 비교
    for (final entry in shortlist.take(40)) {
      final key = entry.key;
      if (cand.length >= 6 && key.contains(cand)) {
        scores[key] = 0.5 * (1 - cand.length / key.length);
      } else {
        final limitDistance = 0.35 * key.length;
        final cutoff = limitDistance < 1.0 ? 1.0 : limitDistance;
        final d = _weightedDistance(cand, key, cutoff);
        if (d <= cutoff) scores[key] = d / key.length;
      }
    }
    return scores;
  }

  /// 헷갈리기 쉬운 글자끼리 바뀐 건 0.4, 그 외 바뀜/빠짐/추가는 1로 계산하는
  /// 편집거리. [cutoff]를 넘으면 계산을 멈추고 cutoff + 1을 반환합니다.
  double _weightedDistance(String a, String b, double cutoff) {
    if (a == b) return 0.0;
    final la = a.length, lb = b.length;
    if ((la - lb).abs() > cutoff) return cutoff + 1;

    var prev = List<double>.generate(lb + 1, (j) => j.toDouble());
    var curr = List<double>.filled(lb + 1, 0.0);
    for (var i = 1; i <= la; i++) {
      curr[0] = i.toDouble();
      var rowMin = curr[0];
      final ca = a[i - 1];
      for (var j = 1; j <= lb; j++) {
        final cb = b[j - 1];
        final sub = ca == cb ? 0.0 : (_similarPairs.contains('$ca$cb') ? 0.4 : 1.0);
        var v = prev[j - 1] + sub;
        final del = prev[j] + 1.0;
        if (del < v) v = del;
        final ins = curr[j - 1] + 1.0;
        if (ins < v) v = ins;
        curr[j] = v;
        if (v < rowMin) rowMin = v;
      }
      if (rowMin > cutoff) return cutoff + 1;
      final tmp = prev;
      prev = curr;
      curr = tmp;
    }
    return prev[lb];
  }

  /// 공백/하이픈 제거 + 대문자 변환 + OCR이 흔히 헷갈리는 문자 통일
  /// (바코드/품번/색상/사이즈 비교에 공통으로 사용)
  ///
  /// 케어라벨은 인쇄 폰트가 작고 흐릿한 경우가 많아 OCR이 아래 문자쌍을
  /// 서로 바꿔 읽는 일이 흔합니다.
  ///   O(영문) ↔ 0(숫자), S(영문) ↔ 5(숫자), B(영문) ↔ 8(숫자),
  ///   Z(영문) ↔ 2(숫자), G(영문) ↔ 6(숫자)
  /// 실제 상품 데이터(바코드/품번/색상/사이즈 전체) 기준으로 이 문자쌍들을
  /// 통일해도 서로 다른 상품끼리 겹치는 경우가 전혀 없음을 확인한 뒤에만
  /// 추가했습니다(예: 영문 I/L/숫자 1처럼 실제로 서로 다른 상품을 구분하는
  /// 데 쓰이는 문자쌍은 겹치는 사례가 있어 일부러 포함하지 않았습니다).
  /// 화면에는 원래 인식된 문자 그대로 표시되므로 사용자에게 혼동을 주지
  /// 않습니다.
  String _normalizeBarcode(String s) => s
      .toUpperCase()
      .replaceAll(RegExp(r'[\s\-]'), '')
      .replaceAll('O', '0')
      .replaceAll('S', '5')
      .replaceAll('B', '8')
      .replaceAll('Z', '2')
      .replaceAll('G', '6');

  /// 정확히 일치하는 바코드를 먼저 찾고, 없으면 OCR 오인식을 감안한
  /// 근사 일치까지 시도합니다. 사용자가 후보를 고르거나 코드를 직접
  /// 수정/입력했을 때도 자동 스캔과 동일한 수준의 보정을 받도록
  /// 화면 쪽 여러 곳에서 공통으로 사용합니다.
  ///
  /// 순서: 바코드 정확히 일치 → 품번·색상·사이즈로 하나로 정해짐(예:
  /// "SN2F2TT002 WHITE M", "SN2F2TT002WH-M"을 잘못 친 것) → 한두 글자만 다른
  /// 바코드가 딱 하나일 때. 비슷한 게 여럿이면 아무거나 고르지 않고 null을
  /// 돌려줘서 화면에서 직접 고르게 합니다([searchVariants]로 후보를 보여줌).
  ProductInfo? findBestBarcode(String code) {
    final exact = findExactBarcode(code);
    if (exact != null) return exact;
    final tokens = _queryTokens(code);
    if (tokens.isNotEmpty) {
      final joined = findExactBarcode(tokens.join(''));
      if (joined != null) return joined;
      final lm = _labelMatch(tokens.join(' '), tokens);
      if (lm != null) {
        return lm.variants.length == 1 && !lm.close ? lm.variants.first.p : null;
      }
    }
    return findClosestBarcode(code);
  }

  /// 영어 색상 이름 대신 한글로 입력해도 찾을 수 있도록(검색용)
  static const Map<String, String> _koreanColors = {
    '스카이블루': 'SKY BLUE',
    '라이트블루': 'LIGHT BLUE',
    '베이비핑크': 'BABY PINK',
    '라이트핑크': 'LIGHT PINK',
    '멜란지그레이': 'MELANGE GREY',
    '라이트그레이': 'LIGHT GREY',
    '다크그레이': 'DARK GREY',
    '오프화이트': 'OFF WHITE',
    '화이트': 'WHITE',
    '흰색': 'WHITE',
    '블랙': 'BLACK',
    '검정': 'BLACK',
    '네이비': 'NAVY',
    '핑크': 'PINK',
    '그레이': 'GREY',
    '회색': 'GREY',
    '베이지': 'BEIGE',
    '아이보리': 'IVORY',
    '블루': 'BLUE',
    '레드': 'RED',
    '빨강': 'RED',
    '그린': 'GREEN',
    '브라운': 'BROWN',
    '크림': 'CREAM',
    '옐로우': 'YELLOW',
    '옐로': 'YELLOW',
    '퍼플': 'PURPLE',
    '오렌지': 'ORANGE',
    '민트': 'MINT',
    '차콜': 'CHARCOAL',
    '카키': 'KHAKI',
    '실버': 'SILVER',
    '골드': 'GOLD',
    '라벤더': 'LAVENDER',
    '라일락': 'LILAC',
    '멜란지': 'MELANGE',
    '체리': 'CHERRY',
    '와인': 'WINE',
    '데님': 'DENIM',
    '살구': 'APRICOT',
    '프리': 'FREE',
    '스몰': 'SMALL',
    '미디움': 'MEDIUM',
    '미디엄': 'MEDIUM',
    '라지': 'LARGE',
  };

  /// 검색어를 단어로 나눕니다(한글 색상·사이즈 이름은 영어로 바꿔서).
  List<String> _queryTokens(String query) {
    var q = query.toUpperCase();
    _koreanColors.forEach((ko, en) => q = q.replaceAll(ko, ' $en '));
    return q
        .split(RegExp(r'[^A-Z0-9\-]+'))
        .where((t) => t.isNotEmpty)
        .toList();
  }

  /// 품번·바코드에 색상(WHITE, 화이트, WH)·사이즈(M, FREE)를 섞어 입력하거나
  /// 한두 글자 틀리게 입력해도, 가장 비슷한 상품을 옵션(색상·사이즈) 단위로
  /// 비슷한 순서대로 찾습니다(상품 직접 검색 화면의 "가장 비슷한 상품").
  List<ProductInfo> searchVariants(String query, {int limit = 12}) {
    final tokens = _queryTokens(query);
    if (tokens.isEmpty || tokens.join().length < 3) return const [];
    final out = <ProductInfo>[];
    final seen = <String>{};
    void add(ProductInfo p) {
      if (out.length < limit && seen.add(p.barcode)) out.add(p);
    }

    // 1) 바코드가 정확히 맞으면 맨 위에
    final joined = findExactBarcode(tokens.join(''));
    if (joined != null) add(joined);
    for (final t in tokens) {
      final p = findExactBarcode(t);
      if (p != null) add(p);
    }
    // 2) 품번 + 색상 + 사이즈로 좁힌 옵션들(입력한 색상·사이즈에 맞는 것만)
    final lm = _labelMatch(tokens.join(' '), tokens);
    if (lm != null) {
      for (final v in lm.variants) {
        add(v.p);
      }
    }
    // 3) 글자가 비슷한 바코드들(오타·일부만 입력)
    for (final sg in suggestProducts(tokens, limit: limit)) {
      add(sg.product);
    }
    return out;
  }

  ProductInfo? findExactBarcode(String code) =>
      _byBarcode[_normalizeBarcode(code)];

  /// OCR 오인식을 감안해 편집거리 이내의 가장 가까운 바코드를 찾습니다.
  /// 너무 짧은 문자열은 오탐 위험이 커서 제외합니다.
  ProductInfo? findClosestBarcode(String code, {int maxDistance = 2}) {
    final target = _normalizeBarcode(code);
    if (target.length < 8) return null;

    ProductInfo? best;
    int bestDist = maxDistance + 1;
    // 같은 거리로 가까운 바코드가 여럿이면(예: 색상만 다른 옵션들) 아무거나
    // 고르지 않습니다.
    var tie = false;

    for (final entry in _byBarcode.entries) {
      if ((entry.key.length - target.length).abs() > maxDistance) continue;
      final dist = _levenshtein(target, entry.key, bestDist);
      if (dist < bestDist) {
        bestDist = dist;
        best = entry.value;
        tie = false;
        if (bestDist == 0) break;
      } else if (dist == bestDist && dist <= maxDistance) {
        tie = true;
      }
    }
    return bestDist <= maxDistance && !tie ? best : null;
  }

  List<ProductInfo> variantsForItemNo(String itemNo) {
    return _byItemNo[itemNo.toUpperCase()] ?? const [];
  }

  /// 품번(+색상/사이즈)으로 상품을 찾습니다. 라벨에 코드가 각각 따로
  /// 인쇄되어 있을 때 사용합니다.
  ProductInfo? findByComponents({
    required String itemNo,
    String? color,
    String? size,
  }) {
    final variants = variantsForItemNo(itemNo);
    if (variants.isEmpty) return null;
    if (variants.length == 1) return variants.first;

    // 색상/사이즈 정보가 전혀 없으면 여러 옵션 중 하나를 임의로 고르지 않고
    // "특정 불가"로 처리합니다(호출부에서 선택 UI로 안내).
    if ((color == null || color.isEmpty) && (size == null || size.isEmpty)) {
      return null;
    }

    for (final v in variants) {
      final colorOk = color == null ||
          !v.hasColor ||
          _normalizeBarcode(v.color) == _normalizeBarcode(color);
      final sizeOk = size == null ||
          _normalizeBarcode(v.size) == _normalizeBarcode(size) ||
          _normalizeBarcode(v.sizeLabel) == _normalizeBarcode(size);
      if (colorOk && sizeOk) return v;
    }
    return null;
  }

  bool isKnownColor(String token) =>
      _knownColors.contains(_normalizeBarcode(token));

  bool isKnownSize(String token) => _knownSizes.contains(_normalizeBarcode(token));

  /// 정확한 품번이거나(하이픈 유무와 무관하게) 인식되면 실제 품번 문자열을 반환합니다.
  String? matchItemNo(String token) {
    final upper = token.toUpperCase();
    if (_byItemNo.containsKey(upper)) return upper;

    final normalized = _normalizeBarcode(token);
    final candidates = _itemNoByNormalized[normalized];
    if (candidates != null && candidates.length == 1) return candidates.first;
    return null;
  }

  /// [matchItemNo]가 정확히 일치하는 품번을 찾지 못했을 때, OCR 오인식을
  /// 감안해 편집거리 이내의 가장 가까운 품번을 찾습니다(바코드 전체가 아니라
  /// 품번/컬러/사이즈가 라벨에 따로 인쇄된 경우를 위한 것입니다).
  /// 가장 가까운 후보가 여러 실제 품번에 걸쳐 있으면(모호하면) null을
  /// 반환해서 잘못된 상품을 임의로 고르지 않도록 합니다.
  String? matchItemNoFuzzy(String token, {int maxDistance = 2}) {
    final target = _normalizeBarcode(token);
    if (target.length < 6) return null;

    List<String>? best;
    int bestDist = maxDistance + 1;
    // 같은 거리로 가까운 품번이 여럿이면(예: 라벨의 SN2F2TT002가 SN2F2TT002WH /
    // NA / PK / GE 모두와 두 글자 차이) 아무거나 고르지 않도록 표시해둡니다.
    var tie = false;

    for (final entry in _itemNoByNormalized.entries) {
      if ((entry.key.length - target.length).abs() > maxDistance) continue;
      final dist = _levenshtein(target, entry.key, bestDist);
      if (dist < bestDist) {
        bestDist = dist;
        best = entry.value;
        tie = false;
        if (bestDist == 0) break;
      } else if (dist == bestDist && dist <= maxDistance) {
        tie = true;
      }
    }
    if (best != null && !tie && bestDist <= maxDistance && best.length == 1) {
      return best.first;
    }
    return null;
  }

  /// 품번 일부로 검색(수동 검색용). 품명도 함께 검색합니다.
  List<ProductInfo> searchItems(String query, {int limit = 30}) {
    if (query.trim().isEmpty) return const [];
    final q = query.toUpperCase().trim();
    final results = <ProductInfo>[];
    final seenItemNo = <String>{};

    for (final entry in _byItemNo.entries) {
      if (results.length >= limit) break;
      final matchesItemNo = entry.key.contains(q);
      final matchesName =
          entry.value.isNotEmpty && entry.value.first.name.toUpperCase().contains(q);
      if ((matchesItemNo || matchesName) && seenItemNo.add(entry.key)) {
        results.add(entry.value.first);
      }
    }
    return results;
  }

  /// OCR로 인식된 토큰들(단어 단위)을 가지고 상품 매칭을 시도합니다.
  ///
  /// 1) 토큰 하나가 바코드와 완전히 일치하는지 확인
  /// 2) (길이가 충분히 길면) 근사 일치 확인 - OCR 오인식 대비
  /// 3) 품번으로 보이는 토큰 + 색상/사이즈로 보이는 토큰을 조합해서 확인
  ///    (라벨에 품번/컬러/사이즈가 따로 인쇄된 경우)
  MatchResult attemptAutoMatch(List<String> tokens, {bool withSuggestions = true}) {
    if (tokens.isEmpty) return const MatchResult(confidence: MatchConfidence.none);

    final sortedByLength = [...tokens]
      ..sort((a, b) => b.length.compareTo(a.length));

    // OCR이 하이픈 등 구분 기호를 다른 문자로 잘못 읽거나 아예 놓쳐서,
    // 원래 하나였던 코드가 인접한 토큰 여러 개로 쪼개지는 경우가 있습니다
    // (예: "SN2F3TO002NA-F" 한 줄이 "SN2" / "F3TO002" / "NA-F" 세 조각으로
    // 인식되는 경우). 두 개만 이어붙이면 이런 경우를 못 잡으므로, 원문에 나온
    // 순서 그대로 이웃한 토큰 2~5개를 이어붙여서도 확인합니다.
    final joinedCandidates = <String>[];
    const maxJoinSpan = 5;
    for (var i = 0; i < tokens.length; i++) {
      var acc = tokens[i];
      for (var span = 2;
          span <= maxJoinSpan && i + span <= tokens.length;
          span++) {
        acc += tokens[i + span - 1];
        joinedCandidates.add(acc);
      }
    }

    for (final t in [...sortedByLength, ...joinedCandidates]) {
      final exact = findExactBarcode(t);
      if (exact != null) {
        return MatchResult(
          product: exact,
          confidence: MatchConfidence.exact,
          matchedFrom: t,
        );
      }
    }

    // 케어라벨 형식: 품번(10자리) / 색상 이름 / 사이즈가 줄마다 따로 찍힌 경우
    // (예: SN2F2TT002 / WHITE / M -> SN2F2TT002WH-M)
    final text = tokens.join(' ');
    final lm = _labelMatch(text, tokens);
    if (lm != null && lm.variants.length == 1) {
      final v = lm.variants.first;
      // 품번이 정확히(또는 비슷한 글자 하나 정도만 다르게) 읽혔으면 확실한 것으로
      // 단, 비슷한 다른 품번이 남아 있으면(close) 확인 창으로 한 번 더 묻습니다.
      final sure = (lm.base.dist <= 0.4 || _nameMatches(text, v.p)) && !lm.close;
      return MatchResult(
        product: v.p,
        confidence: sure ? MatchConfidence.label : MatchConfidence.fuzzy,
        matchedFrom: _labelText(v),
        suggestions:
            (!sure && withSuggestions) ? suggestProducts(tokens) : const [],
      );
    }
    if (lm != null && lm.variants.length > 1) {
      // 품번은 찾았지만 색상이나 사이즈가 덜 읽힌 경우: 남은 옵션 중에서 고르게 합니다.
      return MatchResult(
        confidence: MatchConfidence.components,
        matchedFrom: lm.variants.first.base,
        ambiguousVariants: lm.variants.map((v) => v.p).toList(),
        suggestions: withSuggestions ? suggestProducts(tokens) : const [],
      );
    }

    // 예전에 사용자가 바로잡아준 기록과 똑같이 읽혔으면 그 상품으로 찾습니다.
    if (_learned.isNotEmpty) {
      for (final cand in _matchCandidates(tokens).toList()
        ..sort((a, b) => b.length.compareTo(a.length))) {
        final memo = _learned[cand];
        if (memo == null) continue;
        final product = _byBarcode[_normalizeBarcode(memo.barcode)];
        if (product == null) continue; // 상품 데이터에서 빠진 상품이면 무시
        return MatchResult(
          product: product,
          confidence: MatchConfidence.learned,
          matchedFrom: product.barcode,
          suggestions: withSuggestions ? suggestProducts(tokens) : const [],
          learnedCount: memo.count,
        );
      }
    }

    // 정확히 일치하는 바코드가 없으면 비슷한 상품 후보를 구해둡니다.
    // (예전에는 한두 글자 차이면 바로 "근사 일치"로 골랐는데, 같은 품번의
    // 다른 색상처럼 글자 하나 차이인 상품을 잘못 고르는 경우가 있어서,
    // 확실히 한 상품만 가까울 때만 고르고 나머지는 후보로 보여줍니다.)
    // (라이브 인식처럼 1초에 여러 번 부르는 경우엔 후보 계산을 건너뜁니다.)
    final suggestions =
        withSuggestions ? suggestProducts(tokens) : const <ProductSuggestion>[];

    // 품번 + 색상 + 사이즈가 따로 인쇄된 경우
    String? itemNo;
    int itemNoTokenIndex = -1;
    for (final t in sortedByLength) {
      final matched = matchItemNo(t);
      if (matched != null) {
        itemNo = matched;
        itemNoTokenIndex = tokens.indexOf(t);
        break;
      }
    }

    // 품번이 정확히 일치하지 않으면, OCR 오인식을 감안해 가장 가까운
    // 품번을 근사 매칭으로 찾아봅니다(바코드 근사 매칭과 동일한 원리).
    if (itemNo == null) {
      for (final t in sortedByLength.take(3)) {
        final matched = matchItemNoFuzzy(t);
        if (matched != null) {
          itemNo = matched;
          itemNoTokenIndex = tokens.indexOf(t);
          break;
        }
      }
    }

    if (itemNo != null) {
      // 라벨에는 품번/색상/사이즈 외에도 제조일자, 전화번호, 주소처럼 색상·
      // 사이즈 코드와 우연히 겹칠 수 있는 문자열이 많습니다. 품번이 인식된
      // 위치 "근처"의 토큰을 먼저 살펴보고, 거기서 못 찾으면 전체에서
      // 찾아서 엉뚱한 값을 색상/사이즈로 잘못 고르는 일을 줄입니다.
      final colorGuess = _guessNearby(tokens, itemNoTokenIndex, isKnownColor);
      final sizeGuess = _guessNearby(tokens, itemNoTokenIndex, isKnownSize);
      final combined = findByComponents(
        itemNo: itemNo,
        color: colorGuess.isEmpty ? null : colorGuess,
        size: sizeGuess.isEmpty ? null : sizeGuess,
      );
      if (combined != null) {
        final parts = [itemNo, colorGuess, sizeGuess]
            .where((s) => s.isNotEmpty)
            .join(' ');
        return MatchResult(
          product: combined,
          confidence: MatchConfidence.components,
          matchedFrom: parts,
          suggestions: suggestions,
        );
      }
    }

    // 후보 중 하나만 확실히 가까우면(나머지와 차이가 뚜렷하면) 그 상품으로
    // 고릅니다. 이 경우에도 화면에서 한 번 확인을 받습니다.
    if (suggestions.isNotEmpty) {
      final top = suggestions.first.score;
      final second = suggestions.length > 1 ? suggestions[1].score : 1.0;
      if (top <= 0.15 && second - top >= 0.08) {
        return MatchResult(
          product: suggestions.first.product,
          confidence: MatchConfidence.fuzzy,
          matchedFrom: suggestions.first.product.barcode,
          suggestions: suggestions,
        );
      }
    }

    if (itemNo != null) {
      // 품번은 확실한데 색상/사이즈까지는 특정하지 못한 경우:
      // 임의로 하나를 고르는 대신 옵션 목록을 넘겨 사용자가 고르게 합니다.
      final variants = variantsForItemNo(itemNo);
      if (variants.isNotEmpty) {
        return MatchResult(
          confidence: MatchConfidence.components,
          matchedFrom: itemNo,
          ambiguousVariants: variants,
          suggestions: suggestions,
        );
      }
    }

    return MatchResult(
      confidence: MatchConfidence.none,
      suggestions: suggestions,
    );
  }

  /// [centerIndex](품번 토큰의 위치) 주변 토큰들 중에서 [predicate]를
  /// 만족하는 첫 토큰을 찾습니다. 못 찾으면 전체 토큰에서 찾습니다
  /// (기존 동작과 동일하게 유지해서 인식률이 떨어지지 않도록 함).
  String _guessNearby(
    List<String> tokens,
    int centerIndex,
    bool Function(String) predicate, {
    int window = 4,
  }) {
    if (centerIndex >= 0) {
      final start = (centerIndex - window).clamp(0, tokens.length);
      final end = (centerIndex + window + 1).clamp(0, tokens.length);
      for (var i = start; i < end; i++) {
        if (i == centerIndex) continue;
        if (predicate(tokens[i])) return tokens[i];
      }
    }
    return tokens.firstWhere(predicate, orElse: () => '');
  }

  /// Levenshtein 편집거리. [cutoff]를 넘어서면 더 계산하지 않고 cutoff+1을 반환합니다
  /// (모든 상품과 비교해야 하므로 성능을 위해 조기 종료).
  int _levenshtein(String a, String b, int cutoff) {
    if (a == b) return 0;
    final la = a.length, lb = b.length;
    if ((la - lb).abs() > cutoff) return cutoff + 1;

    List<int> prev = List<int>.generate(lb + 1, (i) => i);
    List<int> curr = List<int>.filled(lb + 1, 0);

    for (var i = 1; i <= la; i++) {
      curr[0] = i;
      var rowMin = curr[0];
      for (var j = 1; j <= lb; j++) {
        final cost = a[i - 1] == b[j - 1] ? 0 : 1;
        curr[j] = [
          prev[j] + 1,
          curr[j - 1] + 1,
          prev[j - 1] + cost,
        ].reduce((v, e) => v < e ? v : e);
        if (curr[j] < rowMin) rowMin = curr[j];
      }
      if (rowMin > cutoff) return cutoff + 1;
      final tmp = prev;
      prev = curr;
      curr = tmp;
    }
    return prev[lb];
  }

  // ================= 케어라벨 형식 매칭 =================
  // 라벨에 바코드 한 줄 대신 아래처럼 줄마다 따로 찍힌 경우를 위한 것입니다.
  //   SN2F2TT002   <- 기본 품번(10자리)
  //   WHITE        <- 색상 이름(상품명 괄호 안 색상과 비교)
  //   M            <- 사이즈(M / FREE / SMALL ...)
  // 품번 4번째 글자 A~F는 품번에 색상 코드가 붙어 있고(SN2F2TT002WH, 바코드
  // SN2F2TT002WH-M), G부터는 품번 10자리 + 색상 + 사이즈(SN2G3BS003GRF)라서
  // 둘 다 "기본 품번 + 색상 + 사이즈"로 맞춰서 찾습니다(웹 버전과 같은 방식).

  static const Map<String, String> _sizeAlias = {
    'FREE': 'F',
    'FRE': 'F',
    'F': 'F',
    'SMALL': 'S',
    'MEDIUM': 'M',
    'LARGE': 'L',
    'XLARGE': 'XL',
    'X-LARGE': 'XL',
    'XSMALL': 'XS',
    'X-SMALL': 'XS',
    'ONESIZE': 'OS',
    'ONE-SIZE': 'OS',
    'FREESIZE': 'F',
  };
  static final RegExp _twoLetters = RegExp(r'^[A-Z]{2}$');
  static final RegExp _parens = RegExp(r'\(([^()]+)\)');
  static final RegExp _nonAlnum = RegExp(r'[^A-Z0-9]+');
  static final RegExp _hasLetter = RegExp(r'[A-Z]');

  String _sizeKeyOf(String s) {
    final u = s.toUpperCase().trim();
    return _sizeAlias[u] ?? u;
  }

  void _addVariant(ProductInfo p, Map<String, Map<String, int>> nameCount) {
    final ik = p.itemNo.toUpperCase();
    final tail =
        ik.length == 12 && _twoLetters.hasMatch(ik.substring(10)) ? ik.substring(10) : '';
    final colorCode = p.hasColor ? p.color.toUpperCase() : tail;
    final base = tail.isNotEmpty ? ik.substring(0, 10) : ik;
    final names = _parens.allMatches(p.name).toList();
    final colorName = names.isNotEmpty && colorCode.isNotEmpty
        ? (names.last.group(1) ?? '').trim().toUpperCase()
        : '';
    if (colorName.isNotEmpty) {
      final c = nameCount.putIfAbsent(colorCode, () => <String, int>{});
      c[colorName] = (c[colorName] ?? 0) + 1;
    }
    _variants.add(_Variant(
      p,
      base,
      colorCode,
      colorName,
      _sizeKeyOf(p.size.isNotEmpty ? p.size : p.sizeLabel),
    ));
  }

  void _buildBaseIndex(Map<String, Map<String, int>> nameCount) {
    // 상품명에 색상 이름이 없으면, 같은 색상 코드에 가장 많이 쓰인 이름을 씁니다.
    final fallbackName = <String, String>{};
    nameCount.forEach((code, counts) {
      var best = '';
      var n = -1;
      counts.forEach((name, c) {
        if (c > n) {
          n = c;
          best = name;
        }
      });
      fallbackName[code] = best;
    });
    for (final v in _variants) {
      if (v.colorCode.isNotEmpty && v.colorName.isEmpty) {
        v.colorName = fallbackName[v.colorCode] ?? v.colorCode;
      }
      for (final w in v.colorName.split(RegExp(r'[^A-Z]+'))) {
        if (w.length >= 3) _allColorWords.add(_normalizeBarcode(w));
      }
      if (v.sizeKey.isNotEmpty) _allSizeKeys.add(v.sizeKey);
      final bk = _normalizeBarcode(v.base);
      if (!_byBase.containsKey(bk)) {
        _byBase[bk] = <_Variant>[];
        _baseKeys.add(bk);
      }
      _byBase[bk]!.add(v);
    }
  }

  String _labelText(_Variant v) => [v.base, v.colorName, v.p.sizeLabel]
      .where((s) => s.isNotEmpty)
      .join(' ');

  /// 읽힌 글자에서 기본 품번(10자리)을 찾습니다.
  ///
  /// 줄이 나뉘어 읽힌 품번을 위해 이웃한 글자를 이어붙여서도 보는데, 다른 줄의
  /// 글자와 이어져 엉뚱한 품번이 만들어지지 않도록(예: "SN2G7AA02" + "SILVER"
  /// → SN2G7AA025) 색상 이름은 이어붙이지 않고, 마지막에 한 글자만 붙어서
  /// 품번이 된 경우는 "정확히 일치"로 보지 않습니다.
  _BaseHit? _findBase(List<String> tokens) {
    bool isColorWord(String t) =>
        t.length >= 3 &&
        RegExp(r'^[A-Za-z]+$').hasMatch(t) &&
        _allColorWords.contains(_normalizeBarcode(t));

    final cands = <_BaseCand>[];
    final seen = <String>{};
    void push(String n, bool joined, int firstLen, int lastLen) {
      if (n.length < 5 || n.length > 24) return;
      if (seen.add('$n|$joined|$firstLen|$lastLen')) {
        cands.add(_BaseCand(n, joined, firstLen, lastLen));
      }
    }

    for (final t in tokens) {
      final n = _normalizeBarcode(t);
      push(n, false, n.length, n.length);
    }
    for (var i = 0; i < tokens.length; i++) {
      if (isColorWord(tokens[i])) continue;
      var acc = tokens[i];
      final firstLen = _normalizeBarcode(tokens[i]).length;
      for (var span = 2; span <= 5 && i + span <= tokens.length; span++) {
        final next = tokens[i + span - 1];
        if (isColorWord(next)) break;
        acc += next;
        push(_normalizeBarcode(acc), true, firstLen, _normalizeBarcode(next).length);
      }
    }
    cands.sort((a, b) => b.n.length.compareTo(a.n.length));

    final near = <String, _BaseHit>{};
    void addNear(String key, double dist) {
      final prev = near[key];
      if (prev == null || dist < prev.dist) near[key] = _BaseHit(key: key, dist: dist);
    }

    for (final c in cands) {
      if (_byBase.containsKey(c.n)) {
        if (c.joined && c.lastLen <= 1) {
          addNear(c.n, 0.6);
        } else {
          return _BaseHit(key: c.n);
        }
      }
    }
    // 색상 코드·사이즈까지 붙어 읽힌 품번(예: SN2D2TT001WH, SN2G3BS003GRF)
    for (final c in cands) {
      if (c.n.length < 12) continue;
      for (final l in <int>[10, c.n.length - 2]) {
        if (l < 6 || l > c.n.length) continue;
        if (c.joined && c.firstLen < l) continue; // 품번이 줄을 넘어 만들어진 경우 제외
        final k = c.n.substring(0, l);
        if (_byBase.containsKey(k)) {
          final end = l + 2 <= c.n.length ? l + 2 : c.n.length;
          return _BaseHit(key: k, suffix: c.n.substring(l, end), sizeTail: c.n.substring(end));
        }
      }
    }
    // 한두 글자 틀리게 읽힌 품번 후보들
    for (final c in cands) {
      final n = c.n;
      if (n.length < 8 || n.length > 13) continue;
      for (final k in _baseKeys) {
        if (k.length < 2) continue;
        if ((k.length - n.length).abs() > 1 || (k[0] != n[0] && k[1] != n[1])) continue;
        final d = _weightedDistance(n, k, math.max(2.0, _baseTolerance));
        if (d <= _baseTolerance) addNear(k, d);
      }
    }
    final list = near.values.toList()..sort((a, b) => a.dist.compareTo(b.dist));
    if (list.isEmpty) return null;
    if (list.length == 1 || list[1].dist - list[0].dist >= 0.55) return list.first;
    return _BaseHit(ambiguous: list.take(6).toList());
  }

  /// 라벨에 찍힌 색상(이름 또는 코드)을 이 품번의 색상들 중에서 찾습니다.
  /// 짧은 이름이 딱 맞아도, 그 이름을 포함하는 더 긴 이름이 거의 맞으면
  /// 긴 쪽으로 정합니다(예: "INDIG BLUE"로 읽힌 INDIGO BLUE를 BLUE로 잘못
  /// 고르지 않도록, "LLGHT BROWN"을 BROWN으로 고르지 않도록).
  _ColorHit? _findColor(String text, List<_Variant> variants, String? suffix) {
    final r = _findColorRaw(text, variants, suffix);
    if (r == null || r.implied || r.isAmbiguous) return r;
    final colors = <String, String>{};
    for (final v in variants) {
      if (v.colorCode.isNotEmpty) {
        colors[v.colorCode] = v.colorName.isNotEmpty ? v.colorName : v.colorCode;
      }
    }
    final short = (colors[r.code] ?? '').replaceAll(RegExp(r'[^A-Z]+'), ' ').trim();
    if (short.isEmpty) return r;
    _ColorHit pick = r;
    colors.forEach((code, name) {
      if (code == r.code || name.length <= short.length) return;
      final spaced = ' ${name.replaceAll(RegExp(r'[^A-Z]+'), ' ').trim()} ';
      if (!spaced.contains(' $short ')) return;
      final d = _mentionD(text, name, null);
      if (d != null && d <= 0.12 && (identical(pick, r) || d < pick.d)) {
        pick = _ColorHit(code: code, d: d, len: name.length, phrase: name);
      }
    });
    return pick;
  }

  /// 글자에서 단어(2글자 이상, 영문 포함)와 이웃 2~3단어 묶음을 만듭니다.
  (List<String>, Set<String>) _phrasesOf(String text) {
    final words = text
        .toUpperCase()
        .split(_nonAlnum)
        .where((w) => w.length >= 2 && _hasLetter.hasMatch(w))
        .toList();
    final phrases = <String>{...words};
    for (var i = 0; i < words.length; i++) {
      if (i + 1 < words.length) phrases.add('${words[i]} ${words[i + 1]}');
      if (i + 2 < words.length) {
        phrases.add('${words[i]} ${words[i + 1]} ${words[i + 2]}');
      }
    }
    return (words, phrases);
  }

  /// 라벨에 이 색상(이름 또는 코드)이 찍혀 있는지. 찍혀 있으면 틀린 정도(0~0.3),
  /// 없으면 null.
  double? _mentionD(String text, String name, String? code) {
    final (words, phrases) = _phrasesOf(text);
    double? best;
    if (code != null && code.isNotEmpty && words.contains(code)) best = 0.05;
    final target = _normalizeBarcode(name.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), ''));
    if (target.length >= 3) {
      final cutoff = math.max(1.0, 0.3 * target.length);
      for (final ph in phrases) {
        final d = _weightedDistance(_normalizeBarcode(ph), target, cutoff) / target.length;
        if (d <= 0.3 && (best == null || d < best)) best = d;
      }
    }
    return best;
  }

  /// 라벨에 어떤 상품이든 색상 이름으로 쓰이는 단어가 찍혀 있는지
  bool _anyColorWord(String text) {
    final (words, _) = _phrasesOf(text);
    return words.any((w) => w.length >= 3 && _allColorWords.contains(_normalizeBarcode(w)));
  }

  /// 라벨에 찍힌 사이즈(상품 데이터 전체 기준, 숫자 사이즈 제외)
  Set<String> _readSizesGlobal(String text) {
    final found = <String>{};
    final ws = text.toUpperCase().split(RegExp(r'[^A-Z0-9\-]+')).where((t) => t.isNotEmpty).toList();
    for (var i = 0; i < ws.length; i++) {
      final k = _sizeKeyOf(ws[i]);
      if (_allSizeKeys.contains(k) && !RegExp(r'^\d+$').hasMatch(k)) found.add(k);
      if (i + 1 < ws.length) {
        final pair = ws[i] + ws[i + 1];
        final alias = _sizeAlias[pair];
        if (alias != null && _allSizeKeys.contains(alias)) found.add(alias);
      }
    }
    return found;
  }

  _ColorHit? _findColorRaw(String text, List<_Variant> variants, String? suffix) {
    final colors = <String, String>{};
    for (final v in variants) {
      if (v.colorCode.isNotEmpty) {
        colors[v.colorCode] = v.colorName.isNotEmpty ? v.colorName : v.colorCode;
      }
    }
    if (colors.length <= 1) {
      return colors.isEmpty ? null : _ColorHit(code: colors.keys.first, implied: true);
    }
    if (suffix != null && suffix.isNotEmpty) {
      for (final code in colors.keys) {
        if (_normalizeBarcode(code) == suffix) return _ColorHit(code: code, phrase: suffix);
      }
    }
    final words = text
        .toUpperCase()
        .split(_nonAlnum)
        .where((w) => w.length >= 2 && _hasLetter.hasMatch(w))
        .toList();
    final phrases = <String>{...words};
    for (var i = 0; i < words.length; i++) {
      if (i + 1 < words.length) phrases.add('${words[i]} ${words[i + 1]}');
      if (i + 2 < words.length) {
        phrases.add('${words[i]} ${words[i + 1]} ${words[i + 2]}');
      }
    }
    // 색상마다 가장 잘 맞는 정도(d: 0이면 완전히 같음)
    final per = <String, _ColorHit>{};
    void consider(String code, double d, int len, String phrase) {
      final cur = per[code];
      if (cur == null ||
          d < cur.d - 1e-9 ||
          ((d - cur.d).abs() < 1e-9 && len > cur.len)) {
        per[code] = _ColorHit(code: code, d: d, len: len, phrase: phrase);
      }
    }

    // 색상 코드(BK, WH…)가 따로 읽힌 경우
    for (final code in colors.keys) {
      if (words.contains(code)) consider(code, 0.05, code.length, _normalizeBarcode(code));
    }
    // 색상 이름(WHITE, NAVY, SKY BLUE…)이 읽힌 경우. 한두 글자 틀려도 찾습니다.
    colors.forEach((code, name) {
      final alts = <String>[name, ...name.split(RegExp(r'[/,&+]| - '))];
      for (final alt in alts) {
        final target = _normalizeBarcode(alt.replaceAll(RegExp(r'[^A-Z0-9]'), ''));
        if (target.length < 3) continue;
        final cutoff = math.max(1.0, 0.3 * target.length);
        for (final ph in phrases) {
          final n = _normalizeBarcode(ph);
          // 'WHITE/APRICOT'처럼 나눠 본 이름은 전체 이름이 딱 맞는 색상보다 살짝 뒤로
          final d = _weightedDistance(n, target, cutoff) / target.length +
              (alt == name ? 0 : 0.01);
          if (d <= 0.3) consider(code, d, target.length, n);
        }
      }
    });
    final ranked = per.values.toList()
      ..sort((a, b) {
        final c = a.d.compareTo(b.d);
        return c != 0 ? c : b.len.compareTo(a.len);
      });
    if (ranked.isEmpty) return null;
    final top = ranked.first;
    // 같은 이름을 쓰는 색상 코드가 둘 이상이면(예: LB·LL 둘 다 LIGHT BLUE) 정하지 않습니다.
    final tied = ranked
        .where((r) => (r.d - top.d).abs() < 1e-9 && r.len == top.len)
        .toList();
    if (tied.length > 1) {
      return _ColorHit(ambiguous: tied.map((r) => r.code).toList(), phrase: top.phrase);
    }
    return top;
  }

  /// 라벨에 찍힌 사이즈(M, FREE, SMALL…) 중 이 상품에 있는 것들
  Set<String> _findSizes(String text, List<_Variant> variants) {
    final have = variants.map((v) => v.sizeKey).toSet();
    final found = <String>{};
    final free = _normalizeBarcode('FREE');
    final words =
        text.toUpperCase().split(RegExp(r'[^A-Z0-9\-]+')).where((t) => t.isNotEmpty).toList();
    // 두 단어로 나뉘어 찍힌 사이즈(ONE SIZE, X SMALL, FREE SIZE)
    for (var i = 0; i + 1 < words.length; i++) {
      final pair = words[i] + words[i + 1];
      final alias = _sizeAlias[pair];
      if (alias != null && have.contains(alias)) found.add(alias);
    }
    for (final t in words) {
      var k = _sizeKeyOf(t);
      if (!have.contains(k) &&
          t.length >= 3 &&
          t.length <= 5 &&
          _weightedDistance(_normalizeBarcode(t), free, 1.2) <= 1.2) {
        k = 'F';
      }
      if (have.contains(k)) found.add(k);
    }
    return found;
  }

  /// 가격표에 찍힌 가격이 이 상품 가격과 같은지
  bool _priceIn(String text, ProductInfo p) {
    final price = p.price;
    if (price == null) return false;
    for (final m in RegExp(r'\d{1,3}(?:[,.\s]\d{3})+|\d{4,7}').allMatches(text)) {
      final v = int.tryParse(m.group(0)!.replaceAll(RegExp(r'[,.\s]'), ''));
      if (v == price) return true;
    }
    return false;
  }

  /// 상품명이 같이 찍혀 있으면, 그 이름이 이 상품과 맞는지
  bool _nameMatches(String text, ProductInfo p) {
    final words = text.toUpperCase().split(_nonAlnum).where((w) => w.length >= 3).toList();
    final nameWords = p.name
        .replaceAll(RegExp(r'\([^)]*\)'), ' ')
        .toUpperCase()
        .split(_nonAlnum)
        .where((w) => w.length >= 3)
        .toList();
    if (nameWords.length < 2 || words.isEmpty) return false;
    var hit = 0;
    for (final nw in nameWords) {
      final cut = math.max(1.0, nw.length * 0.25);
      final target = _normalizeBarcode(nw);
      if (words.any((w) => _weightedDistance(_normalizeBarcode(w), target, cut) <= cut)) {
        hit++;
      }
    }
    return hit / nameWords.length >= 0.75;
  }

  /// 같은 상품(기본 품번·색상·사이즈가 같음)이 바코드 형식만 다르게 두 번 들어
  /// 있으면 하나만 남깁니다. 품번 4번째 글자 A~F는 하이픈 있는 바코드
  /// (SN2F3BS003GR-F), G부터는 하이픈 없는 바코드(SN2G3BS003GRF)를 우선합니다.
  bool _preferredFormat(_Variant v) {
    final hy = v.p.barcode.contains('-');
    final ch = v.base.length > 3 ? v.base[3] : '';
    return RegExp(r'[A-F]').hasMatch(ch) ? hy : !hy;
  }

  List<_Variant> _dedupeSame(List<_Variant> vs) {
    String keyOf(_Variant v) => '${v.base}|${v.colorCode}|${v.sizeKey}';
    final groups = <String, _Variant>{};
    for (final v in vs) {
      final cur = groups[keyOf(v)];
      if (cur == null || (!_preferredFormat(cur) && _preferredFormat(v))) {
        groups[keyOf(v)] = v;
      }
    }
    return vs.where((v) => identical(groups[keyOf(v)], v)).toList();
  }

  /// 케어라벨 형식으로 상품을 찾습니다. 품번을 못 찾으면 null,
  /// 찾으면 색상·사이즈로 좁힌 남은 옵션들(1개면 확정).
  ///
  /// 실제 상품 데이터로 오인식을 흉내 내(품번·색상 글자를 한두 개씩 틀리게)
  /// 2,400번 시험해서 다듬었습니다:
  /// - 비슷한 품번이 여럿이면, 라벨에 찍힌 색상·사이즈가 있는 품번으로 정하고
  ///   그래도 여럿이면 버리지 않고 후보로 보여줍니다.
  /// - 색상이 하나뿐인 품번으로 읽혔는데 라벨의 색상 이름이 다르거나, 라벨의
  ///   사이즈가 그 품번에 없으면 → 한두 글자 다른 품번 중 맞는 것을 찾습니다.
  /// - 그렇게 고쳐 찾았거나 비슷한 후보가 남으면 [close]로 표시해서, 확인 없이
  ///   바로 넣지 않고 한 번 묻습니다.
  _LabelMatch? _labelMatch(String text, List<String> tokens) {
    final found = _findBase(tokens);
    if (found == null) return null;
    _BaseHit base = found;
    var close = false;
    final read = _readSizesGlobal(text);

    // 이 옵션들 중 라벨에 찍힌 색상(하나뿐인 색상이면 그 이름이 실제로 찍혀 있어야 함)
    _ColorHit? colorOk(List<_Variant> vs, String? suffix) {
      final c = _findColor(text, vs, suffix);
      if (c == null) return null;
      if (c.implied) {
        for (final v in vs) {
          if (v.colorCode == c.code) {
            return _mentionD(text, v.colorName, v.colorCode) != null ? c : null;
          }
        }
        return null;
      }
      return c;
    }

    List<_Variant> narrow(List<_Variant> vs, _ColorHit? c) {
      if (c == null) return vs;
      if (c.isAmbiguous) {
        final set = c.ambiguous.toSet();
        return vs.where((v) => set.contains(v.colorCode)).toList();
      }
      return vs.where((v) => v.colorCode == c.code).toList();
    }

    bool hasReadSize(List<_Variant> vs) => vs.any((v) => read.contains(v.sizeKey));

    if (base.isAmbiguous) {
      final scored = <_BaseScore>[];
      for (final b in base.ambiguous) {
        final bvs = _byBase[b.key] ?? const <_Variant>[];
        final c = colorOk(bvs, b.suffix);
        final nv = narrow(bvs, c);
        scored.add(_BaseScore(b, c, nv, read.isEmpty || hasReadSize(nv)));
      }
      var ok = scored.where((x) => x.color != null).toList();
      if (ok.isEmpty) ok = _anyColorWord(text) ? <_BaseScore>[] : scored;
      if (ok.any((x) => x.sizeOk)) ok = ok.where((x) => x.sizeOk).toList();
      ok.sort((a, b) => a.hit.dist.compareTo(b.hit.dist));
      if (ok.isEmpty) return null;
      if (ok.length == 1 || ok[1].hit.dist - ok[0].hit.dist >= 0.3) {
        base = ok.first.hit;
        close = ok.length > 1;
      } else {
        // 거의 똑같이 비슷한 품번이 여럿: 버리지 않고 후보로 보여줍니다.
        final tied = ok.where((x) => x.hit.dist - ok.first.hit.dist < 0.3);
        var merged = <_Variant>[for (final x in tied) ...x.variants];
        if (read.isNotEmpty) {
          final f = merged.where((v) => read.contains(v.sizeKey)).toList();
          if (f.isNotEmpty) merged = f;
        }
        final deduped = _dedupeSame(merged);
        if (deduped.isEmpty) return null;
        return _LabelMatch(
          _BaseHit(key: ok.first.hit.key, dist: math.max(ok.first.hit.dist, 1.0)),
          deduped.take(12).toList(),
          close: true,
        );
      }
    }

    var vs = _byBase[base.key] ?? const <_Variant>[];
    var color = _findColor(text, vs, base.suffix);

    // 색상이 하나뿐인 품번인데 라벨의 색상 이름이 그 색상이 아니면
    var impliedMismatch = false;
    final c0 = color;
    if (c0 != null && c0.implied) {
      var mentioned = false;
      for (final v in vs) {
        if (v.colorCode == c0.code) {
          mentioned = _mentionD(text, v.colorName, v.colorCode) != null;
          break;
        }
      }
      impliedMismatch = !mentioned && _anyColorWord(text);
    }
    // 라벨의 사이즈가 이 품번(+색상)에 없으면
    bool sizeMissing() => read.isNotEmpty && !hasReadSize(narrow(vs, color));

    final noColor = color == null && vs.map((v) => v.colorCode).toSet().length > 1;
    if (noColor || impliedMismatch || sizeMissing()) {
      // 한두 글자 다른 품번 중 라벨의 색상(·사이즈)이 있는 상품을 찾습니다.
      final alts = <_AltBase>[];
      for (final k in _baseKeys) {
        if (k == base.key || (k.length - base.key.length).abs() > 1) continue;
        final d = _weightedDistance(base.key, k, 1.2);
        if (d > 1.2) continue;
        final kvs = _byBase[k] ?? const <_Variant>[];
        final c = colorOk(kvs, base.suffix);
        if (c == null || c.isAmbiguous) continue;
        if (read.isNotEmpty && !hasReadSize(narrow(kvs, c))) continue;
        alts.add(_AltBase(k, d, c));
      }
      alts.sort((a, b) => a.d.compareTo(b.d));
      _AltBase? pick = alts.length == 1 ? alts.first : null;
      if (pick == null && alts.length > 1) {
        final fit = alts
            .where((a) => (_byBase[a.k] ?? const <_Variant>[]).any((v) =>
                v.colorCode == a.c.code &&
                (_nameMatches(text, v.p) || _priceIn(text, v.p))))
            .toList();
        if (fit.length == 1) {
          pick = fit.first;
        } else if (alts[1].d - alts[0].d >= 0.3) {
          pick = alts.first;
          close = true;
        }
      }
      if (pick != null) {
        base = _BaseHit(
          key: pick.k,
          dist: math.max(base.dist, pick.d),
          suffix: base.suffix,
          sizeTail: base.sizeTail,
        );
        vs = _byBase[pick.k] ?? const <_Variant>[];
        color = pick.c;
      } else if (alts.length > 1) {
        vs = [
          for (final a in alts)
            ...(_byBase[a.k] ?? const <_Variant>[]).where((v) => v.colorCode == a.c.code),
        ];
        base = _BaseHit(
          key: base.key,
          dist: math.max(base.dist, 1.0),
          suffix: base.suffix,
          sizeTail: base.sizeTail,
        );
        color = null;
        close = true;
      } else if (impliedMismatch || sizeMissing()) {
        close = true; // 고칠 후보도 없으니 확인을 받습니다.
      }
    }

    vs = narrow(vs, color);
    // 품번 뒤에 색상·사이즈가 붙어 읽힌 경우(SN2G3BS003GRF)의 사이즈 부분도 봅니다.
    var sizeText = text;
    final tail = base.sizeTail;
    if (tail != null && tail.isNotEmpty) {
      final t = tail == '5' ? 'S' : (tail == '05' ? 'OS' : tail);
      sizeText = '$text\n$t';
    }
    final sizes = _findSizes(sizeText, vs);
    if (sizes.length == 1) {
      final s = sizes.first;
      vs = vs.where((v) => v.sizeKey == s).toList();
    }
    if (vs.isEmpty) return null;
    return _LabelMatch(base, _dedupeSame(vs), close: close);
  }
}


/// 케어라벨 형식 매칭용으로 상품마다 미리 계산해두는 값
class _Variant {
  final ProductInfo p;
  final String base; // 기본 품번(라벨에 찍힌 10자리)
  final String colorCode; // 색상 코드(WH, NA…)
  String colorName; // 색상 이름(WHITE, NAVY…)
  final String sizeKey; // 사이즈(F, S, M…)

  _Variant(this.p, this.base, this.colorCode, this.colorName, this.sizeKey);
}

class _BaseHit {
  final String key; // 정규화한 기본 품번
  final double dist; // 0이면 정확히 읽힘
  final String? suffix; // 품번 뒤에 붙어 읽힌 색상 코드
  final String? sizeTail; // 그 뒤에 붙어 읽힌 사이즈
  final List<_BaseHit> ambiguous; // 비슷한 품번이 여럿일 때

  const _BaseHit({
    this.key = '',
    this.dist = 0,
    this.suffix,
    this.sizeTail,
    this.ambiguous = const [],
  });

  bool get isAmbiguous => ambiguous.isNotEmpty;
}

class _ColorHit {
  final String code;
  final double d;
  final int len;
  final String phrase;
  final bool implied; // 색상이 하나뿐이라 저절로 정해짐
  final List<String> ambiguous; // 같은 이름의 색상 코드가 여럿

  const _ColorHit({
    this.code = '',
    this.d = 0,
    this.len = 0,
    this.phrase = '',
    this.implied = false,
    this.ambiguous = const [],
  });

  bool get isAmbiguous => ambiguous.isNotEmpty;
}

class _AltBase {
  final String k;
  final double d;
  final _ColorHit c;

  const _AltBase(this.k, this.d, this.c);
}

class _LabelMatch {
  final _BaseHit base;
  final List<_Variant> variants;

  /// 비슷한 다른 품번이 남아 있거나 품번을 고쳐서 찾은 경우(확인 필요)
  final bool close;

  const _LabelMatch(this.base, this.variants, {this.close = false});
}

/// 품번 후보 글자(줄을 넘어 이어붙였는지, 첫·마지막 조각 길이)
class _BaseCand {
  final String n;
  final bool joined;
  final int firstLen;
  final int lastLen;

  const _BaseCand(this.n, this.joined, this.firstLen, this.lastLen);
}

/// 비슷한 품번 후보 하나에 대해 라벨의 색상·사이즈가 맞는지
class _BaseScore {
  final _BaseHit hit;
  final _ColorHit? color;
  final List<_Variant> variants;
  final bool sizeOk;

  const _BaseScore(this.hit, this.color, this.variants, this.sizeOk);
}
