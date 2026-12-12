// lib/core/navigation/tianhe_deep_link_guard.dart

enum DeepLinkAction {
  connect,
  disconnect,
  switchNode,
  shop,
  ticket,
  diagnostics,
}

class DeepLinkParseResult {
  final bool accepted;
  final DeepLinkAction? action;
  final String? nodeName;
  final String? rejectReason;

  const DeepLinkParseResult._({
    required this.accepted,
    this.action,
    this.nodeName,
    this.rejectReason,
  });

  factory DeepLinkParseResult.accept(DeepLinkAction action, {String? nodeName}) {
    return DeepLinkParseResult._(
      accepted: true,
      action: action,
      nodeName: nodeName,
    );
  }

  factory DeepLinkParseResult.reject(String reason) {
    return DeepLinkParseResult._(
      accepted: false,
      rejectReason: reason,
    );
  }
}

/// 嚴格白名單 Deep Link 解析護欄 (`tianhe://`)
/// 全面封鎖任何攜帶外部訂閱 URL、Token、API 主機或未知 scheme 的注入連結，僅允許已知安全 UI 導航動作。
class TianheDeepLinkGuard {
  TianheDeepLinkGuard._();

  static const Set<String> _forbiddenQueryKeys = {
    'url',
    'sub',
    'subscribe',
    'subscribe_url',
    'config',
    'token',
    'secret',
    'host',
    'hosts',
    'api',
    'api_domain',
    'redirect',
  };

  static DeepLinkParseResult parse(String rawUri) {
    final trimmed = rawUri.trim();
    if (trimmed.isEmpty) {
      return DeepLinkParseResult.reject('empty_uri');
    }
    final Uri? uri = Uri.tryParse(trimmed);
    if (uri == null || uri.scheme.toLowerCase() != 'tianhe') {
      return DeepLinkParseResult.reject('unsupported_scheme');
    }

    for (final key in uri.queryParameters.keys) {
      final lower = key.toLowerCase().trim();
      if (_forbiddenQueryKeys.contains(lower)) {
        return DeepLinkParseResult.reject('forbidden_query_param:$lower');
      }
    }

    final target = (uri.host.isNotEmpty ? uri.host : uri.path.replaceAll('/', '')).toLowerCase().trim();
    switch (target) {
      case 'connect':
        return DeepLinkParseResult.accept(DeepLinkAction.connect);
      case 'disconnect':
        return DeepLinkParseResult.accept(DeepLinkAction.disconnect);
      case 'switch-node':
        final node = uri.queryParameters['name']?.trim();
        if (node == null || node.isEmpty) {
          return DeepLinkParseResult.reject('missing_node_name');
        }
        return DeepLinkParseResult.accept(DeepLinkAction.switchNode, nodeName: node);
      case 'shop':
        return DeepLinkParseResult.accept(DeepLinkAction.shop);
      case 'ticket':
        return DeepLinkParseResult.accept(DeepLinkAction.ticket);
      case 'diagnostics':
        return DeepLinkParseResult.accept(DeepLinkAction.diagnostics);
      default:
        return DeepLinkParseResult.reject('unknown_action:$target');
    }
  }
}
