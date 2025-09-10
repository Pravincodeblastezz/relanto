// lib/main.dart
import 'dart:io';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:archive/archive.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;
import 'package:webview_flutter/webview_flutter.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Flutter HTML EPUB Reader (WebView)',
      theme: ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: Colors.deepPurple)),
      home: const WebHtmlReaderPage(),
    );
  }
}

class WebHtmlReaderPage extends StatefulWidget {
  const WebHtmlReaderPage({super.key});

  @override
  State<WebHtmlReaderPage> createState() => _WebHtmlReaderPageState();
}

class _WebHtmlReaderPageState extends State<WebHtmlReaderPage> {
  late final WebViewController _controller;
  String? _htmlContent; // final HTML with rewritten file:// urls
  String? _originalHtml; // original read string (rewritten base only, used to clear highlights)
  Directory? _outDir;
  bool _loading = true;
  final String assetZipPath = 'assets/relantozipfile.zip'; // change if needed
  final String targetHtmlName = 'pg76842-images.html'; // change if needed

  @override
  void initState() {
    super.initState();

    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..addJavaScriptChannel(
        'flutterWebView',
        onMessageReceived: (message) {
          // messages coming from page's JS
          try {
            final Map<String, dynamic> payload =
            jsonDecode(message.message) as Map<String, dynamic>;
            // handle messages if needed
            if (payload['message'] == 'selection') {
              debugPrint('[webview] selection: ${payload['text']}');
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text('Selected: ${payload['text'] ?? ''}')),
              );
            } else if (payload['message'] == 'highlighted') {
              debugPrint('[webview] highlighted text: ${payload['text']}');
            }
          } catch (e) {
            debugPrint('Could not parse webview message: ${message.message}  error: $e');
          }
        },
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageFinished: (url) {
            debugPrint('WebView finished loading: $url');
            // Optionally run some JS on load
          },
        ),
      );

    _extractAndLoad();
  }

  /// Extracts asset ZIP -> temp dir, rewrites relative URLs, loads HTML into WebView
  Future<void> _extractAndLoad() async {
    setState(() {
      _loading = true;
      _htmlContent = null;
      _originalHtml = null;
    });

    try {
      final data = await rootBundle.load(assetZipPath);
      final bytes = data.buffer.asUint8List();

      final archive = ZipDecoder().decodeBytes(bytes);

      final tempDir = await getTemporaryDirectory();
      final outDir = Directory(p.join(tempDir.path, 'unzipped'));
      _outDir = outDir;

      // remove existing and recreate
      if (await outDir.exists()) await outDir.delete(recursive: true);
      await outDir.create(recursive: true);

      // Extract all files - keep directory structure provided by zip
      for (final file in archive) {
        final filePath = p.join(outDir.path, file.name);
        if (file.isFile) {
          final outFile = File(filePath);
          await outFile.create(recursive: true);
          await outFile.writeAsBytes(file.content as List<int>);
        } else {
          await Directory(filePath).create(recursive: true);
        }
      }

      final targetFile = File(p.join(outDir.path, targetHtmlName));
      if (!await targetFile.exists()) {
        debugPrint("❌ $targetHtmlName not found in zip at ${targetFile.path}.");
        setState(() {
          _loading = false;
        });
        return;
      }

      String html = await targetFile.readAsString();

      // Rewrite relative src/href to absolute file:/// paths
      final rewritten = _rewriteRelativeUrls(html, outDir.path);

      // Inject our helper JS into the page to enable selection/highlight functions.
      final withHelpers = _injectSelectionHelpers(rewritten);

      _originalHtml = rewritten; // keep a clean copy (no helper resets)
      _htmlContent = withHelpers;

      // load into webview. Use file base if supported by the controller; otherwise pass base via <base> tag
      // WebViewController.loadHtmlString may accept baseUrl; if not, embedding <base> in HTML works.
      // We will include <base href="file:///.../"> by _injectSelectionHelpers for resource resolution.

      await _controller.loadHtmlString(_htmlContent!);
    } catch (e, st) {
      debugPrint('Error loading zip: $e\n$st');
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
        });
      }
    }
  }

  /// Rewrite relative src/href attributes to absolute file:// URIs
  String _rewriteRelativeUrls(String html, String baseDir) {
    String rewriteAttr(String attr, String input) {
      final reg = RegExp('$attr\\s*=\\s*"(.*?)"', caseSensitive: false);
      return input.replaceAllMapped(reg, (m) {
        final val = m.group(1) ?? '';
        final lower = val.toLowerCase();
        final isAbsolute = lower.startsWith('http://') ||
            lower.startsWith('https://') ||
            lower.startsWith('data:') ||
            lower.startsWith('file://') ||
            lower.startsWith('mailto:') ||
            lower.startsWith('javascript:');
        if (isAbsolute) return m.group(0)!;
        // Normalize relative path against baseDir
        final absPath = p.normalize(p.join(baseDir, val));
        final uri = Uri.file(absPath).toString(); // file:///...
        return '$attr="$uri"';
      });
    }

    var out = html;
    out = rewriteAttr('src', out);
    out = rewriteAttr('href', out);
    return out;
  }

  /// Inject helpful JS functions into the HTML:
  /// - adds a <base href="file:///.../"> to help relative resolution
  /// - adds functions:
  ///    window.getSelectionText() -> returns selected text
  ///    window.highlightSelection() -> wraps selection in span with background
  ///    window.clearHighlights() -> removes highlight spans (restores markup simply)
  /// - posts messages to Flutter channel "flutterWebView"
  String _injectSelectionHelpers(String html) {
    // If outDir is null, skip injection
    final baseDir = _outDir?.path ?? '';

    // Ensure we have HEAD and BODY to inject into; fallback to prefixing
    final baseTag = baseDir.isNotEmpty ? '<base href="${Uri.file(baseDir).toString()}">' : '';

    const helperScript = r'''
<script>
  // Helper: get currently selected text
  function getSelectionText() {
    var s = "";
    if (window.getSelection) {
      s = window.getSelection().toString();
    } else if (document.selection && document.selection.type != "Control") {
      s = document.selection.createRange().text;
    }
    // send selection to Flutter
    try {
      window.flutterWebView.postMessage(JSON.stringify({message:'selection', text: s}));
    } catch (e) {
      // ignore if channel not present
      console.log('flutterWebView channel not present:', e);
    }
    return s;
  }

  // Wrap the selected range in a span with yellow background
  function highlightSelection() {
    var sel = window.getSelection();
    if (!sel || sel.rangeCount === 0) return '';

    var range = sel.getRangeAt(0);
    if (range.collapsed) return '';

    // Create a wrapper span
    var span = document.createElement("span");
    span.style.backgroundColor = "yellow";
    span.className = "flutter_highlight_span";

    try {
      // surroundContents may fail for partially selected nodes that would split
      range.surroundContents(span);
    } catch (e) {
      // fallback: use document fragment copy approach
      var docFrag = range.cloneContents();
      span.appendChild(docFrag);
      range.deleteContents();
      range.insertNode(span);
    }

    // Clear selection to avoid accidental re-highlighting
    sel.removeAllRanges();

    // notify Flutter
    var text = span.innerText || span.textContent || "";
    try {
      window.flutterWebView.postMessage(JSON.stringify({message:'highlighted', text: text}));
    } catch (e) { console.log(e); }

    return text;
  }

  // Remove all our highlight spans by unwrapping them
  function clearHighlights() {
    var spans = document.querySelectorAll('span.flutter_highlight_span');
    spans.forEach(function(span) {
      var parent = span.parentNode;
      while (span.firstChild) parent.insertBefore(span.firstChild, span);
      parent.removeChild(span);
    });
    try {
      window.flutterWebView.postMessage(JSON.stringify({message:'cleared'}));
    } catch (e) { console.log(e); }
  }

  // Optional: enable double-click to auto highlight a word
  document.addEventListener('dblclick', function (e) {
    // use getSelectionText for debug and optionally auto-highlight
    // var s = getSelectionText();
    // if (s && s.trim().length > 0) highlightSelection();
  }, false);
</script>
''';

    // Inject baseTag into head if present; else add to top
    if (html.contains('<head')) {
      html = html.replaceFirst(RegExp(r'<head\s*>', caseSensitive: false), '<head>$baseTag');
    } else {
      // If no head, add base tag at top
      html = baseTag + html;
    }

    // Insert helperScript before </body> if possible
    if (html.contains('</body>')) {
      html = html.replaceFirst(RegExp(r'</body>', caseSensitive: false), '$helperScript</body>');
    } else {
      // append
      html = html + helperScript;
    }

    return html;
  }

  /// Called when user taps Flutter FAB to highlight selection inside the WebView
  Future<void> _onHighlightPressed() async {
    // Run JS highlightSelection() in the WebView
    try {
      final res = await _controller.runJavaScriptReturningResult('highlightSelection();');
      debugPrint('highlightSelection result: $res');
    } catch (e) {
      debugPrint('Error running highlightSelection JS: $e');
    }
  }

  /// Called when user wants to clear highlights
  Future<void> _onClearHighlights() async {
    try {
      // Use the clearHighlights JS function
      await _controller.runJavaScript('clearHighlights();');
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Highlights cleared (in page)')));
    } catch (e) {
      debugPrint('Error clearing highlights: $e');
      // As fallback: reload the original HTML (without helper side-effects)
      if (_originalHtml != null) {
        final reInjected = _injectSelectionHelpers(_originalHtml!);
        await _controller.loadHtmlString(reInjected);
      }
    }
  }

  /// Reload (re-extract+reload) the ZIP and page (useful if assets changed)
  Future<void> _onReloadEverything() async {
    await _extractAndLoad();
  }

  @override
  void dispose() {
    super.dispose();
  }

  Widget _buildBody() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_htmlContent == null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('No HTML loaded.'),
            const SizedBox(height: 12),
            ElevatedButton(
              onPressed: _onReloadEverything,
              child: const Text('Try extract & load again'),
            ),
          ],
        ),
      );
    }

    return WebViewWidget(controller: _controller);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('E Book'),
        actions: [
          IconButton(
            tooltip: 'Reload zip & page',
            icon: const Icon(Icons.refresh),
            onPressed: _onReloadEverything,
          ),
          IconButton(
            tooltip: 'Clear highlights (in page)',
            icon: const Icon(Icons.format_color_reset),
            onPressed: _onClearHighlights,
          ),
        ],
      ),
      body: _buildBody(),
      floatingActionButton: _loading
          ? null
          : Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          FloatingActionButton.extended(
            heroTag: 'highlight',
            onPressed: _onHighlightPressed,
            icon: const Icon(Icons.highlight),
            label: const Text('Highlight'),
          ),
          const SizedBox(height: 10),
          FloatingActionButton.extended(
            heroTag: 'clear',
            onPressed: _onClearHighlights,
            icon: const Icon(Icons.clear),
            label: const Text('Clear'),
          ),
        ],
      ),
    );
  }
}
