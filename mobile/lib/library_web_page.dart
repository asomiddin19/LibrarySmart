import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

/// Embedded Library Smart website. Uses its own browser cookie session;
/// the Flutter API session is intentionally not injected into WebView.
class LibraryWebPage extends StatefulWidget {
  final String baseUrl;
  final String initialPath;

  const LibraryWebPage({
    super.key,
    required this.baseUrl,
    this.initialPath = '/',
  });

  @override
  State<LibraryWebPage> createState() => _LibraryWebPageState();
}

class _LibraryWebPageState extends State<LibraryWebPage> {
  late final WebViewController controller;
  late final Uri allowedOrigin;
  bool loading = true;
  String? error;

  @override
  void initState() {
    super.initState();
    allowedOrigin = Uri.parse(widget.baseUrl);
    final start = allowedOrigin.resolve(widget.initialPath);
    controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0xFFF3F7F7))
      ..setNavigationDelegate(NavigationDelegate(
        onPageStarted: (_) {
          if (mounted) setState(() { loading = true; error = null; });
        },
        onPageFinished: (_) {
          if (mounted) setState(() => loading = false);
        },
        onWebResourceError: (failure) {
          if (failure.isForMainFrame != true) return;
          if (mounted) setState(() {
            loading = false;
            error = 'Web-sahifani yuklab bo‘lmadi: ${failure.description}';
          });
        },
        onNavigationRequest: (request) {
          final destination = Uri.tryParse(request.url);
          if (destination == null) return NavigationDecision.prevent;
          // Keep any login, account, admin, and document routes on our site.
          if (destination.scheme == 'https' &&
              destination.host == allowedOrigin.host &&
              destination.port == allowedOrigin.port) {
            return NavigationDecision.navigate;
          }
          if (destination.scheme == 'https') {
            launchUrl(destination, mode: LaunchMode.externalApplication);
          }
          return NavigationDecision.prevent;
        },
      ))
      ..loadRequest(start);
  }

  Future<void> goBack() async {
    if (await controller.canGoBack()) {
      await controller.goBack();
    } else if (mounted) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: false,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) goBack();
    },
    child: Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: 'Orqaga',
          onPressed: goBack),
        title: const Text('Library Smart Web'),
        actions: [
          IconButton(
            tooltip: 'Bosh sahifa',
            icon: const Icon(Icons.home_outlined),
            onPressed: () => controller.loadRequest(allowedOrigin)),
          IconButton(
            tooltip: 'Yangilash',
            icon: const Icon(Icons.refresh),
            onPressed: () => controller.reload()),
        ],
      ),
      body: Stack(children: [
        WebViewWidget(controller: controller),
        if (loading) const LinearProgressIndicator(minHeight: 3),
        if (error != null)
          Center(child: Card(
            margin: const EdgeInsets.all(24),
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.wifi_off_rounded, size: 44),
                const SizedBox(height: 12),
                Text(error!, textAlign: TextAlign.center),
                const SizedBox(height: 12),
                FilledButton(
                  onPressed: () => controller.reload(),
                  child: const Text('Qayta urinish')),
              ]),
            ),
          )),
      ]),
    ),
  );
}
