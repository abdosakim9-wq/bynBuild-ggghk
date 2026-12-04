import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

const _ch = MethodChannel('skim/vpn');
const _blue = Color(0xFF1565F5);
const _deep = Color(0xFF0A1A4F);

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    statusBarIconBrightness: Brightness.light,
  ));
  runApp(const SkimApp());
}

class SkimApp extends StatelessWidget {
  const SkimApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'سكيم',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorSchemeSeed: _blue,
        snackBarTheme:
            const SnackBarThemeData(behavior: SnackBarBehavior.floating),
      ),
      builder: (context, child) =>
          Directionality(textDirection: TextDirection.rtl, child: child!),
      home: const HomePage(),
    );
  }
}

class Server {
  final String name;
  final String config;
  Server(this.name, this.config);

  String get endpoint {
    final m = RegExp(r'^\s*Endpoint\s*=\s*(\S+)', multiLine: true, caseSensitive: false)
        .firstMatch(config);
    return m?.group(1) ?? '—';
  }

  Map<String, String> toJson() => {'name': name, 'config': config};
  static Server fromJson(Map<String, dynamic> j) =>
      Server(j['name'] as String, j['config'] as String);
}

enum VpnState { off, connecting, on, disconnecting }

String _errText(Object e) {
  final code = e is PlatformException ? (e.message ?? e.code) : e.toString();
  const map = {
    'VPN_NOT_AUTHORIZED': 'لم يتم منح إذن VPN',
    'DNS_RESOLUTION_FAILURE': 'تعذّر الوصول إلى عنوان الخادم',
    'UNABLE_TO_START_VPN': 'تعذّر تشغيل خدمة VPN',
    'TUN_CREATION_ERROR': 'تعذّر إنشاء واجهة VPN',
    'GO_ACTIVATION_ERROR_CODE': 'فشل تشغيل نفق WireGuard',
  };
  return map[code] ?? 'خطأ: $code';
}

String _bytes(num b) {
  const u = ['B', 'KB', 'MB', 'GB', 'TB'];
  var v = b.toDouble();
  var i = 0;
  while (v >= 1024 && i < u.length - 1) {
    v /= 1024;
    i++;
  }
  return '${v.toStringAsFixed(i == 0 ? 0 : 1)} ${u[i]}';
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  List<Server> _servers = [];
  int _selected = 0;
  VpnState _state = VpnState.off;
  DateTime? _since;
  int _rx = 0, _tx = 0, _rxSpeed = 0, _txSpeed = 0;
  Timer? _poll;
  late final AnimationController _pulse =
      AnimationController(vsync: this, duration: const Duration(seconds: 2))
        ..repeat();

  Server? get _server =>
      _servers.isEmpty ? null : _servers[_selected.clamp(0, _servers.length - 1)];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _poll?.cancel();
    _pulse.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed) _refresh();
  }

  Future<void> _load() async {
    try {
      final raw = await _ch.invokeMethod<String>('prefGet', {'key': 'servers'});
      final sel = await _ch.invokeMethod<String>('prefGet', {'key': 'selected'});
      if (raw != null) {
        _servers = (jsonDecode(raw) as List)
            .map((e) => Server.fromJson(e as Map<String, dynamic>))
            .toList();
      }
      _selected = int.tryParse(sel ?? '') ?? 0;
    } catch (_) {}
    if (mounted) setState(() {});
    await _refresh();
  }

  Future<void> _save() async {
    await _ch.invokeMethod('prefSet', {
      'key': 'servers',
      'value': jsonEncode(_servers.map((e) => e.toJson()).toList()),
    });
    await _ch.invokeMethod('prefSet', {'key': 'selected', 'value': '$_selected'});
  }

  Future<void> _refresh() async {
    try {
      final m = Map<String, dynamic>.from(
          await _ch.invokeMethod<Map>('status') ?? const {});
      final up = m['up'] == true;
      final rx = (m['rx'] as num?)?.toInt() ?? 0;
      final tx = (m['tx'] as num?)?.toInt() ?? 0;
      final since = (m['since'] as num?)?.toInt() ?? 0;
      if (!mounted) return;
      setState(() {
        if (_state == VpnState.on || _state == VpnState.off) {
          _state = up ? VpnState.on : VpnState.off;
        }
        _rxSpeed = up ? (rx - _rx).clamp(0, 1 << 40) : 0;
        _txSpeed = up ? (tx - _tx).clamp(0, 1 << 40) : 0;
        _rx = rx;
        _tx = tx;
        _since = up && since > 0
            ? DateTime.fromMillisecondsSinceEpoch(since)
            : null;
      });
      if (up) {
        _poll ??= Timer.periodic(const Duration(seconds: 1), (_) => _refresh());
      } else {
        _poll?.cancel();
        _poll = null;
      }
    } catch (_) {}
  }

  void _toast(String msg) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _toggle() async {
    if (_state == VpnState.connecting || _state == VpnState.disconnecting) return;
    if (_state == VpnState.on) {
      setState(() => _state = VpnState.disconnecting);
      try {
        await _ch.invokeMethod('disconnect');
      } catch (e) {
        _toast(_errText(e));
      }
      setState(() => _state = VpnState.off);
      await _refresh();
      return;
    }
    final server = _server;
    if (server == null) {
      _toast('أضف خادمًا أولًا');
      _openServers();
      return;
    }
    if (await _ch.invokeMethod<bool>('online') != true) {
      _toast('لا يوجد اتصال بالإنترنت');
      return;
    }
    if (await _ch.invokeMethod<bool>('prepare') != true) {
      _toast('يجب السماح بإنشاء اتصال VPN');
      return;
    }
    setState(() {
      _state = VpnState.connecting;
      _rx = _tx = 0;
    });
    try {
      await _ch.invokeMethod('connect', {'config': server.config});
      setState(() => _state = VpnState.on);
    } catch (e) {
      setState(() => _state = VpnState.off);
      _toast(_errText(e));
    }
    await _refresh();
  }

  Future<void> _openServers() async {
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => ServersPage(
        servers: _servers,
        selected: _selected,
        onChanged: (list, sel) async {
          final changed = _server?.config != (list.isEmpty ? null : list[sel].config);
          setState(() {
            _servers = list;
            _selected = sel;
          });
          await _save();
          if (changed && _state == VpnState.on) {
            try {
              await _ch.invokeMethod('disconnect');
            } catch (_) {}
            setState(() => _state = VpnState.off);
            if (_servers.isNotEmpty) await _toggle();
          }
        },
      ),
    ));
  }

  String get _statusText => switch (_state) {
        VpnState.off => 'غير متصل',
        VpnState.connecting => 'جارٍ الاتصال...',
        VpnState.disconnecting => 'جارٍ قطع الاتصال...',
        VpnState.on => 'متصل ومحمي',
      };

  String get _duration {
    final s = _since;
    if (s == null) return '00:00:00';
    final d = DateTime.now().difference(s);
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(d.inHours)}:${two(d.inMinutes % 60)}:${two(d.inSeconds % 60)}';
  }

  @override
  Widget build(BuildContext context) {
    final on = _state == VpnState.on;
    final noReply = on &&
        _rx == 0 &&
        _since != null &&
        DateTime.now().difference(_since!).inSeconds > 15;
    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [_deep, _blue],
          ),
        ),
        child: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: LayoutBuilder(
                builder: (context, c) => SingleChildScrollView(
                  padding: const EdgeInsets.all(20),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(minHeight: c.maxHeight - 40),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        _header(),
                        const SizedBox(height: 24),
                        _powerButton(on),
                        const SizedBox(height: 20),
                        Text(_statusText,
                            style: const TextStyle(
                                color: Colors.white,
                                fontSize: 22,
                                fontWeight: FontWeight.bold)),
                        const SizedBox(height: 6),
                        Text(_duration,
                            style: TextStyle(
                                color: Colors.white.withOpacity(.8),
                                fontSize: 30,
                                fontFeatures: const [FontFeature.tabularFigures()],
                                letterSpacing: 2)),
                        if (noReply)
                          Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: Text(
                              'لا توجد استجابة من الخادم، تحقّق من إعداداته',
                              textAlign: TextAlign.center,
                              style: TextStyle(color: Colors.amber.shade200),
                            ),
                          ),
                        const SizedBox(height: 24),
                        Row(children: [
                          Expanded(
                              child: _stat(Icons.arrow_downward, 'تنزيل', _rx,
                                  _rxSpeed)),
                          const SizedBox(width: 12),
                          Expanded(
                              child: _stat(
                                  Icons.arrow_upward, 'رفع', _tx, _txSpeed)),
                        ]),
                        const SizedBox(height: 16),
                        _serverCard(),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _header() => Row(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: Image.asset('assets/logo.png', width: 44, height: 44),
          ),
          const SizedBox(width: 12),
          const Text('سكيم',
              style: TextStyle(
                  color: Colors.white,
                  fontSize: 26,
                  fontWeight: FontWeight.w800)),
          const Spacer(),
          IconButton(
            onPressed: _openServers,
            icon: const Icon(Icons.dns_rounded, color: Colors.white),
            tooltip: 'الخوادم',
          ),
        ],
      );

  Widget _powerButton(bool on) {
    final busy =
        _state == VpnState.connecting || _state == VpnState.disconnecting;
    final accent = on ? const Color(0xFF00E5A0) : Colors.white;
    return AnimatedBuilder(
      animation: _pulse,
      builder: (context, child) {
        final t = (on || busy) ? _pulse.value : 0.0;
        return Container(
          width: 230,
          height: 230,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: Colors.white.withOpacity(.06 + .06 * (1 - t)),
            border: Border.all(
                color: accent.withOpacity(.25 + .5 * (1 - t)), width: 2 + 6 * t),
          ),
          child: child,
        );
      },
      child: Material(
        shape: const CircleBorder(),
        color: on ? const Color(0xFF00C48C) : Colors.white,
        elevation: 12,
        shadowColor: Colors.black54,
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: busy ? null : _toggle,
          child: SizedBox(
            width: 160,
            height: 160,
            child: busy
                ? const Padding(
                    padding: EdgeInsets.all(52),
                    child: CircularProgressIndicator(strokeWidth: 5),
                  )
                : Icon(Icons.power_settings_new_rounded,
                    size: 80, color: on ? Colors.white : _blue),
          ),
        ),
      ),
    );
  }

  Widget _stat(IconData icon, String label, int total, int speed) => Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: Colors.white.withOpacity(.12),
          borderRadius: BorderRadius.circular(18),
        ),
        child: Row(children: [
          CircleAvatar(
            radius: 18,
            backgroundColor: Colors.white.withOpacity(.2),
            child: Icon(icon, color: Colors.white, size: 20),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label,
                    style: TextStyle(color: Colors.white.withOpacity(.75))),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text('${_bytes(speed)}/s',
                      style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                          fontSize: 16)),
                ),
                Text(_bytes(total),
                    style: TextStyle(
                        color: Colors.white.withOpacity(.6), fontSize: 12)),
              ],
            ),
          ),
        ]),
      );

  Widget _serverCard() {
    final s = _server;
    return Material(
      color: Colors.white,
      borderRadius: BorderRadius.circular(20),
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: _openServers,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(children: [
            CircleAvatar(
              backgroundColor: _blue.withOpacity(.12),
              child: const Icon(Icons.public, color: _blue),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(s?.name ?? 'لا يوجد خادم',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontWeight: FontWeight.bold, fontSize: 16)),
                  Text(s == null ? 'اضغط لإضافة خادم WireGuard' : s.endpoint,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textDirection:
                          s == null ? TextDirection.rtl : TextDirection.ltr,
                      style: TextStyle(color: Colors.grey.shade600)),
                ],
              ),
            ),
            const Icon(Icons.chevron_left),
          ]),
        ),
      ),
    );
  }
}

class ServersPage extends StatefulWidget {
  final List<Server> servers;
  final int selected;
  final Future<void> Function(List<Server>, int) onChanged;

  const ServersPage(
      {super.key,
      required this.servers,
      required this.selected,
      required this.onChanged});

  @override
  State<ServersPage> createState() => _ServersPageState();
}

class _ServersPageState extends State<ServersPage> {
  late List<Server> _list = List.of(widget.servers);
  late int _sel = widget.selected.clamp(0, _list.isEmpty ? 0 : _list.length - 1);

  Future<void> _commit() => widget.onChanged(List.of(_list), _sel);

  Future<void> _add() async {
    final s = await showDialog<Server>(
        context: context, builder: (_) => const AddServerDialog());
    if (s == null) return;
    setState(() {
      _list.add(s);
      _sel = _list.length - 1;
    });
    await _commit();
  }

  Future<void> _delete(int i) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('حذف الخادم'),
        content: Text('هل تريد حذف "${_list[i].name}"؟'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('إلغاء')),
          FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('حذف')),
        ],
      ),
    );
    if (ok != true) return;
    setState(() {
      _list.removeAt(i);
      if (_sel >= i && _sel > 0) _sel--;
    });
    await _commit();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('الخوادم')),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _add,
        icon: const Icon(Icons.add),
        label: const Text('إضافة خادم'),
      ),
      body: _list.isEmpty
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(32),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.dns_outlined, size: 72, color: Colors.grey),
                    SizedBox(height: 16),
                    Text('لا توجد خوادم بعد',
                        style: TextStyle(
                            fontSize: 18, fontWeight: FontWeight.bold)),
                    SizedBox(height: 8),
                    Text(
                      'أضف ملف إعدادات WireGuard ‏(.conf) من مزوّد VPN أو من خادمك الخاص.',
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              ),
            )
          : ListView.separated(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 96),
              itemCount: _list.length,
              separatorBuilder: (_, __) => const SizedBox(height: 10),
              itemBuilder: (context, i) {
                final s = _list[i];
                final sel = i == _sel;
                return Card(
                  elevation: 0,
                  color: sel ? _blue.withOpacity(.1) : null,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                    side: BorderSide(
                        color: sel ? _blue : Colors.grey.shade300,
                        width: sel ? 2 : 1),
                  ),
                  child: ListTile(
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 6),
                    leading: Icon(
                        sel ? Icons.check_circle : Icons.public,
                        color: sel ? _blue : Colors.grey),
                    title: Text(s.name,
                        style: const TextStyle(fontWeight: FontWeight.bold)),
                    subtitle: Text(s.endpoint,
                        textDirection: TextDirection.ltr,
                        textAlign: TextAlign.right),
                    trailing: IconButton(
                      icon: const Icon(Icons.delete_outline),
                      onPressed: () => _delete(i),
                    ),
                    onTap: () async {
                      setState(() => _sel = i);
                      await _commit();
                      if (context.mounted) Navigator.pop(context);
                    },
                  ),
                );
              },
            ),
    );
  }
}

class AddServerDialog extends StatefulWidget {
  const AddServerDialog({super.key});

  @override
  State<AddServerDialog> createState() => _AddServerDialogState();
}

class _AddServerDialogState extends State<AddServerDialog> {
  final _name = TextEditingController();
  final _conf = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _name.dispose();
    _conf.dispose();
    super.dispose();
  }

  Future<void> _pickFile() async {
    try {
      final r = await _ch.invokeMethod<Map>('pickFile');
      if (r == null) return;
      setState(() {
        _conf.text = r['text'] as String? ?? '';
        if (_name.text.trim().isEmpty) _name.text = r['name'] as String? ?? '';
        _error = null;
      });
    } catch (e) {
      setState(() => _error = 'تعذّرت قراءة الملف');
    }
  }

  Future<void> _paste() async {
    final d = await Clipboard.getData(Clipboard.kTextPlain);
    if (d?.text?.isNotEmpty == true) setState(() => _conf.text = d!.text!);
  }

  Future<void> _submit() async {
    final text = _conf.text.trim();
    if (text.isEmpty) {
      setState(() => _error = 'أدخل إعدادات الخادم');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _ch.invokeMethod('validate', {'config': text});
      final name =
          _name.text.trim().isEmpty ? 'خادم جديد' : _name.text.trim();
      if (mounted) Navigator.pop(context, Server(name, text));
    } catch (e) {
      setState(() {
        _busy = false;
        _error = 'إعدادات WireGuard غير صالحة';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('إضافة خادم WireGuard'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: _name,
                decoration: const InputDecoration(
                    labelText: 'اسم الخادم', border: OutlineInputBorder()),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _conf,
                maxLines: 8,
                minLines: 5,
                textDirection: TextDirection.ltr,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                decoration: InputDecoration(
                  hintText: '[Interface]\nPrivateKey = ...\n\n[Peer]\n...',
                  hintTextDirection: TextDirection.ltr,
                  border: const OutlineInputBorder(),
                  errorText: _error,
                ),
              ),
              const SizedBox(height: 8),
              Row(children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _pickFile,
                    icon: const Icon(Icons.file_open_outlined),
                    label: const Text('من ملف'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _paste,
                    icon: const Icon(Icons.content_paste),
                    label: const Text('لصق'),
                  ),
                ),
              ]),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('إلغاء')),
        FilledButton(
          onPressed: _busy ? null : _submit,
          child: _busy
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2))
              : const Text('حفظ'),
        ),
      ],
    );
  }
}
