import 'dart:io';

import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/utils/cdn_picker.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

/// 覆盖择优记忆里**不依赖网络**的那部分：
/// 生效条件判断、状态文案、落盘/回填、过期作废、失败降级。
void main() {
  const urlA =
      'https://upos-sz-mirrorcoso1.bilivideo.com/upgcxcode/01/video.m4s';
  const urlB =
      'https://upos-sz-mirrorali.bilivideo.com/upgcxcode/01/video.m4s';
  const hostA = 'upos-sz-mirrorcoso1.bilivideo.com';
  const hostB = 'upos-sz-mirrorali.bilivideo.com';

  late Directory tempDir;

  int nowMs() => DateTime.now().millisecondsSinceEpoch;

  Future<void> seedCache({
    required Map<String, List<int>> hosts,
    String? best,
  }) => GStorage.setting.put(SettingBoxKey.cdnPickCache, <String, dynamic>{
    'hosts': hosts,
    'best': best,
  });

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('pilinara-cdn-picker-');
    Hive.init(tempDir.path);
    GStorage.regAdapter();
    GStorage.setting = await Hive.openBox('setting');
  });

  tearDownAll(() async {
    await Hive.close();
    await tempDir.delete(recursive: true);
  });

  setUp(() async {
    await GStorage.setting.clear();
    VideoUtils.cdnService = CDNService.backupUrl;
    VideoUtils.customCDNUrl = null;
    CdnPicker.reset();
  });

  group('effective', () {
    test('备用URL与基础URL下择优生效', () {
      expect(CdnPicker.effective, isTrue);
      VideoUtils.cdnService = CDNService.baseUrl;
      expect(CdnPicker.effective, isTrue);
    });

    test('选了具体服务商后没有可挑的余地', () {
      VideoUtils.cdnService = CDNService.ali;
      expect(CdnPicker.effective, isFalse);
    });

    test('自定义节点同样让择优失效', () {
      VideoUtils.customCDNUrl = 'upos-sz-mirrorali.bilivideo.com';
      expect(CdnPicker.effective, isFalse);
    });
  });

  group('statusLabel', () {
    test('开关关闭时直接说已关闭', () async {
      await GStorage.setting.put(SettingBoxKey.enableCdnMemory, false);
      expect(CdnPicker.statusLabel, '已关闭');
    });

    test('被 CDN 设置覆盖时说明不生效', () {
      VideoUtils.cdnService = CDNService.ali;
      expect(CdnPicker.statusLabel, '已被 CDN 设置覆盖，当前不生效');
    });

    test('没有测速记录时是尚未测速', () {
      expect(CdnPicker.statusLabel, '尚未测速');
    });

    test('有记录时显示主机与 RTT', () async {
      await seedCache(
        hosts: {
          hostA: [120, nowMs()],
        },
        best: hostA,
      );
      CdnPicker.load();
      expect(CdnPicker.statusLabel, '$hostA（120ms）');
      expect(CdnPicker.bestHost, hostA);
      expect(CdnPicker.bestRtt, 120);
    });
  });

  group('load', () {
    test('超过有效期的结论被作废', () async {
      final stale = nowMs() - const Duration(minutes: 31).inMilliseconds;
      await seedCache(
        hosts: {
          hostA: [120, stale],
        },
        best: hostA,
      );
      CdnPicker.load();
      expect(CdnPicker.bestHost, isNull);
      expect(CdnPicker.statusLabel, '尚未测速');
    });

    test('脏数据不会让启动崩掉', () async {
      await GStorage.setting.put(SettingBoxKey.cdnPickCache, 'not a map');
      CdnPicker.load();
      expect(CdnPicker.bestHost, isNull);

      await GStorage.setting.put(SettingBoxKey.cdnPickCache, <String, dynamic>{
        'hosts': {
          'bad': <int>[1],
          42: <int>[2, 3],
        },
        'best': 7,
      });
      CdnPicker.load();
      expect(CdnPicker.bestHost, isNull);
    });
  });

  group('pick / demote', () {
    test('没有记忆时保持原有选路结果', () {
      expect(CdnPicker.pick([urlA, urlB]), urlA);
    });

    test('开关关闭时不干预选路', () async {
      await GStorage.setting.put(SettingBoxKey.enableCdnMemory, false);
      await seedCache(
        hosts: {
          hostA: [120, nowMs()],
          hostB: [40, nowMs()],
        },
        best: hostB,
      );
      CdnPicker.load();
      expect(CdnPicker.pick([urlA, urlB]), urlA);
      expect(CdnPicker.demote(urlA), isNull);
    });

    test('命中记忆主机时优先用它', () async {
      await seedCache(
        hosts: {
          hostA: [120, nowMs()],
          hostB: [40, nowMs()],
        },
        best: hostB,
      );
      CdnPicker.load();
      expect(CdnPicker.pick([urlA, urlB]), urlB);
    });

    test('失败主机降级到下一候选并记住', () async {
      await seedCache(
        hosts: {
          hostA: [40, nowMs()],
          hostB: [120, nowMs()],
        },
        best: hostA,
      );
      CdnPicker.load();
      expect(CdnPicker.pick([urlA, urlB]), urlA);

      expect(CdnPicker.demote(urlA), urlB);
      expect(CdnPicker.bestHost, hostB);
      expect(CdnPicker.pick([urlA, urlB]), urlB);
    });

    test('候选全部失败时清空记录交回上层重试', () async {
      await seedCache(
        hosts: {
          hostA: [40, nowMs()],
        },
        best: hostA,
      );
      CdnPicker.load();
      expect(CdnPicker.pick([urlA]), urlA);
      expect(CdnPicker.demote(urlA), isNull);
      // 记录已清空，下一次还能重新挑
      expect(CdnPicker.pick([urlA]), urlA);
    });
  });
}
