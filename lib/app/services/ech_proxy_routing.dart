import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';

/// 内置 Go ECH 代理的应用层路由。
///
/// CONNECT 隧道隐藏不了 SNI：客户端在隧道内自己 TLS 握手，SNI 明文，
/// 国内按 SNI 重置时 DoH 解析再干净也没用。iwara 在 Cloudflare 上，
/// 正确走法是应用层转发——把请求改写成本地 path-prefix 明文 HTTP
/// `http://127.0.0.1:8080/<目标域名>/<路径>`，由 Go 代理做上游
/// ECH（共享 cloudflare-ech.com 配置）直连，SNI 不出本机。
/// 播放器早已走这条路（_toPlayerProxyUrl），这里把 API/图片/下载补齐。
///
/// 只在「内置代理模式」生效：Android + 代理地址就是本机 Go 代理。
/// 用户配了外部代理时不改写（外部代理不懂 path-prefix 协议），
/// 保持原 CONNECT 隧道行为。
abstract final class EchProxyRouting {
  /// 内置代理地址（host:port），非内置模式为 null。
  /// 启动时由 AppStartupCoordinator._configureProxy 写入。
  static String? builtinProxy;

  static bool get enabled => builtinProxy != null;

  static bool isEchHost(String host) {
    final h = host.toLowerCase();
    return h == 'iwara.tv' ||
        h.endsWith('.iwara.tv') ||
        h == 'iwara.ai' ||
        h.endsWith('.iwara.ai') ||
        h == 'oreno3d.com' ||
        h.endsWith('.oreno3d.com');
  }

  /// https://apiq.iwara.tv/path?query -> http://127.0.0.1:8080/apiq.iwara.tv/path?query
  /// 非内置模式 / 非白名单域名 / 非 https 时原样返回。
  static String rewriteUrl(String url) {
    final proxy = builtinProxy;
    if (proxy == null) return url;
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'https' || !isEchHost(uri.host)) {
      return url;
    }
    final path = uri.path.isEmpty ? '/' : uri.path;
    final query = uri.hasQuery ? '?${uri.query}' : '';
    return 'http://$proxy/${uri.host}$path$query';
  }
}

/// Dio adapter 包装：在 IO adapter 前把白名单 https 请求改写为
/// 本地 path-prefix，响应回来后还原 requestOptions，
/// 这样 CookieManager / CF 过盾拦截器看到的仍是真实域名。
class EchProxyAdapter implements HttpClientAdapter {
  EchProxyAdapter(this._inner);

  final HttpClientAdapter _inner;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final proxy = EchProxyRouting.builtinProxy;
    final uri = options.uri;
    if (proxy == null ||
        uri.scheme != 'https' ||
        !EchProxyRouting.isEchHost(uri.host)) {
      return _inner.fetch(options, requestStream, cancelFuture);
    }
    final originalBaseUrl = options.baseUrl;
    final originalPath = options.path;
    // baseUrl+path 拼出改写后的完整 URL；queryParameters 由 Dio 照常拼。
    // options.path 可能是绝对 URL（手动重定向跟随），此时 uri 已是完整地址，
    // 直接以改写结果为 path、baseUrl 置空。
    if (originalPath.startsWith('http://') ||
        originalPath.startsWith('https://')) {
      options.baseUrl = '';
      options.path = EchProxyRouting.rewriteUrl(uri.toString());
      // query 已在 uri 里，避免 Dio 再拼一遍
      final savedQuery = options.queryParameters;
      options.queryParameters = {};
      try {
        return await _inner.fetch(options, requestStream, cancelFuture);
      } finally {
        options.baseUrl = originalBaseUrl;
        options.path = originalPath;
        options.queryParameters = savedQuery;
      }
    }
    options.baseUrl = 'http://$proxy/${uri.host}';
    try {
      return await _inner.fetch(options, requestStream, cancelFuture);
    } finally {
      options.baseUrl = originalBaseUrl;
    }
  }

  @override
  void close({bool force = false}) => _inner.close(force: force);
}

/// 图片文件服务：发请求前把 iwara 图片 URL 改写为 path-prefix，
/// 缓存键仍是原始 URL（改写只发生在取文件这一步）。
class EchImageFileService extends HttpFileService {
  @override
  Future<FileServiceResponse> get(
    String url, {
    Map<String, String>? headers,
  }) {
    return super.get(EchProxyRouting.rewriteUrl(url), headers: headers);
  }
}

/// 与 DefaultCacheManager 共用同一缓存库（同 key），只换取文件方式。
class EchImageCacheManager extends CacheManager {
  EchImageCacheManager._()
    : super(
        Config(
          DefaultCacheManager.key,
          fileService: EchImageFileService(),
        ),
      );

  static final EchImageCacheManager instance = EchImageCacheManager._();
}

/// Dio 默认 IO adapter（走 HttpOverrides 代理设置）。
HttpClientAdapter dioDefaultAdapter() => IOHttpClientAdapter();

/// 给 Dio 装上 ECH 改写 adapter（幂等）。
void installEchProxyAdapter(Dio dio) {
  if (dio.httpClientAdapter is EchProxyAdapter) return;
  dio.httpClientAdapter = EchProxyAdapter(dio.httpClientAdapter);
}

/// 当前是否应把播放器 URL 改写为 path-prefix（仅内置代理模式）。
bool get echBuiltinProxyEnabled =>
    Platform.isAndroid && EchProxyRouting.enabled;
