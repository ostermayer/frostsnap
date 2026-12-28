import 'package:flutter/widgets.dart';
import 'package:frostsnap/servers/node_check_message.dart';
import 'package:frostsnap/src/rust/api/bitcoin.dart';
import 'package:frostsnap/src/rust/api/settings.dart';
import 'package:frostsnap/theme.dart';

/// The state of setting up the user's own node: an address, and what a test
/// of exactly that address found.
///
/// A test can't be stopped once Rust runs it, so each one is numbered. Only
/// the current one may report, and editing the address ends it.
class OwnNodeSetupController extends ChangeNotifier {
  final Settings settings;
  final BitcoinNetwork network;
  final text = TextEditingController();

  OwnNodeSetupController({
    required this.settings,
    required this.network,
    String initialUrl = '',
  }) {
    _show(initialUrl);
    text.addListener(_onText);
  }

  String _lastText = '';
  int _attempts = 0;
  bool _disposed = false;

  bool get tls => _tls;
  bool _tls = false;

  bool get isTesting => _isTesting;
  bool _isTesting = false;

  /// What the last test found, unless the address was edited since.
  NodeCheck? get check => _check;
  NodeCheck? _check;

  /// The address that [check] is about.
  OwnNodeAddress? get tested => _tested;
  OwnNodeAddress? _tested;

  /// What is wrong with the address, or why it couldn't be tested.
  String? get error => _error;
  String? _error;

  bool get isSearching => _isSearching;
  bool _isSearching = false;

  /// The nodes found on this computer, or `null` before a search.
  List<FoundNode>? get found => _found;
  List<FoundNode>? _found;

  String? get searchError => _searchError;
  String? _searchError;

  /// The tested address, if the node there can be used.
  OwnNodeAddress? get usable {
    final check = _check;
    return check != null && isUsable(check) ? _tested : null;
  }

  UntrustedCertificate? get untrusted => switch (_check) {
    NodeCheck_CertificatePromptNeeded(:final field0) => field0,
    _ => null,
  };

  /// Put [url] in the field, with its scheme as the choice of encryption.
  void _show(String url) {
    _followScheme(url);
    _lastText = url.split('://').last;
    text.text = _lastText;
  }

  void _followScheme(String url) {
    final typed = url.trimLeft().toLowerCase();
    if (typed.startsWith('ssl://')) _tls = true;
    if (typed.startsWith('tcp://')) _tls = false;
  }

  void _onText() {
    // The controller also reports where the cursor is.
    if (text.text == _lastText) return;
    _lastText = text.text;
    _followScheme(_lastText);
    _forgetTest();
  }

  void setTls(bool value) {
    if (value == _tls) return;
    // A typed scheme would say otherwise.
    if (text.text.contains('://')) _show(text.text);
    _tls = value;
    _forgetTest();
  }

  void _forgetTest() {
    _attempts++;
    _isTesting = false;
    _check = null;
    _tested = null;
    _error = null;
    notifyListeners();
  }

  Future<void> test() => _attempt((address) async {});

  /// Trust [certificate], which the node just showed, and test it again.
  Future<void> trust(UntrustedCertificate certificate) => _attempt(
    (address) => settings.trustElectrumCertificate(
      network: network,
      serverUrl: address.url,
      certificate: certificate.certificateDer,
    ),
  );

  Future<void> _attempt(Future<void> Function(OwnNodeAddress) prepare) async {
    if (_isTesting) return;
    _forgetTest();
    final attempt = _attempts;
    try {
      final address = readOwnNodeAddress(typed: text.text, tls: _tls);
      _isTesting = true;
      notifyListeners();
      await prepare(address);
      if (attempt != _attempts) return;
      final check = await settings.testOwnNode(
        network: network,
        url: address.url,
      );
      if (attempt != _attempts) return;
      _tested = address;
      _check = check;
      _found = _found
          ?.map(
            (node) => node.url == address.url
                ? FoundNode(url: node.url, check: check)
                : node,
          )
          .toList();
    } catch (e) {
      if (attempt != _attempts) return;
      _error = _sentence(displayExceptionMessage(e));
    }
    _isTesting = false;
    notifyListeners();
  }

  static String _sentence(String text) =>
      text.isEmpty ? text : text[0].toUpperCase() + text.substring(1);

  Future<void> find() async {
    if (_isSearching) return;
    _isSearching = true;
    _searchError = null;
    notifyListeners();
    try {
      _found = await settings.findOwnNodes(network: network);
    } catch (e) {
      _found = null;
      _searchError = displayExceptionMessage(e);
    }
    _isSearching = false;
    if (!_disposed) notifyListeners();
  }

  /// Take the address of [node]. The search tested it like [test] does.
  void pick(FoundNode node) {
    _show(node.url);
    _forgetTest();
    try {
      _tested = readOwnNodeAddress(typed: text.text, tls: _tls);
      _check = node.check;
    } catch (e) {
      _error = displayExceptionMessage(e);
    }
    notifyListeners();
  }

  /// Leave an untrusted certificate untrusted.
  void rejectCertificate() => _forgetTest();

  @override
  void dispose() {
    _disposed = true;
    _attempts++;
    text.dispose();
    super.dispose();
  }
}
