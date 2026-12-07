import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 背景音乐、单词发音、音效分别由不同播放器播放，设为“混音”，互相不会打断
  try {
    await AudioPlayer.global.setAudioContext(
      AudioContextConfig(focus: AudioContextConfigFocus.mixWithOthers).build(),
    );
  } catch (e) {
    debugPrint('音频模式设置失败：$e');
  }
  runApp(const WenquxingApp());
}

const ink = Color(0xFF243447);
const accent = Color(0xFF287D78);

/// 有道发音类型：2 = 美音，1 = 英音
const youdaoVoiceType = 2;

/// 是否自动朗读：出题时读一遍，判题后（无论对错）再读一遍
const autoSpeakOnPrepare = true;
const autoSpeakOnSubmit = true;

/// 是否播放答题音效：答对是上扬的“叮咚”，答错是低沉的“嘟”
const soundEffects = true;

/// 背景音乐音量（0~1），以及读单词、播音效时临时压低到的音量
const bgmVolume = 0.25;
const bgmDuckVolume = 0.08;

/// 音效风格：'fun' = 掌声 / 故障音，'simple' = 简单的叮咚 / 嘟
const sfxStyle = 'fun';

/// 音效播放后，再等多久开始读单词（毫秒）
const sfxGapMs = sfxStyle == 'fun' ? 800 : 550;

/// 用代码直接合成简单音效（16 位单声道 WAV），不需要额外的音频文件
Uint8List buildToneWav(
  List<List<double>> notes, {
  double volume = 0.5,
  bool rough = false,
}) {
  const sampleRate = 22050;
  final samples = <int>[];

  for (final n in notes) {
    final freq = n[0];
    final dur = n[1];
    final count = (sampleRate * dur).round();
    for (var i = 0; i < count; i++) {
      final t = i / sampleRate;
      final attack = min(1.0, i / (sampleRate * 0.01));
      final release = min(1.0, (count - i) / (sampleRate * 0.04));
      final env = attack * release * (rough ? 1.0 : (1 - 0.5 * i / count));
      final sine = sin(2 * pi * freq * t);
      final v = rough ? 0.5 * sine + 0.3 * (sine >= 0 ? 1.0 : -1.0) : sine;
      samples.add(_toPcm(v * env * volume));
    }
  }

  return _pcmToWav(samples);
}

/// 把 16 位单声道采样打包成 WAV 字节
Uint8List _pcmToWav(List<int> samples) {
  const sampleRate = 22050;
  final dataLen = samples.length * 2;
  final bd = ByteData(44 + dataLen);
  void writeStr(int offset, String str) {
    for (var i = 0; i < str.length; i++) {
      bd.setUint8(offset + i, str.codeUnitAt(i));
    }
  }

  writeStr(0, 'RIFF');
  bd.setUint32(4, 36 + dataLen, Endian.little);
  writeStr(8, 'WAVE');
  writeStr(12, 'fmt ');
  bd.setUint32(16, 16, Endian.little);
  bd.setUint16(20, 1, Endian.little); // PCM
  bd.setUint16(22, 1, Endian.little); // 单声道
  bd.setUint32(24, sampleRate, Endian.little);
  bd.setUint32(28, sampleRate * 2, Endian.little);
  bd.setUint16(32, 2, Endian.little);
  bd.setUint16(34, 16, Endian.little);
  writeStr(36, 'data');
  bd.setUint32(40, dataLen, Endian.little);
  for (var i = 0; i < samples.length; i++) {
    bd.setInt16(44 + i * 2, samples[i], Endian.little);
  }
  return bd.buffer.asUint8List();
}

int _toPcm(double v) => (v * 32767).round().clamp(-32768, 32767).toInt();

/// 往缓冲区里叠加一个带衰减的音（用来给掌声加一声“叮”）
void _addTone(List<double> buf, double startSec, double freq, double dur,
    double vol) {
  const sr = 22050;
  final start = (startSec * sr).round();
  final count = (dur * sr).round();
  for (var i = 0; i < count && start + i < buf.length; i++) {
    final t = i / sr;
    final env = min(1.0, i / (sr * 0.01)) * exp(-4 * t / dur);
    buf[start + i] += sin(2 * pi * freq * t) * env * vol;
  }
}

/// 合成掌声：大量随机的短噪声“拍击”，先密后疏，开头带一声清脆的“叮”
Uint8List buildApplauseWav({double volume = 0.7}) {
  const sr = 22050;
  const dur = 1.3;
  final n = (sr * dur).round();
  final buf = List<double>.filled(n, 0.0);
  final rng = Random(7);

  var placed = 0;
  while (placed < 120) {
    final t = rng.nextDouble() * (dur - 0.03);
    final env = t < 0.12 ? t / 0.12 : max(0.0, (dur - t) / (dur - 0.12));
    if (rng.nextDouble() > env) continue;
    placed++;
    final start = (t * sr).round();
    final len = (0.014 * sr).round();
    final amp = 0.3 + 0.7 * rng.nextDouble();
    for (var j = 0; j < len && start + j < n; j++) {
      buf[start + j] += amp * (rng.nextDouble() * 2 - 1) * exp(-5.0 * j / len);
    }
  }

  // 简单高通，让拍击声更清脆
  var prev = 0.0;
  for (var i = 0; i < n; i++) {
    final x = buf[i];
    buf[i] = x - 0.6 * prev;
    prev = x;
  }

  var peak = 0.0;
  for (final v in buf) {
    peak = max(peak, v.abs());
  }
  final scale = peak > 0 ? 0.8 / peak : 1.0;
  for (var i = 0; i < n; i++) {
    buf[i] *= scale;
  }

  _addTone(buf, 0.0, 880.0, 0.25, 0.35);
  _addTone(buf, 0.0, 1318.5, 0.25, 0.2);

  return _pcmToWav(buf.map((v) => _toPcm(v * volume)).toList());
}

/// 合成故障音：随机方波、噪声碎片和卡顿重复，最后接一段“掉电”下滑音
Uint8List buildGlitchWav({double volume = 0.45}) {
  const sr = 22050;
  final rng = Random(3);
  final out = <double>[];
  var last = <double>[];

  while (out.length < sr * 0.55) {
    final len = (sr * (0.02 + rng.nextDouble() * 0.05)).round();
    var seg = List<double>.filled(len, 0.0);
    final kind = rng.nextInt(4);

    if (kind == 0 && last.isNotEmpty) {
      seg = List<double>.from(last); // 卡顿：重复上一段
    } else if (kind == 1) {
      var hold = 0.0; // 噪声碎片，保持几个采样让声音更粗糙
      for (var i = 0; i < len; i++) {
        if (i % 3 == 0) hold = (rng.nextDouble() * 2 - 1) * 0.7;
        seg[i] = hold;
      }
    } else {
      final freq = kind == 2 ? 150 + rng.nextDouble() * 900 : 80 + rng.nextDouble() * 120;
      for (var i = 0; i < len; i++) {
        seg[i] = (sin(2 * pi * freq * i / sr) >= 0 ? 0.5 : -0.5);
      }
    }
    out.addAll(seg);
    last = seg;
  }

  // 掉电下滑音：锯齿波从 500Hz 滑到 60Hz
  final sweepN = (sr * 0.25).round();
  var phase = 0.0;
  for (var i = 0; i < sweepN; i++) {
    final k = i / sweepN;
    final freq = 500 - 440 * k;
    phase += freq / sr;
    final saw = 2 * (phase - phase.floorToDouble()) - 1;
    out.add(saw * 0.55 * (1 - k));
  }

  final pcm = <int>[];
  for (final v in out) {
    final crushed = (v * 4).round() / 4; // 降低位深，做出“数码损坏”的感觉
    pcm.add(_toPcm(crushed * volume));
  }
  return _pcmToWav(pcm);
}

/// 本次运行期间缓存生成好的背景音乐，进出答题页不用重新生成
Uint8List? _bgmCache;

/// 随机生成一段轻柔的氛围音乐（约 1 分钟，可循环）：
/// 随机选调、选和弦走向和速度；底层是缓慢起落的和弦铺底，
/// 上面是像音乐盒一样的琶音和偶尔出现的五声音阶旋律，最后加一点混响。
/// 需要在 compute 里调用，参数是随机种子。
Uint8List generateAmbientMusicWav(int seed) {
  const sr = 22050;
  final rng = Random(seed);

  final root = 48 + rng.nextInt(12); // 随机主音，MIDI 48~59
  final beat = [0.6, 0.75, 0.9][rng.nextInt(3)];
  final chordLen = beat * 8;
  const chordCount = 12;
  const tail = 2.5; // 结尾留给混响的余音
  final n = (sr * (chordLen * chordCount + tail)).round();
  final dry = Float32List(n);

  double hz(int midi) => 440.0 * pow(2.0, (midi - 69) / 12.0).toDouble();

  // 带衰减的“音乐盒 / 钢琴”音
  void addNote(double startSec, double freq, double dur, double vol,
      {double decay = 0.8, double attack = 0.006}) {
    final start = (startSec * sr).round();
    final count = (dur * sr).round();
    for (var i = 0; i < count; i++) {
      final idx = start + i;
      if (idx >= n) break;
      final t = i / sr;
      final env = min(1.0, t / attack) * exp(-t / decay) * min(1.0, (dur - t) / 0.05);
      final v = sin(2 * pi * freq * t) +
          0.3 * sin(2 * pi * freq * 2 * t) +
          0.1 * sin(2 * pi * freq * 3 * t);
      dry[idx] += v * env * vol;
    }
  }

  // 缓慢淡入淡出的铺底音，带一点点失谐，更温暖
  void addPad(double startSec, double freq, double dur, double vol) {
    final start = (startSec * sr).round();
    final count = (dur * sr).round();
    for (var i = 0; i < count; i++) {
      final idx = start + i;
      if (idx >= n) break;
      final t = i / sr;
      final env = min(1.0, t / 1.6) * min(1.0, (dur - t) / 1.6);
      final v = sin(2 * pi * freq * t) +
          0.5 * sin(2 * pi * freq * 1.004 * t) +
          0.25 * sin(2 * pi * freq * 2 * t);
      dry[idx] += v * env * vol;
    }
  }

  // 几种常见的温柔和弦走向（相对主音的半音数）
  final progressions = <List<int>>[
    [0, 9, 5, 7],
    [0, 5, 9, 7],
    [0, 7, 9, 5],
    [5, 7, 0, 9],
    [9, 5, 0, 7],
    [0, 4, 9, 5],
  ];
  final prog = progressions[rng.nextInt(progressions.length)];
  const minorOffsets = <int>{9, 4, 2};
  const pent = [0, 2, 4, 7, 9]; // 大调五声音阶，怎么组合都不难听

  for (var c = 0; c < chordCount; c++) {
    final offset = prog[c % prog.length];
    final minor = minorOffsets.contains(offset);
    final base = root + offset;
    final tones = minor ? const [0, 3, 7, 10] : const [0, 4, 7, 11];
    final t0 = c * chordLen;

    addPad(t0, hz(base - 12), chordLen + 1.6, 0.09);
    for (var k = 0; k < 3; k++) {
      addPad(t0, hz(base + tones[k]), chordLen + 1.6, 0.045);
    }

    for (var step = 0; step < 8; step++) {
      final ts = t0 + step * beat;

      if (rng.nextDouble() < 0.6) {
        var midi = base + 12 + tones[rng.nextInt(tones.length)];
        if (rng.nextDouble() < 0.35) midi += 12;
        if (midi > 84) midi -= 12;
        addNote(ts, hz(midi), 2.4, 0.06 + rng.nextDouble() * 0.04);
      }

      if (step.isEven && rng.nextDouble() < 0.3) {
        var m = root + 12 + pent[rng.nextInt(pent.length)] + 12 * rng.nextInt(2);
        if (m > 84) m -= 12;
        addNote(ts, hz(m), 3.0, 0.055, decay: 1.6, attack: 0.02);
      }
    }
  }

  // 简单混响：四路梳状滤波
  final wet = Float32List(n);
  const delays = [1117, 1327, 1559, 1753];
  const gains = [0.84, 0.83, 0.82, 0.81];
  for (var d = 0; d < delays.length; d++) {
    final delay = delays[d];
    final g = gains[d];
    final y = Float32List(n);
    for (var i = 0; i < n; i++) {
      final fb = i >= delay ? y[i - delay] : 0.0;
      y[i] = dry[i] + g * fb;
      wet[i] += y[i] * 0.25;
    }
  }

  // 混合、低通（更柔和）、归一化、首尾淡入淡出
  final mix = Float32List(n);
  var lp = 0.0;
  var peak = 0.0;
  for (var i = 0; i < n; i++) {
    final x = dry[i] * 0.55 + wet[i] * 0.08;
    lp += 0.45 * (x - lp);
    mix[i] = lp;
    peak = max(peak, lp.abs());
  }

  final scale = peak > 0 ? 0.9 / peak : 1.0;
  final fadeIn = sr * 1;
  final fadeOut = sr * 2;
  final pcm = Int16List(n);
  for (var i = 0; i < n; i++) {
    var gain = scale;
    if (i < fadeIn) gain *= i / fadeIn;
    final rem = n - i;
    if (rem < fadeOut) gain *= rem / fadeOut;
    pcm[i] = _toPcm(mix[i] * gain);
  }
  return _pcmToWav(pcm);
}

// ============================== 数据模型 ==============================

class WordEntry {
  final String level, grade, book, unit, word, meaning, example, ipa;

  const WordEntry({
    required this.level,
    this.grade = '',
    this.book = '',
    this.unit = '',
    required this.word,
    required this.meaning,
    required this.example,
    required this.ipa,
  });

  factory WordEntry.fromJson(Map<String, dynamic> j) => WordEntry(
        level: j['level'] ?? '',
        grade: j['grade'] ?? '',
        book: j['book'] ?? '',
        unit: j['unit'] ?? '',
        word: j['word'] ?? '',
        meaning: j['meaning'] ?? '',
        example: j['example'] ?? '',
        ipa: j['ipa'] ?? '',
      );

  /// 年级+册+单元标签，如“三年级上册 Unit1”；旧词库没有这些字段时为空
  String get unitLabel {
    final head = '$grade$book'.trim();
    return [head, unit].where((s) => s.isNotEmpty).join(' ');
  }

  /// 学习进度用的唯一键：同一个单词在不同单元出现时分开记进度；
  /// 旧词库没有单元信息时退回用单词本身，和原来的记法一致
  String get progressKey => unitLabel.isEmpty ? word : '$unitLabel|$word';
}

class WordProgress {
  int seen;
  int correct;
  int wrong;
  int streak;
  int intervalDays;
  int dueAt;
  int lastAt;

  WordProgress({
    this.seen = 0,
    this.correct = 0,
    this.wrong = 0,
    this.streak = 0,
    this.intervalDays = 0,
    this.dueAt = 0,
    this.lastAt = 0,
  });

  factory WordProgress.fromJson(Map<String, dynamic> j) => WordProgress(
        seen: j['seen'] ?? 0,
        correct: j['correct'] ?? 0,
        wrong: j['wrong'] ?? 0,
        streak: j['streak'] ?? 0,
        intervalDays: j['intervalDays'] ?? 0,
        dueAt: j['dueAt'] ?? 0,
        lastAt: j['lastAt'] ?? 0,
      );

  Map<String, dynamic> toJson() => {
        'seen': seen,
        'correct': correct,
        'wrong': wrong,
        'streak': streak,
        'intervalDays': intervalDays,
        'dueAt': dueAt,
        'lastAt': lastAt,
      };
}

int dayKeyOf([DateTime? d]) {
  final x = d ?? DateTime.now();
  return x.year * 10000 + x.month * 100 + x.day;
}

// ============================== App ==============================

class WenquxingApp extends StatelessWidget {
  const WenquxingApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: '文曲星背单词',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          useMaterial3: true,
          colorScheme: ColorScheme.fromSeed(seedColor: accent),
          scaffoldBackgroundColor: const Color(0xFFF7F8FA),
          appBarTheme: const AppBarTheme(
            backgroundColor: Color(0xFFF7F8FA),
            foregroundColor: ink,
            centerTitle: false,
          ),
          inputDecorationTheme: const InputDecorationTheme(
            border: OutlineInputBorder(),
            filled: true,
            fillColor: Colors.white,
          ),
        ),
        home: const HomePage(),
      );
}

// ============================== 首页 ==============================

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  List<WordEntry> words = [];
  Map<String, WordProgress> progress = {};
  Set<String> learned = {};
  Set<String> wrongs = {};
  int dailyGoal = 20;
  String gradeFilter = '全部';
  bool loading = true;

  // 今日新学词数（仅统计当天首次学习的词），按日期存储
  int todayNewCount = 0;
  int todayKey = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = await rootBundle.loadString('assets/data/words.json');
      final decoded = (jsonDecode(raw) as List).cast<Map<String, dynamic>>();

      words = decoded.map(WordEntry.fromJson).toList();

      final p = prefs.getString('progress_v2');
      if (p != null) {
        final m = jsonDecode(p) as Map<String, dynamic>;
        progress = m.map(
          (k, v) => MapEntry(
            k,
            WordProgress.fromJson(Map<String, dynamic>.from(v)),
          ),
        );
      }

      learned = (prefs.getStringList('learned_v2') ?? []).toSet();
      wrongs = (prefs.getStringList('wrongs_v2') ?? []).toSet();
      dailyGoal = prefs.getInt('daily_goal') ?? 20;

      // 恢复今日新词计数
      final storedKey = prefs.getInt('today_new_key') ?? 0;
      final storedCount = prefs.getInt('today_new_count') ?? 0;
      final currentKey = dayKeyOf();
      if (storedKey == currentKey) {
        todayNewCount = storedCount;
      } else {
        todayNewCount = 0;
      }
      todayKey = currentKey;
    } catch (e) {
      debugPrint('加载数据失败：$e');
    }

    if (mounted) setState(() => loading = false);
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();

    await prefs.setString(
      'progress_v2',
      jsonEncode(progress.map((k, v) => MapEntry(k, v.toJson()))),
    );
    await prefs.setStringList('learned_v2', learned.toList());
    await prefs.setStringList('wrongs_v2', wrongs.toList());
    await prefs.setInt('daily_goal', dailyGoal);
    await prefs.setInt('today_new_key', todayKey);
    await prefs.setInt('today_new_count', todayNewCount);
  }

  /// 由 QuizPage 回调：某个词今日首次学习时更新计数
  void _notifyFirstLearnedToday() {
    final currentKey = dayKeyOf();
    if (todayKey != currentKey) {
      todayKey = currentKey;
      todayNewCount = 0;
    }
    todayNewCount++;
  }

  int get todayCount => todayNewCount;

  List<WordEntry> get availableWords => words
      .where((w) => gradeFilter == '全部' || w.grade == gradeFilter)
      .toList();

  List<WordEntry> get dueWords => availableWords.where((w) {
        final p = progress[w.progressKey];
        return p != null &&
            p.dueAt > 0 &&
            p.dueAt <= DateTime.now().millisecondsSinceEpoch;
      }).toList()
        ..sort((a, b) => (progress[a.progressKey]?.dueAt ?? 0)
            .compareTo(progress[b.progressKey]?.dueAt ?? 0));

  List<WordEntry> get newWords =>
      availableWords.where((w) => !learned.contains(w.progressKey)).toList();

  void _start({required bool reviewOnly}) {
    final pool = reviewOnly
        ? dueWords
        : <WordEntry>[
            ...dueWords,
            ...newWords.take(max(0, dailyGoal - todayCount)),
          ];

    if (pool.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            reviewOnly
                ? '今天没有到期复习的单词。'
                : '今天的学习任务已完成，或当前词库已学完！',
          ),
        ),
      );
      return;
    }

    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => QuizPage(
          words: pool,
          progress: progress,
          learned: learned,
          wrongs: wrongs,
          onChanged: _save,
          onFirstLearnedToday: _notifyFirstLearnedToday,
          onFinished: () {
            if (mounted) setState(() {});
          },
        ),
      ),
    ).then((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  Widget build(BuildContext context) {
    if (loading) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      );
    }

    final due = dueWords.length;
    final progressRatio = dailyGoal == 0
        ? 0.0
        : (todayCount / dailyGoal).clamp(0.0, 1.0).toDouble();

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          '文曲星背单词',
          style: TextStyle(fontWeight: FontWeight.w800),
        ),
        actions: [
          IconButton(
            onPressed: () {
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => SettingsPage(
                    initialGoal: dailyGoal,
                    onSave: (g) async {
                      setState(() => dailyGoal = g);
                      await _save();
                    },
                  ),
                ),
              );
            },
            icon: const Icon(Icons.settings_outlined),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(18),
        children: [
          Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              gradient: const LinearGradient(
                colors: [Color(0xFF244B54), Color(0xFF287D78)],
              ),
              borderRadius: BorderRadius.circular(24),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '每天一点，积少成多',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 23,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  '今日进度  $todayCount / $dailyGoal 个新词',
                  style: const TextStyle(color: Colors.white70),
                ),
                const SizedBox(height: 14),
                ClipRRect(
                  borderRadius: BorderRadius.circular(20),
                  child: LinearProgressIndicator(
                    value: progressRatio,
                    minHeight: 8,
                    backgroundColor: Colors.white24,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(height: 18),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.white,
                      foregroundColor: ink,
                      padding: const EdgeInsets.symmetric(vertical: 15),
                    ),
                    onPressed: () => _start(reviewOnly: false),
                    icon: const Icon(Icons.play_arrow_rounded),
                    label: const Text('开始今日学习'),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 18),
          Row(
            children: [
              Expanded(
                child: _StatCard(
                  label: '待复习',
                  value: '$due',
                  icon: Icons.replay_rounded,
                  color: const Color(0xFFB56B36),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _StatCard(
                  label: '已学单词',
                  value: '${learned.length}',
                  icon: Icons.menu_book_rounded,
                  color: accent,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _StatCard(
                  label: '错题',
                  value: '${wrongs.length}',
                  icon: Icons.error_outline,
                  color: const Color(0xFFB94B4B),
                ),
              ),
            ],
          ),
          const SizedBox(height: 24),
          const Text(
            '选择年级',
            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 17),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              '全部',
              '三年级',
              '四年级',
              '五年级',
              '六年级',
              '七年级',
              '八年级',
              '九年级'
            ]
                .map(
                  (x) => ChoiceChip(
                    label: Text(x),
                    selected: gradeFilter == x,
                    onSelected: (_) => setState(() => gradeFilter = x),
                  ),
                )
                .toList(),
          ),
          const SizedBox(height: 22),
          _ActionTile(
            icon: Icons.replay_circle_filled_outlined,
            title: '复习到期单词',
            subtitle: '按记忆间隔安排，答错的词会更快回来',
            trailing: '$due 个',
            onTap: () => _start(reviewOnly: true),
          ),
          const SizedBox(height: 10),
          _ActionTile(
            icon: Icons.error_outline,
            title: '错题再练',
            subtitle: '集中练习曾经答错的单词',
            trailing: '${wrongs.length} 个',
            onTap: () {
              final pool = availableWords
                  .where((w) => wrongs.contains(w.progressKey))
                  .toList();

              if (pool.isEmpty) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('错题本还是空的，继续学习后会自动收录。'),
                  ),
                );
                return;
              }

              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => QuizPage(
                    words: pool,
                    progress: progress,
                    learned: learned,
                    wrongs: wrongs,
                    onChanged: _save,
                    onFirstLearnedToday: _notifyFirstLearnedToday,
                    onFinished: () {
                      if (mounted) setState(() {});
                    },
                  ),
                ),
              ).then((_) {
                if (mounted) setState(() {});
              });
            },
          ),
          const SizedBox(height: 10),
          _ActionTile(
            icon: Icons.library_books_outlined,
            title: '浏览词库',
            subtitle: '查看当前内置词汇与释义',
            trailing: '${availableWords.length} 词',
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => WordListPage(
                  words: availableWords,
                  progress: progress,
                ),
              ),
            ),
          ),
          const SizedBox(height: 18),
          const Text(
            '当前内置词库为三年级到九年级的课本词汇，按年级、册和单元排列。这批词条暂未收录例句和音标，后续可继续补充。',
            style: TextStyle(
              color: Colors.black54,
              fontSize: 12,
              height: 1.5,
            ),
          ),
        ],
      ),
    );
  }
}

// ============================== 小组件 ==============================

class _StatCard extends StatelessWidget {
  final String label;
  final String value;
  final IconData icon;
  final Color color;

  const _StatCard({
    required this.label,
    required this.value,
    required this.icon,
    required this.color,
  });

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(vertical: 15, horizontal: 8),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Column(
          children: [
            Icon(icon, color: color),
            const SizedBox(height: 7),
            Text(
              value,
              style: const TextStyle(
                fontWeight: FontWeight.bold,
                fontSize: 20,
              ),
            ),
            Text(
              label,
              style: const TextStyle(fontSize: 12, color: Colors.black54),
            ),
          ],
        ),
      );
}

class _ActionTile extends StatelessWidget {
  final IconData icon;
  final String title, subtitle, trailing;
  final VoidCallback onTap;

  const _ActionTile({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.trailing,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) => Card(
        color: Colors.white,
        elevation: 0,
        margin: EdgeInsets.zero,
        child: ListTile(
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 15, vertical: 8),
          leading: CircleAvatar(
            backgroundColor: const Color(0xFFE6F2F0),
            child: Icon(icon, color: accent),
          ),
          title: Text(
            title,
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
          subtitle: Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(subtitle),
          ),
          trailing: Text(
            trailing,
            style: const TextStyle(
              fontWeight: FontWeight.bold,
              color: accent,
            ),
          ),
          onTap: onTap,
        ),
      );
}

// ============================== 答题页 ==============================

class QuizPage extends StatefulWidget {
  final List<WordEntry> words;
  final Map<String, WordProgress> progress;
  final Set<String> learned, wrongs;
  final Future<void> Function() onChanged;
  final VoidCallback onFirstLearnedToday; // 首次学习当天记录
  final VoidCallback onFinished;

  const QuizPage({
    super.key,
    required this.words,
    required this.progress,
    required this.learned,
    required this.wrongs,
    required this.onChanged,
    required this.onFirstLearnedToday,
    required this.onFinished,
  });

  @override
  State<QuizPage> createState() => _QuizPageState();
}

class _QuizPageState extends State<QuizPage> with WidgetsBindingObserver {
  late List<WordEntry> queue;
  int index = 0;
  late WordEntry current;
  late List<int> hidden;

  final Map<int, TextEditingController> _controllers = {};
  final Map<int, FocusNode> _focusNodes = {};

  bool checked = false;
  bool correct = false;
  bool showMeaning = false;
  String feedback = '';
  int right = 0;
  int answered = 0;

  bool _handlingInput = false;
  final FlutterTts _tts = FlutterTts();
  final AudioPlayer _player = AudioPlayer();
  final AudioPlayer _sfxPlayer = AudioPlayer();
  final AudioPlayer _bgm = AudioPlayer();
  bool musicOn = true;
  bool _musicLoading = false;
  Timer? _duckTimer;

  Future<void> _initMusic() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      musicOn = prefs.getBool('bgm_on') ?? true;
    } catch (_) {}
    if (mounted) setState(() {});
    if (musicOn) await _startMusic();
  }

  Future<void> _startMusic() async {
    if (_musicLoading) return;
    _musicLoading = true;
    try {
      // 生成放到后台线程，不卡界面；每次打开 App 种子不同，所以曲子也不同
      _bgmCache ??= await compute(
        generateAmbientMusicWav,
        DateTime.now().microsecondsSinceEpoch & 0x7fffffff,
      );
      if (!mounted || !musicOn) return;
      await _bgm.setReleaseMode(ReleaseMode.loop);
      await _bgm.setVolume(bgmVolume);
      await _bgm.play(BytesSource(_bgmCache!));
    } catch (e) {
      debugPrint('背景音乐播放失败：$e');
    } finally {
      _musicLoading = false;
    }
  }

  Future<void> _toggleMusic() async {
    setState(() => musicOn = !musicOn);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('bgm_on', musicOn);
    } catch (_) {}
    if (musicOn) {
      await _startMusic();
    } else {
      await _bgm.stop();
    }
  }

  /// 读单词、播音效时把背景音乐压低一会儿，免得盖住发音
  void _duckBgm() {
    if (!musicOn) return;
    _bgm.setVolume(bgmDuckVolume);
    _duckTimer?.cancel();
    _duckTimer = Timer(const Duration(milliseconds: 2800), () {
      if (mounted && musicOn) _bgm.setVolume(bgmVolume);
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _bgm.pause();
    } else if (state == AppLifecycleState.resumed) {
      if (musicOn && _bgm.state == PlayerState.paused) _bgm.resume();
    }
  }

  // 'fun'：答对掌声、答错故障音；'simple'：答对上扬“叮咚”、答错低沉“嘟”
  late final Uint8List _okWav = sfxStyle == 'fun'
      ? buildApplauseWav()
      : buildToneWav([[523.25, 0.12], [659.25, 0.12], [783.99, 0.22]]);
  late final Uint8List _badWav = sfxStyle == 'fun'
      ? buildGlitchWav()
      : buildToneWav([[220.0, 0.18], [164.81, 0.30]],
          rough: true, volume: 0.45);

  Future<void> _playSfx(bool ok) async {
    _duckBgm();
    try {
      await _sfxPlayer.stop();
      await _sfxPlayer.play(BytesSource(ok ? _okWav : _badWav));
    } catch (e) {
      debugPrint('音效播放失败：$e');
    }
  }

  Future<void> _initTts() async {
    try {
      await _tts.setLanguage('en-US');
      await _tts.setSpeechRate(0.42);
      await _tts.setPitch(1.0);
      await _tts.awaitSpeakCompletion(true);
    } catch (e) {
      debugPrint('语音引擎初始化失败：$e');
    }
  }

  @override
  void initState() {
    super.initState();
    queue = [...widget.words]..shuffle();
    WidgetsBinding.instance.addObserver(this);
    _initTts();
    _prepare();
    _initMusic();
  }

  void _disposeInputs() {
    for (final c in _controllers.values) {
      c.dispose();
    }
    for (final f in _focusNodes.values) {
      f.dispose();
    }
    _controllers.clear();
    _focusNodes.clear();
  }

  void _prepare() {
    if (index >= queue.length) return;

    current = queue[index];
    _disposeInputs();

    checked = false;
    correct = false;
    feedback = '';
    showMeaning = false;

    // 只挖英文字母：空格、撇号、连字符等符号直接显示出来，
    // 不然短语和带符号的词会出现永远填不进去的空
    final letterRe = RegExp(r'[A-Za-z]');
    final letterPositions = <int>[];
    for (var i = 0; i < current.word.length; i++) {
      if (letterRe.hasMatch(current.word[i])) letterPositions.add(i);
    }
    final positionsPool = letterPositions.isEmpty
        ? List<int>.generate(current.word.length, (i) => i)
        : letterPositions;
    final n = positionsPool.length;
    final rng = Random();

    final count = n <= 3
        ? 1
        : (n <= 5
                ? max(2, (n / 3).floor())
                : max(2, (n / 3).round()))
            .clamp(1, n - 1)
            .toInt();

    final positions = [...positionsPool]..shuffle(rng);
    hidden = (positions.take(count).toList()..sort());

    for (final pos in hidden) {
      _controllers[pos] = TextEditingController();
      _focusNodes[pos] = FocusNode();
    }

    if (mounted) setState(() {});

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || hidden.isEmpty) return;
      _focusNodes[hidden.first]?.requestFocus();
    });

    // 出题时先读一遍
    if (autoSpeakOnPrepare) _speak();
  }

  /// 延迟到下一帧再切换焦点，避免在 onChanged 回调内直接 requestFocus 导致跳转失效
  void _focusSlot(int pos) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || checked) return;
      _focusNodes[pos]?.requestFocus();
    });
  }

  bool get _allFilled =>
      hidden.every((i) => (_controllers[i]?.text ?? '').isNotEmpty);

  void _onLetterChanged(int pos, String value) {
    if (checked || _handlingInput) return;
    _handlingInput = true;

    try {
      final normalized = value.toLowerCase();

      if (normalized.isNotEmpty) {
        // 只保留最后输入的一个字母（支持覆盖已填的格子）
        final letter = normalized.characters.last;
        _controllers[pos]!.value = TextEditingValue(
          text: letter,
          selection: TextSelection.collapsed(offset: letter.length),
        );

        if (_allFilled) {
          // 全部填完：收起键盘，稍等片刻让最后一个字母显示出来，再自动判题
          _focusNodes[pos]?.unfocus();
          final currentIndex = index;
          Future.delayed(const Duration(milliseconds: 250), () {
            if (!mounted || checked || index != currentIndex) return;
            if (_allFilled) _submit();
          });
        } else {
          // 跳到后面第一个空格；后面都填了就跳到前面第一个空格
          final hiddenIndex = hidden.indexOf(pos);
          int? target;
          for (var k = hiddenIndex + 1; k < hidden.length; k++) {
            if ((_controllers[hidden[k]]?.text ?? '').isEmpty) {
              target = hidden[k];
              break;
            }
          }
          if (target == null) {
            for (var k = 0; k < hiddenIndex; k++) {
              if ((_controllers[hidden[k]]?.text ?? '').isEmpty) {
                target = hidden[k];
                break;
              }
            }
          }
          if (target != null) _focusSlot(target);
        }
      } else {
        // 删除后自动回到上一个空格
        final hiddenIndex = hidden.indexOf(pos);
        if (hiddenIndex > 0) _focusSlot(hidden[hiddenIndex - 1]);
      }

      setState(() {});
    } finally {
      _handlingInput = false;
    }
  }

  /// 当前格子为空时按退格：回到上一个格子并清空它
  KeyEventResult _onKey(int pos, KeyEvent event) {
    if (checked) return KeyEventResult.ignored;
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.backspace &&
        (_controllers[pos]?.text ?? '').isEmpty) {
      final hiddenIndex = hidden.indexOf(pos);
      if (hiddenIndex > 0) {
        final prev = hidden[hiddenIndex - 1];
        _controllers[prev]?.clear();
        _focusSlot(prev);
        setState(() {});
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  void _submit() {
    if (checked) return;

    final answer = hidden.map((i) {
      return (_controllers[i]?.text ?? '').trim().toLowerCase();
    }).join();

    final expected = hidden.map((i) => current.word[i].toLowerCase()).join();
    correct = answer == expected;

    final isFirstLearn = !widget.learned.contains(current.progressKey);
    final p = widget.progress.putIfAbsent(
      current.progressKey,
      () => WordProgress(),
    );

    final now = DateTime.now();

    p.seen++;
    p.lastAt = dayKeyOf(now);
    answered++;

    if (correct) {
      right++;
      p.correct++;
      p.streak++;

      p.intervalDays = p.streak <= 1
          ? 1
          : p.streak == 2
              ? 3
              : p.streak == 3
                  ? 7
                  : (p.intervalDays * 2).clamp(14, 180).toInt();

      p.dueAt = now
          .add(Duration(days: p.intervalDays))
          .millisecondsSinceEpoch;

      widget.learned.add(current.progressKey);
      widget.wrongs.remove(current.progressKey);
      feedback = '答对了！恭喜过关 🎉';

      // 首次学习且今日首次 → 计入今日新词进度
      if (isFirstLearn) {
        widget.onFirstLearnedToday();
      }
    } else {
      p.wrong++;
      p.streak = 0;
      p.intervalDays = 0;
      p.dueAt = now.add(const Duration(hours: 8)).millisecondsSinceEpoch;

      widget.wrongs.add(current.progressKey);
      feedback = '再接再厉，正确答案是 ${current.word}';
    }

    setState(() => checked = true);
    widget.onChanged();

    // 先播音效，再（无论对错）读一遍单词
    if (soundEffects) _playSfx(correct);
    if (autoSpeakOnSubmit) {
      final idx = index;
      Future.delayed(Duration(milliseconds: soundEffects ? sfxGapMs : 0), () {
        if (mounted && index == idx) _speak();
      });
    }
  }

  void _next() {
    if (!checked) return;

    if (index < queue.length - 1) {
      index++;
      _prepare();
    } else {
      widget.onFinished();

      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: const Text('本轮完成！'),
          content: Text('本轮答题 $answered 个，答对 $right 个。错题已自动收录，之后会安排复习。'),
          actions: [
            FilledButton(
              onPressed: () {
                Navigator.pop(ctx);
                Navigator.pop(context);
              },
              child: const Text('完成'),
            ),
          ],
        ),
      );
    }
  }

  /// 取单词音频：先看本地缓存，没有就从有道下载并缓存；失败返回 null
  Future<File?> _wordAudioFile(String word) async {
    try {
      final dir = await getApplicationSupportDirectory();
      final voiceDir = Directory('${dir.path}/voice$youdaoVoiceType');
      if (!await voiceDir.exists()) await voiceDir.create(recursive: true);

      final safeName = word
          .toLowerCase()
          .replaceAll(RegExp(r'[^a-z0-9]+'), '_')
          .replaceAll(RegExp(r'^_+|_+$'), '');
      final file = File(
        '${voiceDir.path}/${safeName.isEmpty ? 'w' : safeName}_${word.hashCode.toUnsigned(32)}.mp3',
      );
      if (await file.exists() && await file.length() > 200) return file;

      final url = Uri.parse(
        'https://dict.youdao.com/dictvoice?audio=${Uri.encodeQueryComponent(word)}&type=$youdaoVoiceType',
      );
      final resp = await http.get(url).timeout(const Duration(seconds: 8));
      if (resp.statusCode != 200 || resp.bodyBytes.length < 200) return null;

      await file.writeAsBytes(resp.bodyBytes, flush: true);
      return file;
    } catch (e) {
      debugPrint('获取单词音频失败：$e');
      return null;
    }
  }

  Future<void> _speak() async {
    final word = current.word;
    _duckBgm();
    try {
      await _tts.stop();
      await _player.stop();

      final file = await _wordAudioFile(word);
      if (!mounted || word != current.word) return;

      _duckBgm();
      if (file != null) {
        await _player.play(DeviceFileSource(file.path));
        return;
      }

      // 联网取音频失败：退回系统朗读
      await _tts.setLanguage('en-US');
      await _tts.speak(word);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('无法播放发音，请检查网络，或手机是否启用了英文语音引擎。'),
        ),
      );
    }
  }

  Future<void> _speakExample() async {
    final text = current.example.trim();
    if (text.isEmpty) return;
    try {
      await _tts.stop();
      await _tts.setLanguage('en-US');
      await _tts.setSpeechRate(0.38);
      await _tts.speak(text);
      await _tts.setSpeechRate(0.42);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('例句朗读失败，请检查手机的英文语音数据。'),
        ),
      );
    }
  }

  Widget _buildWord() {
    // 输入框宽度随单词长度自适应，避免长单词挤爆
    final n = current.word.length;
    final fixedWidth = n > 14 ? 22.0 : 30.0;
    final inputWidth = n > 14 ? 26.0 : 34.0;
    final fontSize = n > 14 ? 26.0 : 32.0;

    return Wrap(
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 1,
      children: List.generate(n, (i) {
        if (!hidden.contains(i)) {
          return SizedBox(
            width: fixedWidth,
            height: 58,
            child: Center(
              child: Text(
                current.word[i],
                style: TextStyle(
                  fontSize: fontSize,
                  fontWeight: FontWeight.w800,
                  color: ink,
                ),
              ),
            ),
          );
        }

        return SizedBox(
          width: inputWidth,
          height: 58,
          child: Focus(
            onKeyEvent: (node, event) => _onKey(i, event),
            child: TextField(
            controller: _controllers[i],
            focusNode: _focusNodes[i],
            enabled: !checked,
            textAlign: TextAlign.center,
            keyboardType: TextInputType.text,
            textCapitalization: TextCapitalization.none,
            autocorrect: false,
            enableSuggestions: false,
            inputFormatters: [
              FilteringTextInputFormatter.allow(RegExp('[a-zA-Z]')),
            ],
            style: TextStyle(
              fontSize: fontSize - 2,
              fontWeight: FontWeight.w800,
              color: accent,
            ),
            decoration: const InputDecoration(
              counterText: '',
              isDense: true,
              contentPadding: EdgeInsets.only(bottom: 3),
              border: UnderlineInputBorder(
                borderSide: BorderSide(color: accent, width: 2),
              ),
              enabledBorder: UnderlineInputBorder(
                borderSide: BorderSide(color: accent, width: 2),
              ),
              focusedBorder: UnderlineInputBorder(
                borderSide: BorderSide(color: accent, width: 3),
              ),
              disabledBorder: UnderlineInputBorder(
                borderSide: BorderSide(color: accent, width: 2),
              ),
            ),
            onChanged: (value) => _onLetterChanged(i, value),
          ),
          ),
        );
      }),
    );
  }

  @override
  void dispose() {
    _disposeInputs();
    _tts.stop();
    _player.dispose();
    _sfxPlayer.dispose();
    WidgetsBinding.instance.removeObserver(this);
    _duckTimer?.cancel();
    _bgm.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (index >= queue.length) {
      return const Scaffold(
        body: Center(child: Text('本轮结束')),
      );
    }

    final ipaText = current.ipa.trim();
    final meaningText = current.meaning.trim();
    final exampleText = current.example.trim();

    return Scaffold(
      appBar: AppBar(
        title: Text('单词练习  ${index + 1}/${queue.length}'),
        actions: [
          IconButton(
            onPressed: _toggleMusic,
            icon: Icon(musicOn ? Icons.music_note : Icons.music_off_outlined),
            tooltip: musicOn ? '关闭背景音乐' : '开启背景音乐',
          ),
          IconButton(
            onPressed: _speak,
            icon: const Icon(Icons.volume_up_outlined),
            tooltip: '发音',
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(22),
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Chip(label: Text(current.unitLabel.isEmpty ? current.level : current.unitLabel)),
              Text(
                '本轮答对 $right 个',
                style: const TextStyle(
                  color: accent,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
          const SizedBox(height: 22),
          const Text(
            '补全单词',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.black54),
          ),
          const SizedBox(height: 22),
          _buildWord(),
          const SizedBox(height: 28),
          if (meaningText.isNotEmpty)
            Text(
              meaningText,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 20),
            ),
          const SizedBox(height: 10),
          if (ipaText.isNotEmpty)
            Text(
              '音标  /$ipaText/',
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: Colors.black54,
                fontSize: 16,
              ),
            ),
          const SizedBox(height: 26),
          if (checked)
            Container(
              padding: const EdgeInsets.all(15),
              decoration: BoxDecoration(
                color: correct
                    ? const Color(0xFFE5F5ED)
                    : const Color(0xFFFFEEEE),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    feedback,
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      color: correct
                          ? const Color(0xFF21734B)
                          : const Color(0xFFB33A3A),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    ipaText.isEmpty
                        ? current.word
                        : '${current.word}  /$ipaText/',
                  ),
                  if (meaningText.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(meaningText),
                  ],
                  if (exampleText.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    const Text(
                      '例句',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                    Text(exampleText),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        onPressed: _speakExample,
                        icon: const Icon(Icons.volume_up_outlined, size: 18),
                        label: const Text('朗读例句'),
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () =>
                              setState(() => showMeaning = !showMeaning),
                          icon: const Icon(Icons.lightbulb_outline),
                          label: Text(showMeaning ? '收起提示' : '记忆提示'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: FilledButton(
                          onPressed: _next,
                          child: Text(
                            index == queue.length - 1 ? '查看结果' : '下一个',
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (showMeaning) ...[
                    const SizedBox(height: 10),
                    Text('记忆提示：${current.word}'),
                    const Text('试着回忆单词的拼写、发音和含义之间的联系。'),
                  ],
                ],
              ),
            ),
          const SizedBox(height: 20),
          Text(
            '小提示：直接输入缺失字母，填完一个会自动跳到下一个空位，全部填完后自动判断对错；删除字母会回到上一个空位。',
            style: TextStyle(
              color: Colors.grey.shade600,
              fontSize: 12,
            ),
          ),
        ],
      ),
    );
  }
}

// ============================== 词库页 ==============================

class WordListPage extends StatelessWidget {
  final List<WordEntry> words;
  final Map<String, WordProgress> progress;

  const WordListPage({
    super.key,
    required this.words,
    required this.progress,
  });

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text('词库（${words.length}）')),
        body: ListView.separated(
          itemCount: words.length,
          separatorBuilder: (_, __) => const Divider(height: 1),
          itemBuilder: (ctx, i) {
            final w = words[i];
            final p = progress[w.progressKey];
            final ipa = w.ipa.trim();
            final parts = [
              if (w.unitLabel.isNotEmpty) w.unitLabel,
              if (w.meaning.trim().isNotEmpty) w.meaning,
              if (ipa.isNotEmpty) '/$ipa/',
              if (w.example.trim().isNotEmpty) w.example,
            ];

            return ListTile(
              title: Text(
                w.word,
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              subtitle: Text(
                parts.join(' · '),
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
              isThreeLine: true,
              trailing: Text(
                p == null
                    ? '未学'
                    : (p.wrong > 0 ? '错 ${p.wrong} 次' : '已掌握'),
                style: const TextStyle(fontSize: 12, color: accent),
              ),
            );
          },
        ),
      );
}

// ============================== 设置页 ==============================

class SettingsPage extends StatefulWidget {
  final int initialGoal;
  final Future<void> Function(int) onSave;

  const SettingsPage({
    super.key,
    required this.initialGoal,
    required this.onSave,
  });

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late int goal;

  @override
  void initState() {
    super.initState();
    goal = widget.initialGoal;
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('学习设置')),
        body: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            const Text(
              '每日新词目标',
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
            ),
            const SizedBox(height: 10),
            Text(
              '$goal 个',
              style: const TextStyle(
                fontSize: 28,
                fontWeight: FontWeight.bold,
                color: accent,
              ),
            ),
            Slider(
              value: goal.toDouble(),
              min: 5,
              max: 50,
              divisions: 9,
              label: '$goal',
              onChanged: (v) => setState(() => goal = v.round()),
            ),
            const Text(
              '建议先从每天 20 个开始。到期复习会优先加入今日练习，不计入新增词目标。',
            ),
            const SizedBox(height: 20),
            FilledButton(
              onPressed: () async {
                await widget.onSave(goal);
                if (context.mounted) Navigator.pop(context);
              },
              child: const Text('保存设置'),
            ),
            const SizedBox(height: 20),
            const Text(
              '记忆算法说明',
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
            ),
            const SizedBox(height: 8),
            const Text(
              '答对后复习间隔依次延长：1 天 → 3 天 → 7 天，之后每次翻倍（上限 180 天）。答错则重置熟练度，并在约 8 小时后重新安排。该规则是第一版的简化间隔复习算法，并非严格复刻某一型号文曲星的内部算法。',
            ),
          ],
        ),
      );
}
