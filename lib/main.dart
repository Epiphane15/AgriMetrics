import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

void main() => runApp(const AgriMetricsApp());

const green = Color(0xFF004B44);
const leaf = Color(0xFF76BC21);
const neutral = Color(0xFFF8F9F5);
const native = MethodChannel('agrimetrics/native');
const apiBaseUrl = String.fromEnvironment('AGRIMETRICS_API_URL');
const crops = ['Maïs', 'Soja', 'Riz', 'Manioc'];
// Demo values only; a deployed build must load sack weights from API reference data.
const demoSackWeightKg = <String, double>{
  'Maïs': 50,
  'Soja': 50,
  'Riz': 50,
  'Manioc': 50,
};
const expenses = [
  'Intrants',
  'Main-d’œuvre',
  'Énergie',
  'Eau',
  'Transport',
  'Outillage',
  'Frais divers',
  'Investissement',
];

class Entry {
  Entry(
    this.kind,
    this.crop,
    this.amount,
    this.date, {
    String? id,
    this.price = 0,
    this.category = '',
    this.buyer = '',
    this.life = 1,
    this.synced = false,
  }) : id =
           id ??
           '${DateTime.now().microsecondsSinceEpoch}-${Random.secure().nextInt(1 << 32)}';
  final String id;
  final String kind, crop, category, buyer;
  final double amount, price;
  final DateTime date;
  final int life;
  bool synced;
  Map<String, dynamic> json() => {
    'id': id,
    'kind': kind,
    'crop': crop,
    'amount': amount,
    'price': price,
    'category': category,
    'buyer': buyer,
    'date': date.toIso8601String(),
    'life': life,
    'synced': synced,
  };
  factory Entry.fromJson(Map<String, dynamic> j) => Entry(
    j['kind'],
    j['crop'],
    (j['amount'] as num).toDouble(),
    DateTime.parse(j['date']),
    id: j['id'],
    price: (j['price'] as num).toDouble(),
    category: j['category'] ?? '',
    buyer: j['buyer'] ?? '',
    life: j['life'] ?? 1,
    synced: j['synced'] ?? false,
  );
}

class Ledger extends ChangeNotifier {
  final List<Entry> entries = [];
  bool online = false, onboarded = false, consent = false, introSeen = false;
  String phone = '';
  String? accessToken;
  Map<String, dynamic> profile = {};
  String storagePath = Directory.systemTemp.path;
  bool unlocked = true;
  bool loaded = false;
  Timer? _syncTimer;
  bool _probing = false;
  Future<void> load() async {
    try {
      if (Platform.isAndroid) {
        storagePath =
            await native.invokeMethod<String>('storagePath') ?? storagePath;
      }
      final f = File('$storagePath/agrimetrics-mobile.json');
      final raw = Platform.isAndroid
          ? await native.invokeMethod<String>('readLocal')
          : (await f.exists() ? await f.readAsString() : null);
      if (raw != null) {
        final j = jsonDecode(raw);
        entries.addAll((j['entries'] as List).map((e) => Entry.fromJson(e)));
        onboarded = j['onboarded'] ?? false;
        consent = j['consent'] ?? false;
        introSeen = j['introSeen'] ?? false;
        phone = j['phone'] ?? '';
        accessToken = j['accessToken'];
        profile = Map<String, dynamic>.from(j['profile'] ?? {});
        if (onboarded && Platform.isAndroid) unlocked = await _authenticate();
      }
    } catch (_) {}
    loaded = true;
    if (apiBaseUrl.isNotEmpty) {
      _syncTimer ??= Timer.periodic(
        const Duration(seconds: 20),
        (_) => _probeAndSync(),
      );
      await _probeAndSync();
    }
    notifyListeners();
  }

  Future<void> save() async {
    final f = File('$storagePath/agrimetrics-mobile.json');
    final payload = jsonEncode({
      'entries': entries.map((e) => e.json()).toList(),
      'onboarded': onboarded,
      'consent': consent,
      'introSeen': introSeen,
      'phone': phone,
      'accessToken': accessToken,
      'profile': profile,
    });
    if (Platform.isAndroid) {
      await native.invokeMethod<void>('writeLocal', {'payload': payload});
    } else {
      await f.writeAsString(payload);
    }
  }

  double harvest(String c) => entries
      .where((e) => e.kind == 'harvest' && e.crop == c)
      .fold(0.0, (s, e) => s + e.amount);
  double sold(String c) => entries
      .where((e) => e.kind == 'sale' && e.crop == c)
      .fold(0.0, (s, e) => s + e.amount);
  double revenue([String? c]) => entries
      .where((e) => e.kind == 'sale' && (c == null || e.crop == c))
      .fold(0.0, (s, e) => s + e.amount * e.price);
  double variable([String? c]) => entries
      .where(
        (e) =>
            e.kind == 'expense' &&
            e.category != 'Investissement' &&
            (c == null || e.crop == c || e.crop == 'Toutes mes cultures'),
      )
      .fold(
        0.0,
        (s, e) =>
            s +
            (c != null && e.crop == 'Toutes mes cultures'
                ? e.amount / crops.length
                : e.amount),
      );
  double amort([String? c]) => entries
      .where(
        (e) =>
            e.kind == 'expense' &&
            e.category == 'Investissement' &&
            (c == null || e.crop == c),
      )
      .fold(0.0, (s, e) => s + e.amount / (e.life * 2));
  double net([String? c]) => revenue(c) - variable(c) - amort(c);
  double available([String? c]) => c == null
      ? crops.fold(0.0, (s, x) => s + harvest(x) - sold(x))
      : harvest(c) - sold(c);
  Future<void> add(Entry e) async {
    entries.insert(0, e);
    await save();
    notifyListeners();
  }

  Future<void> requestOtp(String number) async {
    if (apiBaseUrl.isEmpty) return;
    await _post('/auth/otp/request', {'phone': '+228$number'});
  }

  Future<bool> verifyOtp(String number, String code) async {
    if (apiBaseUrl.isEmpty) return code == '123456';
    final data = await _post('/auth/otp/verify', {
      'phone': '+228$number',
      'code': code,
    });
    accessToken = data['access_token'] as String?;
    profile = Map<String, dynamic>.from(data['profile'] as Map? ?? {});
    return accessToken != null;
  }

  Future<bool> requestAccess(String number, Map<String, String> fields) async {
    if (apiBaseUrl.isEmpty) return false;
    await _post('/auth/access-requests', {'phone': '+228$number', ...fields});
    return true;
  }

  Future<Map<String, dynamic>> _post(
    String path,
    Map<String, dynamic> body,
  ) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12);
    try {
      final request = await client.postUrl(Uri.parse('$apiBaseUrl$path'));
      request.headers.contentType = ContentType.json;
      if (accessToken != null) {
        request.headers.set(
          HttpHeaders.authorizationHeader,
          'Bearer $accessToken',
        );
      }
      request.write(jsonEncode(body));
      final response = await request.close();
      final text = await response.transform(utf8.decoder).join();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw HttpException('API $path (${response.statusCode}): $text');
      }
      if (text.trim().isEmpty) return {};
      return Map<String, dynamic>.from(jsonDecode(text) as Map);
    } finally {
      client.close(force: true);
    }
  }

  Future<void> sync() async {
    if (!online || apiBaseUrl.isEmpty) {
      notifyListeners();
      return;
    }
    final client = HttpClient();
    try {
      for (final e in entries.where((entry) => !entry.synced).toList()) {
        final request = await client.postUrl(
          Uri.parse('$apiBaseUrl/mobile/sync'),
        );
        request.headers.contentType = ContentType.json;
        request.headers.set('Idempotency-Key', e.id);
        if (accessToken != null) {
          request.headers.set(
            HttpHeaders.authorizationHeader,
            'Bearer $accessToken',
          );
        }
        request.write(jsonEncode(e.json()));
        final response = await request.close();
        await response.drain<void>();
        if (response.statusCode >= 200 && response.statusCode < 300) {
          e.synced = true;
          await save();
        } else {
          break;
        }
      }
    } on SocketException {
      online = false;
    } finally {
      client.close(force: true);
      await save();
      notifyListeners();
    }
  }

  Future<void> _probeAndSync() async {
    if (_probing || apiBaseUrl.isEmpty) return;
    _probing = true;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final request = await client.getUrl(Uri.parse('$apiBaseUrl/health'));
      final response = await request.close();
      await response.drain<void>();
      online = response.statusCode >= 200 && response.statusCode < 300;
      if (online && entries.any((entry) => !entry.synced)) await sync();
    } on SocketException {
      online = false;
    } on HttpException {
      online = false;
    } finally {
      client.close(force: true);
      _probing = false;
      notifyListeners();
    }
  }

  Future<bool> _authenticate() async {
    try {
      return await native.invokeMethod<bool>('authenticate') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> unlock() async {
    unlocked = await _authenticate();
    notifyListeners();
    return unlocked;
  }

  Future<void> setAccess({String? phone, bool? accepted}) async {
    if (phone != null) this.phone = phone;
    if (accepted != null) {
      consent = accepted;
      onboarded = accepted;
      unlocked = true;
    }
    await save();
    notifyListeners();
  }

  Future<void> finishIntro() async {
    introSeen = true;
    await save();
    notifyListeners();
  }

  void setOffline() {
    notifyListeners();
  }

  @override
  void dispose() {
    _syncTimer?.cancel();
    super.dispose();
  }
}

class AgriMetricsApp extends StatefulWidget {
  const AgriMetricsApp({super.key});
  @override
  State<AgriMetricsApp> createState() => _AppState();
}

class _AppState extends State<AgriMetricsApp> {
  final ledger = Ledger();
  @override
  void initState() {
    super.initState();
    ledger.load();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'AgriMetrics',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(
        seedColor: green,
        primary: green,
        secondary: leaf,
        surface: Colors.white,
      ),
      scaffoldBackgroundColor: neutral,
      useMaterial3: true,
      fontFamily: 'sans-serif',
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: Colors.white,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: Color(0xFFE2E3DF)),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: Color(0xFFE2E3DF)),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: green, width: 1.5),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: green,
          foregroundColor: Colors.white,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          minimumSize: const Size(0, 50),
        ),
      ),
    ),
    home: AnimatedBuilder(
      animation: ledger,
      builder: (context, _) => !ledger.loaded
          ? const Scaffold(body: Center(child: CircularProgressIndicator()))
          : (ledger.onboarded
                ? (ledger.unlocked
                      ? MainShell(ledger: ledger)
                      : UnlockPage(ledger: ledger))
                : (ledger.introSeen
                      ? Welcome(ledger: ledger)
                      : IntroPage(ledger: ledger))),
    ),
  );
}

class IntroPage extends StatelessWidget {
  const IntroPage({super.key, required this.ledger});
  final Ledger ledger;
  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(28, 36, 28, 28),
        child: Column(
          children: [
            const Spacer(),
            Container(
              width: 104,
              height: 104,
              decoration: BoxDecoration(
                color: green,
                borderRadius: BorderRadius.circular(30),
              ),
              child: const Icon(
                Icons.agriculture_rounded,
                color: Colors.white,
                size: 58,
              ),
            ),
            const SizedBox(height: 22),
            const Text(
              'AgriMetrics',
              style: TextStyle(
                fontSize: 30,
                fontWeight: FontWeight.w800,
                color: green,
              ),
            ),
            const SizedBox(height: 18),
            const Text(
              'Mesurer aujourd’hui, mieux nourrir demain',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 23,
                fontWeight: FontWeight.w700,
                height: 1.2,
              ),
            ),
            const SizedBox(height: 12),
            const Text(
              'Optimisez vos ressources et sécurisez vos récoltes avec la puissance des données agricoles.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Color(0xFF5D5F5C), height: 1.45),
            ),
            const Spacer(),
            SizedBox(
              width: double.infinity,
              height: 54,
              child: FilledButton.icon(
                onPressed: ledger.finishIntro,
                icon: const Icon(Icons.arrow_forward),
                label: const Text('Commencer'),
              ),
            ),
            const SizedBox(height: 18),
            const Text(
              'SOLUTION PROFESSIONNELLE POUR L’AGRICULTURE DURABLE',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 10,
                letterSpacing: 1.1,
                color: Color(0xFF757875),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

class UnlockPage extends StatefulWidget {
  const UnlockPage({super.key, required this.ledger});
  final Ledger ledger;
  @override
  State<UnlockPage> createState() => _UnlockPageState();
}

class _UnlockPageState extends State<UnlockPage> {
  bool busy = false;
  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.fingerprint, color: green, size: 64),
            const SizedBox(height: 16),
            const Text(
              'Déverrouiller AgriMetrics',
              style: TextStyle(fontSize: 21, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            const Text(
              'Confirmez votre identité avec la biométrie ou le code de votre appareil.',
            ),
            const SizedBox(height: 18),
            FilledButton.icon(
              onPressed: busy
                  ? null
                  : () async {
                      final messenger = ScaffoldMessenger.of(context);
                      setState(() => busy = true);
                      final ok = await widget.ledger.unlock();
                      if (!mounted) return;
                      setState(() => busy = false);
                      if (!ok) {
                        messenger.showSnackBar(
                          const SnackBar(
                            content: Text('Vérification annulée. Réessayez.'),
                          ),
                        );
                      }
                    },
              icon: const Icon(Icons.lock_open),
              label: Text(busy ? 'Vérification…' : 'Vérifier mon identité'),
            ),
          ],
        ),
      ),
    ),
  );
}

class Welcome extends StatefulWidget {
  const Welcome({super.key, required this.ledger});
  final Ledger ledger;
  @override
  State<Welcome> createState() => _WelcomeState();
}

class _WelcomeState extends State<Welcome> {
  final phone = TextEditingController();
  final otp = TextEditingController();
  final firstName = TextEditingController();
  final lastName = TextEditingController();
  final locality = TextEditingController();
  String requestedCrop = crops.first;
  int step = 0;
  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Icon(Icons.agriculture_rounded, color: green, size: 64),
              const SizedBox(height: 14),
              const Text(
                'AgriMetrics',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 30,
                  fontWeight: FontWeight.w800,
                  color: green,
                ),
              ),
              const Text(
                'Vos chiffres agricoles, simplement.',
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 32),
              if (step == 0) ...[
                const Text(
                  'Bienvenue',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 22),
                ),
                const SizedBox(height: 8),
                const Text(
                  'Connectez-vous avec le numéro associé à votre profil préchargé.',
                ),
                const SizedBox(height: 18),
                TextField(
                  controller: phone,
                  keyboardType: TextInputType.phone,
                  decoration: const InputDecoration(
                    labelText: 'Téléphone',
                    prefixText: '+228 ',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 14),
                FilledButton(
                  onPressed: _requestOtp,
                  child: const Text('Se connecter'),
                ),
                TextButton(
                  onPressed: () {
                    setState(() => step = 2);
                  },
                  child: const Text('S’inscrire ou demander un accès'),
                ),
              ] else if (step == 1) ...[
                const Text(
                  'Code de vérification',
                  style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
                ),
                if (apiBaseUrl.isEmpty)
                  const Text('Mode démonstration : utilisez le code 123456.'),
                const SizedBox(height: 16),
                TextField(
                  controller: otp,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: 'Code OTP à 6 chiffres',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 14),
                FilledButton(
                  onPressed: _verifyOtp,
                  child: const Text('Vérifier et continuer'),
                ),
              ] else if (step == 2) ...[
                const Text(
                  'Confirmer votre profil',
                  style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
                ),
                const Text(
                  'Vérifiez les informations préchargées. Elles sont en lecture seule dans cette étape.',
                ),
                const SizedBox(height: 12),
                ..._profileRows(),
                const SizedBox(height: 14),
                FilledButton(
                  onPressed: _finish,
                  child: const Text('Confirmer mon profil'),
                ),
              ] else ...[
                const Text(
                  'Demande d’accès',
                  style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
                ),
                const Text(
                  'La demande sera transmise à l’ICAT. Aucune saisie ne sera possible avant validation.',
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: firstName,
                  decoration: const InputDecoration(
                    labelText: 'Prénom',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: lastName,
                  decoration: const InputDecoration(
                    labelText: 'Nom',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: locality,
                  decoration: const InputDecoration(
                    labelText: 'Localité',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<String>(
                  initialValue: requestedCrop,
                  decoration: const InputDecoration(
                    labelText: 'Filière',
                    border: OutlineInputBorder(),
                  ),
                  items: crops
                      .map((c) => DropdownMenuItem(value: c, child: Text(c)))
                      .toList(),
                  onChanged: (v) => setState(() => requestedCrop = v!),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: phone,
                  decoration: const InputDecoration(
                    labelText: 'Téléphone',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 14),
                FilledButton(
                  onPressed: _submitAccess,
                  child: const Text('Envoyer la demande'),
                ),
              ],
              const SizedBox(height: 18),
              Text(
                apiBaseUrl.isEmpty
                    ? 'Données fictives • Mode démonstration'
                    : 'Connexion API configurée',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.black54, fontSize: 12),
              ),
            ],
          ),
        ),
      ),
    ),
  );
  List<Widget> _profileRows() {
    final p = widget.ledger.profile;
    String value(String key, String fallback) => '${p[key] ?? fallback}';
    return [
      _profileRow('Nom', value('last_name', 'Producteur')),
      _profileRow('Prénom', value('first_name', 'Démo')),
      _profileRow('Localité', value('locality', 'À charger depuis le profil')),
      _profileRow('Coopérative', value('cooperative', 'Coopérative Démo')),
      _profileRow('Filières', value('crops', 'Maïs')),
      _profileRow('Superficie', value('area_hectares', '—')),
    ];
  }

  Widget _profileRow(String label, String value) => ListTile(
    dense: true,
    title: Text(label, style: const TextStyle(color: Colors.black54)),
    subtitle: Text(value, style: const TextStyle(fontWeight: FontWeight.w600)),
  );
  Future<void> _requestOtp() async {
    if (phone.text.trim().isEmpty) {
      return _showError('Saisissez votre numéro de téléphone.');
    }
    try {
      await widget.ledger.requestOtp(phone.text.trim());
      if (mounted) setState(() => step = 1);
    } catch (e) {
      _showError('Envoi du code impossible : $e');
    }
  }

  Future<void> _verifyOtp() async {
    try {
      final valid = await widget.ledger.verifyOtp(
        phone.text.trim(),
        otp.text.trim(),
      );
      if (!valid) {
        return _showError('Code incorrect ou réponse API invalide.');
      }
      if (mounted) setState(() => step = 2);
    } catch (e) {
      _showError('Vérification impossible : $e');
    }
  }

  Future<void> _submitAccess() async {
    if ([
      firstName.text,
      lastName.text,
      locality.text,
      phone.text,
    ].any((x) => x.trim().isEmpty)) {
      return _showError('Complétez les champs obligatoires.');
    }
    try {
      final sent = await widget.ledger.requestAccess(phone.text.trim(), {
        'first_name': firstName.text.trim(),
        'last_name': lastName.text.trim(),
        'locality': locality.text.trim(),
        'crop': requestedCrop,
      });
      if (mounted && sent) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Demande d’accès envoyée à l’ICAT.')),
        );
      } else if (mounted) {
        _showError(
          'Mode démonstration : demande non transmise. Configurez l’API pour l’envoyer à l’ICAT.',
        );
      }
    } catch (e) {
      _showError('Envoi de la demande impossible : $e');
    }
  }

  void _showError(String text) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    }
  }

  void _finish() {
    widget.ledger.phone = phone.text;
    if (!widget.ledger.consent) {
      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Consentement et protection des données'),
          content: const Text(
            'J’accepte que mes données agrégées et anonymisées soient consultées par ma coopérative, l’ICAT et le Ministère pour le suivi du pilote.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Refuser'),
            ),
            FilledButton(
              onPressed: () {
                widget.ledger.setAccess(phone: phone.text, accepted: true);
                Navigator.pop(ctx);
              },
              child: const Text('Accepter'),
            ),
          ],
        ),
      );
    } else {
      widget.ledger.setAccess(phone: phone.text, accepted: true);
    }
  }
}

class MainShell extends StatefulWidget {
  const MainShell({super.key, required this.ledger});
  final Ledger ledger;
  @override
  State<MainShell> createState() => _MainShellState();
}

class _MainShellState extends State<MainShell> {
  int tab = 0;
  @override
  Widget build(BuildContext context) {
    final pages = [
      HomePage(
        ledger: widget.ledger,
        onGo: (i) => setState(() => tab = i),
        onCharge: () => Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => Scaffold(
              appBar: AppBar(title: const Text('Nouvelle charge')),
              body: EntryPage(ledger: widget.ledger, kind: 'expense'),
            ),
          ),
        ),
      ),
      EntryPage(ledger: widget.ledger, kind: 'harvest'),
      EntryPage(ledger: widget.ledger, kind: 'sale'),
      ResultPage(ledger: widget.ledger),
      ProfilePage(ledger: widget.ledger),
    ];
    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                color: green,
                borderRadius: BorderRadius.circular(10),
              ),
              child: const Icon(
                Icons.agriculture_rounded,
                color: Colors.white,
                size: 21,
              ),
            ),
            const SizedBox(width: 9),
            const Text(
              'AgriMetrics',
              style: TextStyle(fontWeight: FontWeight.w800, color: green),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'Notifications',
            onPressed: () => ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Aucune nouvelle notification.')),
            ),
            icon: const Icon(Icons.notifications_none_rounded),
          ),
        ],
      ),
      body: IndexedStack(index: tab, children: pages),
      bottomNavigationBar: NavigationBar(
        height: 68,
        backgroundColor: Colors.white,
        indicatorColor: leaf.withValues(alpha: .16),
        selectedIndex: tab,
        onDestinationSelected: (i) => setState(() => tab = i),
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.home_outlined),
            selectedIcon: Icon(Icons.home),
            label: 'Accueil',
          ),
          NavigationDestination(
            icon: Icon(Icons.grass_outlined),
            selectedIcon: Icon(Icons.grass),
            label: 'Production',
          ),
          NavigationDestination(
            icon: Icon(Icons.sell_outlined),
            selectedIcon: Icon(Icons.sell),
            label: 'Ventes',
          ),
          NavigationDestination(
            icon: Icon(Icons.insights_outlined),
            selectedIcon: Icon(Icons.insights),
            label: 'Rentabilité',
          ),
          NavigationDestination(
            icon: Icon(Icons.person_outline),
            selectedIcon: Icon(Icons.person),
            label: 'Profil',
          ),
        ],
      ),
    );
  }
}

class HomePage extends StatelessWidget {
  const HomePage({
    super.key,
    required this.ledger,
    required this.onGo,
    required this.onCharge,
  });
  final Ledger ledger;
  final ValueChanged<int> onGo;
  final VoidCallback onCharge;
  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(18),
    children: [
      Row(
        children: [
          Expanded(
            child: Text(
              'Tableau de bord',
              style: Theme.of(context).textTheme.titleLarge?.copyWith(
                fontWeight: FontWeight.w800,
                color: green,
              ),
            ),
          ),
          IconButton(
            tooltip: apiBaseUrl.isEmpty ? 'API non configurée' : 'Synchroniser',
            onPressed: apiBaseUrl.isEmpty ? null : ledger.sync,
            icon: Icon(
              ledger.online ? Icons.wifi : Icons.wifi_off,
              color: ledger.online ? green : Colors.orange,
            ),
          ),
        ],
      ),
      const SizedBox(height: 12),
      Row(
        children: [
          Expanded(
            child: _filterPill(
              Icons.calendar_month_outlined,
              'Saison en cours',
            ),
          ),
          const SizedBox(width: 8),
          Expanded(child: _filterPill(Icons.expand_more, 'Toutes cultures')),
        ],
      ),
      const SizedBox(height: 12),
      Text(
        ledger.online
            ? 'Connexion au serveur disponible'
            : (apiBaseUrl.isEmpty
                  ? 'Mode local • API serveur non configurée'
                  : 'Hors connexion • saisies gardées sur cet appareil'),
        style: TextStyle(color: ledger.online ? green : Colors.orange),
      ),
      const SizedBox(height: 14),
      Card(
        color: Colors.white,
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Row(
                children: [
                  Icon(
                    Icons.account_balance_wallet_outlined,
                    color: green,
                    size: 20,
                  ),
                  SizedBox(width: 8),
                  Text(
                    'Mon Gain Net',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: green,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              const Text(
                'Résultat net estimé pour la saison active',
                style: TextStyle(color: Color(0xFF757875), fontSize: 12),
              ),
              const SizedBox(height: 14),
              Text(
                '${_fmt(ledger.net())} FCFA',
                style: const TextStyle(
                  color: Color(0xFF151715),
                  fontSize: 27,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ],
          ),
        ),
      ),
      const SizedBox(height: 12),
      Row(
        children: [
          Expanded(
            child: _metric(
              'Revenus',
              '${_fmt(ledger.revenue())} FCFA',
              Icons.trending_up_rounded,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: _metric(
              'Dépenses',
              '${_fmt(ledger.variable() + ledger.amort())} FCFA',
              Icons.trending_down_rounded,
            ),
          ),
        ],
      ),
      const SizedBox(height: 20),
      const Text(
        'Actions rapides',
        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
      ),
      const SizedBox(height: 10),
      GridView.count(
        crossAxisCount: 2,
        crossAxisSpacing: 10,
        mainAxisSpacing: 10,
        childAspectRatio: 2.5,
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        children: [
          _quick('Récolter', Icons.agriculture_rounded, green, () => onGo(1)),
          _quick('Vendre', Icons.sell_outlined, leaf, () => onGo(2)),
          _quick(
            'Saisir charge',
            Icons.payments_outlined,
            const Color(0xFF002D40),
            onCharge,
          ),
          _quick(
            'Stock',
            Icons.inventory_2_outlined,
            const Color(0xFF002D40),
            () => onGo(1),
          ),
        ],
      ),
      const SizedBox(height: 20),
      const Text(
        'Activités récentes',
        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
      ),
      ...ledger.entries
          .take(4)
          .map(
            (e) => ListTile(
              contentPadding: EdgeInsets.zero,
              leading: CircleAvatar(
                backgroundColor: green.withValues(alpha: .1),
                child: Icon(
                  e.kind == 'harvest'
                      ? Icons.grass
                      : e.kind == 'sale'
                      ? Icons.sell
                      : Icons.receipt,
                  color: green,
                ),
              ),
              title: Text(
                '${e.kind == 'harvest'
                    ? 'Récolte'
                    : e.kind == 'sale'
                    ? 'Vente'
                    : e.category} • ${e.crop}',
              ),
              subtitle: Text(
                '${e.date.day}/${e.date.month}/${e.date.year} · ${e.synced ? 'Synchronisé' : 'En attente de connexion'}',
              ),
              trailing: Text(
                '${_fmt(e.amount)} ${e.kind == 'expense' ? 'FCFA' : 'kg'}',
              ),
            ),
          ),
    ],
  );
}

Widget _filterPill(IconData icon, String label) => Container(
  height: 42,
  padding: const EdgeInsets.symmetric(horizontal: 10),
  decoration: BoxDecoration(
    color: Colors.white,
    borderRadius: BorderRadius.circular(12),
    border: Border.all(color: const Color(0xFFE2E3DF)),
  ),
  child: Row(
    children: [
      Icon(icon, size: 17, color: green),
      const SizedBox(width: 6),
      Expanded(
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
        ),
      ),
      const Icon(Icons.expand_more, size: 17),
    ],
  ),
);

Widget _metric(String label, String value, IconData icon) => Card(
  child: Padding(
    padding: const EdgeInsets.all(13),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(icon, color: green, size: 18),
            const SizedBox(width: 6),
            Text(
              label,
              style: const TextStyle(fontSize: 12, color: Color(0xFF5D5F5C)),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Text(
          value,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            fontWeight: FontWeight.w800,
            fontSize: 15,
            color: Color(0xFF151715),
          ),
        ),
      ],
    ),
  ),
);

Widget _quick(String label, IconData icon, Color color, VoidCallback onTap) =>
    Card(
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: color.withValues(alpha: .12),
                  borderRadius: BorderRadius.circular(11),
                ),
                child: Icon(icon, color: color, size: 20),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );

Widget _stockStat(String label, double value) => Column(
  crossAxisAlignment: CrossAxisAlignment.start,
  children: [
    Text(
      label,
      style: const TextStyle(
        fontSize: 9,
        letterSpacing: .6,
        color: Color(0xFF757875),
      ),
    ),
    const SizedBox(height: 3),
    Text(
      '${_fmt(value)} kg',
      style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700),
    ),
  ],
);

class ProfilePage extends StatelessWidget {
  const ProfilePage({super.key, required this.ledger});
  final Ledger ledger;
  @override
  Widget build(BuildContext context) {
    final p = ledger.profile;
    final name =
        '${p['first_name'] ?? 'Producteur'} ${p['last_name'] ?? 'Démo'}';
    return ListView(
      padding: const EdgeInsets.all(18),
      children: [
        Center(
          child: Column(
            children: [
              CircleAvatar(
                radius: 38,
                backgroundColor: green,
                child: const Icon(Icons.person, color: Colors.white, size: 38),
              ),
              const SizedBox(height: 10),
              Text(
                name,
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                '+228 ${ledger.phone}',
                style: const TextStyle(color: Color(0xFF5D5F5C)),
              ),
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: leaf.withValues(alpha: .16),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Text(
                  '${p['role'] ?? 'PRODUCTEUR'}',
                  style: const TextStyle(
                    color: green,
                    fontWeight: FontWeight.w700,
                    fontSize: 11,
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 22),
        const Text(
          'Informations du profil',
          style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
        ),
        const SizedBox(height: 8),
        Card(
          child: Column(
            children: [
              _profileDetail('Nom et prénom', name),
              _profileDetail('Téléphone', '+228 ${ledger.phone}'),
              _profileDetail(
                'Région / localité',
                '${p['region'] ?? '—'} / ${p['locality'] ?? '—'}',
              ),
              _profileDetail('Filières', '${p['crops'] ?? '—'}'),
              _profileDetail('Coopérative', '${p['cooperative'] ?? '—'}'),
              _profileDetail(
                'Superficie',
                '${p['area_hectares'] ?? '—'} ha',
                last: true,
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Card(
          child: Column(
            children: [
              ListTile(
                leading: const Icon(Icons.help_outline, color: green),
                title: const Text('Aide et tutoriels'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => showDialog<void>(
                  context: context,
                  builder: (c) => AlertDialog(
                    title: const Text('Aide AgriMetrics'),
                    content: const Text(
                      'Déclarez vos récoltes, ventes et charges. Vos chiffres sont enregistrés sur cet appareil hors connexion.',
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(c),
                        child: const Text('Fermer'),
                      ),
                    ],
                  ),
                ),
              ),
              ListTile(
                leading: const Icon(Icons.logout, color: green),
                title: const Text('Déconnexion'),
                onTap: () async {
                  await ledger.setAccess(accepted: false);
                },
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _profileDetail(String label, String value, {bool last = false}) =>
      Column(
        children: [
          ListTile(
            title: Text(
              label.toUpperCase(),
              style: const TextStyle(
                fontSize: 10,
                letterSpacing: .7,
                color: Color(0xFF757875),
              ),
            ),
            subtitle: Text(
              value,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
            ),
          ),
          if (!last) const Divider(height: 1, indent: 16, endIndent: 16),
        ],
      );
}

IconData _expenseIcon(String name) => switch (name) {
  'Intrants' => Icons.eco_outlined,
  'Outillage' => Icons.handyman_outlined,
  'Main-d’œuvre' => Icons.groups_outlined,
  'Énergie' => Icons.bolt_outlined,
  'Eau' => Icons.water_drop_outlined,
  'Investissement' => Icons.home_work_outlined,
  'Transport' => Icons.local_shipping_outlined,
  _ => Icons.category_outlined,
};

class EntryPage extends StatefulWidget {
  const EntryPage({super.key, required this.ledger, required this.kind});
  final Ledger ledger;
  final String kind;
  @override
  State<EntryPage> createState() => _EntryPageState();
}

class _EntryPageState extends State<EntryPage> {
  String crop = crops.first, unit = 'kg', category = expenses.first;
  final qty = TextEditingController(), price = TextEditingController();
  final buyer = TextEditingController();
  DateTime date = DateTime.now();
  int life = 5;
  String get title => widget.kind == 'harvest'
      ? 'Déclarer une récolte'
      : widget.kind == 'sale'
      ? 'Déclarer une vente'
      : 'Enregistrer une charge';
  @override
  void dispose() {
    qty.dispose();
    price.dispose();
    buyer.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(18),
    children: [
      Row(
        children: [
          if (widget.kind == 'sale')
            const Icon(Icons.agriculture_rounded, color: green, size: 22),
          if (widget.kind == 'sale') const SizedBox(width: 8),
          Expanded(
            child: Text(
              widget.kind == 'sale'
                  ? 'Déclaration de Vente'
                  : widget.kind == 'harvest'
                  ? 'Ma Production'
                  : 'Nouvelle Charge',
              style: Theme.of(context).textTheme.titleLarge?.copyWith(
                fontWeight: FontWeight.w800,
                color: green,
              ),
            ),
          ),
          if (widget.kind == 'harvest')
            IconButton(
              tooltip: 'Synchronisation',
              onPressed: widget.ledger.online ? widget.ledger.sync : null,
              icon: Icon(
                Icons.sync,
                color: widget.ledger.online ? green : Colors.black38,
              ),
            ),
        ],
      ),
      Text(
        widget.kind == 'harvest'
            ? 'Gérez vos récoltes et suivez vos stocks.'
            : widget.kind == 'sale'
            ? 'Déclarez vos ventes et suivez vos revenus.'
            : 'Enregistrez vos dépenses pour suivre votre rentabilité.',
        style: const TextStyle(color: Color(0xFF5D5F5C), fontSize: 13),
      ),
      if (widget.kind == 'sale') ...[
        const SizedBox(height: 14),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: green,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'REVENU TOTAL ESTIMÉ',
                style: TextStyle(
                  color: Colors.white70,
                  fontSize: 11,
                  letterSpacing: .7,
                ),
              ),
              const SizedBox(height: 5),
              Text(
                '${_fmt(widget.ledger.revenue())} FCFA',
                style: const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.w800,
                  fontSize: 25,
                ),
              ),
              const SizedBox(height: 3),
              const Text(
                'Chiffre d’affaires de la saison en cours',
                style: TextStyle(color: Colors.white70, fontSize: 11),
              ),
            ],
          ),
        ),
      ],
      const SizedBox(height: 16),
      DropdownButtonFormField<String>(
        initialValue: crop,
        decoration: const InputDecoration(
          labelText: 'Filière',
          border: OutlineInputBorder(),
        ),
        items:
            [
                  ...crops,
                  ...(widget.kind == 'expense' ? ['Toutes mes cultures'] : []),
                ]
                .map((x) => DropdownMenuItem<String>(value: x, child: Text(x)))
                .toList(),
        onChanged: (v) => setState(() => crop = v!),
      ),
      const SizedBox(height: 14),
      if (widget.kind == 'expense') ...[
        const SizedBox(height: 10),
        const Text(
          '1. Choisir une catégorie',
          style: TextStyle(fontWeight: FontWeight.w800, fontSize: 15),
        ),
        const SizedBox(height: 8),
        GridView.count(
          crossAxisCount: 2,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          childAspectRatio: 2.8,
          crossAxisSpacing: 8,
          mainAxisSpacing: 8,
          children: expenses.map((item) {
            final selected = category == item;
            return Card(
              color: selected ? leaf.withValues(alpha: .14) : Colors.white,
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => setState(() => category = item),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Row(
                    children: [
                      Icon(
                        _expenseIcon(item),
                        size: 18,
                        color: selected ? green : const Color(0xFF5D5F5C),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          item,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: selected
                                ? FontWeight.w700
                                : FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          }).toList(),
        ),
      ],
      if (widget.kind == 'harvest')
        DropdownButtonFormField<String>(
          initialValue: unit,
          decoration: const InputDecoration(
            labelText: 'Unité',
            border: OutlineInputBorder(),
          ),
          items: const [
            'kg',
            'sac',
          ].map((x) => DropdownMenuItem(value: x, child: Text(x))).toList(),
          onChanged: (v) => setState(() => unit = v!),
        ),
      if (widget.kind == 'harvest' && unit == 'sac')
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            'Conversion de démonstration : 1 sac = ${demoSackWeightKg[crop]!.toStringAsFixed(0)} kg. À remplacer par le référentiel de la coopérative.',
          ),
        ),
      const SizedBox(height: 14),
      TextField(
        controller: qty,
        keyboardType: TextInputType.number,
        decoration: InputDecoration(
          labelText: widget.kind == 'expense'
              ? 'Montant (FCFA)'
              : 'Quantité ($unit)',
          border: const OutlineInputBorder(),
        ),
      ),
      if (widget.kind == 'sale') ...[
        const SizedBox(height: 14),
        TextField(
          controller: price,
          keyboardType: TextInputType.number,
          onChanged: (_) => setState(() {}),
          decoration: const InputDecoration(
            labelText: 'Prix unitaire (FCFA/kg)',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 8),
        ValueListenableBuilder<TextEditingValue>(
          valueListenable: qty,
          builder: (c, q, _) {
            final amount =
                (double.tryParse(q.text) ?? 0) *
                (double.tryParse(price.text) ?? 0);
            return Text(
              'Montant estimé : ${_fmt(amount)} FCFA',
              style: const TextStyle(fontWeight: FontWeight.bold, color: green),
            );
          },
        ),
        const SizedBox(height: 12),
        TextField(
          controller: buyer,
          decoration: const InputDecoration(
            labelText: 'Nom de l’acheteur (facultatif)',
            prefixIcon: Icon(Icons.person_outline),
          ),
        ),
      ],
      if (widget.kind == 'expense' && category == 'Investissement') ...[
        const SizedBox(height: 14),
        DropdownButtonFormField<int>(
          initialValue: life,
          decoration: const InputDecoration(
            labelText: 'Durée de vie (années)',
            border: OutlineInputBorder(),
          ),
          items: [3, 5, 7, 10]
              .map((x) => DropdownMenuItem(value: x, child: Text('$x ans')))
              .toList(),
          onChanged: (v) => setState(() => life = v!),
        ),
      ],
      const SizedBox(height: 14),
      OutlinedButton.icon(
        onPressed: () async {
          final d = await showDatePicker(
            context: context,
            initialDate: date,
            firstDate: DateTime(2020),
            lastDate: DateTime.now(),
          );
          if (d != null) setState(() => date = d);
        },
        icon: const Icon(Icons.calendar_month),
        label: Text('Date : ${date.day}/${date.month}/${date.year}'),
      ),
      if (widget.kind == 'sale')
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Text(
            'Stock disponible : ${_fmt(widget.ledger.available(crop))} kg',
          ),
        ),
      const SizedBox(height: 18),
      FilledButton.icon(
        onPressed: _save,
        icon: const Icon(Icons.check),
        label: Text(
          widget.kind == 'harvest'
              ? 'Enregistrer la Récolte'
              : widget.kind == 'sale'
              ? 'Enregistrer la vente'
              : 'Enregistrer la charge',
        ),
      ),
      const SizedBox(height: 20),
      if (widget.kind == 'harvest') ...[
        const Text(
          'Stock total par filière',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
        ),
        const SizedBox(height: 8),
        ...crops.map(
          (c) => Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(
                        Icons.inventory_2_outlined,
                        color: green,
                        size: 18,
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          c,
                          style: const TextStyle(fontWeight: FontWeight.w700),
                        ),
                      ),
                      Text(
                        '${_fmt(widget.ledger.available(c))} kg dispo.',
                        style: const TextStyle(
                          color: green,
                          fontWeight: FontWeight.w700,
                          fontSize: 12,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: _stockStat('TOTAL', widget.ledger.harvest(c)),
                      ),
                      Expanded(
                        child: _stockStat('VENDU', widget.ledger.sold(c)),
                      ),
                      Expanded(
                        child: _stockStat('DISPO', widget.ledger.available(c)),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    ],
  );
  void _save() async {
    final n = double.tryParse(qty.text.replaceAll(',', '.'));
    if (n == null || n <= 0) {
      _msg('Saisissez une quantité ou un montant valide.');
      return;
    }
    final p = double.tryParse(price.text.replaceAll(',', '.')) ?? 0;
    final amount = widget.kind == 'harvest' && unit == 'sac'
        ? n * (demoSackWeightKg[crop] ?? 50)
        : n;
    if (widget.kind == 'sale' && amount > widget.ledger.available(crop)) {
      _msg('Vente refusée : stock insuffisant. Déclarez la récolte d’abord.');
      return;
    }
    await widget.ledger.add(
      Entry(
        widget.kind,
        crop,
        amount,
        date,
        price: p,
        category: category,
        buyer: widget.kind == 'sale' ? buyer.text.trim() : '',
        life: life,
        synced: false,
      ),
    );
    if (widget.ledger.online) unawaited(widget.ledger.sync());
    qty.clear();
    price.clear();
    _msg(
      'Déclaration enregistrée${widget.ledger.online ? ' et synchronisée' : ', en attente de connexion'}.',
    );
  }

  void _msg(String s) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));
}

class ResultPage extends StatefulWidget {
  const ResultPage({super.key, required this.ledger});
  final Ledger ledger;
  @override
  State<ResultPage> createState() => _ResultPageState();
}

class _ResultPageState extends State<ResultPage> {
  String? crop;
  @override
  Widget build(BuildContext context) {
    final l = widget.ledger,
        rev = l.revenue(crop),
        varc = l.variable(crop),
        am = l.amort(crop),
        net = rev - varc - am,
        sold = crop == null
            ? crops.fold(0.0, (s, c) => s + l.sold(c))
            : l.sold(crop!),
        price = sold > 0 ? rev / sold : 0,
        breakeven = price > 0 ? (varc + am) / price : 0;
    final top =
        expenses
            .where((e) => e != 'Investissement')
            .map(
              (c) => MapEntry(
                c,
                l.entries
                    .where((e) => e.kind == 'expense' && e.category == c)
                    .fold(0.0, (s, e) => s + e.amount),
              ),
            )
            .toList()
          ..sort((a, b) => b.value.compareTo(a.value));
    return ListView(
      padding: const EdgeInsets.all(18),
      children: [
        const Row(
          children: [
            Icon(Icons.insights_outlined, color: green),
            SizedBox(width: 8),
            Text(
              'Vue Rentabilité',
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w800,
                color: green,
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        const Text(
          'Analyse financière de la campagne en cours.',
          style: TextStyle(color: Color(0xFF5D5F5C), fontSize: 13),
        ),
        const SizedBox(height: 14),
        DropdownButtonFormField<String?>(
          initialValue: crop,
          decoration: const InputDecoration(
            labelText: 'Période de calcul',
            border: OutlineInputBorder(),
          ),
          items: <DropdownMenuItem<String?>>[
            const DropdownMenuItem<String?>(
              value: null,
              child: Text('Toutes les filières'),
            ),
            ...crops.map(
              (c) => DropdownMenuItem<String?>(value: c, child: Text(c)),
            ),
          ],
          onChanged: (v) => setState(() => crop = v),
        ),
        const SizedBox(height: 16),
        Card(
          color: net >= 0 ? const Color(0xFFE9F6DA) : const Color(0xFFFFF1E7),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              children: [
                Icon(
                  net >= 0 ? Icons.check_circle_outline : Icons.info_outline,
                  color: net >= 0 ? green : Colors.deepOrange,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        net >= 0
                            ? 'Votre exploitation est rentable !'
                            : 'Votre résultat est déficitaire.',
                        style: TextStyle(
                          fontWeight: FontWeight.w800,
                          color: net >= 0 ? green : Colors.deepOrange,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        net >= 0
                            ? 'Les ventes couvrent vos charges déclarées.'
                            : 'Vérifiez les principaux postes de charges.',
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFF454745),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 10),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                const Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    'Détail financier',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
                  ),
                ),
                const SizedBox(height: 8),
                _line('Revenus des ventes', rev, green),
                const Divider(),
                _line('Charges variables', -varc, Colors.orange),
                _line('Quote-part amortissement', -am, Colors.deepOrange),
                const Divider(),
                _line(
                  'Résultat net estimé',
                  net,
                  net >= 0 ? green : Colors.red,
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 16),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Indicateurs de campagne',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 12),
                Text(
                  'Résultat par kg vendu : ${sold > 0 ? '${_fmt(net / sold)} FCFA/kg' : '—'}',
                ),
                Text(
                  'Seuil de rentabilité : ${price > 0 ? '${_fmt(breakeven)} kg' : '—'}',
                ),
                Text(
                  'Progression : ${breakeven > 0 ? '${((sold / breakeven).clamp(0, 1) * 100).round()} %' : '—'}',
                ),
                const SizedBox(height: 10),
                if (net < 0 && top.isNotEmpty)
                  Text(
                    'Charges les plus élevées : ${top.take(2).map((e) => '${e.key} (${_fmt(e.value)} FCFA)').join(' et ')}',
                  ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 14),
        FilledButton.icon(
          onPressed: () async {
            final report = [
              'AGRIMETRICS - BILAN DE SAISON',
              'Producteur : ${l.phone.isEmpty ? 'Compte de démonstration' : l.phone}',
              'Filière : ${crop ?? 'Toutes les filières'}',
              'Date du bilan : ${DateTime.now().day}/${DateTime.now().month}/${DateTime.now().year}',
              '',
              'Revenus des ventes : ${_fmt(rev)} FCFA',
              'Charges variables : ${_fmt(varc)} FCFA',
              'Quote-part amortissement : ${_fmt(am)} FCFA',
              'Resultat net estime : ${_fmt(net)} FCFA',
              'Resultat par kg vendu : ${sold > 0 ? '${_fmt(net / sold)} FCFA/kg' : 'Non disponible'}',
              'Seuil de rentabilite : ${price > 0 ? '${_fmt(breakeven)} kg' : 'Non disponible'}',
              'Stock disponible : ${_fmt(l.available(crop))} kg',
              '',
              'Document genere par AgriMetrics - donnees de la campagne en cours.',
            ];
            try {
              await native.invokeMethod<String>('sharePdf', {
                'name':
                    'bilan-agrimetrics-${DateTime.now().millisecondsSinceEpoch}.pdf',
                'bytes': _createPdf(report),
              });
            } on PlatformException catch (e) {
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      'Export PDF impossible : ${e.message ?? 'erreur Android'}',
                    ),
                  ),
                );
              }
            } on MissingPluginException {
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text(
                      'Export PDF disponible dans l’application Android.',
                    ),
                  ),
                );
              }
            }
          },
          icon: const Icon(Icons.picture_as_pdf),
          label: const Text('Bilan de saison PDF'),
        ),
      ],
    );
  }

  Widget _line(String label, double value, Color color) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 7),
    child: Row(
      children: [
        Expanded(child: Text(label)),
        Text(
          '${value < 0 ? '−' : ''}${_fmt(value.abs())} FCFA',
          style: TextStyle(fontWeight: FontWeight.bold, color: color),
        ),
      ],
    ),
  );
}

String _fmt(num x) => x.round().toString().replaceAllMapped(
  RegExp(r'\B(?=(\d{3})+(?!\d))'),
  (_) => ' ',
);

String _pdfSafe(String value) =>
    String.fromCharCodes(value.runes.map((rune) => rune <= 255 ? rune : 63));

Uint8List _createPdf(List<String> lines) {
  String escape(String value) => value
      .replaceAll('\\', '\\\\')
      .replaceAll('(', '\\(')
      .replaceAll(')', '\\)');
  final content = StringBuffer('BT\n/F1 16 Tf\n50 790 Td\n');
  for (var i = 0; i < lines.length; i++) {
    if (i == 1) content.write('/F1 11 Tf\n');
    if (i > 0) content.write('0 -28 Td\n');
    content.write('(${escape(lines[i])}) Tj\n');
  }
  content.write('ET');
  final stream = content.toString();
  final objects = [
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>',
    '<< /Length ${latin1.encode(_pdfSafe(stream)).length} >>\nstream\n${_pdfSafe(stream)}\nendstream',
  ];
  final output = StringBuffer('%PDF-1.4\n');
  final offsets = <int>[0];
  var length = latin1.encode(output.toString()).length;
  for (var i = 0; i < objects.length; i++) {
    offsets.add(length);
    final chunk = '${i + 1} 0 obj\n${objects[i]}\nendobj\n';
    output.write(chunk);
    length += latin1.encode(_pdfSafe(chunk)).length;
  }
  final xref = length;
  output.write('xref\n0 ${objects.length + 1}\n0000000000 65535 f \n');
  for (final offset in offsets.skip(1)) {
    output.write('${offset.toString().padLeft(10, '0')} 00000 n \n');
  }
  output.write(
    'trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\nstartxref\n$xref\n%%EOF',
  );
  return Uint8List.fromList(latin1.encode(_pdfSafe(output.toString())));
}
