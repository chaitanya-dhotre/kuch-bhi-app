import 'dart:async';
import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';

import '../../../core/constants/app_strings.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_type.dart';
import '../../../core/utils/username_rules.dart';
import '../../../core/widgets/floating.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/widgets/app_avatar.dart';
import '../../../core/widgets/app_button.dart';
import '../../../core/widgets/app_dialog.dart';
import '../../../core/widgets/app_field.dart';
import '../../../core/widgets/app_sheet.dart';
import '../../../core/widgets/app_toast.dart';
import '../../../core/widgets/photo_picker_badge.dart';
import '../../../core/widgets/status_banner.dart';
import '../../../domain/entities/user.dart';
import '../../../domain/repositories/auth_repository.dart';
import '../../../features/auth/providers/auth_provider.dart';
import '../../../infrastructure/offline/connectivity_signal.dart';
import '../../chat/message_offline_policy.dart';
import 'crop_photo_screen.dart';

class EditProfileScreen extends ConsumerStatefulWidget {
  const EditProfileScreen({super.key});

  @override
  ConsumerState<EditProfileScreen> createState() => _EditProfileScreenState();
}

class _EditProfileScreenState extends ConsumerState<EditProfileScreen> {
  final _nameController = TextEditingController();
  final _usernameController = TextEditingController();
  final _aboutController = TextEditingController();
  final _touched = <String>{};
  bool _saving = false;
  bool _allowPop = false;
  bool _clearAvatar = false;
  File? _pickedImage;
  String? _takenUsername;

  // I1: the strip clears 250ms after reconnect.
  bool _stripVisible = false;
  Timer? _stripTimer;

  @override
  void initState() {
    super.initState();
    final user = _currentUser();
    if (user != null) {
      _nameController.text = user.displayName;
      _usernameController.text = user.username;
      _aboutController.text = user.about ?? '';
    }
    _stripVisible = !_online;
  }

  @override
  void dispose() {
    _stripTimer?.cancel();
    _nameController.dispose();
    _usernameController.dispose();
    _aboutController.dispose();
    deleteTempPhoto(_pickedImage); // F22: the save has read it by now
    super.dispose();
  }

  User? _currentUser() {
    final s = ref.read(authProvider).valueOrNull;
    return s is AuthAuthenticated ? s.user : null;
  }

  bool get _online => ref.read(isOnlineProvider).valueOrNull ?? true;

  String get _username => _usernameController.text.trim().toLowerCase();

  String? get _nameError =>
      _nameController.text.trim().isEmpty ? 'Enter a display name' : null;

  String? get _usernameError {
    final raw = _usernameController.text.trim();
    final error = validateUsername(raw);
    if (error != null) return error;
    if (_takenUsername == _username) return kUsernameTakenCopy;
    return null;
  }

  bool _dirty(User user) =>
      _nameController.text.trim() != user.displayName ||
      _username != user.username ||
      _aboutController.text.trim() != (user.about ?? '') ||
      _pickedImage != null ||
      _clearAvatar;

  void _edited(String field) => setState(() {
        _touched.add(field);
        if (field == 'username' && _takenUsername != _username) {
          _takenUsername = null;
        }
      });

  /// F3: the C4a sheet. Remove shows only when there is a photo to remove.
  Future<void> _openPhotoSheet() async {
    if (_saving) return;
    final user = _currentUser();
    final hasPhoto =
        _pickedImage != null || (!_clearAvatar && user?.avatarUrl != null);
    final choice = await showAppSheet<String>(
      context: context,
      builder: (sheetContext) => AppSheetChrome(
        title: 'Profile photo',
        children: [
          SheetActionRow(
            key: const ValueKey('photo-sheet-gallery'),
            icon: AppIcons.photos,
            label: 'Choose from gallery',
            onTap: () => Navigator.of(sheetContext).pop('gallery'),
          ),
          SheetActionRow(
            key: const ValueKey('photo-sheet-camera'),
            icon: AppIcons.camera,
            label: 'Take photo',
            onTap: () => Navigator.of(sheetContext).pop('camera'),
          ),
          if (hasPhoto)
            SheetActionRow(
              key: const ValueKey('photo-sheet-remove'),
              icon: AppIcons.delete,
              label: 'Remove photo',
              destructive: true,
              onTap: () => Navigator.of(sheetContext).pop('remove'),
            ),
        ],
      ),
    );
    if (!mounted) return;
    switch (choice) {
      case 'gallery':
        await _pickImage(ImageSource.gallery);
      case 'camera':
        await _pickImage(ImageSource.camera);
      case 'remove':
        await _removePhoto();
    }
  }

  /// F3: staged like a picked photo; Save sends the clear.
  Future<void> _removePhoto() async {
    final ok = await showConfirmDialog(
      context: context,
      title: 'Remove profile photo?',
      body: 'Friends will see your initials after you save.',
      confirmLabel: 'Remove',
      confirmIcon: AppIcons.delete,
      destructive: true,
    );
    if (!ok || !mounted) return;
    deleteTempPhoto(_pickedImage);
    setState(() {
      _pickedImage = null;
      // Nothing to clear on the server when only a picked photo was there.
      _clearAvatar = _currentUser()?.avatarUrl != null;
    });
  }

  Future<void> _pickImage(ImageSource source) async {
    if (_saving) return;
    final cropped = await pickCroppedPhoto(context, source: source);
    if (cropped != null && !mounted) deleteTempPhoto(cropped);
    if (cropped != null && mounted) {
      deleteTempPhoto(_pickedImage);
      setState(() {
        _pickedImage = cropped;
        _clearAvatar = false;
      });
    }
  }

  Future<void> _save() async {
    FocusScope.of(context).unfocus();
    setState(() {
      _saving = true;
      _takenUsername = null;
    });
    final timeout = Duration(seconds: _pickedImage != null ? 30 : 8);
    final oldUrl = _currentUser()?.avatarUrl;
    try {
      await ref
          .read(authProvider.notifier)
          .updateProfile(
            displayName: _nameController.text.trim(),
            username: _username,
            about: _aboutController.text.trim(),
            avatarFile: _pickedImage,
            clearAvatar: _clearAvatar,
          )
          .timeout(timeout);
      // F3: drop the old photo's bytes from this phone's image caches.
      if (oldUrl != null && oldUrl != _currentUser()?.avatarUrl) {
        unawaited(
          CachedNetworkImage.evictFromCache(oldUrl).catchError((_) => false),
        );
      }
      if (!mounted) return;
      showToast(context, 'Profile updated');
      Navigator.of(context).pop();
    } on UsernameTakenException {
      if (mounted) setState(() => _takenUsername = _username);
    } catch (e) {
      debugPrint('[Profile] save failed: $e');
      if (mounted) showToast(context, kSaveFailedCopy, error: true);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _onPopBlocked() async {
    if (_saving) return;
    final discard = await showConfirmDialog(
      context: context,
      title: 'Discard changes?',
      body: "Your edits won't be saved.",
      confirmLabel: 'Discard',
      cancelLabel: 'Keep editing',
    );
    if (discard == true && mounted) {
      setState(() => _allowPop = true);
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    ref.listen<AsyncValue<bool>>(isOnlineProvider, (_, next) {
      final online = next.valueOrNull ?? true;
      _stripTimer?.cancel();
      if (!online) {
        setState(() => _stripVisible = true);
      } else {
        _stripTimer = Timer(const Duration(milliseconds: 250), () {
          if (mounted) setState(() => _stripVisible = false);
        });
      }
    });
    final online = ref.watch(isOnlineProvider).valueOrNull ?? true;
    final authState = ref.watch(authProvider).valueOrNull;
    final user = authState is AuthAuthenticated ? authState.user : null;
    if (user == null) {
      return Scaffold(
        backgroundColor: t.bg,
        body: FloatingPage(
          title: 'Edit profile',
          child: const SizedBox.shrink(),
        ),
      );
    }

    final dirty = _dirty(user);
    final valid = _nameError == null && _usernameError == null;
    final canSave = dirty && valid && online && !_saving;
    final avatarUrl = _clearAvatar ? null : user.avatarUrl;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);

    return PopScope(
      canPop: _allowPop || (!_saving && !dirty),
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _onPopBlocked();
      },
      child: Scaffold(
        backgroundColor: t.bg,
        body: FloatingPage(
          title: 'Edit profile',
          actions: [
            // I2: offline dims Save exactly once, with one hint below.
            Opacity(
              opacity: online ? 1 : .38,
              child: FloatingSurface(
                child: Container(
                  height: kFloatingSize,
                  // 16 around the word, with the button's own 12.
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: AppButton(
                    variant: AppButtonVariant.text,
                    onPressed: canSave ? _save : null,
                    busy: _saving,
                    child: const Text('Save'),
                  ),
                ),
              ),
            ),
          ],
          below: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              OfflineNote(visible: _stripVisible),
              if (!online)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
                  child: Text(
                    kOfflineActionHint,
                    textAlign: TextAlign.end,
                    style: TextStyle(
                      fontSize: AppType.footnote,
                      height: 18 / AppType.footnote,
                      color: t.inkSoft,
                    ),
                  ),
                ),
            ],
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const TopRoom(),
                Center(
                  child: Semantics(
                    button: true,
                    label: 'Change profile photo',
                    excludeSemantics: true,
                    child: GestureDetector(
                      onTap: _openPhotoSheet,
                      child: Stack(
                        children: [
                          AnimatedSwitcher(
                            duration: reduceMotion
                                ? Duration.zero
                                : WarmPopTokens.motionFast,
                            child: AppAvatar(
                              key: ValueKey(
                                  _pickedImage?.path ?? avatarUrl ?? ''),
                              image: _pickedImage != null
                                  ? FileImage(_pickedImage!)
                                  : null,
                              url: avatarUrl,
                              initials: initialsOf(user.displayName),
                              radius: 48,
                            ),
                          ),
                          Positioned(
                            bottom: 0,
                            right: 0,
                            child: PhotoPickerBadge(onTap: _openPhotoSheet),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 32),
                TextField(
                  controller: _nameController,
                  readOnly: _saving,
                  maxLength: 50,
                  textCapitalization: TextCapitalization.words,
                  textInputAction: TextInputAction.next,
                  style: TextStyle(fontSize: AppType.body, height: 22 / AppType.body, color: t.ink),
                  onChanged: (_) => _edited('name'),
                  decoration: appFieldDecoration(context, label: 'Display name')
                      .copyWith(
                    error: _touched.contains('name') && _nameError != null
                        ? appFieldError(context, _nameError!)
                        : null,
                  ),
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: _usernameController,
                  readOnly: _saving,
                  autocorrect: false,
                  enableSuggestions: false,
                  textInputAction: TextInputAction.next,
                  style: TextStyle(fontSize: AppType.body, height: 22 / AppType.body, color: t.ink),
                  onChanged: (_) => _edited('username'),
                  decoration: appFieldDecoration(
                    context,
                    label: 'Username',
                    helper: 'Letters, numbers and underscores',
                    prefixText: '@',
                  ).copyWith(
                    error: (_touched.contains('username') ||
                                _takenUsername != null) &&
                            _usernameError != null
                        ? appFieldError(context, _usernameError!)
                        : null,
                  ),
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: _aboutController,
                  readOnly: _saving,
                  maxLength: 150,
                  maxLines: 3,
                  textInputAction: TextInputAction.done,
                  style: TextStyle(fontSize: AppType.body, height: 22 / AppType.body, color: t.ink),
                  onChanged: (_) => _edited('about'),
                  decoration: appFieldDecoration(
                    context,
                    label: 'About',
                    hint: 'A line about you',
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
