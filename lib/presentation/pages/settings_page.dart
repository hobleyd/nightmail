import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import '../widgets/adaptive_switch.dart';
import '../widgets/adaptive_alert_dialog.dart';
import 'package:flutter/services.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/config/app_config.dart';
import '../../core/error/exceptions.dart';
import '../../core/platform/touch_metrics.dart';
import '../../core/settings/app_settings.dart';
import '../../core/signature/signature_import.dart';
import '../../core/signature/signature_merge_engine.dart';
import '../../core/theme/app_colors.dart';
import '../../domain/entities/action_limit.dart';
import '../../domain/entities/chat.dart';
import '../../domain/entities/email.dart';
import '../../domain/repositories/chat_repository.dart';
import '../../infrastructure/sync/folder_backfill_service.dart';
import '../../injection_container.dart';
import '../../infrastructure/notifications/meeting_reminder_board.dart';
import '../../infrastructure/accounts/account.dart';
import '../../infrastructure/accounts/account_manager.dart';
import '../../infrastructure/slack/slack_workspaces.dart';
import 'settings/ai_settings_page.dart';
import 'settings/mail_rules_page.dart';
import 'settings/out_of_office_page.dart';
import '../blocs/account/account_cubit.dart';
import '../blocs/email_list/email_list_bloc.dart';
import '../blocs/mail_poller/mail_poller_cubit.dart';
import '../blocs/mail_poller/mail_poller_state.dart';
import '../blocs/theme/theme_cubit.dart';
import '../blocs/theme/theme_state.dart';
import '../blocs/update/update_cubit.dart';
import '../widgets/app_update_section.dart';
import '../widgets/compose_body_builder.dart';
import '../widgets/html_email_editor.dart';
import '../widgets/insert_link_dialog.dart';
import '../../core/platform/platform.dart';

bool get _isApplePlatform => !kIsWeb && (Platform.isMacOS || Platform.isIOS);

enum SettingsSection {
  about('About'),
  accounts('Accounts'),
  ai('AI'),
  appearance('Appearance'),
  general('General'),
  outOfOffice('Out of Office'),
  rules('Rules'),
  security('Security');

  const SettingsSection(this.label);
  final String label;
}

class SettingsDialog extends StatefulWidget {
  const SettingsDialog({super.key});

  /// Opens settings: a push route on mobile, a dialog on desktop.
  static Future<void> open(BuildContext context) {
    final isMobile = !kIsWeb && (Platform.isAndroid || Platform.isIOS);

    final themeCubit = context.read<ThemeCubit>();
    final accountCubit = context.read<AccountCubit>();
    final pollerCubit = context.read<MailPollerCubit>();
    // Settings opens as its own route — a dialog on desktop, a page on mobile —
    // so HomePage's provider subtree is out of scope inside it and every cubit
    // the sections read has to be carried across explicitly. _AboutSection
    // reads the update status, hence UpdateCubit.
    final updateCubit = context.read<UpdateCubit>();
    // The mail list behind Settings, where there is one, so a new rule can be
    // run on the folder it is showing (MailRulesPage).
    final listBloc = context.read<EmailListBloc?>();

    Widget wrap(Widget child) => MultiBlocProvider(
          providers: [
            BlocProvider.value(value: themeCubit),
            BlocProvider.value(value: accountCubit),
            BlocProvider.value(value: pollerCubit),
            BlocProvider.value(value: updateCubit),
            if (listBloc != null) BlocProvider.value(value: listBloc),
          ],
          child: child,
        );

    if (isMobile) {
      return Navigator.of(context).push<void>(
        MaterialPageRoute(
          builder: (_) => wrap(const _MobileSettingsPage()),
        ),
      );
    }

    return showDialog<void>(
      context: context,
      builder: (ctx) => wrap(const SettingsDialog()),
    );
  }

  @override
  State<SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<SettingsDialog> {
  SettingsSection _selectedSection = SettingsSection.about;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    // Get sections in alphabetical order
    final sections = SettingsSection.values.toList()
      ..sort((a, b) => a.label.toLowerCase().compareTo(b.label.toLowerCase()));

    return Dialog(
      backgroundColor: c.surfacePanel,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Container(
        width: 800,
        height: 600,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
        ),
        child: Row(
          children: [
            // Sidebar
            Container(
              width: 200,
              color: c.surfaceBase,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      'Settings',
                      style: TextStyle(
                        color: c.textPrimary,
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                        letterSpacing: -0.3,
                      ),
                    ),
                  ),
                  Expanded(
                    child: ListView.builder(
                      itemCount: sections.length,
                      itemBuilder: (context, index) {
                        final section = sections[index];
                        final isSelected = _selectedSection == section;
                        return InkWell(
                          onTap: () => setState(() => _selectedSection = section),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 24,
                              vertical: 12,
                            ),
                            color: isSelected ? c.surfacePanel : null,
                            child: Text(
                              section.label,
                              style: TextStyle(
                                color: isSelected ? c.textPrimary : c.textSecondary,
                                fontSize: 13,
                                fontWeight: isSelected ? FontWeight.w600 : FontWeight.normal,
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: TextButton(
                      onPressed: () => Navigator.of(context).pop(),
                      style: TextButton.styleFrom(
                        foregroundColor: AppColors.accent,
                      ),
                      child: const Text('Done'),
                    ),
                  ),
                ],
              ),
            ),
            VerticalDivider(width: 1, color: c.separatorStrong),
            // Content
            Expanded(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _selectedSection.label.toUpperCase(),
                      style: TextStyle(
                        color: c.textMuted,
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.8,
                      ),
                    ),
                    const SizedBox(height: 24),
                    Expanded(
                      child: switch (_selectedSection) {
                        SettingsSection.about => const _AboutSection(),
                        SettingsSection.accounts => const _AccountsSection(),
                        SettingsSection.ai => const AiSettingsPage(),
                        SettingsSection.appearance => const _AppearanceSection(),
                        SettingsSection.general => const _GeneralSection(),
                        SettingsSection.outOfOffice => const OutOfOfficePage(),
                        SettingsSection.rules => const MailRulesPage(),
                        SettingsSection.security => const _SecuritySection(),
                      },
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AboutSection extends StatefulWidget {
  const _AboutSection();

  @override
  State<_AboutSection> createState() => _AboutSectionState();
}

class _AboutSectionState extends State<_AboutSection> {
  String? _version;

  @override
  void initState() {
    super.initState();
    PackageInfo.fromPlatform().then((info) {
      if (mounted) {
        setState(() => _version = '${info.version}+${info.buildNumber}');
      }
    });
    // Every visit to About re-checks for updates, in the background: the
    // service's own check is at launch and every 6 h, and a user who opens
    // this page wants to know *now*. Nothing is awaited — the page paints and
    // the update block below redraws as the check reports.
    context.read<UpdateCubit>().checkOnOpen();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          const SizedBox(height: 16),
          Image.asset(
            'assets/sharpblue.png',
            width: 80,
            height: 80,
          ),
          const SizedBox(height: 20),
          Text(
            'NightMail',
            style: TextStyle(
              color: c.textPrimary,
              fontSize: 22,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.5,
            ),
          ),
          if (_version != null) ...[
            const SizedBox(height: 4),
            Text(
              '($_version)',
              style: TextStyle(
                color: c.textMuted,
                fontSize: 13,
              ),
            ),
          ],
          const SizedBox(height: 4),
          Text(
            'by SharpBlue',
            style: TextStyle(
              color: c.textMuted,
              fontSize: 13,
            ),
          ),
          const SizedBox(height: 24),
          Text(
            'NightMail is a fast, focused email client for Microsoft 365, Gmail, and IMAP accounts. '
            'It brings together your inbox, calendar, and tasks in a clean, native interface '
            'designed for professionals who value clarity and focus.',
            textAlign: TextAlign.center,
            style: TextStyle(
              color: c.textSecondary,
              fontSize: 13,
              height: 1.6,
            ),
          ),
          const SizedBox(height: 24),
          Text(
            'Written by Claude with help from David Hobley.',
            textAlign: TextAlign.center,
            style: TextStyle(
              color: c.textMuted,
              fontSize: 12,
              height: 1.5,
            ),
          ),
          // The App Store owns updates on iOS; an updater section there could
          // only ever say "managed outside the app", which reads as a fault.
          if (!(!kIsWeb && Platform.isIOS)) ...[
            const SizedBox(height: 24),
            const AppUpdateSection(),
          ],
          const SizedBox(height: 8),
        ],
      ),
    );
  }
}

class _AppearanceSection extends StatelessWidget {
  const _AppearanceSection();

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        _ThemeSetting(),
        const SizedBox(height: 12),
        _FontFamilySetting(),
        const SizedBox(height: 12),
        _FontSizeSetting(),
        const SizedBox(height: 12),
        const _ComposeFormatSetting(),
        const SizedBox(height: 12),
        const _InternalReplySignatureSetting(),
        const SizedBox(height: 12),
        const _MeetingRemindersSetting(),
      ],
    );
  }
}

class _GeneralSection extends StatelessWidget {
  const _GeneralSection();

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        _PollIntervalSetting(),
        const SizedBox(height: 12),
        const _DeleteConfirmSetting(),
        const SizedBox(height: 12),
        const _KeepFoldersOfflineSetting(),
        const SizedBox(height: 12),
        const _ChatNotificationsSetting(),
        const SizedBox(height: 20),
        const _ActionLimitsSetting(),
        const SizedBox(height: 20),
        const _SlackSetting(),
      ],
    );
  }
}

class _PollIntervalSetting extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return BlocBuilder<MailPollerCubit, MailPollerState>(
      builder: (context, state) {
        return Row(
          children: [
            Text(
              'Check for new mail',
              style: TextStyle(color: c.textSecondary, fontSize: 13),
            ),
            const Spacer(),
            SizedBox(
              width: 180,
              child: Container(
                height: 32,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: c.surfaceBase,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: c.separatorStrong),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<int>(
                    value: state.pollIntervalSeconds,
                    isDense: true,
                    isExpanded: true,
                    dropdownColor: c.surfacePanel,
                    style: TextStyle(color: c.textSecondary, fontSize: 13),
                    items: const [
                      DropdownMenuItem(value: 0, child: Text('Never')),
                      DropdownMenuItem(
                          value: 30, child: Text('Every 30 seconds')),
                      DropdownMenuItem(
                          value: 60, child: Text('Every minute')),
                      DropdownMenuItem(
                          value: 120, child: Text('Every 2 minutes')),
                      DropdownMenuItem(
                          value: 300, child: Text('Every 5 minutes')),
                    ],
                    onChanged: (val) {
                      if (val != null) {
                        context.read<MailPollerCubit>().updatePollInterval(val);
                      }
                    },
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _ThemeSetting extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return BlocBuilder<ThemeCubit, ThemeState>(
      builder: (context, state) {
        return Row(
          children: [
            Text(
              'Theme',
              style: TextStyle(
                color: c.textSecondary,
                fontSize: 13,
              ),
            ),
            const Spacer(),
            SizedBox(
              width: 180,
              child: Container(
                height: 32,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: c.surfaceBase,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: c.separatorStrong),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<AppThemeMode>(
                    value: state.mode,
                    isDense: true,
                    isExpanded: true,
                    dropdownColor: c.surfacePanel,
                    style: TextStyle(color: c.textSecondary, fontSize: 13),
                    items: const [
                      DropdownMenuItem(
                        value: AppThemeMode.system,
                        child: Text('OS Default'),
                      ),
                      DropdownMenuItem(
                        value: AppThemeMode.light,
                        child: Text('Light'),
                      ),
                      DropdownMenuItem(
                        value: AppThemeMode.dark,
                        child: Text('Dark'),
                      ),
                    ],
                    onChanged: (mode) {
                      if (mode != null) context.read<ThemeCubit>().setMode(mode);
                    },
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _FontFamilySetting extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return BlocBuilder<ThemeCubit, ThemeState>(
      builder: (context, state) {
        return Row(
          children: [
            Text(
              'Font',
              style: TextStyle(color: c.textSecondary, fontSize: 13),
            ),
            const Spacer(),
            SizedBox(
              width: 180,
              child: Container(
                height: 32,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: c.surfaceBase,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: c.separatorStrong),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<String?>(
                    value: state.fontFamily,
                    isDense: true,
                    isExpanded: true,
                    dropdownColor: c.surfacePanel,
                    style: TextStyle(color: c.textSecondary, fontSize: 13),
                    items: [
                      DropdownMenuItem<String?>(
                        value: null,
                        child: Text('System Default', style: TextStyle(color: c.textSecondary)),
                      ),
                      ...const [
                        ('Arial', 'Arial'),
                        ('Georgia', 'Georgia'),
                        ('Courier New', 'Courier New'),
                        ('Segoe UI', 'Segoe UI'),
                        ('Verdana', 'Verdana'),
                        ('Trebuchet MS', 'Trebuchet MS'),
                      ].map((entry) {
                        final (label, family) = entry;
                        return DropdownMenuItem<String?>(
                          value: family,
                          child: Text(
                            label,
                            style: TextStyle(fontFamily: family),
                          ),
                        );
                      }),
                    ],
                    onChanged: (family) {
                      context.read<ThemeCubit>().setFontFamily(family);
                    },
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _FontSizeSetting extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return BlocBuilder<ThemeCubit, ThemeState>(
      builder: (context, state) {
        return Row(
          children: [
            Text(
              'Font Size',
              style: TextStyle(color: c.textSecondary, fontSize: 13),
            ),
            const Spacer(),
            SizedBox(
              width: 180,
              child: Container(
                height: 32,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  color: c.surfaceBase,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: c.separatorStrong),
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<double>(
                    value: state.fontScale,
                    isDense: true,
                    isExpanded: true,
                    dropdownColor: c.surfacePanel,
                    style: TextStyle(color: c.textSecondary, fontSize: 13),
                    items: const [
                      DropdownMenuItem(value: 0.85, child: Text('Small')),
                      DropdownMenuItem(value: 1.0, child: Text('Default')),
                      DropdownMenuItem(value: 1.15, child: Text('Large')),
                      DropdownMenuItem(value: 1.3, child: Text('Extra Large')),
                    ],
                    onChanged: (scale) {
                      if (scale != null) context.read<ThemeCubit>().setFontScale(scale);
                    },
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _DeleteConfirmSetting extends StatefulWidget {
  const _DeleteConfirmSetting();

  @override
  State<_DeleteConfirmSetting> createState() => _DeleteConfirmSettingState();
}

class _DeleteConfirmSettingState extends State<_DeleteConfirmSetting> {
  bool _value = AppSettings.defaultConfirmDeleteEmail;

  @override
  void initState() {
    super.initState();
    sl<AppSettings>().loadConfirmDeleteEmail().then((v) {
      if (mounted) setState(() => _value = v);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Row(
      children: [
        Text(
          'Ask every time before deleting',
          style: TextStyle(color: c.textSecondary, fontSize: 13),
        ),
        const Spacer(),
        SizedBox(
          width: 180,
          child: Align(
            alignment: Alignment.centerRight,
            child: Checkbox(
              value: _value,
              onChanged: (val) {
                if (val == null) return;
                setState(() => _value = val);
                sl<AppSettings>().saveConfirmDeleteEmail(val);
              },
            ),
          ),
        ),
      ],
    );
  }
}

/// The user's own limits — "No email on weekends", "No meetings before 9am"
/// — checked when they press Send or save an event, and enforced outright on
/// the commitments agent (see `ActionLimit`). Only a sentence NightMail can
/// turn into a check is accepted, so every listed limit is enforced.
class _ActionLimitsSetting extends StatefulWidget {
  const _ActionLimitsSetting();

  @override
  State<_ActionLimitsSetting> createState() => _ActionLimitsSettingState();
}

class _ActionLimitsSettingState extends State<_ActionLimitsSetting> {
  final _controller = TextEditingController();
  List<String> _limits = const [];

  @override
  void initState() {
    super.initState();
    sl<AppSettings>().loadActionLimits().then((v) {
      if (mounted) setState(() => _limits = v);
    });
    _controller.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _save(List<String> limits) {
    setState(() => _limits = limits);
    sl<AppSettings>().saveActionLimits(limits);
  }

  void _add() {
    final parsed = ActionLimit.parse(_controller.text);
    if (parsed == null) return;
    _save([..._limits, parsed.text]);
    _controller.clear();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final draft = _controller.text.trim();
    final parsed = draft.isEmpty ? null : ActionLimit.parse(draft);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Limits',
            style: TextStyle(color: c.textSecondary, fontSize: 13)),
        const SizedBox(height: 2),
        Text(
          'Your own rules for when mail goes out and meetings start, checked '
          'when you press Send or save an event. The AI scheduling assistant '
          'cannot break them.',
          style: TextStyle(color: c.textTertiary, fontSize: 11),
        ),
        const SizedBox(height: 8),
        for (final (i, text) in _limits.indexed)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(text,
                          style:
                              TextStyle(color: c.textPrimary, fontSize: 13)),
                      Text(
                        ActionLimit.parse(text)?.describe() ??
                            'No longer recognised — not checked.',
                        style: TextStyle(color: c.textTertiary, fontSize: 11),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: 'Remove',
                  icon: const Icon(Icons.close_rounded, size: 16),
                  onPressed: () => _save([..._limits]..removeAt(i)),
                ),
              ],
            ),
          ),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _controller,
                style: TextStyle(color: c.textPrimary, fontSize: 13),
                decoration: const InputDecoration(
                  isDense: true,
                  hintText: 'e.g. No email on weekends',
                ),
                onSubmitted: (_) => _add(),
              ),
            ),
            const SizedBox(width: 8),
            TextButton(
              onPressed: parsed == null ? null : _add,
              child: const Text('Add'),
            ),
          ],
        ),
        if (draft.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              parsed?.describe() ??
                  'Not one NightMail can check. Try “Don\'t send email after '
                      '6pm”, “No email on weekends” or “No meetings before '
                      '9am” — say am or pm; one day or time, no names or '
                      'conditions.',
              style: TextStyle(
                color: parsed == null ? c.textTertiary : c.textSecondary,
                fontSize: 11,
              ),
            ),
          ),
      ],
    );
  }
}

/// Downloads every message of each opened folder in the background, so the
/// list scrolls to the end from the cache — see `FolderBackfillService`.
class _KeepFoldersOfflineSetting extends StatefulWidget {
  const _KeepFoldersOfflineSetting();

  @override
  State<_KeepFoldersOfflineSetting> createState() =>
      _KeepFoldersOfflineSettingState();
}

class _KeepFoldersOfflineSettingState
    extends State<_KeepFoldersOfflineSetting> {
  bool _value = AppSettings.defaultKeepFoldersOffline;

  @override
  void initState() {
    super.initState();
    sl<AppSettings>().loadKeepFoldersOffline().then((v) {
      if (mounted) setState(() => _value = v);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Keep opened folders offline',
                style: TextStyle(color: c.textSecondary, fontSize: 13),
              ),
              const SizedBox(height: 2),
              Text(
                'Downloads every message in the folders you open, so they '
                'scroll to the end without waiting. Rechecked monthly. '
                'Microsoft 365 and Gmail accounts.',
                style: TextStyle(color: c.textTertiary, fontSize: 11),
              ),
            ],
          ),
        ),
        SizedBox(
          width: 180,
          child: Align(
            alignment: Alignment.centerRight,
            child: Checkbox(
              value: _value,
              onChanged: (val) {
                if (val == null) return;
                setState(() => _value = val);
                sl<AppSettings>().saveKeepFoldersOffline(val);
                sl<FolderBackfillService>().setEnabled(val);
              },
            ),
          ),
        ),
      ],
    );
  }
}

/// New-message notifications for chat (Teams, Google Chat, NightMail Server,
/// Slack). One chat or channel is muted from the bell beside its name.
class _ChatNotificationsSetting extends StatefulWidget {
  const _ChatNotificationsSetting();

  @override
  State<_ChatNotificationsSetting> createState() =>
      _ChatNotificationsSettingState();
}

class _ChatNotificationsSettingState
    extends State<_ChatNotificationsSetting> {
  bool _value = AppSettings.defaultChatNotifications;

  @override
  void initState() {
    super.initState();
    sl<AppSettings>().loadChatNotifications().then((v) {
      if (mounted) setState(() => _value = v);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Chat notifications',
                style: TextStyle(color: c.textSecondary, fontSize: 13),
              ),
              const SizedBox(height: 2),
              Text(
                'Notifies you of new chat messages. To mute one chat or '
                'channel, use the bell beside its name.',
                style: TextStyle(color: c.textTertiary, fontSize: 11),
              ),
            ],
          ),
        ),
        SizedBox(
          width: 180,
          child: Align(
            alignment: Alignment.centerRight,
            child: Checkbox(
              value: _value,
              onChanged: (val) {
                if (val == null) return;
                setState(() => _value = val);
                sl<AppSettings>().saveChatNotifications(val);
              },
            ),
          ),
        ),
      ],
    );
  }
}

/// Slack as a second chat system beside the account's own (or the only one,
/// for an IMAP account). Connecting a workspace is what turns the Chat button
/// into a menu of systems — see `docs/claude/chat.md`.
class _SlackSetting extends StatefulWidget {
  const _SlackSetting();

  @override
  State<_SlackSetting> createState() => _SlackSettingState();
}

class _SlackSettingState extends State<_SlackSetting> {
  final _repo = sl<ChatRepository>();
  List<ChatSource> _workspaces = const [];
  StreamSubscription<void>? _changes;

  /// The workspace being reconnected, or '' while a new one connects.
  String? _busy;
  String? _error;

  @override
  void initState() {
    super.initState();
    _changes = _repo.sourcesChanged.listen((_) => _load());
    _load();
  }

  @override
  void dispose() {
    _changes?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final list = await _repo.sources(null);
    if (mounted) setState(() => _workspaces = list);
  }

  Future<void> _connect({String? reconnecting}) async {
    // A workspace short of scopes usually has an app made from an older
    // manifest: Slack's sign-in refuses scopes the app lacks, so the app is
    // brought up to date in Slack first.
    final source = reconnecting == null
        ? null
        : _workspaces.where((w) => w.id == reconnecting).firstOrNull;
    if (source != null && source.missingScopes) {
      final settingsUrl = await _repo.slackAppSettingsUrl(source.id);
      if (!mounted || settingsUrl == null) return;
      final go = await showDialog<bool>(
        context: context,
        builder: (_) => _SlackUpdateAppDialog(settingsUrl: settingsUrl),
      );
      if (go != true || !mounted) return;
    }
    final last = reconnecting != null
        ? await _repo.slackClientId(reconnecting)
        : null;
    if (!mounted) return;
    final clientId = last ??
        await showDialog<String>(
          context: context,
          builder: (_) => _SlackClientIdDialog(
            initial: _workspaces.isEmpty ? AppConfig.slackClientId : '',
          ),
        );
    if (clientId == null || clientId.trim().isEmpty || !mounted) return;
    setState(() {
      _busy = reconnecting ?? '';
      _error = null;
    });
    final result = await _repo.connectSlack(clientId);
    if (!mounted) return;
    setState(() {
      _busy = null;
      _error = result.match(
        (f) => f.message == const SignInSupersededException().message
            ? null
            : f.message,
        (_) => null,
      );
    });
    await _load();
  }

  Future<void> _disconnect(ChatSource w) async {
    await _repo.disconnectSlack(w.id);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              'Slack',
              style: TextStyle(color: c.textSecondary, fontSize: 13),
            ),
            const Spacer(),
            SizedBox(
              width: 180,
              child: Align(
                alignment: Alignment.centerRight,
                child: _busy == ''
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : TextButton(
                        onPressed: _busy != null ? null : () => _connect(),
                        child: Text(_workspaces.isEmpty
                            ? 'Connect workspace…'
                            : 'Add workspace…'),
                      ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          _workspaces.isEmpty
              ? 'Chat on Slack from the Chat button. With Slack beside your '
                  'account\'s own chat, the button asks which to open.'
              : 'The Chat button now asks which chat to open.',
          style: TextStyle(color: c.textMuted, fontSize: 12),
        ),
        for (final w in _workspaces)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Row(
              children: [
                Icon(Icons.tag_rounded, size: 15, color: c.textMuted),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    w.label.replaceFirst('Slack · ', ''),
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: c.textPrimary, fontSize: 13),
                  ),
                ),
                if (w.needsReconnect || w.missingScopes)
                  _busy == w.id
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Tooltip(
                          message: w.needsReconnect
                              ? 'Slack no longer accepts this sign-in.'
                              : 'NightMail needs more Slack permissions '
                                  '(such as reactions or custom emoji).',
                          child: TextButton(
                            onPressed: _busy != null
                                ? null
                                : () => _connect(reconnecting: w.id),
                            child: const Text('Reconnect'),
                          ),
                        ),
                TextButton(
                  onPressed: _busy != null ? null : () => _disconnect(w),
                  child: const Text('Disconnect'),
                ),
              ],
            ),
          ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(_error!,
                style: TextStyle(color: c.errorBannerText, fontSize: 12)),
          ),
      ],
    );
  }
}

/// Asks for the Slack app's Client ID: each workspace has its own internal
/// NightMail app. The steps are all in Slack's own pages — the button opens
/// "Create an app from a manifest" with NightMail's manifest filled in —
/// so nobody needs `tool/setup_slack_app.sh`.
class _SlackClientIdDialog extends StatefulWidget {
  const _SlackClientIdDialog({required this.initial});

  final String initial;

  @override
  State<_SlackClientIdDialog> createState() => _SlackClientIdDialogState();
}

class _SlackClientIdDialogState extends State<_SlackClientIdDialog> {
  static const _steps = [
    'Press "Create the app in Slack" below. Sign in to Slack if asked, '
        'choose your workspace, press Next, then Create. NightMail\'s '
        'settings are already filled in.',
    'In the new app\'s menu, open Install App and press Install to your '
        'workspace, then Allow. If your workspace needs an admin to approve '
        'apps, Slack sends them the request; carry on once it is approved.',
    'Open Basic Information, copy the Client ID under App Credentials, '
        'and paste it here.',
  ];

  late final _controller = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return AlertDialog(
      backgroundColor: c.surfacePanel,
      title: const Text('Connect a Slack workspace'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'NightMail signs in through a NightMail app added to your '
                'Slack workspace. If your workspace already has one, ask '
                'whoever set it up for its Client ID. Otherwise, in Slack:',
                style: TextStyle(color: c.textSecondary, fontSize: 12.5),
              ),
              const SizedBox(height: 8),
              for (final (i, step) in _steps.indexed)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: 18,
                        child: Text('${i + 1}.',
                            style: TextStyle(
                                color: c.textSecondary, fontSize: 12.5)),
                      ),
                      Expanded(
                        child: Text(step,
                            style: TextStyle(
                                color: c.textSecondary, fontSize: 12.5)),
                      ),
                    ],
                  ),
                ),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  icon: const Icon(Icons.open_in_new, size: 16),
                  label: const Text('Create the app in Slack'),
                  onPressed: () => unawaited(launchUrl(
                      SlackWorkspaces.createAppUrl,
                      mode: LaunchMode.externalApplication)),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _controller,
                autofocus: true,
                style: TextStyle(color: c.textPrimary, fontSize: 13),
                decoration: const InputDecoration(
                  labelText: 'Client ID',
                  hintText: '1234567890.1234567890123',
                  isDense: true,
                ),
                onSubmitted: (v) => Navigator.of(context).pop(v.trim()),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_controller.text.trim()),
          child: const Text('Sign in with Slack'),
        ),
      ],
    );
  }
}

/// Walks through bringing a workspace's NightMail Slack app up to the
/// current manifest, in Slack's own pages: the manifest goes on the
/// clipboard and the app's settings page opens. Pops true to go on to sign
/// in again, which is what grants the token the new scopes.
class _SlackUpdateAppDialog extends StatelessWidget {
  const _SlackUpdateAppDialog({required this.settingsUrl});

  final Uri settingsUrl;

  static const _steps = [
    'Press "Copy settings and open Slack". Sign in to Slack if asked, and '
        'open the NightMail app for this workspace.',
    'In the app\'s menu, open App Manifest. Select everything in the '
        'manifest, paste over it, and press Save Changes.',
    'If Slack asks you to reinstall the app, press Reinstall, then Allow. '
        'A workspace that needs an admin to approve apps sends them the '
        'request first.',
    'Come back here and press Sign in with Slack.',
  ];

  Future<void> _copyAndOpen() async {
    await Clipboard.setData(ClipboardData(
        text: const JsonEncoder.withIndent('  ')
            .convert(SlackWorkspaces.appManifest)));
    await launchUrl(settingsUrl, mode: LaunchMode.externalApplication);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final style = TextStyle(color: c.textSecondary, fontSize: 12.5);
    return AlertDialog(
      backgroundColor: c.surfacePanel,
      title: const Text('Update the NightMail app in Slack'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'This version of NightMail needs Slack permissions the '
                'NightMail app in this workspace was not made with. Add '
                'them in Slack, then sign in again. If someone else set the '
                'app up, ask them to do steps 1 to 3.',
                style: style,
              ),
              const SizedBox(height: 8),
              for (final (i, step) in _steps.indexed)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(width: 18, child: Text('${i + 1}.', style: style)),
                      Expanded(child: Text(step, style: style)),
                    ],
                  ),
                ),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  icon: const Icon(Icons.open_in_new, size: 16),
                  label: const Text('Copy settings and open Slack'),
                  onPressed: () => unawaited(_copyAndOpen()),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Sign in with Slack'),
        ),
      ],
    );
  }
}

class _MeetingRemindersSetting extends StatefulWidget {
  const _MeetingRemindersSetting();

  @override
  State<_MeetingRemindersSetting> createState() =>
      _MeetingRemindersSettingState();
}

class _MeetingRemindersSettingState extends State<_MeetingRemindersSetting> {
  bool _value = AppSettings.defaultShowMeetingReminders;

  @override
  void initState() {
    super.initState();
    sl<AppSettings>().loadShowMeetingReminders().then((v) {
      if (mounted) setState(() => _value = v);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Row(
      children: [
        Text(
          'Show Meeting Reminders',
          style: TextStyle(color: c.textSecondary, fontSize: 13),
        ),
        const Spacer(),
        SizedBox(
          width: 180,
          child: Align(
            alignment: Alignment.centerRight,
            child: Checkbox(
              value: _value,
              onChanged: (val) {
                if (val == null) return;
                setState(() => _value = val);
                sl<AppSettings>().saveShowMeetingReminders(val);
                // Settings runs in the main window, beside the board.
                sl<MeetingReminderBoard>().setEnabled(val);
              },
            ),
          ),
        ),
      ],
    );
  }
}

class _InternalReplySignatureSetting extends StatefulWidget {
  const _InternalReplySignatureSetting();

  @override
  State<_InternalReplySignatureSetting> createState() =>
      _InternalReplySignatureSettingState();
}

class _InternalReplySignatureSettingState
    extends State<_InternalReplySignatureSetting> {
  bool _value = AppSettings.defaultHideSignatureForInternalReplies;

  @override
  void initState() {
    super.initState();
    sl<AppSettings>().loadHideSignatureForInternalReplies().then((v) {
      if (mounted) setState(() => _value = v);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Row(
      children: [
        Text(
          'Hide signature on internal replies',
          style: TextStyle(color: c.textSecondary, fontSize: 13),
        ),
        const Spacer(),
        SizedBox(
          width: 180,
          child: Align(
            alignment: Alignment.centerRight,
            child: Checkbox(
              value: _value,
              onChanged: (val) {
                if (val == null) return;
                setState(() => _value = val);
                sl<AppSettings>().saveHideSignatureForInternalReplies(val);
              },
            ),
          ),
        ),
      ],
    );
  }
}

class _ComposeFormatSetting extends StatefulWidget {
  const _ComposeFormatSetting();

  @override
  State<_ComposeFormatSetting> createState() => _ComposeFormatSettingState();
}

class _ComposeFormatSettingState extends State<_ComposeFormatSetting> {
  EmailBodyType _value = AppSettings.defaultComposeFormat;

  @override
  void initState() {
    super.initState();
    sl<AppSettings>().loadDefaultComposeFormat().then((v) {
      if (mounted) setState(() => _value = v);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Row(
      children: [
        Text(
          'Compose format',
          style: TextStyle(color: c.textSecondary, fontSize: 13),
        ),
        const Spacer(),
        SizedBox(
          width: 180,
          child: Container(
            height: 32,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            decoration: BoxDecoration(
              color: c.surfaceBase,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: c.separatorStrong),
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<EmailBodyType>(
                value: _value,
                isDense: true,
                isExpanded: true,
                dropdownColor: c.surfacePanel,
                style: TextStyle(color: c.textSecondary, fontSize: 13),
                items: const [
                  DropdownMenuItem(
                    value: EmailBodyType.html,
                    child: Text('Rich Text (HTML)'),
                  ),
                  DropdownMenuItem(
                    value: EmailBodyType.text,
                    child: Text('Plain Text'),
                  ),
                ],
                onChanged: (val) {
                  if (val == null) return;
                  setState(() => _value = val);
                  sl<AppSettings>().saveDefaultComposeFormat(val);
                },
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Signature editor for one account. A controlled component: the parent
/// (`_AccountsSectionState`) owns the persisted value and is notified of
/// every change via [onChanged]; this widget just renders whichever editor
/// matches the app's Compose Format preference. Read-only, with no
/// toolbar and Import HTML disabled, until the account's Edit button sets
/// [editable] — and while read-only it shows the signature as it will be
/// sent, merge tags resolved from [account]'s profile, not the template.
class _SignatureEditor extends StatefulWidget {
  const _SignatureEditor({
    super.key,
    required this.initialHtml,
    required this.account,
    required this.composeFormat,
    required this.editable,
    required this.onChanged,
  });

  /// The template, with its merge tags unresolved.
  final String initialHtml;

  /// Whose profile fills the merge tags in the read-only preview.
  final Account account;
  final EmailBodyType composeFormat;
  final bool editable;
  final ValueChanged<String> onChanged;

  @override
  State<_SignatureEditor> createState() => _SignatureEditorState();
}

class _SignatureEditorState extends State<_SignatureEditor> {
  final _htmlEditorKey = GlobalKey<HtmlEmailEditorState>();
  late final TextEditingController _plainController;

  @override
  void initState() {
    super.initState();
    _plainController =
        TextEditingController(text: ComposeBodyBuilder.stripHtml(_shownHtml));
  }

  /// What the editor shows: the template while editing, the merged
  /// signature otherwise.
  String get _shownHtml => widget.editable
      ? widget.initialHtml
      : SignatureMergeEngine.merge(widget.initialHtml, widget.account);

  @override
  void didUpdateWidget(_SignatureEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.editable != oldWidget.editable) {
      unawaited(_swapShown(leavingEdit: oldWidget.editable));
    } else if (!widget.editable &&
        (widget.account != oldWidget.account ||
            widget.initialHtml != oldWidget.initialHtml)) {
      // Saved profile fields (or another window's signature edit) change
      // what the preview resolves to.
      unawaited(_showContent(_shownHtml));
    }
  }

  /// What the editor serialised the template as on entering Edit — see
  /// [_swapShown].
  String? _editBaseline;

  /// Swaps the template for the preview, or back.
  ///
  /// Leaving Edit, the editor's last keystrokes are collected first: it
  /// debounces changes by 300 ms, and that pending change would otherwise
  /// fire *after* the preview was loaded, read the merged text out of the
  /// page and save it over the template — every merge tag gone.
  /// [_onHtmlChanged] drops anything arriving while read-only for the same
  /// reason. What is collected is saved only if it differs from how the
  /// editor itself serialised the template on the way in, not from the
  /// stored template: an imported file is kept byte for byte (see
  /// [_importHtml]), and the editor's copy of it can differ with nothing
  /// typed — Edit then Save would otherwise overwrite it with that copy.
  Future<void> _swapShown({required bool leavingEdit}) async {
    final editor = _htmlEditorKey.currentState;
    if (editor == null) {
      await _showContent(_shownHtml);
      return;
    }
    if (!leavingEdit) {
      await editor.setContent(widget.initialHtml);
      final baseline = await editor.getContent();
      if (mounted) _editBaseline = baseline;
      return;
    }
    final html = await editor.getContent();
    if (!mounted) return;
    final changed = _editBaseline != null && html != _editBaseline;
    _editBaseline = null;
    if (changed) widget.onChanged(html);
    // The preview has to be of what was just saved, not of an initialHtml
    // the parent has not rebuilt with yet.
    await _showContent(
      SignatureMergeEngine.merge(
        changed ? html : widget.initialHtml,
        widget.account,
      ),
    );
  }

  Future<void> _showContent(String html) async {
    if (widget.composeFormat == EmailBodyType.html) {
      await _htmlEditorKey.currentState?.setContent(html);
    } else {
      _plainController.text = ComposeBodyBuilder.stripHtml(html);
    }
  }

  void _onHtmlChanged(String html) {
    if (widget.editable) widget.onChanged(html);
  }

  @override
  void dispose() {
    _plainController.dispose();
    super.dispose();
  }

  void _savePlainText(String text) {
    widget.onChanged(ComposeBodyBuilder.plainToHtml(text));
  }

  Future<void> _onLinkRequested(BuildContext context) async {
    final editorState = _htmlEditorKey.currentState;
    if (editorState != null) await editorState.hide();
    if (!context.mounted) return;

    final url = await showInsertLinkDialog(context);

    if (mounted && editorState != null) await editorState.show();
    if (url != null && url.isNotEmpty) {
      _htmlEditorKey.currentState?.insertLink(url);
    }
  }

  static const _htmlTypes = XTypeGroup(
    label: 'HTML',
    extensions: ['html', 'htm'],
    mimeTypes: ['text/html'],
    uniformTypeIdentifiers: ['public.html'],
  );

  /// Replaces the signature with an HTML file's `<body>`. Merge tags in the
  /// file are kept unresolved, exactly as if typed into the editor.
  Future<void> _importHtml(BuildContext context) async {
    final file = await openFile(acceptedTypeGroups: const [_htmlTypes]);
    if (file == null || !mounted) return;
    final html = SignatureImport.fromBytes(await file.readAsBytes());
    if (!mounted) return;

    final editorState = _htmlEditorKey.currentState;
    final current = editorState != null
        ? await editorState.getContent()
        : _plainController.text;
    if (!context.mounted) return;
    if (ComposeBodyBuilder.stripHtml(current).trim().isNotEmpty) {
      // The HTML editor is a native view drawn above Flutter on the desktop,
      // so it has to be hidden for the dialog to be visible.
      await editorState?.hide();
      if (!context.mounted) return;
      final replace = await showDialog<bool>(
        context: context,
        builder: (ctx) => AdaptiveAlertDialog(
          title: const Text('Replace Signature'),
          content: Text('Replace the current signature with "${file.name}"?'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Replace'),
            ),
          ],
        ),
      );
      if (mounted) await editorState?.show();
      if (replace != true || !mounted) return;
    }

    // The file is stored as it is, not as the editor re-serialises it: the
    // HTML parser foster-parents text out of a <table>, so the editor's copy
    // of a template that wraps rows in IFEXISTS(..., <tr>…</tr>, ) would come
    // back with the call split from its row. Nothing is lost by skipping the
    // editor's sanitiser here — the merged signature still goes through it in
    // the compose editor's setContent. Loading content doesn't raise
    // onContentChanged, so the editor only replaces this once it's edited.
    widget.onChanged(html);
    if (editorState != null) {
      await editorState.setContent(html);
    } else {
      _plainController.text = ComposeBodyBuilder.stripHtml(html
              .replaceAll(
                  RegExp(r'<(style|script)\b[^>]*>.*?</\1\s*>',
                      caseSensitive: false, dotAll: true),
                  '')
              .replaceAll(RegExp(r'<!--.*?-->', dotAll: true), ''))
          .trim();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(
              'Signature',
              style: TextStyle(color: c.textSecondary, fontSize: 13),
            ),
            const Spacer(),
            TextButton.icon(
              onPressed:
                  widget.editable ? () => _importHtml(context) : null,
              icon: const Icon(Icons.file_open_outlined, size: 16),
              label: const Text('Import HTML…'),
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                textStyle: const TextStyle(fontSize: 12),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Container(
          height: 160,
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            color: c.surfaceBase,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: c.separatorStrong),
          ),
          child: widget.composeFormat == EmailBodyType.html
              ? HtmlEmailEditor(
                  key: _htmlEditorKey,
                  initialHtml: _shownHtml,
                  readOnly: !widget.editable,
                  onContentChanged: _onHtmlChanged,
                  onLinkRequested: () => _onLinkRequested(context),
                  onAttachRequested: (_) {},
                )
              : Padding(
                  padding: const EdgeInsets.all(10),
                  child: TextField(
                    controller: _plainController,
                    readOnly: !widget.editable,
                    maxLines: null,
                    expands: true,
                    textAlignVertical: TextAlignVertical.top,
                    style: TextStyle(color: c.textPrimary, fontSize: 13),
                    decoration: InputDecoration(
                      hintText: 'e.g.\n\n--\nJohn Smith',
                      hintStyle: TextStyle(color: c.textMuted, fontSize: 13),
                      border: InputBorder.none,
                      isCollapsed: true,
                    ),
                    onChanged: _savePlainText,
                  ),
                ),
        ),
        const SizedBox(height: 6),
        Text(
          'Merge tags: {{first_name}} {{last_name}} {{job_title}} {{phone}} '
          '{{mobile}} {{email}} {{address}} — also supports '
          'IFEXISTS(cond, then, else).',
          style: TextStyle(color: c.textMuted, fontSize: 11),
        ),
      ],
    );
  }
}

class _AccountsSection extends StatefulWidget {
  const _AccountsSection();

  @override
  State<_AccountsSection> createState() => _AccountsSectionState();
}

class _AccountsSectionState extends State<_AccountsSection> {
  Account? _selectedAccount;
  bool _isEditing = false;
  bool _reauthenticating = false;

  late TextEditingController _nameController;
  late TextEditingController _emailController;
  late TextEditingController _hostController;
  late TextEditingController _portController;
  late TextEditingController _smtpHostController;
  late TextEditingController _smtpPortController;
  bool _useSsl = true;
  bool _smtpUseSsl = false;

  // Nextcloud calendar (non-Apple platforms only)
  late TextEditingController _caldavUrlController;
  late TextEditingController _caldavUsernameController;
  late TextEditingController _caldavPasswordController;
  bool _nextcloudEnabled = false;

  // Profile fields, used as email signature merge tags.
  late TextEditingController _firstNameController;
  late TextEditingController _lastNameController;
  late TextEditingController _jobTitleController;
  late TextEditingController _phoneController;
  late TextEditingController _mobileController;
  late TextEditingController _addressController;
  late TextEditingController _phishingInboxController;

  EmailBodyType _composeFormat = AppSettings.defaultComposeFormat;

  @override
  void initState() {
    super.initState();
    _nameController = TextEditingController();
    _emailController = TextEditingController();
    _hostController = TextEditingController();
    _portController = TextEditingController();
    _smtpHostController = TextEditingController();
    _smtpPortController = TextEditingController();
    _caldavUrlController = TextEditingController();
    _caldavUsernameController = TextEditingController();
    _caldavPasswordController = TextEditingController();
    _firstNameController = TextEditingController();
    _lastNameController = TextEditingController();
    _jobTitleController = TextEditingController();
    _phoneController = TextEditingController();
    _mobileController = TextEditingController();
    _addressController = TextEditingController();
    _phishingInboxController = TextEditingController();
    sl<AppSettings>().loadDefaultComposeFormat().then((format) {
      if (mounted) setState(() => _composeFormat = format);
    });
  }

  @override
  void dispose() {
    _nameController.dispose();
    _emailController.dispose();
    _hostController.dispose();
    _portController.dispose();
    _smtpHostController.dispose();
    _smtpPortController.dispose();
    _caldavUrlController.dispose();
    _caldavUsernameController.dispose();
    _caldavPasswordController.dispose();
    _firstNameController.dispose();
    _lastNameController.dispose();
    _jobTitleController.dispose();
    _phoneController.dispose();
    _mobileController.dispose();
    _addressController.dispose();
    _phishingInboxController.dispose();
    super.dispose();
  }

  void _syncControllers(Account account) {
    _nameController.text = account.displayName;
    _emailController.text = account.emailAddress;
    _firstNameController.text = account.firstName;
    _lastNameController.text = account.lastName;
    _jobTitleController.text = account.jobTitle;
    _phoneController.text = account.phone;
    _mobileController.text = account.mobile;
    _addressController.text = account.address;
    _phishingInboxController.text = account.phishingInbox;
    if (account is ImapAccount) {
      _hostController.text = account.host;
      _portController.text = account.port.toString();
      _useSsl = account.useSsl;
      _smtpHostController.text = account.smtpHost;
      _smtpPortController.text = account.smtpPort.toString();
      _smtpUseSsl = account.smtpUseSsl;
      final caldav = account.nextcloudCalendarConfig;
      _nextcloudEnabled = caldav != null;
      _caldavUrlController.text = caldav?.serverUrl ?? '';
      _caldavUsernameController.text = caldav?.username ?? '';
      _caldavPasswordController.text = '';
    }
  }

  void _onSignatureChanged(String html) {
    final account = _selectedAccount;
    if (account == null || html == account.signatureHtml) return;
    context.read<AccountCubit>().updateAccount(account.copyWith(signatureHtml: html));
  }

  bool _fetchingProfile = false;

  Future<void> _fetchProfileFromDirectory() async {
    final account = _selectedAccount;
    if (account == null) return;
    setState(() => _fetchingProfile = true);
    final profile = await sl<AccountManager>().fetchOwnProfileFields(account.id);
    if (!mounted) return;
    setState(() {
      _fetchingProfile = false;
      if (profile != null) {
        if (profile.firstName.isNotEmpty) _firstNameController.text = profile.firstName;
        if (profile.lastName.isNotEmpty) _lastNameController.text = profile.lastName;
        if (profile.jobTitle.isNotEmpty) _jobTitleController.text = profile.jobTitle;
        if (profile.phone.isNotEmpty) _phoneController.text = profile.phone;
        if (profile.mobile.isNotEmpty) _mobileController.text = profile.mobile;
      }
    });
    if (profile == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
              'Could not fetch profile fields — check account permissions and try again.'),
        ),
      );
    }
  }

  void _loadCalDavPassword(String accountId) {
    sl<AccountManager>().loadCalDavPassword(accountId).then((p) {
      if (mounted) setState(() => _caldavPasswordController.text = p ?? '');
    });
  }

  void _confirmDeleteAccount(BuildContext context) {
    if (_selectedAccount == null) return;
    final account = _selectedAccount!;
    final name = account.displayName.isEmpty
        ? account.emailAddress
        : account.displayName;
    showDialog<void>(
      context: context,
      builder: (ctx) => AdaptiveAlertDialog(
        title: const Text('Delete Account'),
        content: Text(
          'Remove "$name" and all its cached data? This cannot be undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              Navigator.of(ctx).pop();
              context.read<AccountCubit>().removeAccount(account.id);
              setState(() {
                _selectedAccount = null;
                _isEditing = false;
              });
            },
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
  }

  /// Runs the OAuth sign-in flow again for the selected account.
  ///
  /// The account keeps working throughout — nothing is cleared up front, so
  /// cancelling the browser flow is a no-op. Needed whenever the app starts
  /// asking for a provider scope the stored token predates: providers won't add
  /// a scope on refresh, so the only way to get it is a fresh consent.
  Future<void> _reauthenticate(BuildContext context) async {
    final account = _selectedAccount;
    if (account == null) return;

    final messenger = ScaffoldMessenger.of(context);
    final accountCubit = context.read<AccountCubit>();
    setState(() => _reauthenticating = true);
    try {
      await accountCubit.reauthenticateOAuthAccount(account.id);
      messenger.showSnackBar(SnackBar(
        content: Text('Signed in again as ${account.emailAddress}.'),
      ));
    } on SignInSupersededException {
      // A second click took over; that attempt reports for itself.
    } catch (e) {
      // An AuthException's message is written for the user — "you signed in
      // as X, but this account is Y" — so show it without the type's prefix.
      messenger.showSnackBar(SnackBar(
        content: Text(
            'Sign-in failed: ${e is AuthException ? e.message : e}'),
        backgroundColor: Colors.red.shade700,
      ));
    } finally {
      if (mounted) setState(() => _reauthenticating = false);
    }
  }

  void _confirmClearCache(BuildContext context) {
    if (_selectedAccount == null) return;
    final account = _selectedAccount!;
    final name = account.displayName.isEmpty
        ? account.emailAddress
        : account.displayName;
    showDialog<void>(
      context: context,
      builder: (ctx) => AdaptiveAlertDialog(
        title: const Text('Clear Cache'),
        content: Text(
          'Clear the locally cached mail for "$name"? The account stays '
          'signed in and everything re-downloads from the server. Use this '
          'if cached messages look stale or incomplete.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () async {
              final messenger = ScaffoldMessenger.of(context);
              final accountCubit = context.read<AccountCubit>();
              Navigator.of(ctx).pop();
              final error = await accountCubit.clearCache(account.id);
              messenger.showSnackBar(
                SnackBar(
                  content: Text(
                    error == null
                        ? 'Cache cleared. Refresh a folder to re-download.'
                        : 'Failed to clear cache: $error',
                  ),
                ),
              );
            },
            child: const Text('Clear'),
          ),
        ],
      ),
    );
  }

  void _saveChanges() {
    if (_selectedAccount == null) return;

    final phishingInbox = _phishingInboxController.text.trim();
    if (phishingInbox.isNotEmpty && !phishingInbox.contains('@')) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('Phishing Inbox must be an email address, or empty'),
      ));
      return;
    }

    NextcloudCalendarConfig? caldavConfig;
    if (_selectedAccount is ImapAccount && _nextcloudEnabled) {
      final url = _caldavUrlController.text.trim();
      final user = _caldavUsernameController.text.trim();
      if (url.isNotEmpty && user.isNotEmpty) {
        caldavConfig = NextcloudCalendarConfig(serverUrl: url, username: user);
      }
    }

    final updated = switch (_selectedAccount!) {
      // Client ID/Secret/Tenant ID are not editable here — they're set once
      // at sign-in and pinned to whatever token was actually issued under
      // them; copyWith leaves clientId untouched by not passing it.
      MicrosoftAccount a => a.copyWith(
          displayName: _nameController.text,
          emailAddress: _emailController.text,
          firstName: _firstNameController.text,
          lastName: _lastNameController.text,
          jobTitle: _jobTitleController.text,
          phone: _phoneController.text,
          mobile: _mobileController.text,
          address: _addressController.text,
          phishingInbox: phishingInbox,
        ),
      GmailAccount a => a.copyWith(
          displayName: _nameController.text,
          emailAddress: _emailController.text,
          firstName: _firstNameController.text,
          lastName: _lastNameController.text,
          jobTitle: _jobTitleController.text,
          phone: _phoneController.text,
          mobile: _mobileController.text,
          address: _addressController.text,
          phishingInbox: phishingInbox,
        ),
      ImapAccount a => a.copyWith(
          displayName: _nameController.text,
          emailAddress: _emailController.text,
          firstName: _firstNameController.text,
          lastName: _lastNameController.text,
          jobTitle: _jobTitleController.text,
          phone: _phoneController.text,
          mobile: _mobileController.text,
          address: _addressController.text,
          phishingInbox: phishingInbox,
          host: _hostController.text,
          port: int.tryParse(_portController.text) ?? a.port,
          useSsl: _useSsl,
          smtpHost: _smtpHostController.text,
          smtpPort: int.tryParse(_smtpPortController.text) ?? a.smtpPort,
          smtpUseSsl: _smtpUseSsl,
          nextcloudCalendarConfig: caldavConfig,
        ),
    };

    // Persist CalDAV password if provided
    if (updated is ImapAccount) {
      final pw = _caldavPasswordController.text;
      if (pw.isNotEmpty) {
        sl<AccountManager>().saveCalDavPassword(updated.id, pw);
      } else if (!_nextcloudEnabled) {
        // Cleared — remove stored password
        sl<AccountManager>().saveCalDavPassword(updated.id, '');
      }
    }

    context.read<AccountCubit>().updateAccount(updated);
    setState(() {
      _selectedAccount = updated;
      _isEditing = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return BlocBuilder<AccountCubit, AccountState>(
      builder: (context, state) {
        if (state is! AccountsLoaded) {
          return const Center(child: Text('No accounts configured'));
        }

        final accounts = state.accounts;

        // After a save/delete the local _selectedAccount reference may no
        // longer match any item in the new state (different instance). Always
        // re-anchor it to the matching object from state by ID so the
        // DropdownButton value is guaranteed to be in its items list.
        if (_selectedAccount != null) {
          final fresh = accounts.cast<Account?>().firstWhere(
            (a) => a!.id == _selectedAccount!.id,
            orElse: () => null,
          );
          if (fresh == null) {
            _selectedAccount = null; // account was deleted
          } else if (!identical(fresh, _selectedAccount)) {
            _selectedAccount = fresh; // account was updated
          }
        }

        if (_selectedAccount == null) {
          if (accounts.isEmpty) {
            return const Center(child: Text('No accounts configured'));
          }
          _selectedAccount = state.activeAccount;
          _syncControllers(_selectedAccount!);
        }

        final signature = _SignatureEditor(
          key: ValueKey(_selectedAccount!.id),
          initialHtml: _selectedAccount!.signatureHtml,
          account: _selectedAccount!,
          composeFormat: _composeFormat,
          editable: _isEditing,
          onChanged: _onSignatureChanged,
        );

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(
                  'Select Account',
                  style: TextStyle(
                    color: c.textSecondary,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(width: 24),
                const Spacer(),
                Flexible(
                  child: Container(
                    height: 32,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    decoration: BoxDecoration(
                      color: c.surfaceBase,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: c.separatorStrong),
                    ),
                    child: DropdownButtonHideUnderline(
                      child: DropdownButton<Account>(
                        value: _selectedAccount,
                        isDense: true,
                        isExpanded: true,
                        dropdownColor: c.surfacePanel,
                        style: TextStyle(
                          color: c.textSecondary,
                          fontSize: 13,
                          overflow: TextOverflow.ellipsis,
                        ),
                        items: accounts.map((account) {
                          return DropdownMenuItem(
                            value: account,
                            child: Text(
                              account.displayName.isEmpty
                                  ? account.emailAddress
                                  : account.displayName,
                              overflow: TextOverflow.ellipsis,
                            ),
                          );
                        }).toList(),
                        onChanged: _isEditing
                            ? null
                            : (account) {
                                if (account != null) {
                                  setState(() {
                                    _selectedAccount = account;
                                    _syncControllers(account);
                                  });
                                }
                              },
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 32),
            if (_selectedAccount != null)
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // On the desktop the signature editor is html_view's
                    // native overlay (WebView2/WKWebView), whose screen
                    // position is only recalculated on layout/window-resize,
                    // never on scroll deltas — nested in a SingleChildScrollView
                    // it visually detaches from the rest of the form as soon
                    // as you scroll, so there it gets its own fixed area below
                    // (matching how compose_dialog.dart places it). On a phone
                    // the editor is a real platform view that scrolls with the
                    // form, and the fixed area was the problem: with the
                    // keyboard up it left the fields a few lines of scroll
                    // space under a 160px box that looked to be covering them.
                    Expanded(
                      child: SingleChildScrollView(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                      _AccountDetailRow(
                        label: 'Name',
                        value: _selectedAccount!.displayName,
                        isEditing: _isEditing,
                        controller: _nameController,
                      ),
                      _AccountDetailRow(
                        label: 'Email',
                        value: _selectedAccount!.emailAddress,
                        isEditing: _isEditing,
                        controller: _emailController,
                      ),
                      Row(
                        children: [
                          _SectionSubheader(label: 'Profile'),
                          const Spacer(),
                          if (_isEditing &&
                              (_selectedAccount is MicrosoftAccount ||
                                  _selectedAccount is GmailAccount))
                            TextButton(
                              onPressed: _fetchingProfile
                                  ? null
                                  : _fetchProfileFromDirectory,
                              style: TextButton.styleFrom(
                                padding: EdgeInsets.zero,
                                minimumSize: Size.zero,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                textStyle: const TextStyle(fontSize: 11),
                              ),
                              child: Text(_fetchingProfile
                                  ? 'Fetching…'
                                  : 'Fetch from ${_selectedAccount is MicrosoftAccount ? 'Microsoft' : 'Google'}'),
                            ),
                        ],
                      ),
                      _AccountDetailRow(
                        label: 'First Name',
                        value: _selectedAccount!.firstName,
                        isEditing: _isEditing,
                        controller: _firstNameController,
                      ),
                      _AccountDetailRow(
                        label: 'Last Name',
                        value: _selectedAccount!.lastName,
                        isEditing: _isEditing,
                        controller: _lastNameController,
                      ),
                      _AccountDetailRow(
                        label: 'Job Title',
                        value: _selectedAccount!.jobTitle,
                        isEditing: _isEditing,
                        controller: _jobTitleController,
                      ),
                      _AccountDetailRow(
                        label: 'Phone',
                        value: _selectedAccount!.phone,
                        isEditing: _isEditing,
                        controller: _phoneController,
                      ),
                      _AccountDetailRow(
                        label: 'Mobile',
                        value: _selectedAccount!.mobile,
                        isEditing: _isEditing,
                        controller: _mobileController,
                      ),
                      _AccountDetailRow(
                        label: 'Address',
                        value: _selectedAccount!.address,
                        isEditing: _isEditing,
                        controller: _addressController,
                      ),
                      _AccountDetailRow(
                        label: 'Type',
                        value: switch (_selectedAccount!) {
                          MicrosoftAccount(isNightmailServer: true) =>
                            'NightMail Server',
                          MicrosoftAccount() => 'Microsoft',
                          GmailAccount() => 'Gmail',
                          ImapAccount() => 'IMAP',
                        },
                      ),
                      // Not editable: Client ID is pinned to whatever the
                      // account actually signed in with (see AccountManager
                      // and MicrosoftAccount.clientId) — changing it here
                      // without a fresh sign-in would break this account's
                      // own token refresh.
                      // Not editable either: the endpoints are what the
                      // server published when the account was added.
                      if (_selectedAccount case MicrosoftAccount(
                        :final server?,
                      ))
                        _AccountDetailRow(
                          label: 'Server',
                          value: server.serverUrl ?? server.graphBaseUrl,
                        ),
                      if (_selectedAccount is MicrosoftAccount)
                        _AccountDetailRow(
                          label: 'Client ID',
                          value: (_selectedAccount as MicrosoftAccount)
                                  .clientId ??
                              '(default)',
                        ),
                      if (_selectedAccount is GmailAccount)
                        _AccountDetailRow(
                          label: 'Client ID',
                          value:
                              (_selectedAccount as GmailAccount).clientId ??
                                  '(default)',
                        ),
                      // Empty is the platform default — see
                      // EmailRepositoryImpl.reportPhishing.
                      _AccountDetailRow(
                        label: 'Phishing Inbox',
                        value: _selectedAccount!.phishingInbox.isEmpty
                            ? '(platform default)'
                            : _selectedAccount!.phishingInbox,
                        isEditing: _isEditing,
                        controller: _phishingInboxController,
                        keyboardType: TextInputType.emailAddress,
                      ),
                      if (_selectedAccount is ImapAccount) ...[
                        _SectionSubheader(label: 'Incoming (IMAP)'),
                        _AccountDetailRow(
                          label: 'Host',
                          value: (_selectedAccount as ImapAccount).host,
                          isEditing: _isEditing,
                          controller: _hostController,
                        ),
                        _AccountDetailRow(
                          label: 'Port',
                          value: (_selectedAccount as ImapAccount).port.toString(),
                          isEditing: _isEditing,
                          controller: _portController,
                          keyboardType: TextInputType.number,
                        ),
                        _SslRow(
                          label: 'SSL',
                          value: (_selectedAccount as ImapAccount).useSsl,
                          isEditing: _isEditing,
                          onChanged: (val) => setState(() => _useSsl = val),
                          editingValue: _useSsl,
                        ),
                        _SectionSubheader(label: 'Outgoing (SMTP)'),
                        _AccountDetailRow(
                          label: 'Host',
                          value: (_selectedAccount as ImapAccount).smtpHost,
                          isEditing: _isEditing,
                          controller: _smtpHostController,
                        ),
                        _AccountDetailRow(
                          label: 'Port',
                          value: (_selectedAccount as ImapAccount).smtpPort.toString(),
                          isEditing: _isEditing,
                          controller: _smtpPortController,
                          keyboardType: TextInputType.number,
                        ),
                        _SslRow(
                          label: 'SSL',
                          value: (_selectedAccount as ImapAccount).smtpUseSsl,
                          isEditing: _isEditing,
                          onChanged: (val) => setState(() => _smtpUseSsl = val),
                          editingValue: _smtpUseSsl,
                        ),
                        _SectionSubheader(label: 'Calendar'),
                        if (_isApplePlatform &&
                            !(_isEditing
                                ? _nextcloudEnabled
                                : (_selectedAccount as ImapAccount)
                                        .nextcloudCalendarConfig !=
                                    null))
                          const _AccountDetailRow(
                            label: 'Source',
                            value: 'System Calendar (EventKit)',
                          ),
                        _SslRow(
                          label: 'Nextcloud',
                          value: (_selectedAccount as ImapAccount)
                                  .nextcloudCalendarConfig !=
                              null,
                          isEditing: _isEditing,
                          editingValue: _nextcloudEnabled,
                          onChanged: (val) =>
                              setState(() => _nextcloudEnabled = val),
                        ),
                        if (_isEditing && _nextcloudEnabled ||
                            !_isEditing &&
                                (_selectedAccount as ImapAccount)
                                        .nextcloudCalendarConfig !=
                                    null) ...[
                          _AccountDetailRow(
                            label: 'Server URL',
                            value: (_selectedAccount as ImapAccount)
                                    .nextcloudCalendarConfig
                                    ?.serverUrl ??
                                '',
                            isEditing: _isEditing,
                            controller: _caldavUrlController,
                          ),
                          _AccountDetailRow(
                            label: 'Username',
                            value: (_selectedAccount as ImapAccount)
                                    .nextcloudCalendarConfig
                                    ?.username ??
                                '',
                            isEditing: _isEditing,
                            controller: _caldavUsernameController,
                          ),
                          if (_isEditing)
                            _AccountDetailRow(
                              label: 'Password',
                              value: '',
                              isEditing: true,
                              controller: _caldavPasswordController,
                              obscureText: true,
                            ),
                        ],
                      ],
                            if (isTouchPlatform) ...[
                              const SizedBox(height: 12),
                              signature,
                            ],
                          ],
                        ),
                      ),
                    ),
                    if (!isTouchPlatform) ...[
                      const SizedBox(height: 12),
                      signature,
                    ],
                  ],
                ),
              ),
            const SizedBox(height: 16),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                // OAuth accounts only — IMAP signs in with a stored password,
                // re-entered through the Edit fields rather than a browser flow.
                if (_selectedAccount is! ImapAccount)
                  TextButton(
                    onPressed:
                        _reauthenticating ? null : () => _reauthenticate(context),
                    style: TextButton.styleFrom(
                      textStyle: const TextStyle(fontSize: 13),
                    ),
                    child: Text(
                      _reauthenticating ? 'Signing In…' : 'Sign In Again',
                    ),
                  ),
                TextButton(
                  onPressed: () => _confirmClearCache(context),
                  style: TextButton.styleFrom(
                    textStyle: const TextStyle(fontSize: 13),
                  ),
                  child: const Text('Clear Cache'),
                ),
                TextButton(
                  onPressed: () => _confirmDeleteAccount(context),
                  style: TextButton.styleFrom(
                    foregroundColor: Colors.red,
                    textStyle: const TextStyle(fontSize: 13),
                  ),
                  child: const Text('Delete Account'),
                ),
                ElevatedButton(
                  onPressed: () {
                    if (_isEditing) {
                      _saveChanges();
                    } else {
                      setState(() {
                        _isEditing = true;
                        _syncControllers(_selectedAccount!);
                      });
                      if (_selectedAccount is ImapAccount) {
                        _loadCalDavPassword(_selectedAccount!.id);
                      }
                    }
                  },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.accent,
                    foregroundColor: Colors.white,
                    elevation: 0,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                  child: Text(_isEditing ? 'Save' : 'Edit'),
                ),
              ],
            ),
          ],
        );
      },
    );
  }
}

class _SectionSubheader extends StatelessWidget {
  const _SectionSubheader({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 8),
      child: Text(
        label,
        style: TextStyle(
          color: c.textMuted,
          fontSize: 11,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.5,
        ),
      ),
    );
  }
}

class _SslRow extends StatelessWidget {
  const _SslRow({
    required this.label,
    required this.value,
    required this.isEditing,
    required this.editingValue,
    required this.onChanged,
  });

  final String label;
  final bool value;
  final bool isEditing;
  final bool editingValue;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        children: [
          SizedBox(
            width: 100,
            child: Text(
              label,
              style: TextStyle(color: c.textMuted, fontSize: 13),
            ),
          ),
          if (isEditing)
            AdaptiveSwitch(
              value: editingValue,
              onChanged: onChanged,
              activeThumbColor: Colors.white,
              activeTrackColor: AppColors.accent,
            )
          else
            Text(
              value ? 'Yes' : 'No',
              style: TextStyle(
                color: c.textSecondary,
                fontSize: 13,
                fontWeight: FontWeight.w500,
              ),
            ),
        ],
      ),
    );
  }
}

class _SecuritySection extends StatefulWidget {
  const _SecuritySection();

  @override
  State<_SecuritySection> createState() => _SecuritySectionState();
}

class _SecuritySectionState extends State<_SecuritySection> {
  List<String> _domains = [];
  Set<String> _selectedDomains = {};
  int? _lastSelectedIndex;

  @override
  void initState() {
    super.initState();
    _loadDomains();
  }

  Future<void> _loadDomains() async {
    final domains = await sl<AppSettings>().loadExternalImageDomains();
    if (mounted) {
      setState(() => _domains = domains.toList()..sort());
    }
  }

  void _handleTap(int index) {
    final domain = _domains[index];
    final isShift = HardwareKeyboard.instance.isShiftPressed;
    final isMeta = HardwareKeyboard.instance.isMetaPressed ||
        HardwareKeyboard.instance.isControlPressed;

    setState(() {
      if (isShift && _lastSelectedIndex != null) {
        final lo = _lastSelectedIndex! < index ? _lastSelectedIndex! : index;
        final hi = _lastSelectedIndex! > index ? _lastSelectedIndex! : index;
        _selectedDomains = {for (int i = lo; i <= hi; i++) _domains[i]};
      } else if (isMeta) {
        final next = Set<String>.from(_selectedDomains);
        if (next.contains(domain)) {
          next.remove(domain);
        } else {
          next.add(domain);
          _lastSelectedIndex = index;
        }
        _selectedDomains = next;
      } else {
        _selectedDomains = {domain};
        _lastSelectedIndex = index;
      }
    });
  }

  Future<void> _removeSelected() async {
    await sl<AppSettings>().removeExternalImageDomains(_selectedDomains);
    if (!mounted) return;
    setState(() {
      _selectedDomains = {};
      _lastSelectedIndex = null;
    });
    await _loadDomains();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Approved Image Domains',
          style: TextStyle(
            color: c.textSecondary,
            fontSize: 13,
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          'External images are automatically loaded from these domains.',
          style: TextStyle(color: c.textMuted, fontSize: 12),
        ),
        const SizedBox(height: 12),
        Expanded(
          child: Container(
            decoration: BoxDecoration(
              border: Border.all(color: c.separatorStrong),
              borderRadius: BorderRadius.circular(8),
            ),
            clipBehavior: Clip.antiAlias,
            child: _domains.isEmpty
                ? Center(
                    child: Text(
                      'No approved domains',
                      style: TextStyle(color: c.textMuted, fontSize: 13),
                    ),
                  )
                : ListView.separated(
                    itemCount: _domains.length,
                    separatorBuilder: (_, _) =>
                        Divider(height: 1, thickness: 1, color: c.separator),
                    itemBuilder: (context, index) {
                      final domain = _domains[index];
                      final isSelected = _selectedDomains.contains(domain);
                      return GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => _handleTap(index),
                        child: Container(
                          color: isSelected ? c.selectionBg : null,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 9),
                          child: Text(
                            domain,
                            style: TextStyle(
                              color: isSelected
                                  ? AppColors.accent
                                  : c.textSecondary,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ),
        const SizedBox(height: 12),
        Align(
          alignment: Alignment.bottomRight,
          child: ElevatedButton(
            onPressed: _selectedDomains.isEmpty ? null : _removeSelected,
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.red.shade700,
              disabledBackgroundColor: c.surfaceBase,
              foregroundColor: Colors.white,
              disabledForegroundColor: c.textMuted,
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
              ),
            ),
            child: const Text('Remove'),
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Mobile settings navigation
// ---------------------------------------------------------------------------

class _MobileSettingsPage extends StatelessWidget {
  const _MobileSettingsPage();

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final sections = SettingsSection.values.toList()
      ..sort((a, b) => a.label.toLowerCase().compareTo(b.label.toLowerCase()));

    return Scaffold(
      backgroundColor: c.surfacePanel,
      appBar: AppBar(
        title: Text(
          'Settings',
          style: TextStyle(
            color: c.textPrimary,
            fontSize: 17,
            fontWeight: FontWeight.w600,
          ),
        ),
        backgroundColor: c.surfacePanel,
        elevation: 0,
        iconTheme: IconThemeData(color: c.textMuted),
      ),
      // The AppBar covers the top inset; this covers the home indicator.
      body: SafeArea(
        top: false,
        child: ListView.separated(
        itemCount: sections.length,
        separatorBuilder: (_, _) => Divider(height: 1, color: c.separator),
        itemBuilder: (context, index) {
          final section = sections[index];
          return ListTile(
            title: Text(
              section.label,
              style: TextStyle(color: c.textSecondary, fontSize: 15),
            ),
            trailing: Icon(Icons.chevron_right_rounded, color: c.textMuted),
            onTap: () {
              final themeCubit = context.read<ThemeCubit>();
              final accountCubit = context.read<AccountCubit>();
              final pollerCubit = context.read<MailPollerCubit>();
              final listBloc = context.read<EmailListBloc?>();
              Navigator.of(context).push<void>(
                MaterialPageRoute(
                  builder: (_) => MultiBlocProvider(
                    providers: [
                      BlocProvider.value(value: themeCubit),
                      BlocProvider.value(value: accountCubit),
                      BlocProvider.value(value: pollerCubit),
                      if (listBloc != null) BlocProvider.value(value: listBloc),
                    ],
                    child: _MobileSettingsSectionPage(section: section),
                  ),
                ),
              );
            },
          );
        },
        ),
      ),
    );
  }
}

class _MobileSettingsSectionPage extends StatelessWidget {
  const _MobileSettingsSectionPage({required this.section});

  final SettingsSection section;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Scaffold(
      backgroundColor: c.surfacePanel,
      appBar: AppBar(
        title: Text(
          section.label,
          style: TextStyle(
            color: c.textPrimary,
            fontSize: 17,
            fontWeight: FontWeight.w600,
          ),
        ),
        backgroundColor: c.surfacePanel,
        elevation: 0,
        iconTheme: IconThemeData(color: c.textMuted),
      ),
      body: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: switch (section) {
            SettingsSection.about => const _AboutSection(),
            SettingsSection.accounts => const _AccountsSection(),
            SettingsSection.ai => const AiSettingsPage(),
            SettingsSection.appearance => const _AppearanceSection(),
            SettingsSection.general => const _GeneralSection(),
            SettingsSection.outOfOffice => const OutOfOfficePage(),
            SettingsSection.rules => const MailRulesPage(),
            SettingsSection.security => const _SecuritySection(),
          },
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------

class _AccountDetailRow extends StatelessWidget {
  const _AccountDetailRow({
    required this.label,
    required this.value,
    this.isEditing = false,
    this.controller,
    this.keyboardType,
    this.obscureText = false,
  });

  final String label;
  final String value;
  final bool isEditing;
  final TextEditingController? controller;
  final TextInputType? keyboardType;
  final bool obscureText;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: 100,
            child: Text(
              label,
              style: TextStyle(
                color: c.textMuted,
                fontSize: 13,
              ),
            ),
          ),
          Expanded(
            child: isEditing && controller != null
                ? SizedBox(
                    height: touchRowHeight(36),
                    child: TextField(
                      controller: controller,
                      keyboardType: keyboardType,
                      obscureText: obscureText,
                      style: TextStyle(
                        color: c.textSecondary,
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                      ),
                      decoration: InputDecoration(
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                          borderSide: BorderSide(color: c.separatorStrong),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                          borderSide: const BorderSide(color: AppColors.accent),
                        ),
                      ),
                    ),
                  )
                : Text(
                    value,
                    style: TextStyle(
                      color: c.textSecondary,
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}
