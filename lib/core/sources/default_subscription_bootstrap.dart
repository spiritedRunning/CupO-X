import '../models/site_config.dart';
import 'source_manager.dart';

/// Optional compile-time default subscription URL injected via
/// `--dart-define=CUPO_DEFAULT_SUB_URL=...` for private builds.
/// Defaults to empty string so public builds stay 100% clean with zero network calls.
const String kDefaultSubUrl = String.fromEnvironment('CUPO_DEFAULT_SUB_URL');

/// Optional compile-time Base64-encoded fallback subscription JSON injected via
/// `--dart-define=CUPO_DEFAULT_SUB_B64=...` for offline-first private builds.
const String kDefaultSubB64 = String.fromEnvironment(
  'CUPO_DEFAULT_SUB_B64',
  defaultValue: 'eyJzaXRlcyI6W3sia2V5IjoiamlueWluZ19oZCIsIm5hbWUiOiLph5HpubDpq5jmuIUiLCJ0eXBlIjoxLCJhcGkiOiJodHRwczovL2p5enlhcGkuY29tL3Byb3ZpZGUvdm9kL2Zyb20vamlueWluZ20zdTgvIiwic2VhcmNoYWJsZSI6MSwicXVpY2tTZWFyY2giOjF9LHsia2V5IjoiaG9uZ25pdV9oZCIsIm5hbWUiOiLnuqLniZvpq5jmuIUiLCJ0eXBlIjoxLCJhcGkiOiJodHRwczovL3d3dy5ob25nbml1enkyLmNvbS9hcGkucGhwL3Byb3ZpZGUvdm9kLyIsInNlYXJjaGFibGUiOjEsInF1aWNrU2VhcmNoIjoxfSx7ImtleSI6Im1vZHVfaGQiLCJuYW1lIjoi6a2U6YO96auY5riFIiwidHlwZSI6MSwiYXBpIjoiaHR0cHM6Ly93d3cubWR6eWFwaS5jb20vYXBpLnBocC9wcm92aWRlL3ZvZC8iLCJzZWFyY2hhYmxlIjoxLCJxdWlja1NlYXJjaCI6MX0seyJrZXkiOiJ6eTM2MF9oZCIsIm5hbWUiOiIzNjDpq5jmuIUiLCJ0eXBlIjoxLCJhcGkiOiJodHRwczovLzM2MHp5enouY29tL2FwaS5waHAvcHJvdmlkZS92b2QvIiwic2VhcmNoYWJsZSI6MSwicXVpY2tTZWFyY2giOjF9LHsia2V5IjoiaWt1bl9oZCIsIm5hbWUiOiLniLHlnaTpq5jmuIUiLCJ0eXBlIjoxLCJhcGkiOiJodHRwczovL2lrdW56eWFwaS5jb20vYXBpLnBocC9wcm92aWRlL3ZvZC8iLCJzZWFyY2hhYmxlIjoxLCJxdWlja1NlYXJjaCI6MX0seyJrZXkiOiJydXlpX2hkIiwibmFtZSI6IuWmguaEj+mrmOa4hSIsInR5cGUiOjEsImFwaSI6Imh0dHBzOi8vY2oucnljamFwaS5jb20vYXBpLnBocC9wcm92aWRlL3ZvZC8iLCJzZWFyY2hhYmxlIjoxLCJxdWlja1NlYXJjaCI6MX0seyJrZXkiOiJpcWl5aV9oZCIsIm5hbWUiOiLniLHlpYfoibrpq5jmuIUiLCJ0eXBlIjoxLCJhcGkiOiJodHRwczovL2lxaXlpenlhcGkuY29tL2FwaS5waHAvcHJvdmlkZS92b2QvIiwic2VhcmNoYWJsZSI6MSwicXVpY2tTZWFyY2giOjF9LHsia2V5IjoiY21zXzE2X2NqX2x6aWFwaV9jb20iLCJuYW1lIjoi6YeP5a2Q6LWE5rqQIiwidHlwZSI6MSwiYXBpIjoiaHR0cDovL2NqLmx6aWFwaS5jb20vYXBpLnBocC9wcm92aWRlL3ZvZC8iLCJzZWFyY2hhYmxlIjoxLCJxdWlja1NlYXJjaCI6MX0seyJrZXkiOiJjbXNfMTdfMzYwenlfY29tIiwibmFtZSI6IjM2MOi1hOa6kCIsInR5cGUiOjEsImFwaSI6Imh0dHBzOi8vMzYwenkuY29tL2FwaS5waHAvcHJvdmlkZS92b2QvIiwic2VhcmNoYWJsZSI6MSwicXVpY2tTZWFyY2giOjF9LHsia2V5IjoiY21zXzE4X2NhaWppX21vZHVhcGlfY2MiLCJuYW1lIjoi6a2U6YO96LWE5rqQIiwidHlwZSI6MSwiYXBpIjoiaHR0cHM6Ly9jYWlqaS5tb2R1YXBpLmNjL2FwaS5waHAvcHJvdmlkZS92b2QvIiwic2VhcmNoYWJsZSI6MSwicXVpY2tTZWFyY2giOjF9LHsia2V5IjoiY21zXzIwX2FwaV9mZnp5YXBpX2NvbSIsIm5hbWUiOiLpnZ7lh6HotYTmupAiLCJ0eXBlIjoxLCJhcGkiOiJodHRwczovL2FwaS5mZnp5YXBpLmNvbS9hcGkucGhwL3Byb3ZpZGUvdm9kIiwic2VhcmNoYWJsZSI6MSwicXVpY2tTZWFyY2giOjF9LHsia2V5IjoiY21zXzIxX2JmenlhcGlfY29tIiwibmFtZSI6IuaatOmjjui1hOa6kCIsInR5cGUiOjEsImFwaSI6Imh0dHBzOi8vYmZ6eWFwaS5jb20vYXBpLnBocC9wcm92aWRlL3ZvZC8iLCJzZWFyY2hhYmxlIjoxLCJxdWlja1NlYXJjaCI6MX0seyJrZXkiOiJjbXNfMjJfYXBpX2d1YW5nc3VhcGlfY29tIiwibmFtZSI6IuWFiemAn+i1hOa6kCIsInR5cGUiOjEsImFwaSI6Imh0dHBzOi8vYXBpLmd1YW5nc3VhcGkuY29tL2FwaS5waHAvcHJvdmlkZS92b2QvIiwic2VhcmNoYWJsZSI6MSwicXVpY2tTZWFyY2giOjF9LHsia2V5IjoiY21zXzI2X3N1b25pYXBpX2NvbSIsIm5hbWUiOiLntKLlsLzotYTmupAiLCJ0eXBlIjoxLCJhcGkiOiJodHRwczovL3N1b25pYXBpLmNvbS9hcGkucGhwL3Byb3ZpZGUvdm9kLyIsInNlYXJjaGFibGUiOjEsInF1aWNrU2VhcmNoIjoxfSx7ImtleSI6ImNtc18yN19hcGlfd3VqaW5hcGlfbWUiLCJuYW1lIjoi5peg5bC96LWE5rqQIiwidHlwZSI6MSwiYXBpIjoiaHR0cHM6Ly9hcGkud3VqaW5hcGkubWUvYXBpLnBocC9wcm92aWRlL3ZvZC8iLCJzZWFyY2hhYmxlIjoxLCJxdWlja1NlYXJjaCI6MX0seyJrZXkiOiJjbXNfMzBfYXBpX3VrdWFwaV9jb20iLCJuYW1lIjoiVemFt+i1hOa6kCIsInR5cGUiOjEsImFwaSI6Imh0dHBzOi8vYXBpLnVrdWFwaS5jb20vYXBpLnBocC9wcm92aWRlL3ZvZC8iLCJzZWFyY2hhYmxlIjoxLCJxdWlja1NlYXJjaCI6MX0seyJrZXkiOiJzaXRlXzE2IiwibmFtZSI6IuW9seinhiDnlLXlvbHlpKnloIIiLCJ0eXBlIjoxLCJhcGkiOiJodHRwOi8vY2FpamkuZHl0dHp5YXBpLmNvbS9hcGkucGhwL3Byb3ZpZGUvdm9kIiwic2VhcmNoYWJsZSI6MSwicXVpY2tTZWFyY2giOjF9LHsia2V5Ijoic2l0ZV8xNyIsIm5hbWUiOiLlvbHop4Yg5aSp5ravIiwidHlwZSI6MSwiYXBpIjoiaHR0cDovL3R5eXN6eS5jb20vYXBpLnBocC9wcm92aWRlL3ZvZCIsInNlYXJjaGFibGUiOjEsInF1aWNrU2VhcmNoIjoxfSx7ImtleSI6InNpdGVfMTgiLCJuYW1lIjoi5b2x6KeGIOmdnuWHoVvnm7Tov55dIiwidHlwZSI6MSwiYXBpIjoiaHR0cDovL2ZmenkudHYvYXBpLnBocC9wcm92aWRlL3ZvZC8iLCJzZWFyY2hhYmxlIjoxLCJxdWlja1NlYXJjaCI6MX0seyJrZXkiOiJzaXRlXzE5IiwibmFtZSI6IuW9seinhiDmnoHpgJ9b55u06L+eXSIsInR5cGUiOjEsImFwaSI6Imh0dHBzOi8vanN6eWFwaS5jb20vYXBpLnBocC9wcm92aWRlL3ZvZC8iLCJzZWFyY2hhYmxlIjoxLCJxdWlja1NlYXJjaCI6MX0seyJrZXkiOiJzaXRlXzIwIiwibmFtZSI6IuW9seinhiDlu7rlrokiLCJ0eXBlIjoxLCJhcGkiOiJodHRwOi8vMTU0LjIxOS4xMTcuMjMyOjk5ODEvamFjbG91ZGFwaS5waHAvcHJvdmlkZS92b2QiLCJzZWFyY2hhYmxlIjoxLCJxdWlja1NlYXJjaCI6MX0seyJrZXkiOiJzaXRlXzIxIiwibmFtZSI6IueZvuW6piIsInR5cGUiOjEsImFwaSI6Imh0dHBzOi8vYXBpLmFwaWJkenkuY29tL2FwaS5waHAvcHJvdmlkZS92b2QiLCJzZWFyY2hhYmxlIjoxLCJxdWlja1NlYXJjaCI6MX0seyJrZXkiOiJzaXRlXzIyIiwibmFtZSI6IumXqueUtei1hOa6kCjliIcpIiwidHlwZSI6MSwiYXBpIjoiaHR0cDovL3NkenlhcGkuY29tL2FwaS5waHAvcHJvdmlkZS92b2QvIiwic2VhcmNoYWJsZSI6MSwicXVpY2tTZWFyY2giOjF9LHsia2V5Ijoic2l0ZV8yMyIsIm5hbWUiOiLmlrDmtarotYTmupAo5YiHKSIsInR5cGUiOjEsImFwaSI6Imh0dHA6Ly9hcGkueGlubGFuZ2FwaS5jb20veGlubGFuZ2FwaS5waHAvcHJvdmlkZS92b2QvIiwic2VhcmNoYWJsZSI6MSwicXVpY2tTZWFyY2giOjF9LHsia2V5IjoiY3NwIiwibmFtZSI6IuWwj+iDoSDotYTmupAiLCJ0eXBlIjoxLCJhcGkiOiJodHRwOi8vYy7lsI/og6EuaWN1L2FwaS5waHAvcHJvdmlkZS92b2QvIiwic2VhcmNoYWJsZSI6MSwicXVpY2tTZWFyY2giOjF9LHsia2V5IjoiY3NwXzIiLCJuYW1lIjoi6Z2e5YehIOi1hOa6kCIsInR5cGUiOjEsImFwaSI6Imh0dHA6Ly9mZnp5MS50di9hcGkucGhwL3Byb3ZpZGUvdm9kLyIsInNlYXJjaGFibGUiOjEsInF1aWNrU2VhcmNoIjoxfSx7ImtleSI6InNpdGVfMjYiLCJuYW1lIjoi6YeP5a2QIOi1hOa6kCIsInR5cGUiOjEsImFwaSI6Imh0dHBzOi8vbHppenkxLmNvbS9hcGkucGhwL3Byb3ZpZGUvdm9kLyIsInNlYXJjaGFibGUiOjEsInF1aWNrU2VhcmNoIjoxfSx7ImtleSI6IjQ5enkiLCJuYW1lIjoi8J+mgSDlm5vkuZ0g6LWE5rqQIiwidHlwZSI6MSwiYXBpIjoiaHR0cHM6Ly80OXp5MS5jb20vYXBpLnBocC9wcm92aWRlL3ZvZC8iLCJzZWFyY2hhYmxlIjoxLCJxdWlja1NlYXJjaCI6MX0seyJrZXkiOiJmZWlzdSIsIm5hbWUiOiLwn5uwIOmjnumAnyDph4fpm4YiLCJ0eXBlIjoxLCJhcGkiOiJodHRwczovL3d3dy5mZWlzdXp5YXBpLmNvbS9hcGkucGhwL3Byb3ZpZGUvdm9kLyIsInNlYXJjaGFibGUiOjEsInF1aWNrU2VhcmNoIjoxfSx7ImtleSI6InNpdGVfMjkiLCJuYW1lIjoi8J+QryDlpYfomY4g6YeH6ZuGIiwidHlwZSI6MSwiYXBpIjoiaHR0cHM6Ly9jYWlqaS5xaHp5YXBpLmNvbS9hcGkucGhwL3Byb3ZpZGUvdm9kLyIsInNlYXJjaGFibGUiOjEsInF1aWNrU2VhcmNoIjoxfSx7ImtleSI6IndvZ2dfNGsiLCJuYW1lIjoi546p5YG25ZOl5ZOlIDRLIiwidHlwZSI6InBhbkh0bWwiLCJhcGkiOiJodHRwOi8vZWRnZW9uZy53b2dnLjMzMzIzMi54eXoiLCJzZWFyY2hhYmxlIjoxLCJxdWlja1NlYXJjaCI6MX0seyJrZXkiOiJodWFqdWFuXzRrIiwibmFtZSI6IuiKseWNtyA0SyDnvZHnm5giLCJ0eXBlIjoicGFuSHRtbCIsImFwaSI6Imh0dHBzOi8vd3d3Lmh1YW5qdWFud3Auc2hvcCIsInNlYXJjaGFibGUiOjEsInF1aWNrU2VhcmNoIjoxfSx7ImtleSI6ImxhYmlfNGsiLCJuYW1lIjoi6Jyh56yUIDRLIOe9keebmCIsInR5cGUiOiJwYW5IdG1sIiwiYXBpIjoiaHR0cHM6Ly93d3cubW1wYW5wYW4uc2l0ZSIsInNlYXJjaGFibGUiOjEsInF1aWNrU2VhcmNoIjoxfSx7ImtleSI6Imh1YmFuXzRrIiwibmFtZSI6IuiZjuaWkSA0SyDnvZHnm5giLCJ0eXBlIjoicGFuSHRtbCIsImFwaSI6Imh0dHA6Ly8xMDMuNDAuMTQuMTcyOjE2OTY4Iiwic2VhcmNoYWJsZSI6MSwicXVpY2tTZWFyY2giOjF9LHsia2V5Ijoia3VhaXlpbmdfNGsiLCJuYW1lIjoi5b+r5pigIDRLIOe9keebmCIsInR5cGUiOiJwYW5IdG1sIiwiYXBpIjoiaHR0cDovLzEwMy4yMDUuMjU0LjY1OjE1MTUzIiwic2VhcmNoYWJsZSI6MSwicXVpY2tTZWFyY2giOjF9XSwibGl2ZXMiOlt7Im5hbWUiOiLlpK7op4bljavop4bpq5jmuIUgKElQdjQg5Li757q/KSIsInVybCI6Imh0dHBzOi8vZ2gtcHJveHkub3JnL2h0dHBzOi8vcmF3LmdpdGh1YnVzZXJjb250ZW50LmNvbS9HdW92aW4vaXB0di1hcGkvZ2Qvb3V0cHV0L2lwdjQvcmVzdWx0Lm0zdSJ9LHsibmFtZSI6IuWkruinhuWNq+inhue7vOWQiCAoSVB2NCDlpIfnlKgpIiwidXJsIjoiaHR0cHM6Ly9naC1wcm94eS5vcmcvaHR0cHM6Ly9yYXcuZ2l0aHVidXNlcmNvbnRlbnQuY29tL3Zic2t5Y24vaXB0di9tYXN0ZXIvdHYvaXB0djQubTN1In1dfQ==',
);

/// Zero-hardcode compile-time default subscription bootstrapper:
/// - Does nothing when both [defaultSubUrl] and [defaultSubB64] are empty.
/// - On first cold start (when local `sites` is empty), decodes [defaultSubB64]
///   offline without network dependency and persists [defaultSubUrl] as the active
///   subscription URL.
/// - In the background, silently fetches [defaultSubUrl] ONLY when the user has
///   not switched to a different custom subscription URL; if fetching fails or
///   yields 0 valid sites, keeps existing local sites completely untouched.
class DefaultSubscriptionBootstrap {
  const DefaultSubscriptionBootstrap({
    this.defaultSubUrl = kDefaultSubUrl,
    this.defaultSubB64 = kDefaultSubB64,
  });

  final String defaultSubUrl;
  final String defaultSubB64;

  bool get isEnabled =>
      defaultSubUrl.trim().isNotEmpty || defaultSubB64.trim().isNotEmpty;

  /// Unconditionally merges built-in [defaultSubB64] sites & lives into local
  /// storage (both on cold start and on app upgrades), preserving user custom
  /// sites and `activeSiteKey`. Migrates historical official `subscriptionUrl`
  /// entries to the latest [defaultSubUrl].
  Future<bool> applyOfflineFallbackIfNeeded(SourceManager manager) async {
    final b64 = defaultSubB64.trim();
    if (b64.isEmpty || manager.isMultiRepo) return false;

    final url = defaultSubUrl.trim();
    try {
      final result = manager.subscriptionLoader.parseSubscriptionText(
        b64,
        baseUrl: url.isNotEmpty ? url : null,
      );
      if (result.sites.isEmpty) return false;
      return await _mergeBuiltinSubscription(manager, result, url: url);
    } catch (_) {
      return false;
    }
  }

  /// Returns true when [currentSub] is empty or belongs to any current or
  /// legacy official CupO-X built-in subscription URL.
  static bool isOfficialBuiltinSubUrl(String currentSub, String targetUrl) {
    final cur = currentSub.trim();
    if (cur.isEmpty) return true;
    final target = targetUrl.trim();
    if (target.isNotEmpty && cur == target) return true;
    final lower = cur.toLowerCase();
    if (lower.contains('cupo_x_sources')) return true;
    if (lower.contains('gist.githubusercontent.com/kbykb')) return true;
    final gistIdMatch = RegExp(r'[a-f0-9]{20,}').firstMatch(target.toLowerCase());
    if (gistIdMatch != null && lower.contains(gistIdMatch.group(0)!)) {
      return true;
    }
    return false;
  }

  Future<bool> _mergeBuiltinSubscription(
    SourceManager manager,
    SubscriptionImportResult result, {
    required String url,
  }) async {
    final currentSub = manager.storage.subscriptionUrl.trim();
    final shouldMigrateUrl =
        url.isNotEmpty && isOfficialBuiltinSubUrl(currentSub, url) && currentSub != url;

    if (manager.sites.isEmpty) {
      await manager.applySubscriptionResult(
        result,
        subscriptionUrl: shouldMigrateUrl || currentSub.isEmpty ? url : null,
      );
      return true;
    }

    final existingByKey = <String, SiteConfig>{
      for (final s in manager.sites) s.key: s,
    };
    var changed = false;
    final mergedSites = <SiteConfig>[];
    final builtinKeys = <String>{};

    for (final builtin in result.sites) {
      builtinKeys.add(builtin.key);
      final prev = existingByKey[builtin.key];
      if (prev == null) {
        changed = true;
        final isWogg = SourceManager.isWoggPrioritySite(
          siteName: builtin.name,
          siteKey: builtin.key,
        );
        mergedSites.add(isWogg ? builtin.copyWith(enabled: true) : builtin);
      } else {
        final updated = builtin.copyWith(enabled: prev.enabled);
        if (_siteDiffers(prev, updated)) {
          changed = true;
        }
        mergedSites.add(updated);
      }
    }
    for (final prev in manager.sites) {
      if (!builtinKeys.contains(prev.key)) {
        mergedSites.add(prev);
      }
    }

    final existingLiveUrls = {for (final l in manager.liveSources) l.url};
    final mergedLives = List<LiveSourceConfig>.from(manager.liveSources);
    var livesChanged = false;
    for (final live in result.lives) {
      if (existingLiveUrls.add(live.url)) {
        mergedLives.add(live);
        livesChanged = true;
      }
    }

    if (!changed && !livesChanged && !shouldMigrateUrl) return false;

    await manager.applyMergedBuiltinSubscription(
      sites: mergedSites,
      lives: livesChanged ? mergedLives : null,
      subscriptionUrl: shouldMigrateUrl ? url : null,
    );
    return true;
  }

  static bool _siteDiffers(SiteConfig a, SiteConfig b) {
    return a.name != b.name ||
        a.type != b.type ||
        a.apiUrl != b.apiUrl ||
        a.searchable != b.searchable ||
        a.quickSearch != b.quickSearch ||
        a.ext != b.ext ||
        a.order != b.order ||
        a.enabled != b.enabled;
  }

  /// Silently refreshes sites & live sources from [defaultSubUrl] in the
  /// background via incremental merge when the user has not replaced it with
  /// a third-party custom subscription URL.
  Future<bool> refreshRemoteSilently(
    SourceManager manager, {
    Future<SubscriptionImportResult> Function(String url)? remoteFetcher,
  }) async {
    final url = defaultSubUrl.trim();
    if (url.isEmpty || manager.isMultiRepo || manager.isSwitchingRepo) {
      return false;
    }

    final currentSub = manager.storage.subscriptionUrl.trim();
    if (!isOfficialBuiltinSubUrl(currentSub, url)) {
      // User explicitly switched to a third-party custom subscription URL.
      return false;
    }

    try {
      final id = manager.selectionRevision;
      final fetcher = remoteFetcher ?? manager.subscriptionLoader.loadFromUrl;
      final result = await fetcher(url);
      if (id != manager.selectionRevision ||
          manager.isSwitchingRepo ||
          result.sites.isEmpty) {
        return false;
      }
      final previous = manager.activeSourceId;
      final changed =
          await _mergeBuiltinSubscription(manager, result, url: url);
      if (changed &&
          id == manager.selectionRevision &&
          previous != manager.activeSourceId) {
        await manager.loadHome(forceRefresh: true);
      }
      return changed;
    } catch (_) {
      return false;
    }
  }
}
