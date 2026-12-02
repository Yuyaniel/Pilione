import 'dart:async';

import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';

/// CDN 择优 + 记忆
///
/// B 站给同一个分片会同时下发 `baseUrl` 与若干 `backupUrl`（不同 CDN 主机），
/// `VideoUtils.getCdnUrl` 只按设置里的 `CDNService` 静态改写主机，不测速。
///
/// 这里只在**这些候选地址里挑**：
/// 1. 首帧后对候选主机各发一个 1KB 的 Range 请求，记录 RTT；
/// 2. 记住最快的主机（落 Hive，重启不丢，30 分钟后作废）；
/// 3. 下一次取流（换画质 / 下一集 / 重进）时优先用它；
/// 4. 选中的主机打不开时，换下一条候选重试。
///
/// 绝不凭空拼地址；探测在后台跑，不阻塞起播。
abstract final class CdnPicker {
  static final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 2),
      receiveTimeout: const Duration(seconds: 3),
      validateStatus: (_) => true,
      headers: {
        'user-agent': BrowserUa.pc,
        'referer': 'https://www.bilibili.com/',
        'origin': 'https://www.bilibili.com',
      },
    ),
  );

  /// host -> 实测 RTT（ms），越小越快
  static final Map<String, int> _rtt = <String, int>{};

  /// host -> 测速时刻（epoch ms），用于过期判定
  static final Map<String, int> _rttAt = <String, int>{};

  static String? _bestHost;
  static String? _lastProbedPath;
  static int _lastProbedAt = 0;
  static bool _probing = false;

  /// 探测进行中被挤掉的那一轮，等当前这轮结束后补测（只留最新一份）
  static List<String>? _pendingUrls;
  static bool _pendingAudio = false;

  /// 最近一次 [pick] 的候选（已按 CDN 设置改写），供播放失败换线路
  static List<String> _lastCandidates = const <String>[];

  /// 本次运行里已确认打不开的主机，[pick] 与 [demote] 会跳过
  static final Set<String> _failed = <String>{};

  /// RTT 结论有效期：超过就作废，避免昨天的结论套到今天
  static const Duration _ttl = Duration(minutes: 30);

  /// 当前记住的最快主机（设置页展示 / 调试用）
  static String? get bestHost => _bestHost;

  /// 优选主机的 RTT（ms），无记录时 null
  static int? get bestRtt {
    final host = _bestHost;
    return host == null ? null : _rtt[host];
  }

  /// 择优是否真的会生效。
  ///
  /// CDN 设置选了具体服务商或自定义节点后，每个候选改写出来都是同一台主机，
  /// 没有可挑的余地（[pick] 会原样走 `getCdnUrl` 的结果）。
  static bool get effective {
    if (VideoUtils.customCDNUrl != null) return false;
    final service = VideoUtils.cdnService;
    return service == CDNService.backupUrl || service == CDNService.baseUrl;
  }

  /// 设置页展示用的一行状态
  static String get statusLabel {
    if (!Pref.enableCdnMemory) return '已关闭';
    if (!effective) return '已被 CDN 设置覆盖，当前不生效';
    _pruneExpired();
    final host = _bestHost;
    if (host == null) return '尚未测速';
    final rtt = _rtt[host];
    return rtt == null ? host : '$host（${rtt}ms）';
  }

  /// 启动时载入上次的测速结论（必须在 [GStorage.init] 之后调用）
  static void load() {
    final raw = GStorage.setting.get(SettingBoxKey.cdnPickCache);
    if (raw is! Map) return;
    final hosts = raw['hosts'];
    if (hosts is Map) {
      for (final entry in hosts.entries) {
        final key = entry.key;
        final value = entry.value;
        if (key is! String || value is! List || value.length < 2) continue;
        final rtt = value[0];
        final at = value[1];
        if (rtt is int && at is int) {
          _rtt[key] = rtt;
          _rttAt[key] = at;
        }
      }
    }
    if (raw['best'] case final String best) _bestHost = best;
    _pruneExpired();
  }

  /// 在 [urls] 里挑一个地址：命中记忆里的最快主机就用它，否则走原来的逻辑。
  static String pick(Iterable<String> urls, {bool isAudio = false}) {
    final list = urls.where((e) => e.isNotEmpty).toList();
    if (list.isEmpty) return '';
    final fallback = VideoUtils.getCdnUrl(list, isAudio: isAudio);
    if (!Pref.enableCdnMemory) return fallback;

    // 逐个套用原有的 CDNService 改写，保证选出的地址与「正常路径」同构
    _lastCandidates = [
      for (final url in list) VideoUtils.getCdnUrl([url], isAudio: isAudio),
    ];

    _pruneExpired();
    final best = _bestHost;
    if (best == null || _failed.contains(best)) return fallback;

    for (final rewritten in _lastCandidates) {
      if (Uri.tryParse(rewritten)?.host == best) return rewritten;
    }
    return fallback;
  }

  /// 当前地址打不开时换一条候选：把失败主机记下来，按 RTT 升序取下一个。
  ///
  /// 返回 null 表示没有别的候选（或择优未启用），调用方保持原有重试行为。
  static String? demote(String currentUrl) {
    if (!Pref.enableCdnMemory) return null;
    if (Uri.tryParse(currentUrl)?.host case final host?) _failed.add(host);

    _pruneExpired();
    final ranked =
        _lastCandidates.where((url) {
          final host = Uri.tryParse(url)?.host;
          return host != null && !_failed.contains(host);
        }).toList()..sort((a, b) => _rttOf(a).compareTo(_rttOf(b)));

    if (ranked.isEmpty) {
      // 候选全试过了：清空失败记录，交回上层原地重试
      _failed.clear();
      return null;
    }
    final next = ranked.first;
    _bestHost = Uri.tryParse(next)?.host;
    unawaited(_save());
    return next;
  }

  static int _rttOf(String url) {
    final host = Uri.tryParse(url)?.host;
    if (host == null) return 1 << 30;
    return _rtt[host] ?? 1 << 30;
  }

  /// 后台探速（同一个资源在有效期内只探一次）
  static void probe(Iterable<String> urls, {bool isAudio = false}) {
    if (!Pref.enableCdnMemory) return;
    final list = urls.where((e) => e.isNotEmpty).toList();
    if (list.isEmpty) return;

    final path = Uri.tryParse(list.first)?.path;
    if (path == null) return;
    // 同一个资源在有效期内不重复探；超过有效期（结论已作废）允许重探
    final now = DateTime.now().millisecondsSinceEpoch;
    if (path == _lastProbedPath && now - _lastProbedAt < _ttl.inMilliseconds) {
      return;
    }
    // 正在探别的资源：先排一个待办，等当前这轮结束立刻补上。
    // 直接 return 会让快速切视频时这条的探测被永久吞掉（同一 cid 不会再来第二次）。
    if (_probing) {
      _pendingUrls = list;
      _pendingAudio = isAudio;
      return;
    }
    _startProbe(list, path, isAudio);
  }

  static void _startProbe(List<String> list, String path, bool isAudio) {
    _lastProbedPath = path;
    _lastProbedAt = DateTime.now().millisecondsSinceEpoch;
    _probing = true;
    unawaited(
      _run(list, isAudio).whenComplete(() {
        _probing = false;
        final pending = _pendingUrls;
        _pendingUrls = null;
        if (pending == null) return;
        final pendingAudio = _pendingAudio;
        _pendingAudio = false;
        if (!Pref.enableCdnMemory) return;
        final pendingPath = Uri.tryParse(pending.first)?.path;
        if (pendingPath == null) return;
        _startProbe(pending, pendingPath, pendingAudio);
      }),
    );
  }

  static Future<void> _run(List<String> urls, bool isAudio) async {
    final hostToUrl = <String, String>{};
    for (final url in urls.take(4)) {
      final rewritten = VideoUtils.getCdnUrl([url], isAudio: isAudio);
      final host = Uri.tryParse(rewritten)?.host;
      if (host == null || hostToUrl.containsKey(host)) continue;
      hostToUrl[host] = rewritten;
    }
    // 已有新鲜结论的主机不重测：记忆按主机存，不同视频的候选高度重叠，
    // 每换一条视频都重测一遍纯属浪费流量。
    _pruneExpired();
    hostToUrl.removeWhere((host, _) => _rtt.containsKey(host));
    // 可挑的主机不足两台就没有择优的意义（已测过的算在内）
    if (hostToUrl.isEmpty || hostToUrl.length + _rtt.length < 2) {
      _refreshBest();
      return;
    }

    final results = await Future.wait(
      hostToUrl.entries.map((e) async {
        final sw = Stopwatch()..start();
        try {
          final res = await _dio.get<dynamic>(
            e.value,
            options: Options(
              responseType: ResponseType.stream,
              headers: const {'range': 'bytes=0-1023'},
            ),
          );
          if (res.data case final ResponseBody body) {
            await body.stream.listen(null).cancel();
          }
          sw.stop();
          final code = res.statusCode ?? 0;
          if (code >= 200 && code < 400) {
            return MapEntry(e.key, sw.elapsedMilliseconds);
          }
        } catch (_) {}
        return const MapEntry<String, int>('', -1);
      }),
    );

    final now = DateTime.now().millisecondsSinceEpoch;
    for (final r in results) {
      if (r.value >= 0) {
        _rtt[r.key] = r.value;
        _rttAt[r.key] = now;
      }
    }
    _refreshBest();
    unawaited(_save());
  }

  /// 按现有 RTT 重算最快主机（顺带剔除过期结论）
  static void _refreshBest() {
    _pruneExpired();
    if (_rtt.isEmpty) {
      _bestHost = null;
      return;
    }
    _bestHost = _rtt.entries
        .reduce((a, b) => a.value <= b.value ? a : b)
        .key;
  }

  static Future<void> _save() async {
    try {
      await GStorage.setting.put(SettingBoxKey.cdnPickCache, <String, dynamic>{
        'hosts': <String, dynamic>{
          for (final e in _rtt.entries)
            e.key: <int>[e.value, _rttAt[e.key] ?? 0],
        },
        'best': _bestHost,
      });
    } catch (_) {
      // 落盘失败不影响本次运行的择优
    }
  }

  /// 清空记忆（网络切换 / 用户手动重置时调用）
  static void reset() {
    _rtt.clear();
    _rttAt.clear();
    _bestHost = null;
    _lastProbedPath = null;
    _lastProbedAt = 0;
    _lastCandidates = const <String>[];
    _failed.clear();
    _pendingUrls = null;
    _pendingAudio = false;
    unawaited(
      GStorage.setting.delete(SettingBoxKey.cdnPickCache).catchError((_) => 0),
    );
  }

  static StreamSubscription<List<ConnectivityResult>>? _connSub;

  /// 网络一变（切 Wi-Fi / 换流量 / 断网重连），旧的测速结论就不作数了
  static void watchConnectivity() {
    _connSub ??= Connectivity().onConnectivityChanged.skip(1).listen((result) {
      if (result.contains(ConnectivityResult.none)) return;
      reset();
    });
  }

  static void disposeConnectivity() {
    _connSub?.cancel();
    _connSub = null;
  }

  static void _pruneExpired() {
    final now = DateTime.now().millisecondsSinceEpoch;
    _rtt.removeWhere((host, _) {
      final at = _rttAt[host];
      return at == null || now - at > _ttl.inMilliseconds;
    });
    _rttAt.removeWhere((host, _) => !_rtt.containsKey(host));
    final best = _bestHost;
    if (best != null && !_rtt.containsKey(best)) _bestHost = null;
  }
}
