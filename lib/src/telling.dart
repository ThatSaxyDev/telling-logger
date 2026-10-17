import 'dart:async';
import 'dart:convert';
import 'dart:io' show gzip, Platform;
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'models/log_event.dart';
import 'models/device_metadata.dart';
import 'package:telling_logger/src/models/version_check_result.dart';
import 'package:telling_logger/src/version_check.dart';
import 'models/session.dart';
import 'device_info_collector.dart';
import 'rate_limiter.dart';
import 'screen_tracker.dart';
import 'go_router_screen_tracker.dart';
import 'utils/stack_trace_parser.dart';
// import 'performance_tracker.dart';

class Telling {
  static final Telling _instance = Telling._internal();
  static Telling get instance => _instance;

  String? _apiKey;
  static const String _serverUrl = 'https://telling-api.kiishi.space/api/v1';
  bool _initialized = false;
  DeviceMetadata? _deviceMetadata;
  static const String _storageKey = 'telling_logs_buffer';
  static const String _firstOpenKey = 'telling_first_open';
  static const String _lastAppVersionKey = 'telling_last_app_version';
  static const String _updateSnoozedUntilKey = 'telling_update_snoozed_until';
  static const String _snoozedMinVersionKey = 'telling_snoozed_min_version';
  bool _enableDebugLogs = false;

  // User context
  String? _userId;
  String? _userName;
  String? _userEmail;

  // User properties for segmentation
  final Map<String, dynamic> _userProperties = {};

  // Simple buffer to avoid spamming network
  final List<LogEvent> _buffer = [];
  Timer? _flushTimer;
  Timer? _cleanupTimer;

  // Rate limiter
  final LogRateLimiter _rateLimiter = LogRateLimiter();

  // Session tracking
  Session? _currentSession;

  // Screen tracking
  ScreenTracker? _screenTracker;
  GoRouterScreenTracker? _goRouterScreenTracker;
  DateTime? _screenStartTime;
  String? _currentScreen;

  // Breadcrumbs for debugging context
  final List<Map<String, dynamic>> _breadcrumbs = [];
  static const int _maxBreadcrumbs = 20;

  // Performance tracking
  // PerformanceTracker? _performanceTracker;

  Telling._internal();

  // Retry tracking for failed flushes
  int _consecutiveFailures = 0;
  static const int _maxConsecutiveFailures = 5;
  bool _permanentFailure = false;
  DateTime? _nextRetryTime;

  // Buffer limits
  static const int _maxBufferSize = 500;
  static const int _bufferTrimSize = 400; // Trim to this when max reached
  static const int _batchFlushSize = 20; // Flush when buffer hits this size

  /// Initialize the Telling SDK
  Future<void> init(
    String apiKey, {
    String? userId,
    String? userName,
    String? userEmail,
    bool? enableDebugLogs,
    // bool enablePerformanceTracking = false,
  }) async {
    _apiKey = apiKey;
    _userId = userId;
    _userName = userName;
    _userEmail = userEmail;
    _enableDebugLogs = enableDebugLogs ?? kDebugMode;

    _initialized = true;

    // Performance tracking - Disabled for MVP, uncomment when scaling
    // if (enablePerformanceTracking) {
    //   _performanceTracker = PerformanceTracker((metric, data) {
    //     log(
    //       metric,
    //       type: LogType.performance,
    //       metadata: data,
    //     );
    //   });
    //   _performanceTracker!.start();
    // }

    // Collect device metadata
    _deviceMetadata = await DeviceInfoCollector.collect();

    // Track lifecycle events
    await _trackLifecycleEvents();

    // Start new session
    _startNewSession();

    // Load persisted logs
    await _loadPersistedLogs();

    _startFlushTimer();

    // Setup app lifecycle listeners
    _setupAppLifecycleListeners();

    if (_enableDebugLogs) {
      print('Telling SDK Initialized');
    }
  }

  /// Check if the app version meets the minimum requirements defined in the dashboard.
  ///
  /// Returns a [VersionCheckResult] indicating if an update is required.
  Future<VersionCheckResult> checkVersion() async {
    if (!_initialized || _apiKey == null) {
      if (_enableDebugLogs) print('Telling SDK not initialized');
      return VersionCheckResult.noUpdateRequired;
    }

    final currentVersion = _deviceMetadata?.appVersion;
    final currentBuild = _deviceMetadata?.appBuildNumber;
    if (currentVersion == null) {
      return VersionCheckResult.noUpdateRequired;
    }

    try {
      final platform = Platform.isIOS
          ? 'ios'
          : Platform.isAndroid
          ? 'android'
          : 'unknown';

      if (platform == 'unknown') {
        return VersionCheckResult.noUpdateRequired;
      }

      final result = await fetchVersionCheck(
        serverUrl: _serverUrl,
        platform: platform,
        version: currentVersion,
        build: currentBuild,
        apiKey: _apiKey!,
        get: (uri, headers) async {
          final response = await http.get(uri, headers: headers);
          return response.statusCode == 200
              ? jsonDecode(response.body) as Map<String, dynamic>
              : null;
        },
      );
      final requiresUpdate = result.requiresUpdate;
      final isRequired = result.isRequired;
      final minVersion = result.minVersion;
      final updateTarget = result.snoozeTarget;

      // For non-compulsory updates, check if user has snoozed this version
      if (requiresUpdate && !isRequired && updateTarget != null) {
        final isSnoozed = await _isUpdateSnoozed(result);
        if (isSnoozed) {
          if (_enableDebugLogs) {
            print('Telling: Update snoozed for min version $minVersion');
          }
          // Log version check with snoozed status
          log(
            'update_check_completed',
            level: LogLevel.info,
            type: LogType.analytics,
            metadata: {
              'requires_update': true,
              'is_required': false,
              'min_version': minVersion,
              'current_version': currentVersion,
              'current_build': currentBuild,
              'min_build': result.minBuild,
              'target': updateTarget,
              'decision_source': result.decisionSource,
              'is_snoozed': true,
            },
          );
          return VersionCheckResult.noUpdateRequired;
        }
      }

      // Log version check completion
      log(
        'update_check_completed',
        level: LogLevel.info,
        type: LogType.analytics,
        metadata: {
          'requires_update': result.requiresUpdate,
          'is_required': result.isRequired,
          'min_version': result.minVersion,
          'current_version': currentVersion,
          'current_build': currentBuild,
          'min_build': result.minBuild,
          'target': updateTarget,
          'decision_source': result.decisionSource,
          'is_snoozed': false,
        },
      );

      // If update is required, log that user will be prompted
      if (result.requiresUpdate) {
        log(
          'update_prompted',
          level: LogLevel.info,
          type: LogType.analytics,
          metadata: {
            'is_required': result.isRequired,
            'min_version': result.minVersion,
            'current_version': currentVersion,
            'current_build': currentBuild,
            'min_build': result.minBuild,
            'target': updateTarget,
            'decision_source': result.decisionSource,
          },
        );
      }

      return result;
    } catch (e) {
      if (_enableDebugLogs) {
        print('Error checking version: $e');
      }
      return VersionCheckResult.noUpdateRequired;
    }
  }

  /// Check snoozes against the exact target, including a triggering build.
  Future<bool> _isUpdateSnoozed(VersionCheckResult result) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return isUpdateSnoozed(
        result: result,
        storedTarget: prefs.getString(_snoozedMinVersionKey),
        storedUntil: prefs.getString(_updateSnoozedUntilKey),
      );
    } catch (e) {
      if (_enableDebugLogs) {
        print('Telling: Error checking snooze state: $e');
      }
      return false;
    }
  }

  /// Snooze the update prompt for the specified number of days.
  ///
  /// Call this when the user taps "Later" or "Skip" on a non-compulsory update.
  /// Pass [target] from VersionCheckResult.snoozeTarget to scope the snooze
  /// to both version and build. [minVersion] remains supported for older clients.
  ///
  /// Example:
  /// ```dart
  /// final result = await Telling.instance.checkVersion();
  /// if (result.requiresUpdate && !result.isRequired) {
  ///   final skipped = await showSkippableUpdateDialog();
  ///   if (skipped && result.minVersion != null) {
  ///     await Telling.instance.snoozeUpdate(days: 2, minVersion: result.minVersion!, target: result.snoozeTarget);
  ///   }
  /// }
  /// ```
  Future<void> snoozeUpdate({
    required int days,
    required String minVersion,
    String? target,
  }) async {
    // 0 or negative days = no snooze, prompt every time
    if (days <= 0) {
      if (_enableDebugLogs) {
        print(
          'Telling: Snooze days is 0, not snoozing (will prompt every time)',
        );
      }
      return;
    }

    // Clamp to max 3 days
    final clampedDays = days.clamp(1, 3);

    final prefs = await SharedPreferences.getInstance();
    final snoozedUntil = DateTime.now().add(Duration(days: clampedDays));
    await prefs.setString(
      _updateSnoozedUntilKey,
      snoozedUntil.toIso8601String(),
    );
    await prefs.setString(_snoozedMinVersionKey, target ?? minVersion);

    // Log the snooze event
    log(
      'update_snoozed',
      level: LogLevel.info,
      type: LogType.analytics,
      metadata: {
        'snooze_days': clampedDays,
        'min_version': minVersion,
        'current_version': _deviceMetadata?.appVersion,
        'current_build': _deviceMetadata?.appBuildNumber,
        'target': target ?? minVersion,
      },
    );

    if (_enableDebugLogs) {
      print(
        'Telling: Update snoozed until $snoozedUntil for min version $minVersion',
      );
    }
  }

  /// Call this when the user accepts an update prompt and you're about to
  /// redirect them to the app store.
  ///
  /// This logs the `update_accepted` analytics event before opening the store.
  /// Call this right before launching the store URL to ensure the event is
  /// captured before the user leaves the app.
  ///
  /// Example:
  /// ```dart
  /// if (shouldUpdate == true) {
  ///   await Telling.instance.acceptUpdate(minVersion: result.minVersion, target: result.snoozeTarget);
  ///   launchUrl(Uri.parse(result.storeUrl!));
  /// }
  /// ```
  Future<void> acceptUpdate({String? minVersion, String? target}) async {
    log(
      'update_accepted',
      level: LogLevel.info,
      type: LogType.analytics,
      metadata: {
        'min_version': minVersion,
        'current_version': _deviceMetadata?.appVersion,
        'current_build': _deviceMetadata?.appBuildNumber,
        'target': target ?? minVersion,
      },
    );

    // Flush immediately to ensure event is sent before user leaves the app
    await _flush();
  }

  /// Track first_open, app_update, and app_open lifecycle events
  Future<void> _trackLifecycleEvents() async {
    final prefs = await SharedPreferences.getInstance();

    // Check for first open (new install)
    final hasOpenedBefore = prefs.getBool(_firstOpenKey) ?? false;
    if (!hasOpenedBefore) {
      log(
        'first_open',
        level: LogLevel.info,
        type: LogType.analytics,
        metadata: {
          'app_version': _deviceMetadata?.appVersion,
          'install_time': DateTime.now().toUtc().toIso8601String(),
        },
      );
      await prefs.setBool(_firstOpenKey, true);
    }

    // Check for app update (version change)
    final lastVersion = prefs.getString(_lastAppVersionKey);
    final currentVersion = _deviceMetadata?.appVersion;
    if (lastVersion != null &&
        currentVersion != null &&
        lastVersion != currentVersion) {
      log(
        'app_update',
        level: LogLevel.info,
        type: LogType.analytics,
        metadata: {
          'previous_version': lastVersion,
          'current_version': currentVersion,
        },
      );
    }
    if (currentVersion != null) {
      await prefs.setString(_lastAppVersionKey, currentVersion);
    }

    // Always log app_open
    log(
      'app_open',
      level: LogLevel.info,
      type: LogType.analytics,
      metadata: {'app_version': _deviceMetadata?.appVersion},
    );
  }

  /// Enable automatic crash reporting
  void enableCrashReporting() {
    if (!_initialized) {
      if (_enableDebugLogs) {
        print(
          'Telling SDK not initialized. Call Telling.instance.init() first.',
        );
      }
      return;
    }

    // Catch Flutter framework errors
    FlutterError.onError = (details) {
      if (_enableDebugLogs) {
        print('Telling: CAUGHT FLUTTER ERROR: ${details.exception}');
      }

      // Determine severity based on error type
      final errorString = details.exception.toString().toLowerCase();
      final isRenderIssue =
          errorString.contains('overflow') ||
          errorString.contains('renderflex') ||
          errorString.contains('renderbox') ||
          errorString.contains('disposed') ||
          errorString.contains('trying to render');

      final isLayoutIssue =
          errorString.contains('constraints') ||
          errorString.contains('size') ||
          errorString.contains('layout');

      // Framework/render issues are warnings, actual crashes are fatal
      final level = (isRenderIssue || isLayoutIssue)
          ? LogLevel.warning
          : LogLevel.fatal;
      final type = (isRenderIssue || isLayoutIssue)
          ? LogType.general
          : LogType.crash;

      log(
        'Flutter Error: ${details.exception}',
        level: level,
        error: details.exception,
        stackTrace: details.stack,
        type: type,
      );

      // Still print to console in debug mode
      if (_enableDebugLogs) {
        FlutterError.dumpErrorToConsole(details);
      }
    };

    // Catch async errors
    PlatformDispatcher.instance.onError = (error, stack) {
      if (_enableDebugLogs) {
        print('Telling: CAUGHT PLATFORM ERROR: $error');
      }

      // Platform errors are usually fatal
      log(
        'Platform Error: $error',
        level: LogLevel.fatal,
        error: error,
        stackTrace: stack,
        type: LogType.crash,
      );
      return true;
    };

    if (_enableDebugLogs) {
      print('Telling: Crash reporting enabled');
    }
  }

  /// Capture and report an exception
  ///
  /// Use this to report exceptions that you've caught in try-catch blocks.
  /// This ensures handled exceptions are still tracked for debugging.
  ///
  /// Example:
  /// ```dart
  /// try {
  ///   await riskyOperation();
  /// } catch (e, stackTrace) {
  ///   Telling.instance.captureException(
  ///     error: e,
  ///     stackTrace: stackTrace,
  ///     context: 'checkout_flow',
  ///   );
  ///   // Handle the error gracefully...
  /// }
  /// ```
  void captureException({
    required Object error,
    StackTrace? stackTrace,
    String? context,
    Map<String, dynamic>? metadata,
  }) {
    final enrichedMetadata = <String, dynamic>{
      'exception_type': error.runtimeType.toString(),
      if (context != null) 'context': context,
      ...?metadata,
    };

    log(
      error.toString(),
      level: LogLevel.error,
      error: error,
      stackTrace: stackTrace,
      metadata: enrichedMetadata,
      type: LogType.crash,
    );
  }

  /// Track an analytics event
  void event(String name, {Map<String, dynamic>? properties}) {
    log(
      name,
      level: LogLevel.info,
      metadata: properties,
      type: LogType.analytics,
    );
  }

  /// Track a funnel step
  ///
  /// **IMPORTANT:** For accurate funnel analysis, call `setUser()` BEFORE tracking
  /// any funnel steps. If you call `setUser()` mid-funnel, the backend will see
  /// steps before and after as belonging to different users, breaking the funnel.
  ///
  /// Usage:
  /// ```dart
  /// // 1. Set user first (even for anonymous users, use a temp ID)
  /// Telling.instance.setUser(userId: 'user123');
  ///
  /// // 2. Then track funnel steps
  /// Telling.instance.trackFunnel(
  ///   funnelName: 'onboarding',
  ///   stepName: 'email_entered',
  ///   step: 1,
  /// );
  /// ```
  void trackFunnel({
    required String funnelName,
    required String stepName,
    int? step,
    Map<String, dynamic>? properties,
  }) {
    log(
      'Funnel: $funnelName - $stepName',
      level: LogLevel.info,
      type: LogType.analytics,
      metadata: {
        'funnel_name': funnelName,
        'funnel_step_name': stepName,
        if (step != null) 'funnel_step_number': step,
        ...?properties,
      },
    );
  }

  /// Set user context (call after user logs in)
  void setUser({required String userId, String? userName, String? userEmail}) {
    if (!_initialized) {
      if (_enableDebugLogs) {
        print(
          'Telling SDK not initialized. Call Telling.instance.init() first.',
        );
      }
      return;
    }

    _userId = userId;
    _userName = userName;
    _userEmail = userEmail;

    // Start a new session with the updated user context
    _endSession();
    _startNewSession();

    if (_enableDebugLogs) {
      print('Telling: User context updated - $userId');
    }

    // Log the user identification event
    log(
      'User identified',
      level: LogLevel.info,
      type: LogType.analytics,
      metadata: {
        'userId': userId,
        if (userName != null) 'userName': userName,
        if (userEmail != null) 'userEmail': userEmail,
      },
    );
  }

  /// Clear user context (call after user logs out)
  void clearUser() {
    if (!_initialized) {
      if (_enableDebugLogs) {
        print(
          'Telling SDK not initialized. Call Telling.instance.init() first.',
        );
      }
      return;
    }

    if (_enableDebugLogs) {
      print('Telling: User context cleared');
    }

    // Log the logout event before clearing
    log('User logged out', level: LogLevel.info, type: LogType.analytics);

    _userId = null;
    _userName = null;
    _userEmail = null;

    // Start a new anonymous session
    _endSession();
    _startNewSession();
  }

  /// Set a single user property
  void setUserProperty({required String key, required dynamic value}) {
    _userProperties[key] = value;

    // Log property change
    log(
      'User property set',
      type: LogType.analytics,
      metadata: {'property_key': key, 'property_value': value},
    );
  }

  /// Set multiple user properties at once
  void setUserProperties(Map<String, dynamic> properties) {
    _userProperties.addAll(properties);

    // Log property change
    log(
      'User properties set',
      type: LogType.analytics,
      metadata: {'properties': properties},
    );
  }

  /// Get a user property value
  dynamic getUserProperty(String key) {
    return _userProperties[key];
  }

  /// Clear a specific user property
  void clearUserProperty(String key) {
    _userProperties.remove(key);
  }

  /// Clear all user properties
  void clearUserProperties() {
    _userProperties.clear();
  }

  /// Internal: Add a breadcrumb for debugging context (called automatically)
  void _addBreadcrumb(String message, {Map<String, dynamic>? metadata}) {
    if (!_initialized) return;

    final breadcrumb = <String, dynamic>{
      'message': message,
      'timestamp': DateTime.now().toUtc().toIso8601String(),
      if (metadata != null) ...metadata,
    };

    _breadcrumbs.add(breadcrumb);

    // Maintain circular buffer - remove oldest when exceeding max
    if (_breadcrumbs.length > _maxBreadcrumbs) {
      _breadcrumbs.removeAt(0);
    }
  }

  /// Clear all breadcrumbs (called on new session)
  void _clearBreadcrumbs() {
    _breadcrumbs.clear();
  }

  /// Get the screen tracker for use with Navigator
  RouteObserver<PageRoute> get screenTracker {
    _screenTracker ??= ScreenTracker(onScreenView: _handleScreenView);
    return _screenTracker!;
  }

  /// Get the go_router compatible screen tracker
  NavigatorObserver get goRouterScreenTracker {
    _goRouterScreenTracker ??= GoRouterScreenTracker(
      onScreenView: _handleScreenView,
    );
    return _goRouterScreenTracker!;
  }

  /// Handle screen view events
  void _handleScreenView(String screenName, String? previousScreen) {
    final now = DateTime.now();

    // Track time spent on previous screen
    if (_currentScreen != null && _screenStartTime != null) {
      final timeSpent = now.difference(_screenStartTime!);
      log(
        'Screen view ended: $_currentScreen',
        level: LogLevel.info,
        type: LogType.analytics,
        metadata: {
          'screen': _currentScreen,
          'timeSpent': timeSpent.inSeconds,
          'nextScreen': screenName,
        },
      );
    }

    // Track new screen view
    _currentScreen = screenName;
    _screenStartTime = now;

    if (_enableDebugLogs) {
      print(
        'Telling: Screen view - $screenName${previousScreen != null ? " (from $previousScreen)" : ""}',
      );
    }

    log(
      'Screen view: $screenName',
      level: LogLevel.info,
      type: LogType.analytics,
      metadata: {
        'screen': screenName,
        if (previousScreen != null) 'previousScreen': previousScreen,
      },
    );
  }

  /// Log a message
  void log(
    String message, {
    LogLevel level = LogLevel.info,
    Object? error,
    StackTrace? stackTrace,
    Map<String, dynamic>? metadata,
    LogType type = LogType.general,
  }) {
    if (!_initialized) {
      if (_enableDebugLogs) {
        print(
          'Telling SDK not initialized. Call Telling.instance.init() first.',
        );
      }
      return;
    }

    // Build metadata with breadcrumbs for all logs (activity trail context)
    final enrichedMetadata = <String, dynamic>{
      ...?metadata,
      if (_breadcrumbs.isNotEmpty)
        'breadcrumbs': List<Map<String, dynamic>>.from(_breadcrumbs),
    };

    // Parse stack trace into structured elements
    final rawStackTrace =
        stackTrace?.toString() ??
        (error is Error ? error.stackTrace?.toString() : null);

    List<Map<String, String>>? parsedElements;
    if (rawStackTrace != null && rawStackTrace.isNotEmpty) {
      try {
        final frames = parseStackTrace(
          stackTrace ??
              (error is Error ? error.stackTrace! : StackTrace.current),
        );
        if (frames.isNotEmpty) {
          parsedElements = stackFramesToJson(frames);
        }
      } catch (e) {
        // Parsing failed, continue without structured elements
        if (_enableDebugLogs) {
          print('Telling: Failed to parse stack trace: $e');
        }
      }
    }

    final event = LogEvent(
      type: type,
      level: level,
      message: message,
      timestamp: DateTime.now().toUtc(),
      stackTrace: rawStackTrace,
      stackTraceElements: parsedElements,
      metadata: enrichedMetadata.isNotEmpty ? enrichedMetadata : null,
      deviceMetadata: _deviceMetadata,
      userId: _userId,
      userName: _userName,
      userEmail: _userEmail,
      sessionId: _currentSession?.sessionId,
    );

    // Check rate limiter
    if (!_rateLimiter.shouldSendLog(event)) {
      if (_enableDebugLogs) {
        print('Telling: Rate limited log (${event.level}/${event.type})');
      }
      return; // Drop rate-limited log
    }

    // Enforce buffer size limit - drop oldest logs if full
    if (_buffer.length >= _maxBufferSize) {
      final dropCount = _buffer.length - _bufferTrimSize;
      _buffer.removeRange(0, dropCount);
      if (_enableDebugLogs) {
        print('Telling: Buffer full, dropped $dropCount oldest logs');
      }
    }

    _buffer.add(event);
    _rateLimiter.markLogSent(event);
    _persistLogs(); // Save to disk immediately

    // Auto-add breadcrumb for analytics events (captures user activity trail)
    if (type == LogType.analytics) {
      _addBreadcrumb(message, metadata: metadata);
    }

    // Flush immediately on error or when batch size reached
    if (level == LogLevel.error || _buffer.length >= _batchFlushSize) {
      _flush();
    }
  }

  void _startFlushTimer() {
    _flushTimer?.cancel();
    _flushTimer = Timer.periodic(const Duration(seconds: 5), (_) => _flush());

    // Periodic cleanup for rate limiter
    _cleanupTimer?.cancel();
    _cleanupTimer = Timer.periodic(const Duration(minutes: 2), (_) {
      _rateLimiter.cleanup();
    });
  }

  Future<void> _flush() async {
    if (_buffer.isEmpty) return;

    // Skip if we've hit permanent failure (e.g., bad API key)
    if (_permanentFailure) {
      if (_enableDebugLogs) {
        print(
          'Telling: Skipping flush due to permanent failure (check API key)',
        );
      }
      return;
    }

    // Check if we should wait before retrying (exponential backoff)
    if (_nextRetryTime != null && DateTime.now().isBefore(_nextRetryTime!)) {
      if (_enableDebugLogs) {
        final waitSeconds = _nextRetryTime!
            .difference(DateTime.now())
            .inSeconds;
        print('Telling: Waiting ${waitSeconds}s before retry (backoff)');
      }
      return;
    }

    // Deduplicate buffer by hash before sending
    final uniqueLogs = <String, LogEvent>{};
    for (var log in _buffer) {
      final hash = '${log.message}_${log.level}_${log.stackTrace ?? ""}'
          .hashCode
          .toString();
      uniqueLogs[hash] = log; // Keeps last occurrence
    }

    final eventsToSend = uniqueLogs.values.toList();
    _buffer.clear();

    if (kDebugMode && eventsToSend.length < _buffer.length) {
      if (_enableDebugLogs) {
        print(
          'Telling: Deduplicated buffer: ${_buffer.length} → ${eventsToSend.length} unique logs',
        );
      }
    }

    try {
      // Batch sending
      // if (kDebugMode) {
      //   print('Telling: Sending ${eventsToSend.length} logs to $_serverUrl/logs');
      // }

      final jsonPayload = jsonEncode(
        eventsToSend.map((e) => e.toJson()).toList(),
      );
      final jsonBytes = utf8.encode(jsonPayload);

      // Use gzip compression for payloads > 1KB to reduce network overhead
      final bool useCompression = jsonBytes.length > 1024;
      final List<int> body;
      final Map<String, String> headers = {
        'Content-Type': 'application/json',
        'x-api-key': _apiKey!,
      };

      if (useCompression) {
        body = gzip.encode(jsonBytes);
        headers['Content-Encoding'] = 'gzip';
        // Compression logging disabled for cleaner output
        // if (_enableDebugLogs) {
        //   final savings = ((1 - body.length / jsonBytes.length) * 100).toStringAsFixed(0);
        //   print('Telling: Compressed ${jsonBytes.length} → ${body.length} bytes ($savings% reduction)');
        // }
      } else {
        body = jsonBytes;
      }

      final response = await http.post(
        Uri.parse('$_serverUrl/logs'),
        headers: headers,
        body: body,
      );

      if (response.statusCode == 200) {
        // Success! Reset failure counter and backoff
        _consecutiveFailures = 0;
        _nextRetryTime = null;
        _persistLogs();
      } else if (response.statusCode == 403) {
        // Forbidden - likely invalid API key
        _consecutiveFailures++;

        if (_consecutiveFailures >= _maxConsecutiveFailures) {
          _permanentFailure = true;
          _buffer.clear(); // Don't retry
          _persistLogs();

          if (_enableDebugLogs) {
            print('━' * 60);
            print('🚨 Telling SDK: INVALID API KEY');
            print('━' * 60);
            print('Your API key is not recognized by the backend.');
            print('');
            print('To fix this:');
            print('1. Create a project in your Telling dashboard');
            print('2. Copy the project API key');
            print('3. Update Telling.instance.init() with the correct key');
            print('');
            print('Current API key: ${_apiKey!.substring(0, 8)}...');
            print('━' * 60);
          }
        } else {
          if (_enableDebugLogs) {
            print(
              'Telling: Invalid API key (attempt $_consecutiveFailures/$_maxConsecutiveFailures)',
            );
          }
          // Don't put back in buffer - discard on 403
          _buffer.clear();
          _persistLogs();
        }
      } else {
        // Other errors - retry with exponential backoff
        _consecutiveFailures++;
        _setBackoff();

        if (_consecutiveFailures >= _maxConsecutiveFailures) {
          if (_enableDebugLogs) {
            print(
              'Telling: Giving up after $_maxConsecutiveFailures failures. Status: ${response.statusCode}',
            );
          }
          _consecutiveFailures = 0;
          _nextRetryTime = null;
          // Keep logs in buffer for next app session
        } else {
          if (_enableDebugLogs) {
            final backoffSeconds = _nextRetryTime!
                .difference(DateTime.now())
                .inSeconds;
            print(
              'Telling: Failed (${response.statusCode}). Retry $_consecutiveFailures/$_maxConsecutiveFailures in ${backoffSeconds}s',
            );
          }
          _buffer.addAll(eventsToSend); // Retry
        }
        _persistLogs();
      }
    } catch (e) {
      _consecutiveFailures++;
      _setBackoff();

      if (_consecutiveFailures >= _maxConsecutiveFailures) {
        if (_enableDebugLogs) {
          print(
            'Telling: Connection issue, giving up after $_consecutiveFailures attempts. Logs persisted.',
          );
        }
        _consecutiveFailures = 0;
        _nextRetryTime = null;
        // Keep logs in buffer for next app session
      } else {
        if (_enableDebugLogs) {
          final backoffSeconds = _nextRetryTime!
              .difference(DateTime.now())
              .inSeconds;
          print(
            'Telling: Connection issue. Retry $_consecutiveFailures/$_maxConsecutiveFailures in ${backoffSeconds}s',
          );
        }
        _buffer.addAll(eventsToSend); // Retry
      }
      _persistLogs();
    }
  }

  /// Calculate exponential backoff: 5s, 10s, 20s, 40s, 80s
  void _setBackoff() {
    final backoffSeconds =
        5 * (1 << (_consecutiveFailures - 1)); // 5, 10, 20, 40, 80
    _nextRetryTime = DateTime.now().add(Duration(seconds: backoffSeconds));
  }

  Future<void> _persistLogs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final logsJson = _buffer.map((e) => jsonEncode(e.toJson())).toList();
      await prefs.setStringList(_storageKey, logsJson);
    } catch (e) {
      if (_enableDebugLogs) {
        print('Telling: Failed to persist logs: $e');
      }
    }
  }

  Future<void> _loadPersistedLogs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final logsJson = prefs.getStringList(_storageKey);

      if (logsJson != null && logsJson.isNotEmpty) {
        if (_enableDebugLogs) {
          print('Telling: Found ${logsJson.length} unsent logs on disk.');
        }
        for (var logString in logsJson) {
          try {
            final map = jsonDecode(logString) as Map<String, dynamic>;
            final event = LogEvent.fromJson(map);
            _buffer.add(event);
          } catch (e) {
            if (_enableDebugLogs) {
              print('Telling: Error parsing persisted log: $e');
            }
          }
        }
        // Try to send immediately
        _flush();
      }
    } catch (e) {
      if (_enableDebugLogs) {
        print('Telling: Failed to load persisted logs: $e');
      }
    }
  }

  // ===== Session Management =====

  /// Start a new session
  void _startNewSession() {
    // Clear breadcrumbs for fresh activity trail
    _clearBreadcrumbs();

    _currentSession = Session(
      sessionId: _generateSessionId(),
      startTime: DateTime.now(),
      userId: _userId,
      userEmail: _userEmail,
      userName: _userName,
    );

    if (_enableDebugLogs) {
      print('Telling: Started session ${_currentSession!.sessionId}');
    }

    // Track session start event
    log(
      'Session started',
      level: LogLevel.info,
      type: LogType.analytics,
      metadata: {
        'sessionId': _currentSession!.sessionId,
        'startTime': _currentSession!.startTime.toIso8601String(),
      },
    );
  }

  /// End the current session
  void _endSession() {
    if (_currentSession != null && _currentSession!.isActive) {
      _currentSession!.endTime = DateTime.now();

      if (_enableDebugLogs) {
        print(
          'Telling: Ended session ${_currentSession!.sessionId} (duration: ${_currentSession!.duration?.inSeconds}s)',
        );
      }

      // Track session end event
      log(
        'Session ended',
        level: LogLevel.info,
        type: LogType.analytics,
        metadata: _currentSession!.toJson(),
      );

      // Flush logs immediately
      _flush();
    }
  }

  DateTime? _lastBackgroundTime;
  static const Duration _sessionTimeout = Duration(minutes: 5);

  void _onAppPaused() {
    _lastBackgroundTime = DateTime.now();
    _flush(); // Ensure logs are sent before potential OS kill
  }

  void _onAppResumed() {
    if (_lastBackgroundTime != null) {
      final timeInBackground = DateTime.now().difference(_lastBackgroundTime!);

      if (timeInBackground > _sessionTimeout) {
        // Session timed out - end old one and start new one
        if (_enableDebugLogs) {
          print(
            'Telling: Session timed out (${timeInBackground.inMinutes}m). Starting new session.',
          );
        }
        _endSession();
        _startNewSession();
      } else {
        // Continue current session
        if (_enableDebugLogs) {
          print(
            'Telling: Resuming session (backgrounded for ${timeInBackground.inSeconds}s)',
          );
        }
      }
      _lastBackgroundTime = null;
    } else {
      // Should not happen usually, but safe fallback
      if (_currentSession == null) {
        _startNewSession();
      }
    }
  }

  /// Generate a unique session ID
  String _generateSessionId() {
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final userPrefix = _userId ?? 'anon';
    return '${userPrefix}_$timestamp';
  }

  /// Setup app lifecycle listeners for session tracking
  void _setupAppLifecycleListeners() {
    WidgetsBinding.instance.addObserver(
      _AppLifecycleObserver(
        onPause: _onAppPaused,
        onResume: _onAppResumed,
        onDetach: _endSession, // End session immediately on detach
      ),
    );
  }

  void dispose() {
    _flushTimer?.cancel();
  }
}

/// Observer for app lifecycle changes to manage sessions
class _AppLifecycleObserver extends WidgetsBindingObserver {
  final VoidCallback onPause;
  final VoidCallback onResume;
  final VoidCallback onDetach;

  _AppLifecycleObserver({
    required this.onPause,
    required this.onResume,
    required this.onDetach,
  });

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      onPause();
    } else if (state == AppLifecycleState.resumed) {
      onResume();
    } else if (state == AppLifecycleState.detached) {
      onDetach();
    }
  }
}
