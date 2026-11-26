import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() => runApp(const WolApp());

// ---------------------------------------------------------------------------
// Model
// ---------------------------------------------------------------------------

class Device {
  String name;
  String mac;

  /// Yerel ağ için 255.255.255.255 ya da alt ağ broadcast'i (192.168.1.255).
  /// İnternet üzerinden uyandırma için: public IP veya DDNS adresi.
  String broadcast;

  /// Durum kontrolü için cihazın yerel IP'si veya hostname'i (opsiyonel).
  String ip;

  /// WOL UDP portu (genelde 9, bazen 7).
  int port;

  Device({
    required this.name,
    required this.mac,
    this.broadcast = '255.255.255.255',
    this.ip = '',
    this.port = 9,
  });

  Map<String, dynamic> toJson() => {
        'name': name,
        'mac': mac,
        'broadcast': broadcast,
        'ip': ip,
        'port': port,
      };

  factory Device.fromJson(Map<String, dynamic> j) => Device(
        name: j['name'] ?? '',
        mac: j['mac'] ?? '',
        broadcast: j['broadcast'] ?? '255.255.255.255',
        ip: j['ip'] ?? '',
        port: j['port'] ?? 9,
      );
}

// ---------------------------------------------------------------------------
// WOL + durum kontrolü
// ---------------------------------------------------------------------------

Uint8List? buildMagicPacket(String mac) {
  final hex = mac.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
  if (hex.length != 12) return null;
  final macBytes = List<int>.generate(
      6, (i) => int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16));
  final packet = <int>[...List.filled(6, 0xFF)];
  for (var i = 0; i < 16; i++) {
    packet.addAll(macBytes);
  }
  return Uint8List.fromList(packet);
}

Future<void> sendWol(Device d) async {
  final packet = buildMagicPacket(d.mac);
  if (packet == null) throw 'Geçersiz MAC adresi';

  final addrs = await InternetAddress.lookup(
    d.broadcast.trim(),
    type: InternetAddressType.IPv4,
  );
  if (addrs.isEmpty) throw 'Adres çözümlenemedi: ${d.broadcast}';

  final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
  try {
    socket.broadcastEnabled = true;
    // Paket kaybına karşı 3 kez gönder.
    for (var i = 0; i < 3; i++) {
      socket.send(packet, addrs.first, d.port);
      await Future.delayed(const Duration(milliseconds: 100));
    }
  } finally {
    socket.close();
  }
}

/// ICMP ping Android/Windows'ta tutarlı çalışmadığı için ortak portlara TCP
/// bağlantısı denenir. Bağlantı kabul edilirse VEYA aktif olarak reddedilirse
/// (RST) cihaz açıktır; zaman aşımı = kapalı/ulaşılamaz.
Future<bool> isOnline(String host) async {
  host = host.trim();
  if (host.isEmpty) return false;

  const ports = [445, 3389, 135, 22, 80, 443, 5357, 8080];

  Future<bool> probe(int port) async {
    try {
      final s = await Socket.connect(host, port,
          timeout: const Duration(milliseconds: 900));
      s.destroy();
      return true;
    } on SocketException catch (e) {
      final code = e.osError?.errorCode;
      // Connection refused: Linux/Android 111, macOS 61, Windows 10061
      return code == 111 || code == 61 || code == 10061;
    } catch (_) {
      return false;
    }
  }

  final results = await Future.wait(ports.map(probe));
  return results.any((r) => r);
}

// ---------------------------------------------------------------------------
// Uygulama
// ---------------------------------------------------------------------------

class WolApp extends StatelessWidget {
  const WolApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'WOL',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: Colors.indigo,
        useMaterial3: true,
      ),
      darkTheme: ThemeData(
        colorSchemeSeed: Colors.indigo,
        brightness: Brightness.dark,
        useMaterial3: true,
      ),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  static const _prefsKey = 'devices_v1';

  List<Device> _devices = [];
  final Map<String, bool?> _status = {}; // mac -> true/false/null(bilinmiyor)
  final Set<String> _checking = {};
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _load();
    _timer = Timer.periodic(const Duration(seconds: 15), (_) => _refreshAll());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsKey);
    if (raw != null) {
      final list = (jsonDecode(raw) as List)
          .map((e) => Device.fromJson(e as Map<String, dynamic>))
          .toList();
      setState(() => _devices = list);
    }
    _refreshAll();
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _prefsKey, jsonEncode(_devices.map((d) => d.toJson()).toList()));
  }

  Future<void> _refresh(Device d) async {
    if (d.ip.trim().isEmpty) return;
    if (_checking.contains(d.mac)) return;
    _checking.add(d.mac);
    final online = await isOnline(d.ip);
    _checking.remove(d.mac);
    if (mounted) setState(() => _status[d.mac] = online);
  }

  Future<void> _refreshAll() async {
    await Future.wait(_devices.map(_refresh));
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _wake(Device d, {bool silent = false}) async {
    try {
      await sendWol(d);
      if (!silent) _toast('${d.name}: uyandırma paketi gönderildi');
      // Cihazın açılmasını izlemek için birkaç kez durum kontrolü yap.
      for (final s in [5, 15, 30, 60]) {
        Future.delayed(Duration(seconds: s), () => _refresh(d));
      }
    } catch (e) {
      if (!silent) _toast('${d.name}: hata - $e');
    }
  }

  Future<void> _wakeAll() async {
    if (_devices.isEmpty) return;
    for (final d in _devices) {
      await _wake(d, silent: true);
    }
    _toast('${_devices.length} cihaza uyandırma paketi gönderildi');
  }

  Future<void> _edit({Device? device, int? index}) async {
    final result = await showDialog<Device>(
      context: context,
      builder: (_) => DeviceDialog(device: device),
    );
    if (result == null) return;
    setState(() {
      if (index != null) {
        _status.remove(_devices[index].mac);
        _devices[index] = result;
      } else {
        _devices.add(result);
      }
    });
    await _save();
    _refresh(result);
  }

  Future<void> _delete(int index) async {
    final d = _devices[index];
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Cihazı sil'),
        content: Text('"${d.name}" silinsin mi?'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Vazgeç')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Sil')),
        ],
      ),
    );
    if (ok != true) return;
    setState(() {
      _status.remove(d.mac);
      _devices.removeAt(index);
    });
    await _save();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Wake-on-LAN'),
        actions: [
          IconButton(
            tooltip: 'Durumları yenile',
            icon: const Icon(Icons.refresh),
            onPressed: _refreshAll,
          ),
          IconButton(
            tooltip: 'Hepsini uyandır',
            icon: const Icon(Icons.power_settings_new),
            onPressed: _devices.isEmpty ? null : _wakeAll,
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _edit(),
        icon: const Icon(Icons.add),
        label: const Text('Cihaz ekle'),
      ),
      body: _devices.isEmpty
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(32),
                child: Text(
                  'Henüz cihaz yok.\nSağ alttan bir cihaz ekleyerek başla.',
                  textAlign: TextAlign.center,
                ),
              ),
            )
          : ListView.builder(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 96),
              itemCount: _devices.length,
              itemBuilder: (_, i) => _deviceCard(i),
            ),
    );
  }

  Widget _deviceCard(int i) {
    final d = _devices[i];
    final st = _status[d.mac];
    final color = st == null
        ? Colors.grey
        : (st ? Colors.green : Colors.redAccent);
    final label = d.ip.trim().isEmpty
        ? 'Durum takibi yok'
        : (st == null ? 'Kontrol ediliyor…' : (st ? 'Açık' : 'Kapalı'));

    return Card(
      child: ListTile(
        leading: Icon(Icons.circle, color: color, size: 16),
        title: Text(d.name),
        subtitle: Text('${d.mac}\n$label'
            '${d.ip.isNotEmpty ? '  •  ${d.ip}' : ''}'),
        isThreeLine: true,
        onTap: () => _wake(d),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            FilledButton.tonalIcon(
              onPressed: () => _wake(d),
              icon: const Icon(Icons.bolt),
              label: const Text('Uyandır'),
            ),
            PopupMenuButton<String>(
              onSelected: (v) {
                if (v == 'edit') _edit(device: d, index: i);
                if (v == 'delete') _delete(i);
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'edit', child: Text('Düzenle')),
                PopupMenuItem(value: 'delete', child: Text('Sil')),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Cihaz ekle / düzenle penceresi
// ---------------------------------------------------------------------------

class DeviceDialog extends StatefulWidget {
  final Device? device;
  const DeviceDialog({super.key, this.device});

  @override
  State<DeviceDialog> createState() => _DeviceDialogState();
}

class _DeviceDialogState extends State<DeviceDialog> {
  final _form = GlobalKey<FormState>();
  late final TextEditingController _name;
  late final TextEditingController _mac;
  late final TextEditingController _ip;
  late final TextEditingController _broadcast;
  late final TextEditingController _port;

  @override
  void initState() {
    super.initState();
    final d = widget.device;
    _name = TextEditingController(text: d?.name ?? '');
    _mac = TextEditingController(text: d?.mac ?? '');
    _ip = TextEditingController(text: d?.ip ?? '');
    _broadcast = TextEditingController(text: d?.broadcast ?? '255.255.255.255');
    _port = TextEditingController(text: '${d?.port ?? 9}');
  }

  @override
  void dispose() {
    _name.dispose();
    _mac.dispose();
    _ip.dispose();
    _broadcast.dispose();
    _port.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.device == null ? 'Cihaz ekle' : 'Cihazı düzenle'),
      content: SizedBox(
        width: 420,
        child: Form(
          key: _form,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextFormField(
                  controller: _name,
                  decoration: const InputDecoration(labelText: 'Ad'),
                  validator: (v) =>
                      (v == null || v.trim().isEmpty) ? 'Ad gerekli' : null,
                ),
                TextFormField(
                  controller: _mac,
                  decoration: const InputDecoration(
                      labelText: 'MAC adresi', hintText: 'AA:BB:CC:DD:EE:FF'),
                  validator: (v) =>
                      buildMagicPacket(v ?? '') == null ? 'Geçersiz MAC' : null,
                ),
                TextFormField(
                  controller: _ip,
                  decoration: const InputDecoration(
                    labelText: 'Cihaz IP / hostname (durum için)',
                    hintText: '192.168.1.20',
                  ),
                ),
                TextFormField(
                  controller: _broadcast,
                  decoration: const InputDecoration(
                    labelText: 'Broadcast / uzak adres',
                    helperText: 'Yerel: 255.255.255.255 veya 192.168.1.255\n'
                        'İnternet: public IP ya da DDNS adresi',
                    helperMaxLines: 3,
                  ),
                  validator: (v) =>
                      (v == null || v.trim().isEmpty) ? 'Adres gerekli' : null,
                ),
                TextFormField(
                  controller: _port,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: 'UDP portu'),
                  validator: (v) {
                    final p = int.tryParse(v ?? '');
                    return (p == null || p < 1 || p > 65535)
                        ? 'Geçersiz port'
                        : null;
                  },
                ),
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Vazgeç')),
        FilledButton(
          onPressed: () {
            if (!_form.currentState!.validate()) return;
            Navigator.pop(
              context,
              Device(
                name: _name.text.trim(),
                mac: _mac.text.trim().toUpperCase(),
                ip: _ip.text.trim(),
                broadcast: _broadcast.text.trim(),
                port: int.parse(_port.text),
              ),
            );
          },
          child: const Text('Kaydet'),
        ),
      ],
    );
  }
}
