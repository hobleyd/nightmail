import 'dart:async';
import 'dart:io' hide Platform;

import 'package:desktop_updater/desktop_updater.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:package_info_plus/package_info_plus.dart';

import '../../core/platform/sub_window_session.dart';
import '../../core/platform/window_utils.dart';
import '../../core/platform/app_data_directory.dart';
import 'android_apk_updater.dart';
import 'app_update_status.dart';
import 'completed_install_marker.dart';
import 'release_notes_fetcher.dart';
import 'snap_updater.dart';
import 'update_recovery_store.dart';
import '../../core/platform/platform.dart';

/// Where the signed app-archive and the release notes are published. The
/// release workflow's `deploy` job writes both to this GitHub Pages site.
const String kUpdateBaseUrl = 'https://hobleyd.github.io/nightmail/';

/// The signed index of every published release, per platform and channel.
final Uri kAppArchiveUrl = Uri.parse('${kUpdateBaseUrl}app-archive.json');

/// Notes for the newest published release. Regenerated on every deploy.
final Uri kReleaseNotesUrl = Uri.parse('${kUpdateBaseUrl}release-notes.json');

/// Must match `--package-id` in the release workflow's packaging step and the
/// `packageId` bound into each signed release descriptor.
const String kUpdatePackageId = 'au.com.sharpblue.nightmail';

/// Pinned Ed25519 public keys from `desktop_updater.keys.json`.
///
/// Only an app-archive and release descriptor signed by the matching private
/// key — a GitHub Actions secret, never in this repository — are trusted. This
/// is the whole of the update chain's security: an attacker who serves a
/// different archive from the same URL cannot sign it.
const Map<String, String> kTrustedReleasePublicKeys = {
  'release-b53948b0e36b895fa047a8f4':
      'CS5SJb9jMzPxDQZpkLXANll0mu0sFBpyQFny9lp72Qw=',
};

/// How a waiting release is named on screen: `1.22.3+157`, not `1.22.3`.
///
/// The About panel prints the *installed* version as `version+build`, so naming
/// the available one by its semver alone left the two lines comparing different
/// things — a release at the same semver and a higher build read "Version 1.22.2
/// is available" against an installed "1.22.2+21", which is exactly what the old
/// `github.run_number` build numbers produced on every locally built app. The
/// build number is also the *whole* of `desktop_updater`'s comparison (see
/// "In-App Updates" in CLAUDE.md), so it is the only part that explains why an
/// update is being offered at all.
@visibleForTesting
String formatReleaseVersion(String version, int? buildNumber) =>
    buildNumber == null ? version : '$version+$buildNumber';

/// The message shown for a failed check, download or install.
String _describeUpdateError(Object error) {
  if (error is AndroidInstallException) return error.message;
  if (error is SnapInstallException) return error.message;
  if (error is StateError) return error.message;
  // `desktop_updater`'s native side reports through the method channel, so an
  // install failure arrives as a PlatformException whose toString() is a wall
  // of code, message and details map. The message is the only readable part and
  // is written for a person.
  if (error is PlatformException) {
    final message = error.message;
    if (message != null && message.isNotEmpty) return message;
  }
  return error.toString();
}

/// Puts what the method channel carried besides the message into the
/// diagnostics log: the code, and the details map that for an install failure
/// says whether recovery is required and which transaction it was.
/// [_describeUpdateError] keeps those off the screen on purpose; the log is
/// where they are read.
void _logNativeError(Object error) {
  if (error is PlatformException) {
    debugPrint('[Update] native ${error.code}: ${error.message} '
        'details=${error.details}');
  }
}

/// The error code macOS raises when the privileged install helper has not been
/// approved yet. `desktop_updater` documents the remedy in the error's own
/// `details` map, which names [DesktopUpdaterController.openMacOSBackgroundItemsSettings].
const String _helperApprovalErrorCode = 'PrivilegedHelperApprovalRequired';

/// Translates `desktop_updater`'s state into the status to show, or null when
/// the state says nothing about what to show.
///
/// **[UpdateIdle] is that null case**, and it is the reason this reports
/// "no change" at all rather than a phase for every state. The controller has
/// no "up to date" state: a check that found nothing newer leaves it idle,
/// which is also what it holds before anything has been checked. Reading that
/// as [AppUpdatePhase.checking] left the spinner turning forever for anyone
/// level with the archive — reachable for any install running the newest
/// published build. `_checkDesktop` emits [AppUpdatePhase.upToDate] off the
/// typed result of `checkForUpdates()` instead, which is the only thing that
/// distinguishes the two.
///
/// [UpdateFreshInstallRequired] gets its own phase rather than being folded
/// into [AppUpdatePhase.available]: the controller *throws* from
/// `downloadUpdate()` in that state, so an "available" mapping would offer a
/// Download button that reliably fails. [UpdateBlockedBySupportPolicy] is
/// different — the controller accepts a download there, treating it as
/// mandatory — so it does map onto [AppUpdatePhase.available], with the
/// deadline as the explanatory message.
@visibleForTesting
AppUpdateStatus? desktopStatusFor(UpdateState state, AppUpdateStatus current) {
  return switch (state) {
    UpdateIdle() => null,
    UpdateChecking() => current.copyWith(phase: AppUpdatePhase.checking),
    UpdateAvailable(:final descriptor) => current.copyWith(
        phase: AppUpdatePhase.available,
        availableVersion:
            formatReleaseVersion(descriptor.version, descriptor.buildNumber),
        clearError: true,
      ),
    UpdateFreshInstallRequired(:final descriptor) => current.copyWith(
        phase: AppUpdatePhase.freshInstallRequired,
        availableVersion:
            formatReleaseVersion(descriptor.version, descriptor.buildNumber),
        clearError: true,
      ),
    UpdateBlockedBySupportPolicy(:final descriptor) => current.copyWith(
        phase: AppUpdatePhase.available,
        availableVersion:
            formatReleaseVersion(descriptor.version, descriptor.buildNumber),
        error: 'This version is no longer supported. Please update.',
      ),
    UpdateDownloading(:final receivedBytes, :final totalBytes) =>
      current.copyWith(
        phase: AppUpdatePhase.downloading,
        receivedBytes: receivedBytes,
        totalBytes: totalBytes,
      ),
    UpdateReadyToInstall() =>
      current.copyWith(phase: AppUpdatePhase.readyToInstall),
    UpdateInstalling() => current.copyWith(phase: AppUpdatePhase.installing),
    UpdateFailed(:final error) => current.copyWith(
        phase: AppUpdatePhase.failed,
        error: _describeUpdateError(error),
      ),
  };
}

/// Which of the three update paths a platform takes. Decided once, from the
/// platform, and overridable in tests because every path is otherwise chosen
/// by `Platform.is*`, which a test cannot change.
enum UpdateMechanism { desktop, android, snap }

/// Owns in-app updating, and is the one place that knows which mechanism this
/// platform uses.
///
/// | Platform | Mechanism |
/// |---|---|
/// | macOS, Windows | `desktop_updater` — a signed app-archive on GitHub Pages, downloaded, verified, staged, then handed to a native installer |
/// | Android | An APK from the newest GitHub release, handed to the system package installer ([AndroidApkUpdater]) |
/// | Linux, inside the snap | The newest GitHub release's `.snap`, installed by snapd from the downloaded file, then relaunched ([SnapUpdater]) |
/// | Linux, outside the snap; iOS, web | None |
///
/// **This is constructed and started at launch, not when Settings opens.** The
/// dot on the Settings icon has to be able to appear before the user has gone
/// looking, so `HomePage` calls [start] on the singleton and the About panel
/// merely attaches to the status it is already publishing. That is the one
/// deliberate structural divergence from `../inkworm`, which builds its
/// controller inside the About widget's `initState` and so cannot show a dot at
/// all.
///
/// **Main window only.** `desktop_multi_window` re-enters `main()` with a fresh
/// isolate and service locator per sub-window, so a second engine would run its
/// own recovery pass over the same marker file and could start a second native
/// install handoff concurrently with the first. [AppWindow.isMain] gates the
/// whole thing; in a sub-window every method is a no-op and the status stays
/// [AppUpdatePhase.unsupported].
class AppUpdateService {
  AppUpdateService({
    AndroidApkUpdater? androidUpdater,
    SnapUpdater? snapUpdater,
    ReleaseNotesFetcher? releaseNotesFetcher,
    @visibleForTesting bool? isSupportedOverride,
    @visibleForTesting UpdateMechanism? mechanismOverride,
  })  : _androidUpdater = androidUpdater ?? AndroidApkUpdater(),
        _snapUpdater = snapUpdater ?? SnapUpdater(),
        _releaseNotesFetcher =
            releaseNotesFetcher ?? ReleaseNotesFetcher(url: kReleaseNotesUrl),
        _isSupported = isSupportedOverride ?? _platformIsSupported(),
        _mechanism = mechanismOverride ?? _platformMechanism();

  final AndroidApkUpdater _androidUpdater;
  final SnapUpdater _snapUpdater;
  final ReleaseNotesFetcher _releaseNotesFetcher;
  final bool _isSupported;
  final UpdateMechanism _mechanism;

  final _controller = StreamController<AppUpdateStatus>.broadcast();

  AppUpdateStatus _status = const AppUpdateStatus();

  /// The current status. Never null; starts [AppUpdatePhase.unsupported] on a
  /// platform without an updater, and [AppUpdatePhase.idle] elsewhere.
  AppUpdateStatus get status => _status;

  /// Emits on every status change. [UpdateCubit] rides on this.
  Stream<AppUpdateStatus> get changes => _controller.stream;

  bool get isSupported => _isSupported;

  /// How often a still-running app looks again. NightMail is left open for
  /// days, so a check only at launch would mean never in practice. It only
  /// *checks* — nothing downloads or installs without the user pressing the
  /// button, which is why this can be quiet and unattended.
  static const _recheckInterval = Duration(hours: 6);

  DesktopUpdaterController? _desktop;
  AndroidReleaseCheck? _androidCheck;
  SnapReleaseCheck? _snapCheck;
  File? _snapFile;
  Timer? _recheckTimer;
  bool _started = false;

  static bool _platformIsSupported() {
    if (kIsWeb || !AppWindow.isMain) return false;
    // Linux only counts inside the snap: that is the one Linux build snapd can
    // install a downloaded release over. A `flutter run` or plain-bundle Linux
    // build has no such thing, and the About panel says so rather than sitting
    // on a check that can never lead anywhere.
    return Platform.isMacOS ||
        Platform.isWindows ||
        Platform.isAndroid ||
        SnapUpdater.isRunningInSnap;
  }

  static UpdateMechanism _platformMechanism() {
    if (!kIsWeb && Platform.isAndroid) return UpdateMechanism.android;
    if (!kIsWeb && Platform.isLinux) return UpdateMechanism.snap;
    return UpdateMechanism.desktop;
  }

  /// Reads the running version and starts the first check. Safe to call
  /// repeatedly — `HomePage` calls it on every build, as it does for
  /// [OverdueTasksCubit].
  Future<void> start() async {
    if (_started) return;
    _started = true;

    if (!_isSupported) {
      _emit(const AppUpdateStatus.unsupported());
      // The installed version is still worth showing on an unsupported
      // platform: the About panel prints it whether or not it can update.
      await _loadInstalledVersion(unsupported: true);
      return;
    }

    await _loadInstalledVersion();
    await checkForUpdate();

    // Skipped once an update has been found: there is nothing further to learn
    // until the user acts on it, and re-checking would clear and re-set the
    // status the dot is drawn from.
    _recheckTimer ??= Timer.periodic(_recheckInterval, (_) {
      if (_status.hasActionableUpdate) return;
      unawaited(checkForUpdate());
    });
  }

  /// See [clearCompletedInstallMarker]: the marker a completed install leaves
  /// behind would otherwise refuse every later install, and the package's own
  /// recovery pass — run right after this — can never clear it.
  Future<void> _clearCompletedInstallMarker(File marker) async {
    try {
      final info = await PackageInfo.fromPlatform();
      await clearCompletedInstallMarker(
        marker: marker,
        installedVersion: info.version,
        installedBuildNumber: info.buildNumber,
      );
    } catch (error) {
      debugPrint('[Update] could not inspect the pending-install marker: $error');
    }
  }

  Future<void> _loadInstalledVersion({bool unsupported = false}) async {
    try {
      final info = await PackageInfo.fromPlatform();
      _emit(_status.copyWith(
        installedVersion: '${info.version}+${info.buildNumber}',
        phase: unsupported ? AppUpdatePhase.unsupported : null,
      ));
    } catch (_) {
      // A missing platform version is not worth failing an update check over.
    }
  }

  /// Checks for a newer release. Reports the outcome on [changes] rather than
  /// throwing — every caller is a UI that wants to draw the failure.
  Future<void> checkForUpdate() async {
    if (!_isSupported) return;
    if (_status.phase == AppUpdatePhase.downloading ||
        _status.phase == AppUpdatePhase.installing) {
      return;
    }

    _emit(_status.copyWith(
      phase: AppUpdatePhase.checking,
      // Reset explicitly: a download that failed leaves counters behind, and
      // AppUpdateStatus.progress would then report a fraction for a transfer
      // that is no longer happening.
      receivedBytes: 0,
      totalBytes: 0,
      clearError: true,
      clearAvailableVersion: true,
    ));

    try {
      switch (_mechanism) {
        case UpdateMechanism.android:
          await _checkAndroid();
        case UpdateMechanism.snap:
          await _checkSnap();
        case UpdateMechanism.desktop:
          await _checkDesktop();
      }
    } catch (error) {
      _logNativeError(error);
      _emit(_status.copyWith(
        phase: AppUpdatePhase.failed,
        error: _describeUpdateError(error),
      ));
    }

    // Notes are fetched alongside the check, not on demand from the About
    // panel: they describe the newest release either way, so there is nothing
    // to wait for a user action for, and a failure here must not turn a
    // successful check into a failed one.
    unawaited(_loadReleaseNotes());
  }

  Future<void> _checkAndroid() async {
    final check = await _androidUpdater.check();
    _androidCheck = check;

    if (check == null || !check.hasUpdate) {
      _emit(_status.copyWith(phase: AppUpdatePhase.upToDate));
      return;
    }
    _emit(_status.copyWith(
      // No build number to add: Android compares the GitHub tag, which the
      // release workflow strips to the semver part, so the semver is the whole
      // of what is known about the release here.
      phase: AppUpdatePhase.available,
      availableVersion: check.releaseVersion.toString(),
    ));
  }

  Future<void> _checkSnap() async {
    final check = await _snapUpdater.check();
    _snapCheck = check;
    _snapFile = null;

    if (check == null || !check.hasUpdate) {
      _emit(_status.copyWith(phase: AppUpdatePhase.upToDate));
      return;
    }
    _emit(_status.copyWith(
      // The GitHub tag is the semver alone, as on Android: that is all that is
      // known about the release here.
      phase: AppUpdatePhase.available,
      availableVersion: check.releaseVersion.toString(),
    ));
  }

  Future<void> _checkDesktop() async {
    final controller = await _desktopController();

    // A recovery pass that found a half-finished install owns the status: the
    // native installer may still be running, and checking for a *newer* release
    // on top of that would report "up to date" over the top of it. The package's
    // own startup path guards the same way; calling checkForUpdates() directly
    // means doing it here.
    if (controller.state is UpdateInstalling ||
        controller.state is UpdateReadyToInstall) {
      _readDesktopState(controller);
      return;
    }

    // checkVersion() throws on failure; checkForUpdates() returns a typed
    // result instead, which is what a user-triggered check wants.
    final result = await controller.checkForUpdates();

    // **The controller has no "up to date" state.** A check that found nothing
    // newer leaves it on UpdateIdle — the same state it holds before anything
    // has been checked at all — so this typed result is the only thing that
    // says a check finished with nothing to offer. Reading it off the state
    // instead is what left "Checking for updates…" turning forever for anyone
    // whose installed build was level with the archive.
    if (result is ManualUpdateCheckUpToDate) {
      _emit(_status.copyWith(
        phase: AppUpdatePhase.upToDate,
        clearAvailableVersion: true,
        clearError: true,
      ));
      return;
    }
    _readDesktopState(controller);
  }

  void _readDesktopState(DesktopUpdaterController controller) {
    final next = desktopStatusFor(controller.state, _status);
    if (next != null) _emit(next);
  }

  /// Downloads the waiting update.
  ///
  /// On desktop this stages it and leaves the status at
  /// [AppUpdatePhase.readyToInstall] — installing is a second, explicit step,
  /// because it restarts the app. The snap does the same: the file is on disk
  /// and verified, and [installUpdate] is where the password prompt and the
  /// relaunch happen. On Android the system installer takes over as soon as
  /// the APK lands, so there is no such pause and the status runs straight
  /// through to [AppUpdatePhase.installing].
  Future<void> downloadUpdate() async {
    if (!_isSupported || _status.phase != AppUpdatePhase.available) return;

    _emit(_status.copyWith(
      phase: AppUpdatePhase.downloading,
      receivedBytes: 0,
      totalBytes: 0,
      clearError: true,
    ));

    try {
      switch (_mechanism) {
        case UpdateMechanism.android:
          final check = _androidCheck;
          if (check == null) {
            throw StateError('No Android release has been checked for.');
          }
          await _androidUpdater.downloadAndInstall(
            check,
            onProgress: (received, total) => _emit(_status.copyWith(
              phase: AppUpdatePhase.downloading,
              receivedBytes: received,
              totalBytes: total,
            )),
          );
          _emit(_status.copyWith(phase: AppUpdatePhase.installing));
        case UpdateMechanism.snap:
          final check = _snapCheck;
          if (check == null) {
            throw StateError('No snap release has been checked for.');
          }
          _snapFile = await _snapUpdater.download(
            check,
            onProgress: (received, total) => _emit(_status.copyWith(
              phase: AppUpdatePhase.downloading,
              receivedBytes: received,
              totalBytes: total,
            )),
          );
          _emit(_status.copyWith(phase: AppUpdatePhase.readyToInstall));
        case UpdateMechanism.desktop:
          final controller = await _desktopController();
          // The controller notifies through _readDesktopState as progress
          // arrives, so the download's own states need no handling here.
          await controller.downloadUpdate();
      }
    } catch (error) {
      _logNativeError(error);
      _emit(_status.copyWith(
        phase: AppUpdatePhase.failed,
        error: _describeUpdateError(error),
      ));
    }
  }

  /// Opens the release's own download page in a browser.
  ///
  /// The only thing [AppUpdatePhase.freshInstallRequired] supports: the release
  /// is marked as needing a full reinstall, so there is nothing for the in-app
  /// updater to stage and `downloadUpdate()` would throw.
  Future<void> openFreshInstallDownload() async {
    if (!_isSupported ||
        _mechanism != UpdateMechanism.desktop ||
        _status.phase != AppUpdatePhase.freshInstallRequired) {
      return;
    }
    try {
      final controller = await _desktopController();
      await controller.openFreshInstallDownload();
    } catch (error) {
      _logNativeError(error);
      _emit(_status.copyWith(
        phase: AppUpdatePhase.failed,
        error: _describeUpdateError(error),
      ));
    }
  }

  /// Desktop and snap only: hands the staged update to the installer, which
  /// replaces the app and relaunches it. Does not return in the normal case.
  ///
  /// On the snap that is `snap install` over the running revision — the
  /// desktop asks for the user's password on the way — followed by
  /// [SnapUpdater.relaunch], which exits this process once a helper is waiting
  /// to start the new one. A cancelled prompt lands in [AppUpdatePhase.failed]
  /// with the file still on disk, so the same button tries again.
  Future<void> installUpdate() async {
    if (!_isSupported ||
        _mechanism == UpdateMechanism.android ||
        _status.phase != AppUpdatePhase.readyToInstall) {
      return;
    }
    debugPrint('[Update] installing ${_status.availableVersion} over '
        '${_status.installedVersion} via ${_mechanism.name}');
    _emit(_status.copyWith(phase: AppUpdatePhase.installing, clearError: true));
    // The restart may not pass through the main window's shutdown, which is
    // where the open Calendar/Tasks/Chat/Commitments windows are recorded.
    await const SubWindowSession().record();
    if (_mechanism == UpdateMechanism.snap) {
      try {
        final file = _snapFile;
        if (file == null) {
          throw StateError('No snap has been downloaded.');
        }
        await _snapUpdater.install(file);
        await _snapUpdater.relaunch();
      } catch (error) {
        // Back to readyToInstall, not failed: the verified file is still on
        // disk, and a cancelled password prompt is the common case here. The
        // panel prints the error under the same Restart and install button.
        _emit(_status.copyWith(
          phase: AppUpdatePhase.readyToInstall,
          error: _describeUpdateError(error),
        ));
      }
      return;
    }
    try {
      final controller = await _desktopController();
      await controller.restartApp();
    } on PlatformException catch (error) {
      _logNativeError(error);
      // Not a failure: macOS asks the user to approve the privileged install
      // helper the first time it is registered, which is the normal path on a
      // first install rather than something that went wrong. Reporting it as a
      // failure would show a raw PlatformException and no way to act on it.
      if (error.code == _helperApprovalErrorCode) {
        _emit(_status.copyWith(phase: AppUpdatePhase.helperApprovalRequired));
        return;
      }
      _emit(_status.copyWith(
        phase: AppUpdatePhase.failed,
        error: _describeUpdateError(error),
      ));
    } catch (error) {
      _logNativeError(error);
      _emit(_status.copyWith(
        phase: AppUpdatePhase.failed,
        error: _describeUpdateError(error),
      ));
    }
  }

  /// Opens macOS's Login Items & Extensions pane, where the privileged install
  /// helper is approved.
  ///
  /// The staged update is still staged, so the user comes back to
  /// [AppUpdatePhase.readyToInstall] and presses Restart and install again.
  Future<void> openHelperApprovalSettings() async {
    if (!_isSupported ||
        _mechanism != UpdateMechanism.desktop ||
        !Platform.isMacOS) {
      return;
    }
    try {
      final controller = await _desktopController();
      await controller.openMacOSBackgroundItemsSettings();
      // Back to the state the install was attempted from: nothing about the
      // stage changed, and the same button is what finishes the job.
      _emit(_status.copyWith(phase: AppUpdatePhase.readyToInstall));
    } catch (error) {
      _logNativeError(error);
      _emit(_status.copyWith(
        phase: AppUpdatePhase.failed,
        error: _describeUpdateError(error),
      ));
    }
  }

  /// Throws away a pending install that is refusing every later one — the
  /// action behind About's "Clear pending install…", offered only while
  /// [AppUpdateStatus.isBlockedByPendingInstall].
  ///
  /// Removes the marker and its stage ([clearPendingInstallMarker]), then
  /// drops the controller: it still holds the stage it built in memory, which
  /// may be the one just deleted. The next use builds a fresh one, and the
  /// check that follows leaves the user at "Download update".
  Future<void> clearPendingInstall() async {
    if (!_isSupported ||
        _mechanism != UpdateMechanism.desktop ||
        _status.isBusy) {
      return;
    }
    try {
      await clearPendingInstallMarker(marker: await _recoveryFile());
    } catch (error) {
      debugPrint('[Update] could not clear the pending install: $error');
      _emit(_status.copyWith(
        phase: AppUpdatePhase.failed,
        error: 'Could not clear the pending install: $error',
      ));
      return;
    }
    final controller = _desktop;
    _desktop = null;
    controller?.removeListener(_onDesktopControllerChanged);
    controller?.dispose();
    await checkForUpdate();
  }

  /// Re-read on **every** check, not once per process.
  ///
  /// The document describes whatever release is newest at the moment it is
  /// fetched, so holding the first answer for the life of the process meant a
  /// long-running app kept showing the notes for the release it was already on
  /// while the status line beside them offered a newer one: "Version 1.22.4 is
  /// available" over "What's new in 1.22.3". A check is a network round trip to
  /// the archive already, and this is one small JSON document beside it.
  Future<void> _loadReleaseNotes() async {
    try {
      final notes = await _releaseNotesFetcher.fetch();
      // An empty answer leaves whatever is on screen: a document that failed to
      // parse, or one briefly missing mid-deploy, is not a reason to take the
      // notes away from a panel that is already showing them.
      if (notes.isNotEmpty) _emit(_status.copyWith(notes: notes));
    } catch (_) {
      // Notes are decoration. A missing or malformed document leaves the panel
      // without a "What's new" block and changes nothing else.
    }
  }

  /// Builds the `desktop_updater` controller on first use.
  ///
  /// `skipInitialVersionCheck` is on because construction would otherwise start
  /// a check that reports only through `notifyListeners` — this service drives
  /// checks itself so every one of them has a caller to report to. The recovery
  /// pass that constructor would also have run is done explicitly here instead.
  Future<DesktopUpdaterController> _desktopController() async {
    final existing = _desktop;
    if (existing != null) return existing;

    final recoveryFile = await _recoveryFile();
    await _clearCompletedInstallMarker(recoveryFile);

    final controller = DesktopUpdaterController(
      appArchiveUrl: kAppArchiveUrl,
      expectedPackageId: kUpdatePackageId,
      trustedReleasePublicKeys: kTrustedReleasePublicKeys,
      recoveryStore: NightMailUpdateRecoveryStore(recoveryFile),
      skipInitialVersionCheck: true,
    )..addListener(_onDesktopControllerChanged);

    _desktop = controller;
    await controller.recoverPendingInstall();
    return controller;
  }

  static Future<File> _recoveryFile() async {
    final supportDir = await appDataDirectory();
    return File(
      '${supportDir.path}${Platform.pathSeparator}'
      'desktop_updater_pending_install.json',
    );
  }

  void _onDesktopControllerChanged() {
    final controller = _desktop;
    if (controller != null) _readDesktopState(controller);
  }

  void _emit(AppUpdateStatus next) {
    if (next == _status) return;
    _logTransition(_status, next);
    _status = next;
    if (!_controller.isClosed) _controller.add(next);
  }

  /// The diagnostics log's view of an update: the release found, and every
  /// error, with the phase it interrupted. The panel's text is gone the moment
  /// the user moves on; when two Macs refused an update on 2026-10-09 the log
  /// held nothing about it at all, and the cause had to be dug out of the
  /// install helper's log and the system log instead.
  static void _logTransition(AppUpdateStatus from, AppUpdateStatus to) {
    if (to.phase == AppUpdatePhase.available &&
        to.availableVersion != from.availableVersion) {
      final installed = to.installedVersion;
      debugPrint('[Update] ${to.availableVersion} is available'
          '${installed == null ? '' : ' (installed $installed)'}');
    }
    final error = to.error;
    if (error != null && error != from.error) {
      debugPrint('[Update] ${to.phase.name} after ${from.phase.name}: $error');
    }
  }


  Future<void> dispose() async {
    _recheckTimer?.cancel();
    _recheckTimer = null;
    _desktop?.removeListener(_onDesktopControllerChanged);
    _desktop?.dispose();
    _desktop = null;
    await _controller.close();
  }
}
