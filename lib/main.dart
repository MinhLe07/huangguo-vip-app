// 修复 main.dart 的问题:
// 1. 详情 API 改成 /api/videos/{id} (JSON), 不再解析 HTML
// 2. 列表分页: 读取 pagination.pages, 可切换自动拉满所有页
// 3. 封面 URL 先按 _cleanCoverUrl 去掉 auth_key 防失效，失败时自动回退原始 URL
// 4. 封面图下载后检测文件头，若非明文图片则使用 AES-128-CBC / PKCS7 解密
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:pointycastle/export.dart' as pc;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

const String _apiBase = 'https://huangguoai.com';
const List<
  String
> _coverHosts = [
  'https://pic.qnlycc.cn',
  'https://pic.drleao.cn',
];

final Uint8List _coverKey = Uint8List.fromList(utf8.encode('f5d965df75336270'));
final Uint8List _coverIv = Uint8List.fromList(utf8.encode('97b60394abc2fbe1'));

/// false: 滚动分页加载（启动快、避免一次发出 148 个请求）
/// true: 按作者注释在后台自动拉满全部页码
const bool _autoFetchAllPages = false;

const Map<
  String,
  String
> _requestHeaders = {
  'Accept': 'application/json',
  'User-Agent':
      'Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15',
  'Referer': '$_apiBase/',
};

const Map<
  String,
  String
> _imageHeaders = {
  'User-Agent':
      'Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15',
  'Referer': '$_apiBase/',
};

final Map<
  String,
  Uint8List
> _coverMemoryCache = {};
const int _maxCachedCovers = 150;

void _putCoverCache(String key, Uint8List bytes) {
  if (_coverMemoryCache.length >= _maxCachedCovers &&
      !_coverMemoryCache.containsKey(key)) {
    _coverMemoryCache.remove(_coverMemoryCache.keys.first);
  }
  _coverMemoryCache[key] = bytes;
}

bool _isValidImageBytes(Uint8List b) {
  // JPEG: FF D8 FF
  if (b.length >= 3 && b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF) {
    return true;
  }
  // PNG: 89 50 4E 47 0D 0A 1A 0A
  if (b.length >= 8 &&
      b[0] == 0x89 &&
      b[1] == 0x50 &&
      b[2] == 0x4E &&
      b[3] == 0x47 &&
      b[4] == 0x0D &&
      b[5] == 0x0A &&
      b[6] == 0x1A &&
      b[7] == 0x0A) {
    return true;
  }
  // WebP: RIFF....WEBP
  if (b.length >= 12 &&
      b[0] == 0x52 &&
      b[1] == 0x49 &&
      b[2] == 0x46 &&
      b[3] == 0x46 &&
      b[8] == 0x57 &&
      b[9] == 0x45 &&
      b[10] == 0x42 &&
      b[11] == 0x50) {
    return true;
  }
  // GIF: GIF8
  if (b.length >= 4 &&
      b[0] == 0x47 &&
      b[1] == 0x49 &&
      b[2] == 0x46 &&
      b[3] == 0x38) {
    return true;
  }
  return false;
}

Uint8List? _decryptCoverBytes(Uint8List rawBytes) {
  if (_isValidImageBytes(rawBytes)) return rawBytes;
  if (rawBytes.isEmpty || rawBytes.length % 16 != 0) return null;
  try {
    final params = pc.PaddedBlockCipherParameters(
      pc.ParametersWithIV<
        pc.KeyParameter
      >(
        pc.KeyParameter(_coverKey),
        _coverIv,
      ),
      null,
    );
    final cipher = pc.PaddedBlockCipherImpl(
      pc.PKCS7Padding(),
      pc.CBCBlockCipher(pc.AESEngine()),
    );
    cipher.init(false, params);
    final decrypted = cipher.process(rawBytes);
    return _isValidImageBytes(decrypted) ? decrypted : null;
  } catch (e) {
    debugPrint('AES decrypt error: $e');
    return null;
  }
}

/// 去掉 CDN auth_key, 防止图片 24h 后失效 403
String _cleanCoverUrl(String url) {
  final idx = url.indexOf('?');
  return idx > 0 ? url.substring(0, idx) : url;
}

List<
  String
> _buildCoverCandidates(String rawUrl) {
  final trimmed = rawUrl.trim();
  if (trimmed.isEmpty) return const [];

  final bases = <
    String
  >[];
  if (trimmed.startsWith('//')) {
    bases.add('https:$trimmed');
  } else if (trimmed.startsWith('/')) {
    for (final host in _coverHosts) {
      bases.add('$host$trimmed');
    }
  } else {
    bases.add(trimmed);
  }

  final out = <
    String
  >[];
  for (final u in bases) {
    final cleaned = _cleanCoverUrl(u);
    if (!out.contains(cleaned)) out.add(cleaned);
    if (!out.contains(u)) out.add(u);
  }
  return out;
}

int _parseInt(dynamic value, {int fallback = 0}) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse(value?.toString() ?? '') ?? fallback;
}

double _parseDouble(dynamic value, {double fallback = 0.0}) {
  if (value is double) return value;
  if (value is num) return value.toDouble();
  return double.tryParse(value?.toString() ?? '') ?? fallback;
}

void main() => runApp(const HuangguoVIPApp());

class HuangguoVIPApp extends StatelessWidget {
  const HuangguoVIPApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: '黄果短剧 VIP版',
        theme: ThemeData(
          colorScheme: ColorScheme.fromSeed(
            seedColor: Colors.amber,
            brightness: Brightness.dark,
          ),
          useMaterial3: true,
        ),
        home: const HomePage(),
      );
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<
    HomePage
  > createState() => _HomePageState();
}

class _HomePageState extends State<
  HomePage
> {
  final List<
    Map<
      String,
      dynamic
    >
  > _dramas = [];
  final Set<
    String
  > _dramaIds = {};
  bool _loading = true;
  bool _loadingMore = false;
  bool _hasMore = true;
  int _currentPage = 1;
  int _loadedPages = 0;
  int? _totalPages;
  int _loadGeneration = 0;
  String _filterStatus = 'all'; // all/finished/unfinished
  String _filterSort = 'hot'; // hot/new
  bool _isVIP = true;
  String? _errorMsg;

  @override
  void initState() {
    super.initState();
    _loadVIPStatus();
    _loadDramas(reset: true);
  }

  @override
  void dispose() {
    _loadGeneration++;
    super.dispose();
  }

  Future<
    void
  > _loadVIPStatus() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() => _isVIP = prefs.getBool('isVIP') ?? true);
  }

  int? _extractTotalPages(dynamic pagination) {
    if (pagination is num) {
      final v = pagination.toInt();
      return v > 0 ? v : null;
    }
    if (pagination is Map) {
      final rawPages = pagination['pages'] ??
          pagination['total_pages'] ??
          pagination['last_page'] ??
          pagination['totalPages'];
      if (rawPages != null) {
        final v = _parseInt(rawPages, fallback: 0);
        if (v > 0) return v;
      }
      final total = _parseInt(pagination['total'], fallback: 0);
      final perPage = _parseInt(
        pagination['size'] ??
            pagination['per_page'] ??
            pagination['page_size'] ??
            pagination['limit'],
        fallback: 0,
      );
      if (total > 0 && perPage > 0) {
        return (total / perPage).ceil();
      }
    }
    return null;
  }

Future<
    void
  > _loadDramas({bool reset = false}) async {
    if (reset) {
      _loadGeneration++;
      final gen = _loadGeneration;
      setState(() {
        _dramas.clear();
        _dramaIds.clear();
        _currentPage = 1;
        _loadedPages = 0;
        _totalPages = null;
        _hasMore = true;
        _loading = true;
        _loadingMore = false;
        _errorMsg = null;
      });
      final ok = await _fetchPage(page: 1, gen: gen);
      if (!ok || !mounted || gen != _loadGeneration || !_hasMore) return;
      if (_autoFetchAllPages) {
        _autoFetchRemaining(gen);
        return;
      }
      if (_filterStatus != 'all') {
        int extraTries = 0;
        while (mounted &&
            gen == _loadGeneration &&
            _hasMore &&
            _dramas.length < 12 &&
            extraTries < 9) {
          if (_loadingMore) break;
          extraTries++;
          await Future<
            void
          >.delayed(const Duration(milliseconds: 250));
          if (!mounted || gen != _loadGeneration || !_hasMore || _loadingMore) {
            break;
          }
          final nextOk = await _fetchPage(page: _currentPage, gen: gen);
          if (!nextOk) break;
        }
      }
      return;
    }

    if (_loading || _loadingMore || !_hasMore) return;
    final gen = _loadGeneration;
    final startCount = _dramas.length;
    final ok = await _fetchPage(page: _currentPage, gen: gen);
    if (!ok || _filterStatus == 'all') return;
    int extraTries = 0;
    while (mounted &&
        gen == _loadGeneration &&
        _hasMore &&
        _dramas.length == startCount &&
        extraTries < 4) {
      if (_loadingMore) break;
      extraTries++;
      await Future<
        void
      >.delayed(const Duration(milliseconds: 250));
      if (!mounted || gen != _loadGeneration || !_hasMore || _loadingMore) {
        break;
      }
      final nextOk = await _fetchPage(page: _currentPage, gen: gen);
      if (!nextOk) break;
    }
  }

  Future<
    void
  > _autoFetchRemaining(int gen) async {
    while (mounted && gen == _loadGeneration && _hasMore) {
      await Future<
        void
      >.delayed(const Duration(milliseconds: 250));
      if (!mounted || gen != _loadGeneration || !_hasMore) break;
      final ok = await _fetchPage(page: _currentPage, gen: gen);
      if (!ok) break;
    }
  }

  Future<
    bool
  > _fetchPage({required int page, required int gen}) async {
    if (page > 1 && _loadingMore) return false;
    if (page > 1 && mounted && gen == _loadGeneration) {
      setState(() {
        _loadingMore = true;
        _errorMsg = null;
      });
    }

    try {
      final params = <
        String,
        String
      >{
        'page': page.toString(),
        'sort': _filterSort,
      };
      final uri =
          Uri.parse('$_apiBase/api/videos').replace(queryParameters: params);
      final response = await http
          .get(uri, headers: _requestHeaders)
          .timeout(const Duration(seconds: 15));

      if (!mounted || gen != _loadGeneration) return false;

      if (response.statusCode == 200) {
        final decoded = json.decode(response.body);
        if (decoded is Map<
              String,
              dynamic
            > &&
            decoded['status'] == 1 &&
            decoded['data'] is Map<
              String,
              dynamic
            >) {
          final dataMap = decoded['data'] as Map<
            String,
            dynamic
          >;
          final items = (dataMap['items'] as List<
                dynamic
              >?) ??
              [];
          final parsedPages = _extractTotalPages(dataMap['pagination']);

          setState(() {
            for (final item in items) {
              if (item is! Map) continue;
              final idStr = (item['id'] ?? '').toString();
              if (idStr.isEmpty || _dramaIds.contains(idStr)) continue;
              _dramaIds.add(idStr);

              final isFinished =
                  item['is_finished'] == true || item['is_finished'] == 1;
              if (_filterStatus == 'finished' && !isFinished) continue;
              if (_filterStatus == 'unfinished' && isFinished) continue;

              _dramas.add({
                'id': idStr,
                'title': (item['title'] ?? '').toString(),
                'cover': (item['cover'] ?? '').toString(),
                'score': _parseDouble(item['score']),
                'episodes': _parseInt(item['episode_count'], fallback: 1),
                'isFinished': isFinished,
                'tags': (item['tags'] as List<
                      dynamic
                    >?) ??
                    [],
                'desc': (item['description'] ?? '').toString(),
              });
            }
            if (parsedPages != null) _totalPages = parsedPages;
            _loadedPages = page;
            _currentPage = page + 1;
            _hasMore = items.isNotEmpty &&
                (_totalPages == null || _currentPage <= _totalPages!);
            _loading = false;
            _loadingMore = false;
          });
          return true;
        }
        setState(() {
          _errorMsg = '数据格式异常';
          _loading = false;
          _loadingMore = false;
        });
        return false;
      }

      final bodyText = response.body.trim().replaceAll('\n', ' ');
      final shortBody =
          bodyText.length > 120 ? bodyText.substring(0, 120) : bodyText;
      setState(() {
        _errorMsg = shortBody.isEmpty
            ? 'HTTP ${response.statusCode}'
            : 'HTTP ${response.statusCode}: $shortBody';
        _loading = false;
        _loadingMore = false;
      });
      return false;
    } catch (e) {
      debugPrint('API error: $e');
      if (!mounted || gen != _loadGeneration) return false;
      setState(() {
        _errorMsg = '$e';
        _loading = false;
        _loadingMore = false;
      });
      return false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            const Text('黄果短剧'),
            if (_isVIP)
              Container(
                margin: const EdgeInsets.only(left: 8),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.amber,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: const Text(
                  'VIP',
                  style: TextStyle(
                    color: Colors.black,
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            if (_autoFetchAllPages && _totalPages != null && _loadedPages > 0)
              Padding(
                padding: const EdgeInsets.only(left: 8),
                child: Text(
                  '$_loadedPages/$_totalPages',
                  style: const TextStyle(fontSize: 12, color: Colors.grey),
                ),
              ),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.filter_list),
            onPressed: _showFilterDialog,
          ),
          IconButton(
            icon: const Icon(Icons.history),
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (context) => const HistoryPage()),
            ),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _dramas.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _errorMsg == null ? '没有数据' : '加载失败: $_errorMsg',
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 12),
                        ElevatedButton(
                          onPressed: () => _loadDramas(reset: true),
                          child: const Text('重试'),
                        ),
                      ],
                    ),
                  ),
                )
              : NotificationListener<
                  ScrollNotification
                >(
                  onNotification: (notif) {
                    if (!_autoFetchAllPages && notif is ScrollEndNotification) {
                      final pix =
                          notif.metrics.maxScrollExtent - notif.metrics.pixels;
                      if (pix < 400) _loadDramas();
                    }
                    return false;
                  },
                  child: GridView.builder(
                    padding: const EdgeInsets.all(8),
                    gridDelegate:
                        const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 3,
                      childAspectRatio: 3 / 4,
                      crossAxisSpacing: 8,
                      mainAxisSpacing: 8,
                    ),
                    itemCount: _dramas.length + (_loadingMore ? 1 : 0),
                    itemBuilder: (context, index) {
                      if (index == _dramas.length) {
                        return const Center(
                          child: CircularProgressIndicator(strokeWidth: 2),
                        );
                      }
                      final drama = _dramas[index];
                      return DramaCard(
                        drama: drama,
                        onTap: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (context) => DetailPage(
                              dramaId: drama['id'].toString(),
                              dramaTitle: drama['title'].toString(),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
    );
  }

  void _showFilterDialog() {
    String tempSort = _filterSort;
    String tempStatus = _filterStatus;

    showDialog<
      void
    >(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('筛选条件'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('排序'),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: ['hot', 'new']
                    .map(
                      (s) => ChoiceChip(
                        label: Text(s == 'hot' ? '最热' : '最新'),
                        selected: tempSort == s,
                        onSelected: (_) => setDialogState(() => tempSort = s),
                      ),
                    )
                    .toList(),
              ),
              const SizedBox(height: 16),
              const Text('状态'),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: ['all', 'finished', 'unfinished']
                    .map(
                      (s) => ChoiceChip(
                        label: Text(
                          s == 'all'
                              ? '全部'
                              : s == 'finished'
                                  ? '已完结'
                                  : '连载中',
                        ),
                        selected: tempStatus == s,
                        onSelected: (_) =>
                            setDialogState(() => tempStatus = s),
                      ),
                    )
                    .toList(),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () {
                Navigator.pop(ctx);
                _onFilterChange(tempSort, tempStatus);
              },
              child: const Text('确定'),
            ),
          ],
        ),
      ),
    );
  }

  void _onFilterChange(String sort, String status) {
    setState(() {
      _filterSort = sort;
      _filterStatus = status;
    });
    _loadDramas(reset: true);
  }
}

class _DramaCoverImage extends StatefulWidget {
  final String rawUrl;
  final double? height;
  final double iconSize;

  const _DramaCoverImage({
    super.key,
    required this.rawUrl,
    this.height,
    this.iconSize = 24,
  });

  @override
  State<
    _DramaCoverImage
  > createState() => _DramaCoverImageState();
}

class _DramaCoverImageState extends State<
  _DramaCoverImage
> {
  Uint8List? _bytes;
  bool _loading = true;
  String? _errorLabel;
  int _reqId = 0;

  @override
  void initState() {
    super.initState();
    _loadCover();
  }

  @override
  void didUpdateWidget(covariant _DramaCoverImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.rawUrl != widget.rawUrl) {
      _loadCover();
    }
  }

  Future<
    void
  > _loadCover() async {
    final req = ++_reqId;
    final candidates = _buildCoverCandidates(widget.rawUrl);
    if (candidates.isEmpty) {
      if (!mounted || req != _reqId) return;
      setState(() {
        _bytes = null;
        _loading = false;
        _errorLabel = '';
      });
      return;
    }

    final cacheKey = candidates.first;
    final cached = _coverMemoryCache[cacheKey];
    if (cached != null) {
      if (!mounted || req != _reqId) return;
      setState(() {
        _bytes = cached;
        _loading = false;
        _errorLabel = null;
      });
      return;
    }

    if (mounted) {
      setState(() {
        _bytes = null;
        _loading = true;
        _errorLabel = null;
      });
    }

    String lastErr = '加载失败';
    for (final url in candidates) {
      try {
        final resp = await http
            .get(Uri.parse(url), headers: _imageHeaders)
            .timeout(const Duration(seconds: 15));
        if (!mounted || req != _reqId) return;

        if (resp.statusCode == 200) {
          final plain = _decryptCoverBytes(resp.bodyBytes);
          if (plain != null) {
            _putCoverCache(cacheKey, plain);
            setState(() {
              _bytes = plain;
              _loading = false;
              _errorLabel = null;
            });
            return;
          }
          lastErr = '解密失败(${resp.bodyBytes.length}B)';
        } else {
          lastErr = 'HTTP ${resp.statusCode}';
        }
      } catch (e) {
        debugPrint('Cover fetch error ($url): $e');
        lastErr = '网络异常';
      }
    }

    if (!mounted || req != _reqId) return;
    setState(() {
      _bytes = null;
      _loading = false;
      _errorLabel = lastErr;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_bytes != null) {
      return Image.memory(
        _bytes!,
        height: widget.height,
        width: double.infinity,
        fit: BoxFit.cover,
        gaplessPlayback: true,
        errorBuilder: (_, __, ___) => Container(
          height: widget.height,
          width: double.infinity,
          color: Colors.grey[800],
          child: Center(
            child: Icon(Icons.image_not_supported, size: widget.iconSize),
          ),
        ),
      );
    }

    if (_loading) {
      return Container(
        height: widget.height,
        width: double.infinity,
        color: Colors.grey[850],
        child: const Center(
          child: SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    }

    if ((_errorLabel ?? '').isEmpty) {
      return Container(
        height: widget.height,
        width: double.infinity,
        color: Colors.grey[800],
        child: Center(child: Icon(Icons.movie, size: widget.iconSize)),
      );
    }

    return Container(
      height: widget.height,
      width: double.infinity,
      color: Colors.grey[800],
      padding: const EdgeInsets.all(4),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.image_not_supported, size: widget.iconSize),
            const SizedBox(height: 4),
            Text(
              _errorLabel!,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 9, color: Colors.white70),
            ),
          ],
        ),
      ),
    );
  }
}

class DramaCard extends StatelessWidget {
  final Map<
    String,
    dynamic
  > drama;
  final VoidCallback onTap;

  const DramaCard({super.key, required this.drama, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final cover = (drama['cover'] ?? '').toString();
    final title = (drama['title'] ?? '').toString();
    final score = _parseDouble(drama['score']);
    final episodes = _parseInt(drama['episodes'], fallback: 1);
    final isFinished = drama['isFinished'] == true;

    return GestureDetector(
      onTap: onTap,
      child: Card(
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: _DramaCoverImage(
                key: ValueKey(cover),
                rawUrl: cover,
                iconSize: 22,
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _TranslatedText(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.amber,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          score.toStringAsFixed(1),
                          style: const TextStyle(
                            fontSize: 10,
                            color: Colors.black,
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          isFinished ? '全$episodes集' : '更新至$episodes集',
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 10,
                            color: Colors.grey,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class DetailPage extends StatefulWidget {
  final String dramaId;
  final String dramaTitle;

  const DetailPage({
    super.key,
    required this.dramaId,
    required this.dramaTitle,
  });

  @override
  State<
    DetailPage
  > createState() => _DetailPageState();
}

class _DetailPageState extends State<
  DetailPage
> {
  Map<
    String,
    dynamic
  >? _drama;
  bool _loading = true;
  String? _errorMsg;

  @override
  void initState() {
    super.initState();
    _loadDetail();
  }

  Future<
    void
  > _loadDetail() async {
    setState(() {
      _loading = true;
      _errorMsg = null;
    });
    try {
      final response = await http
          .get(
            Uri.parse('$_apiBase/api/videos/${widget.dramaId}'),
            headers: _requestHeaders,
          )
          .timeout(const Duration(seconds: 10));

      if (!mounted) return;

      if (response.statusCode == 200) {
        final decoded = json.decode(response.body);
        if (decoded is Map<
              String,
              dynamic
            > &&
            decoded['status'] == 1 &&
            decoded['data'] is Map<
              String,
              dynamic
            >) {
          final d = decoded['data'] as Map<
            String,
            dynamic
          >;
          final rawTotal = _parseInt(d['episode_count']);
          final totalEpisodes = rawTotal > 0 ? rawTotal : 0;
          setState(() {
            _drama = {
              'id': (d['id'] ?? widget.dramaId).toString(),
              'title': (d['title'] ?? widget.dramaTitle).toString(),
              'cover': (d['cover'] ?? '').toString(),
              'desc': (d['description'] ?? '').toString(),
              'score': _parseDouble(d['score']),
              'totalEpisodes': totalEpisodes,
              'isFinished': d['is_finished'] == true || d['is_finished'] == 1,
              'tags': (d['tags'] as List<
                    dynamic
                  >?) ??
                  [],
              'episodes': List<
                int
              >.generate(totalEpisodes, (i) => i + 1),
              // 剧集播放信息: 详情 API 没有 epPlaySrcs, 需走播放接口拿 m3u8
              'epPlaySrcs': <
                String,
                String
              >{},
            };
            _loading = false;
          });
          return;
        }
        setState(() {
          _errorMsg = '数据格式异常';
          _loading = false;
        });
      } else {
        setState(() {
          _errorMsg = 'HTTP ${response.statusCode}';
          _loading = false;
        });
      }
    } catch (e) {
      debugPrint('Detail error: $e');
      if (!mounted) return;
      setState(() {
        _errorMsg = '$e';
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cover = (_drama?['cover'] ?? '').toString();
    final tags = (_drama?['tags'] as List<
          dynamic
        >?) ??
        [];
    final episodes = (_drama?['episodes'] as List<
          int
        >?) ??
        [];

    return Scaffold(
      appBar: AppBar(
        title: _TranslatedText(
          (_drama?['title'] ?? widget.dramaTitle).toString(),
          overflow: TextOverflow.ellipsis,
        ),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _drama == null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _errorMsg == null ? '加载失败' : '加载失败: $_errorMsg',
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 12),
                        ElevatedButton(
                          onPressed: _loadDetail,
                          child: const Text('重试'),
                        ),
                      ],
                    ),
                  ),
                )
              : SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _DramaCoverImage(
                        key: ValueKey('detail_$cover'),
                        rawUrl: cover,
                        height: 220,
                        iconSize: 40,
                      ),
                      Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _TranslatedText(
                              _drama!['title'].toString(),
                              style: const TextStyle(
                                fontSize: 20,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            const SizedBox(height: 8),
                            Row(
                              children: [
                                Text(
                                  _drama!['isFinished'] == true ? '已完结' : '连载中',
                                  style: const TextStyle(color: Colors.amber),
                                ),
                                const SizedBox(width: 12),
                                Text('共${_drama!['totalEpisodes']}集'),
                                const SizedBox(width: 12),
                                Text(
                                  '${(_drama!['score'] as double).toStringAsFixed(1)}分',
                                ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: tags
                                  .map(
                                    (t) => Chip(
                                      label: Text(
                                        t is Map
                                            ? (t['name'] ?? t).toString()
                                            : t.toString(),
                                      ),
                                      backgroundColor:
                                          Colors.amber.withValues(alpha: 0.2),
                                    ),
                                  )
                                  .toList(),
                            ),
                            const SizedBox(height: 12),
                            _TranslatedText(
                              _drama!['desc'].toString(),
                              style: const TextStyle(
                                fontSize: 13,
                                color: Colors.grey,
                              ),
                            ),
                             
                            const SizedBox(height: 24),
                            const Text(
                              '剧集列表',
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            const SizedBox(height: 8),
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: episodes
                                  .map(
                                    (ep) => ElevatedButton(
                                      onPressed: () => _playEpisode(ep),
                                      child: Text('第$ep集'),
                                    ),
                                  )
                                  .toList(),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
    );
  }

  void _playEpisode(int ep) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) => VideoPlayerWebViewPage(
          dramaId: widget.dramaId,
          dramaTitle: (_drama?['title'] ?? widget.dramaTitle).toString(),
          episode: ep,
        ),
      ),
    );
  }
}

class VideoPlayerWebViewPage extends StatefulWidget {
  final String dramaId;
  final String dramaTitle;
  final int episode;

  const VideoPlayerWebViewPage({
    super.key,
    required this.dramaId,
    required this.dramaTitle,
    required this.episode,
  });

  @override
  State<
    VideoPlayerWebViewPage
  > createState() => _VideoPlayerWebViewPageState();
}

class _VideoPlayerWebViewPageState extends State<
  VideoPlayerWebViewPage
> {
  late final WebViewController _controller;
  int _progress = 0;
  String? _errorMsg;
  bool _fullscreenShown = false;

  String get _episodeUrl =>
      '$_apiBase/video/${widget.dramaId}/ep-${widget.episode}/';

  String get _seriesUrl => '$_apiBase/video/${widget.dramaId}/';

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0xFF000000))
      ..setNavigationDelegate(
        NavigationDelegate(
          onProgress: (int progress) {
            if (!mounted) return;
            setState(() => _progress = progress);
          },
          onPageStarted: (_) {
            if (!mounted) return;
            setState(() {
              _errorMsg = null;
              _progress = 0;
            });
          },
          onPageFinished: (_) {
            if (!mounted) return;
            setState(() => _progress = 100);
          },
          onWebResourceError: (WebResourceError error) {
            if (!mounted) return;
            if (error.isForMainFrame == true) {
              setState(() => _errorMsg = error.description);
            }
          },
          onNavigationRequest: (NavigationRequest request) {
            final scheme = Uri.tryParse(request.url)?.scheme.toLowerCase();
            if (scheme == 'http' ||
                scheme == 'https' ||
                scheme == 'about' ||
                scheme == 'data' ||
                scheme == 'blob') {
              return NavigationDecision.navigate;
            }
            return NavigationDecision.prevent;
          },
        ),
      )
      ..loadRequest(Uri.parse(_episodeUrl));

    final platform = _controller.platform;
    if (platform is AndroidWebViewController) {
      platform.setMediaPlaybackRequiresUserGesture(false);
      platform.setCustomWidgetCallbacks(
        onShowCustomWidget: (customView, callback) {
          _fullscreenShown = true;
          Navigator.of(context)
              .push(
                MaterialPageRoute<
                  void
                >(
                  fullscreenDialog: true,
                  builder: (ctx) => Scaffold(
                    backgroundColor: Colors.black,
                    body: SafeArea(child: customView),
                  ),
                ),
              )
              .whenComplete(() {
                _fullscreenShown = false;
              });
        },
        onHideCustomWidget: () {
          if (_fullscreenShown &&
              mounted &&
              Navigator.of(context).canPop()) {
            Navigator.of(context).pop();
          }
        },
      );
    }
  }

  void _openUrl(String url) {
    setState(() {
      _errorMsg = null;
      _progress = 0;
    });
    _controller.loadRequest(Uri.parse(url));
  }

  void _reload() {
    setState(() {
      _errorMsg = null;
      _progress = 0;
    });
    _controller.reload();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: _TranslatedText(
          widget.dramaTitle,
          suffix: ' · 第${widget.episode}集',
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.list),
            tooltip: 'Trang phim',
            onPressed: () => _openUrl(_seriesUrl),
          ),
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Tải lại',
            onPressed: _reload,
          ),
        ],
      ),
      body: Column(
        children: [
          if (_progress < 100)
            LinearProgressIndicator(
              value: _progress > 0 ? _progress / 100.0 : null,
            ),
          Expanded(
            child: _errorMsg != null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            'Không tải được trang phát: $_errorMsg',
                            textAlign: TextAlign.center,
                          ),
                          const SizedBox(height: 12),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            alignment: WrapAlignment.center,
                            children: [
                              ElevatedButton(
                                onPressed: _reload,
                                child: const Text('Thử lại'),
                              ),
                              OutlinedButton(
                                onPressed: () => _openUrl(_seriesUrl),
                                child: const Text('Mở trang phim'),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  )
                : WebViewWidget(controller: _controller),
          ),
        ],
      ),
    );
  }
}

class _TitleTranslator {
  static const String _prefsKey = 'hg_vi_title_cache_v1';
  static const int _maxBatchSize = 15;
  static const int _maxSingleThreshold = 50;
  static const int _maxCacheEntries = 600;

  static final Map<
    String,
    String
  > _cache = <
    String,
    String
  >{};
  static final Set<
    String
  > _pending = <
    String
  >{};
  static final Set<
    String
  > _failed = <
    String
  >{};
  static final ValueNotifier<
    int
  > revision = ValueNotifier<
    int
  >(0);

  static bool _loaded = false;
  static bool _loadingCache = false;
  static bool _scheduled = false;
  static bool _running = false;
  static final RegExp _cjkRegex = RegExp(r'[\u4e00-\u9fff]');

  static bool _needsTranslation(String text) {
    final clean = text.trim();
    return clean.isNotEmpty && _cjkRegex.hasMatch(clean);
  }

  static String lookup(String raw) {
    final key = raw.trim();
    if (key.isEmpty) return raw;
    return _cache[key] ?? raw;
  }

  static Future<
    void
  > _ensureLoaded() async {
    if (_loaded || _loadingCache) return;
    _loadingCache = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_prefsKey);
      if (saved != null && saved.isNotEmpty) {
        final decoded = json.decode(saved);
        if (decoded is Map) {
          decoded.forEach((k, v) {
            if (k is String && v is String && v.trim().isNotEmpty) {
              _cache[k] = v;
            }
          });
          revision.value++;
        }
      }
    } catch (e) {
      debugPrint('Translate cache load error: $e');
    } finally {
      _loaded = true;
      _loadingCache = false;
    }
  }

  static Future<
    void
  > _saveCache() async {
    try {
      while (_cache.length > _maxCacheEntries) {
        _cache.remove(_cache.keys.first);
      }
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefsKey, json.encode(_cache));
    } catch (e) {
      debugPrint('Translate cache save error: $e');
    }
  }

  static void request(String raw) {
    final key = raw.trim();
    if (!_needsTranslation(key)) return;
    if (_cache.containsKey(key) || _failed.contains(key)) return;
    _pending.add(key);
    _scheduleFlush();
  }

  static void _scheduleFlush() {
    if (_scheduled || _running) return;
    _scheduled = true;
    Future<
      void
    >.delayed(const Duration(milliseconds: 250), () {
      _scheduled = false;
      _flush();
    });
  }

  static Future<
    void
  > _flush() async {
    if (_running) return;
    _running = true;
    try {
      await _ensureLoaded();

      final batch = <
        String
      >[];
      final skipped = <
        String
      >[];
      for (final item in _pending) {
        if (_cache.containsKey(item) || _failed.contains(item)) {
          skipped.add(item);
        } else if (item.length > _maxSingleThreshold) {
          if (batch.isEmpty) {
            batch.add(item);
            break;
          }
        } else if (batch.length < _maxBatchSize) {
          batch.add(item);
        }
      }
      for (final s in skipped) {
        _pending.remove(s);
      }
      for (final b in batch) {
        _pending.remove(b);
      }

      if (batch.isNotEmpty) {
        final ok = await _translateBatch(batch);
        if (ok) {
          revision.value++;
          await _saveCache();
        }
      }
    } finally {
      _running = false;
      if (_pending.isNotEmpty) {
        _scheduleFlush();
      }
    }
  }

  static Future<
    bool
  > _translateBatch(List<
    String
  > texts) async {
    if (texts.length == 1) {
      final rawText = texts.first.trim();
      final out = await _callGoogle(rawText);
      if (out != null && out.trim().isNotEmpty) {
        _cache[texts.first] = out.trim();
        return true;
      }
      _failed.add(texts.first);
      return false;
    }

    final sanitized = texts
        .map((t) => t.replaceAll(RegExp(r'[\r\n]+'), ' ').trim())
        .toList();
    final joined = sanitized.join('\n');
    final translated = await _callGoogle(joined);
    if (translated == null) {
      for (final t in texts) {
        _failed.add(t);
      }
      return false;
    }

    final lines = translated.split('\n');
    if (lines.length == texts.length) {
      bool changed = false;
      for (int i = 0; i < texts.length; i++) {
        final out = lines[i].trim();
        if (out.isNotEmpty) {
          _cache[texts[i]] = out;
          changed = true;
        }
      }
      return changed;
    }

    bool changed = false;
    for (int i = 0; i < texts.length; i++) {
      final single = await _callGoogle(sanitized[i]);
      if (single != null && single.trim().isNotEmpty) {
        _cache[texts[i]] = single.trim();
        changed = true;
      } else {
        _failed.add(texts[i]);
      }
      await Future<
        void
      >.delayed(const Duration(milliseconds: 150));
    }
    return changed;
  }

  static Future<
    String?
  > _callGoogle(String text) async {
    try {
      final uri = Uri.https('translate.googleapis.com', '/translate_a/single', <
        String,
        String
      >{
        'client': 'gtx',
        'sl': 'zh-CN',
        'tl': 'vi',
        'dt': 't',
      });
      final resp = await http
          .post(
            uri,
            body: <
              String,
              String
            >{
              'q': text,
            },
          )
          .timeout(const Duration(seconds: 10));
      if (resp.statusCode != 200) {
        debugPrint('Translate HTTP ${resp.statusCode}');
        return null;
      }
      final decoded = json.decode(utf8.decode(resp.bodyBytes));
      if (decoded is List && decoded.isNotEmpty && decoded.first is List) {
        final segments = decoded.first as List;
        final buffer = StringBuffer();
        for (final seg in segments) {
          if (seg is List && seg.isNotEmpty && seg.first is String) {
            buffer.write(seg.first as String);
          }
        }
        final result = buffer.toString();
        return result.isEmpty ? null : result;
      }
    } catch (e) {
      debugPrint('Translate error: $e');
    }
    return null;
  }
}

class _TranslatedText extends StatelessWidget {
  final String text;
  final int? maxLines;
  final TextOverflow? overflow;
  final TextStyle? style;
  final String suffix;

  const _TranslatedText(
    this.text, {
    this.maxLines,
    this.overflow,
    this.style,
    this.suffix = '',
  });

  @override
  Widget build(BuildContext context) {
    _TitleTranslator.request(text);
    return ValueListenableBuilder<
      int
    >(
      valueListenable: _TitleTranslator.revision,
      builder: (_, __, ___) {
        final display = _TitleTranslator.lookup(text) + suffix;
        return Text(
          display,
          maxLines: maxLines,
          overflow: overflow,
          style: style,
        );
      },
    );
  }
}
class HistoryPage extends StatelessWidget {
  const HistoryPage({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('观看历史')),
        body: const Center(child: Text('暂无历史记录')),
      );
}
