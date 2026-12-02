import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:app_links/app_links.dart';
import 'pdf_reader.dart';
import 'epub_reader.dart';
import 'learning_pages.dart';
import 'library_pages.dart';

const server = String.fromEnvironment('LIBRARY_API_BASE',
    defaultValue: 'https://librarysmart-production.up.railway.app');

class Api {
  final client = http.Client();
  final storage = const FlutterSecureStorage();
  String baseUrl = server;
  String googleWebClientId = const String.fromEnvironment('GOOGLE_WEB_CLIENT_ID');
  String? cookie;
  String? csrf;
  Future<void> init() async {
    final stored = await storage.read(key: 'server_url');
    baseUrl = stored == 'https://librarysmart-api-staging.up.railway.app' ? server : (stored ?? server);
    if (stored == 'https://librarysmart-api-staging.up.railway.app') {
      await storage.delete(key: 'server_url');
      await storage.delete(key: 'session');
      cookie = null;
    }
    cookie = await storage.read(key: 'session');
    try {
      final oauth = await client.get(Uri.parse('$baseUrl/api/v1/auth/google/config/'));
      if (oauth.statusCode == 200) {
        final config = jsonDecode(oauth.body);
        if (config is Map && config['enabled'] == true && config['web_client_id'] is String) {
          googleWebClientId = config['web_client_id'];
        } else {
          googleWebClientId = '';
        }
      } else {
        googleWebClientId = '';
      }
    } catch (_) {
      googleWebClientId = '';
    }
    final res = await client.get(Uri.parse('$baseUrl/api/v1/auth/csrf/'));
    final raw = res.headers['set-cookie'];
    if (raw != null && raw.contains('csrftoken=')) {
      final match = RegExp(r'csrftoken=([^;]+)').firstMatch(raw);
      csrf = match?.group(1);
    }
  }
  Future<void> changeServer(String value) async {
    final uri = Uri.tryParse(value.trim());
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty ||
        uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/')) {
      throw const FormatException('Faqat HTTPS server domenini kiriting.');
    }
    final candidate = uri.origin;
    final response = await client.get(Uri.parse('$candidate/api/v1/health/'));
    if (response.statusCode != 200) {
      throw FormatException('Bu manzilda Library Smart API mavjud emas (HTTP ${response.statusCode}).');
    }
    dynamic health;
    try { health = jsonDecode(response.body); } catch (_) {
      throw const FormatException('Server API holatini JSON shaklida qaytarmadi.');
    }
    if (health is! Map || health['status'] != 'ok' || health['api'] != 'v1') {
      throw const FormatException('Manzilda mos Library Smart API topilmadi.');
    }
    baseUrl = candidate;
    cookie = null;
    csrf = null;
    await storage.delete(key: 'session');
    await storage.write(key: 'server_url', value: baseUrl);
    await init();
  }
  Future<Uint8List> epubBytes(int bookId) async {
    final response = await client.get(Uri.parse('$baseUrl/api/v1/books/$bookId/epub/'),
      headers: {if (cookie != null) 'Cookie': cookie!});
    if (response.statusCode != 200 || !response.headers['content-type'].toString().contains('epub')) {
      throw Exception('EPUB yuklab olinmadi: HTTP ${response.statusCode}');
    }
    return response.bodyBytes;
  }
  Future<Uint8List> pdfBytes(int bookId) async {
    final headers = <String, String>{if (cookie != null) 'Cookie': cookie!};
    final response = await client.get(Uri.parse('$baseUrl/api/v1/books/$bookId/pdf/'), headers: headers);
    if (response.statusCode != 200 || !response.headers['content-type'].toString().contains('pdf')) {
      throw Exception('PDF yuklab olinmadi: HTTP ${response.statusCode}');
    }
    return response.bodyBytes;
  }
  Future<dynamic> request(String path, {String method = 'GET', Object? body}) async {
    final uri = Uri.parse('$baseUrl/api/v1/$path');
    final headers = <String, String>{'Accept': 'application/json'};
    if (cookie != null) headers['Cookie'] = cookie!;
    if (csrf != null) {
      headers['X-CSRFToken'] = csrf!;
      headers['Origin'] = baseUrl;
      headers['Cookie'] = [if (cookie != null) cookie!, 'csrftoken=$csrf'].join('; ');
    }
    if (body != null) headers['Content-Type'] = 'application/json';
    final response = await client.send(http.Request(method, uri)
      ..headers.addAll(headers)
      ..body = body == null ? '' : jsonEncode(body));
    final full = await http.Response.fromStream(response);
    final setCookie = full.headers['set-cookie'];
    if (setCookie != null && setCookie.contains('csrftoken=')) {
      csrf = RegExp(r'csrftoken=([^;]+)').firstMatch(setCookie)?.group(1) ?? csrf;
    }
    if (setCookie != null && setCookie.contains('sessionid=')) {
      final match = RegExp(r'sessionid=([^;]+)').firstMatch(setCookie);
      if (match != null) {
        cookie = 'sessionid=${match.group(1)}';
        await storage.write(key: 'session', value: cookie!);
      }
    }
    dynamic data;
    try { data = jsonDecode(full.body); } catch (_) { throw Exception('Server JSON javob qaytarmadi (HTTP ${full.statusCode}).'); }
    if (full.statusCode >= 400) throw Exception(data['error'] ?? 'HTTP ${full.statusCode}');
    return data;
  }
}

void main() => runApp(const LibraryApp());

class LibraryApp extends StatefulWidget {
  const LibraryApp({super.key});
  @override
  State<LibraryApp> createState() => _LibraryAppState();
}

class _LibraryAppState extends State<LibraryApp> {
  final api = Api();
  final navigatorKey = GlobalKey<NavigatorState>();
  StreamSubscription<Uri>? linkSubscription;
  int? pendingBookId;
  bool ready = false;
  bool loggedIn = false;
  @override
  void initState() {
    super.initState();
    linkSubscription = AppLinks().uriLinkStream.listen((uri) {
      if (uri.scheme != 'librarysmart' || uri.host != 'book' || uri.pathSegments.isEmpty) return;
      final id = int.tryParse(uri.pathSegments.first);
      if (id == null || id <= 0) return;
      pendingBookId = id;
      openPendingBook();
    });
    boot();
  }
  Future<void> openPendingBook() async {
    if (!ready || !loggedIn || pendingBookId == null) return;
    final id = pendingBookId!;
    pendingBookId = null;
    try {
      final book = await api.request('books/$id/');
      if (!mounted) return;
      navigatorKey.currentState?.push(MaterialPageRoute(
        builder: (_) => BookDetail(api: api, book: book)));
    } catch (_) {
      if (mounted && navigatorKey.currentContext != null) {
        ScaffoldMessenger.maybeOf(navigatorKey.currentContext!)?.showSnackBar(
          const SnackBar(content: Text('Kitobni ochib bo‘lmadi.')));
      }
    }
  }
  @override
  void dispose() {
    linkSubscription?.cancel();
    api.client.close();
    super.dispose();
  }
  Future<void> boot() async {
    try {
      await api.init();
      await api.request('me/');
      loggedIn = true;
    } catch (_) { loggedIn = false; }
    if (mounted) {
      setState(() => ready = true);
      WidgetsBinding.instance.addPostFrameCallback((_) => openPendingBook());
    }
  }
  @override
  Widget build(BuildContext context) => MaterialApp(
    navigatorKey: navigatorKey,
    title: 'Library Smart',
    theme: ThemeData(useMaterial3: true, scaffoldBackgroundColor: const Color(0xFFF3F7F7), colorSchemeSeed: const Color(0xFF117B70), appBarTheme: const AppBarTheme(backgroundColor: Color(0xFFF3F7F7), foregroundColor: Color(0xFF16323B))),
    home: !ready ? const Scaffold(body: Center(child: CircularProgressIndicator()))
      : loggedIn ? Home(api: api, onLogout: () async {
          await api.request('auth/logout/', method: 'POST');
          api.cookie = null;
          await api.storage.delete(key: 'session');
          setState(() => loggedIn = false);
        }) : Login(api: api, onLogin: () {
          setState(() => loggedIn = true);
          WidgetsBinding.instance.addPostFrameCallback((_) => openPendingBook());
        }),
  );
}

class Login extends StatefulWidget {
  final Api api; final VoidCallback onLogin;
  const Login({super.key, required this.api, required this.onLogin});
  @override State<Login> createState() => _LoginState();
}
class _LoginState extends State<Login> {
  static Future<void>? googleInitialization;
  final username = TextEditingController(), password = TextEditingController();
  final serverAddress = TextEditingController();
  String error = ''; bool busy = false; bool showPassword = false;
  @override void initState() { super.initState(); serverAddress.text = widget.api.baseUrl; }
  @override void dispose() { username.dispose(); password.dispose(); serverAddress.dispose(); super.dispose(); }
  Future<void> saveServer() async {
    setState(() { busy = true; error = ''; });
    try {
      await widget.api.changeServer(serverAddress.text);
      if (mounted) setState(() => error = 'Server ulandi. Endi login qiling.');
    } catch (e) {
      if (mounted) setState(() => error = 'Server sozlamasi: $e');
    } finally { if (mounted) setState(() => busy = false); }
  }
  Future<void> googleLogin() async {
    setState(() { busy = true; error = ''; });
    try {
      final clientId = widget.api.googleWebClientId;
      if (clientId.isEmpty) throw Exception('GOOGLE_WEB_CLIENT_ID sozlanmagan.');
      final signIn = GoogleSignIn.instance;
      googleInitialization ??= signIn.initialize(serverClientId: clientId);
      await googleInitialization;
      final account = await signIn.authenticate();
      final token = account.authentication.idToken;
      if (token == null) throw Exception('Google ID token kelmadi.');
      await widget.api.request('auth/google/', method: 'POST', body: {'id_token': token});
      widget.onLogin();
    } catch (e) { if (mounted) setState(() => error = e.toString()); }
    finally { if (mounted) setState(() => busy = false); }
  }
  Future<void> register() async {
    setState(() { busy = true; error = ''; });
    try {
      await widget.api.request('auth/signup/', method: 'POST',
        body: {'email': username.text.trim(), 'password': password.text});
      widget.onLogin();
    } catch (e) { if (mounted) setState(() => error = e.toString()); }
    finally { if (mounted) setState(() => busy = false); }
  }
  Future<void> submit() async {
    setState(() { busy = true; error = ''; });
    try {
      await widget.api.request('auth/login/', method: 'POST',
          body: {'username': username.text, 'password': password.text});
      widget.onLogin();
    } catch (e) { if (mounted) setState(() => error = e.toString()); }
    finally { if (mounted) setState(() => busy = false); }
  }
  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: Center(child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 20),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 430),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Container(
              padding: const EdgeInsets.all(25),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFF103A43), Color(0xFF117B70)]),
                borderRadius: BorderRadius.circular(24)),
              child: const Column(children: [
                Icon(Icons.auto_stories_rounded, size: 58, color: Colors.white),
                SizedBox(height: 10),
                Text('Library Smart', textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 29, fontWeight: FontWeight.w800,
                    color: Colors.white)),
                SizedBox(height: 5),
                Text('RAQAMLI KUTUBXONA / TERDU',
                  style: TextStyle(letterSpacing: 1.2, fontSize: 11,
                    color: Color(0xFFB9F1DE))),
              ]),
            ),
            const SizedBox(height: 22),
            const Text('Xush kelibsiz!', style: TextStyle(
              fontSize: 25, fontWeight: FontWeight.w800,
              color: Color(0xFF16323B))),
            const SizedBox(height: 4),
            const Text('Web-saytdagi akkauntingiz bilan kiring.',
              style: TextStyle(color: Color(0xFF647A82))),
            const SizedBox(height: 20),
            TextField(controller: username, keyboardType: TextInputType.emailAddress,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: 'Email yoki login',
                prefixIcon: Icon(Icons.person_outline_rounded))),
            const SizedBox(height: 12),
            TextField(controller: password, obscureText: !showPassword,
              decoration: InputDecoration(
                labelText: 'Parol',
                prefixIcon: const Icon(Icons.lock_outline_rounded),
                suffixIcon: IconButton(
                  tooltip: showPassword ? 'Parolni yashirish' : 'Parolni ko‘rsatish',
                  icon: Icon(showPassword ? Icons.visibility_off : Icons.visibility),
                  onPressed: () => setState(() => showPassword = !showPassword)))),
            const SizedBox(height: 16),
            if (error.isNotEmpty) Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Text(error, style: const TextStyle(color: Colors.red))),
            FilledButton.icon(
              onPressed: busy ? null : submit,
              icon: const Icon(Icons.login_rounded),
              label: Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(busy ? 'Tekshirilmoqda...' : 'Tizimga kirish'))),
            const SizedBox(height: 7),
            OutlinedButton(
              onPressed: busy ? null : register,
              child: const Padding(
                padding: EdgeInsets.symmetric(vertical: 10),
                child: Text('Yangi hisob yaratish'))),
            if (widget.api.googleWebClientId.isNotEmpty)
              TextButton.icon(
                onPressed: busy ? null : googleLogin,
                icon: const Icon(Icons.account_circle_outlined),
                label: const Text('Google bilan kirish')),
            const SizedBox(height: 9),
            TextButton.icon(
              onPressed: () => openLibraryWeb(context, widget.api.baseUrl),
              icon: const Icon(Icons.language_rounded),
              label: const Text('Web-saytdan foydalanish'),
            ),
            const SizedBox(height: 17),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text('Server sozlamalari',
                style: TextStyle(fontSize: 13, color: Color(0xFF647A82))),
              children: [
                TextField(controller: serverAddress, autocorrect: false,
                  decoration: const InputDecoration(labelText: 'Server (HTTPS)')),
                TextButton(onPressed: busy ? null : saveServer,
                  child: const Text('Server manzilini saqlash')),
              ]),
            const SizedBox(height: 8),
            const Text('Ma’lumotlar Library Smart serveri bilan sinxronlashtiriladi.',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: Color(0xFF647A82))),
          ]),
        ),
      )),
    ),
  );
}

/// Opens the original Library Smart website in a separate browser session.
/// Web sign-in may be required even when the mobile API is authenticated.
Future<void> openLibraryWeb(BuildContext context, String baseUrl,
    {String path = '/'}) async {
  final target = Uri.parse(baseUrl).resolve(path);
  if (target.scheme != 'https') {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Web manzili HTTPS bo‘lishi kerak.')));
    return;
  }
  try {
    final opened = await launchUrl(target, mode: LaunchMode.externalApplication);
    if (!opened && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Web-saytni ochib bo‘lmadi.')));
    }
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Brauzerni ochishda xatolik yuz berdi.')));
    }
  }
}

class Home extends StatefulWidget {
  final Api api; final Future<void> Function() onLogout;
  const Home({super.key, required this.api, required this.onLogout});
  @override State<Home> createState() => _HomeState();
}
class _HomeState extends State<Home> {
  final search = TextEditingController();
  int page = 1;
  String category = '';
  String format = '';
  late Future<dynamic> books;

  @override
  void initState() { super.initState(); reload(); }
  @override
  void dispose() { search.dispose(); super.dispose(); }
  void reload() {
    final query = Uri(queryParameters: {
      'page': '$page',
      'q': search.text.trim(),
      if (category.isNotEmpty) 'category': category,
      if (format.isNotEmpty) 'format': format,
    }).query;
    books = widget.api.request('books/?$query');
  }
  void loadPage(int target) {
    setState(() { page = target; reload(); });
  }
  void filter({String? type, String? section}) {
    setState(() {
      format = type ?? '';
      category = section ?? '';
      page = 1;
      reload();
    });
  }
  Widget formatTile(String emoji, String label, String value) => Expanded(
    child: InkWell(
      borderRadius: BorderRadius.circular(15),
      onTap: () => filter(type: value),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 3),
        decoration: BoxDecoration(
          color: format == value ? const Color(0xFFD9EEE9) : Colors.white,
          border: Border.all(color: const Color(0xFFDCE7E8)),
          borderRadius: BorderRadius.circular(15)),
        child: Column(children: [
          Text(emoji, style: const TextStyle(fontSize: 29)),
          const SizedBox(height: 5),
          Text(label, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12)),
        ]),
      ),
    ),
  );
  Widget categoryChip(String emoji, String name) => Padding(
    padding: const EdgeInsets.only(right: 6),
    child: ActionChip(
      avatar: Text(emoji),
      label: Text(name),
      backgroundColor: category == name
          ? const Color(0xFFD9EEE9) : Colors.white,
      onPressed: () => filter(section: category == name ? '' : name),
    ),
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Row(children: [
        Icon(Icons.auto_stories_rounded, color: Color(0xFF117B70)),
        SizedBox(width: 9),
        Text('Library Smart', style: TextStyle(fontWeight: FontWeight.w800)),
      ]), actions: [
      IconButton(
        icon: const Icon(Icons.language_rounded),
        tooltip: 'Web-saytni ochish',
        onPressed: () => openLibraryWeb(context, widget.api.baseUrl),
      ),
      IconButton(icon: const Icon(Icons.person), tooltip: 'Profil',
        onPressed: () => Navigator.push(context, MaterialPageRoute(
          builder: (_) => ProfilePage(api: widget.api.request)))),
      IconButton(
        icon: const Icon(Icons.bookmark),
        tooltip: 'Mening kutubxonam',
        onPressed: () {
          Navigator.push(context, MaterialPageRoute(
            builder: (shelfContext) => ShelfPage(
              api: widget.api.request,
              openBook: (book) {
                Navigator.push(shelfContext, MaterialPageRoute(
                  builder: (_) => BookDetail(api: widget.api, book: book),
                ));
              },
            ),
          ));
        },
      ),
      IconButton(icon: const Icon(Icons.quiz), tooltip: 'Testlar',
        onPressed: () => Navigator.push(context, MaterialPageRoute(
          builder: (_) => QuizListPage(api: widget.api.request)))),
      IconButton(icon: const Icon(Icons.logout), onPressed: widget.onLogout),
    ]),
    body: Column(children: [
      Container(
        margin: const EdgeInsets.fromLTRB(16, 12, 16, 4),
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(19),
          gradient: const LinearGradient(
            colors: [Color(0xFF135B59), Color(0xFF238574)])),
        child: const Row(children: [
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('BILIMLAR OLAMIGA XUSH KELIBSIZ',
              style: TextStyle(fontSize: 10, letterSpacing: 1.2,
                fontWeight: FontWeight.bold, color: Color(0xFFB9F1DE))),
            SizedBox(height: 8),
            Text('Elektron kutubxonangiz',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: Colors.white)),
            SizedBox(height: 5),
            Text('O‘qing, tinglang va o‘rganing',
              style: TextStyle(color: Color(0xFFE6F5EF))),
          ])),
          Icon(Icons.menu_book_rounded, size: 43, color: Color(0xFFB9F1DE)),
        ]),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
        child: OutlinedButton.icon(
          onPressed: () => openLibraryWeb(context, widget.api.baseUrl),
          icon: const Icon(Icons.open_in_browser_rounded),
          label: const Padding(
            padding: EdgeInsets.symmetric(vertical: 11),
            child: Text('Web kutubxonaga o‘tish')),
        ),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
        child: Row(children: [
          formatTile('📄', 'PDF', 'pdf'),
          const SizedBox(width: 9),
          formatTile('📖', 'EPUB', 'epub'),
          const SizedBox(width: 9),
          formatTile('🎧', 'Audio', 'audio'),
        ]),
      ),
      SizedBox(
        height: 55,
        child: ListView(scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          children: [
            categoryChip('🌍', 'Jahon adabiyoti'),
            categoryChip('🇺🇿', 'O‘zbek adabiyoti'),
            categoryChip('🧸', 'Bolalar adabiyoti'),
            categoryChip('💻', 'Dasturlash'),
            categoryChip('🛡️', 'Kiberxavfsizlik'),
          ]),
      ),
      Padding(padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
        child: TextField(controller: search, textInputAction: TextInputAction.search,
          onSubmitted: (_) => loadPage(1),
          decoration: InputDecoration(labelText: 'Kitob yoki muallifni qidirish',
            prefixIcon: const Icon(Icons.search),
            suffixIcon: IconButton(icon: const Icon(Icons.arrow_forward),
              onPressed: () => loadPage(1)),
            border: const OutlineInputBorder()),
        )),
      Expanded(child: FutureBuilder<dynamic>(future: books, builder: (context, snapshot) {
        if (snapshot.hasError) return Center(child: Text('Xato: ${snapshot.error}'));
        if (!snapshot.hasData) return const Center(child: CircularProgressIndicator());
        final data = snapshot.data;
        final entries = data['results'] as List<dynamic>;
        final count = data['count'] as int;
        return RefreshIndicator(onRefresh: () async {
          setState(reload);
          await books;
        }, child: ListView(children: [
          Padding(padding: const EdgeInsets.all(16), child: Text('Elektron kitoblar ($count)',
            style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold))),
          for (final item in entries) Card(
            margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 5),
            color: Colors.white,
            elevation: 0,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16),
              side: const BorderSide(color: Color(0xFFDCE7E8))),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () => Navigator.push(context, MaterialPageRoute(
                builder: (_) => BookDetail(api: widget.api, book: item))),
              child: Padding(
                padding: const EdgeInsets.all(13),
                child: Row(children: [
                  Container(width: 65, height: 88,
                    decoration: BoxDecoration(borderRadius: BorderRadius.circular(12),
                      gradient: const LinearGradient(colors: [
                        Color(0xFF163D56), Color(0xFF117B70)])),
                    child: const Icon(Icons.auto_stories_rounded,
                      color: Colors.white, size: 32)),
                  const SizedBox(width: 13),
                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text((item['title'] ?? '').toString(), maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 16)),
                      const SizedBox(height: 4),
                      Text((item['author'] ?? '').toString(),
                        maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Color(0xFF647A82))),
                      const SizedBox(height: 4),
                      Text((item['category'] ?? '').toString(),
                        style: const TextStyle(color: Color(0xFF117B70), fontSize: 12)),
                      const SizedBox(height: 7),
                      Wrap(spacing: 7, children: [
                        if (item['has_pdf'] == true) const Text('📄 PDF'),
                        if (item['has_epub'] == true) const Text('📖 EPUB'),
                        if (item['has_audio'] == true) const Text('🎧 Audio'),
                      ]),
                    ])),
                  const Icon(Icons.chevron_right, color: Color(0xFF117B70)),
                ]),
              ),
            ),
          ),
          if (entries.isEmpty) const Padding(
            padding: EdgeInsets.all(28),
            child: Center(child: Text('Bu bo‘limda hozircha kitob topilmadi.')),
          ),
          Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            TextButton(onPressed: page > 1 ? () => loadPage(page - 1) : null,
              child: const Text('Oldingi')),
            Text('$page / ${(count / 20).ceil().clamp(1, 100000)}'),
            TextButton(onPressed: page * 20 < count ? () => loadPage(page + 1) : null,
              child: const Text('Keyingi')),
          ]),
        ]));
      })),
    ]),
  );
}
class BookDetail extends StatefulWidget {
  final Api api; final dynamic book;
  const BookDetail({super.key, required this.api, required this.book});
  @override State<BookDetail> createState() => _BookDetailState();
}
class _BookDetailState extends State<BookDetail> {
  late bool favorite;
  late int page;
  @override void initState() {
    super.initState(); favorite = widget.book['favorite'] ?? false;
    page = widget.book['page'] ?? 1;
  }
  Future<void> save({bool? newFavorite, int? newPage}) async {
    try {
      await widget.api.request('books/${widget.book['id']}/reading/',
        method: 'PUT', body: {
          if (newFavorite != null) 'favorite': newFavorite,
          if (newPage != null) 'page': newPage,
        });
      if (mounted) setState(() {
        if (newFavorite != null) { favorite = newFavorite; }
        if (newPage != null) { page = newPage; }
      });
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(e.toString())));
    }
  }
  @override Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.book['title'])),
    body: ListView(padding: const EdgeInsets.all(20), children: [
      Text(widget.book['author'], style: Theme.of(context).textTheme.titleLarge),
      const SizedBox(height: 12),
      Text(widget.book['description'] ?? ''),
      const SizedBox(height: 18),
      SwitchListTile(title: const Text('Sevimli kitob'),
        value: favorite, onChanged: (value) => save(newFavorite: value)),
      Text('O‘qilgan sahifa: $page / ${widget.book['pages']}'),
      Slider(value: page.toDouble().clamp(1.0, ((widget.book['pages'] as int).clamp(1, 100000000)).toDouble()).toDouble(),
        min: 1, max: ((widget.book['pages'] as int).clamp(1, 100000000)).toDouble(),
        divisions: (widget.book['pages'] as int) > 1 ? (widget.book['pages'] as int)-1 : null,
        onChanged: (value) => setState(() => page = value.round()),
        onChangeEnd: (value) => save(newPage: value.round())),
      const SizedBox(height: 12),
      OutlinedButton.icon(
        icon: const Icon(Icons.open_in_browser),
        label: const Text('Web-versiyada ochish'),
        onPressed: () async {
          final uri = Uri.parse('${widget.api.baseUrl}/books/${widget.book['id']}/');
          if (!await launchUrl(uri, mode: LaunchMode.externalApplication) && mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Brauzerni ochib bo‘lmadi.')),
            );
          }
        },
      ),
      if (widget.book['has_pdf'] == true) OutlinedButton.icon(
        icon: const Icon(Icons.auto_awesome),
        label: const Text('AI bilan o‘rganish'),
        onPressed: () => Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => AskBookPage(api: widget.api.request,
            bookId: widget.book['id'] as int, title: widget.book['title']))),
      ),
      if (widget.book['has_epub'] == true) FilledButton.icon(
        icon: const Icon(Icons.chrome_reader_mode),
        label: const Text('EPUB kitobni o‘qish'),
        onPressed: () => Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => EpubReaderPage(
            title: widget.book['title'],
            initialLocator: widget.book['locator'] ?? '',
            fetchEpub: () => widget.api.epubBytes(widget.book['id'] as int),
            onLocatorChanged: (locator) async {
              await widget.api.request('books/${widget.book['id']}/reading/',
                method: 'PUT', body: {'locator': locator});
            },
          ),
        )),
      ),
      if (widget.book['has_pdf'] == true) FilledButton.icon(
        icon: const Icon(Icons.menu_book),
        label: const Text('PDF kitobni o‘qish'),
        onPressed: () => Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => PdfReader(
            title: widget.book['title'], initialPage: page,
            fetchPdf: () => widget.api.pdfBytes(widget.book['id'] as int),
            onPageChanged: (newPage) => save(newPage: newPage),
          ),
        )),
      ),
    ]),
  );
}
