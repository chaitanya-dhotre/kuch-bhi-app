import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/router/app_router.dart';
import '../../../core/theme/tokens.dart';
import '../../../core/utils/username_rules.dart';
import '../../../core/widgets/app_button.dart';
import '../../../core/widgets/app_toast.dart';
import '../../../core/widgets/floating.dart';
import '../../../infrastructure/offline/connectivity_signal.dart';
import '../password_strength.dart';
import '../providers/auth_provider.dart';
import '../widgets/auth_text_field.dart';
import '../widgets/auth_ui.dart';
import 'confirm_email_screen.dart';

/// The one validator lives in core (audit §3.2); re-exported so existing
/// `register_screen.dart` imports keep resolving it.
export '../../../core/utils/username_rules.dart' show validateUsername;

/// D3 / F4: shared with Google onboarding.
String? validateDisplayName(String? v) {
  if (v == null || v.trim().isEmpty) return 'Enter your name';
  if (v.trim().length < 2) return 'At least 2 characters';
  // Edit profile's limit.
  if (v.trim().characters.length > 50) return 'Use 50 characters or fewer';
  return null;
}

const kEmailFormatCopy = 'Enter an email like name@example.com';

String? validateEmail(String? v) {
  final email = v?.trim() ?? '';
  if (email.isEmpty) return 'Enter your email';
  return RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(email)
      ? null
      : kEmailFormatCopy;
}

/// The longest texts under the two fields Google onboarding shares.
const kNameRoom = ['Use 50 characters or fewer'];
const kUsernameRoom = [kUsernameHelper];

/// Takes the person to the first field with a problem; false when all is
/// well. The button stays on, so a tap always says what is wrong (C1).
bool checkSignUpForm(GlobalKey<FormState> form) {
  final bad = form.currentState!.validateGranularly();
  if (bad.isEmpty) return true;
  bad.first.context.findAncestorStateOfType<AuthTextFieldState>()?.goTo();
  return false;
}

const kUsernameHelper = 'Letters, numbers and underscores. At least 3.';

class RegisterScreen extends ConsumerStatefulWidget {
  const RegisterScreen({super.key});

  @override
  ConsumerState<RegisterScreen> createState() => _RegisterScreenState();
}

class _RegisterScreenState extends ConsumerState<RegisterScreen> {
  final _formKey = GlobalKey<FormState>();
  final _displayNameController = TextEditingController();
  final _usernameController    = TextEditingController();
  final _emailController       = TextEditingController();
  final _passwordController    = TextEditingController();
  final _confirmController     = TextEditingController();

  final _displayNameFocus = FocusNode();
  final _usernameFocus    = FocusNode();
  final _emailFocus       = FocusNode();
  final _passwordFocus    = FocusNode();
  final _confirmFocus     = FocusNode();

  final _usernameField = GlobalKey<AuthTextFieldState>();
  final _emailField    = GlobalKey<AuthTextFieldState>();
  final _confirmField  = GlobalKey<AuthTextFieldState>();

  /// What a password shouldn't contain.
  late final _names = [_usernameController, _displayNameController];

  bool _obscurePassword = true;
  bool _obscureConfirm  = true;
  bool _busy = false;

  /// D4: server errors on their fields until that field is edited.
  String? _usernameServerError;
  String? _emailServerError;

  @override
  void initState() {
    super.initState();
    // C1: a changed password can break or fix "Confirm password".
    _passwordFocus.addListener(() {
      if (!_passwordFocus.hasFocus) _recheckConfirm();
    });
  }

  void _recheckConfirm({bool onlyClear = false}) {
    // Not while it is being typed for the first time.
    if (!_confirmFocus.hasFocus) {
      _confirmField.currentState?.recheck(onlyClear: onlyClear);
    }
  }

  @override
  void dispose() {
    _displayNameController.dispose();
    _usernameController.dispose();
    _emailController.dispose();
    _passwordController.dispose();
    _confirmController.dispose();
    _displayNameFocus.dispose();
    _usernameFocus.dispose();
    _emailFocus.dispose();
    _passwordFocus.dispose();
    _confirmFocus.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    // G5: the keyboard's Done must not bypass the disabled button.
    if (_busy || !(ref.read(isOnlineProvider).valueOrNull ?? true)) return;
    if (!checkSignUpForm(_formKey)) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _usernameServerError = null;
      _emailServerError = null;
    });
    try {
      final email = _emailController.text.trim();
      final password = _passwordController.text;
      final made = await ref.read(authProvider.notifier).register(
            displayName: _displayNameController.text.trim(),
            username: _usernameController.text.trim().toLowerCase(),
            email: email,
            password: password,
          );
      if (!mounted) return;
      // G4: this screen reports only the action it started.
      final s = ref.read(authProvider).valueOrNull;
      if (made) {
        TextInput.finishAutofillContext();
        // Email A1; back keeps this form's fields (D-4).
        context.push(AppRoutes.confirmEmail,
            extra: ConfirmEmailArgs(identity: email, password: password));
      } else if (s is AuthError) {
        switch (s.field) {
          case 'username':
            setState(() => _usernameServerError = s.message);
            _usernameField.currentState?.goTo();
          case 'email':
            setState(() => _emailServerError = s.message);
            _emailField.currentState?.goTo();
          default:
            showToast(context, s.message, error: true);
        }
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _toSignIn() {
    if (context.canPop()) {
      context.pop();
    } else {
      context.go(AppRoutes.login);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final online = ref.watch(isOnlineProvider).valueOrNull ?? true;

    return Scaffold(
      backgroundColor: t.bg,
      body: FloatingPage(
        title: 'Create account',
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: kAuthGutter),
            child: Form(
              key: _formKey,
              child: AutofillGroup(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const TopRoom(),
                    const SizedBox(height: 8),
                    Text('Join Kuch Bhi', style: authBodyStyle(context)),
                    const SizedBox(height: 24),
                    AuthTextField(
                      controller: _displayNameController,
                      focusNode: _displayNameFocus,
                      label: 'Display name',
                      textInputAction: TextInputAction.next,
                      textCapitalization: TextCapitalization.words,
                      autofillHints: const [AutofillHints.name],
                      onEditingComplete: () =>
                          FocusScope.of(context).requestFocus(_usernameFocus),
                      validator: validateDisplayName,
                      live: true,
                      roomFor: kNameRoom,
                    ),
                    const SizedBox(height: 12),
                    AuthTextField(
                      key: _usernameField,
                      controller: _usernameController,
                      focusNode: _usernameFocus,
                      label: 'Username',
                      prefixText: '@',
                      helperText: kUsernameHelper,
                      textInputAction: TextInputAction.next,
                      autofillHints: const [AutofillHints.newUsername],
                      errorText: _usernameServerError,
                      onChanged: (_) {
                        if (_usernameServerError != null) {
                          setState(() => _usernameServerError = null);
                        }
                      },
                      onEditingComplete: () =>
                          FocusScope.of(context).requestFocus(_emailFocus),
                      validator: validateUsername,
                      live: true,
                      roomFor: kUsernameRoom,
                    ),
                    const SizedBox(height: 12),
                    AuthTextField(
                      key: _emailField,
                      controller: _emailController,
                      focusNode: _emailFocus,
                      label: 'Email',
                      keyboardType: TextInputType.emailAddress,
                      textInputAction: TextInputAction.next,
                      autofillHints: const [AutofillHints.email],
                      errorText: _emailServerError,
                      onChanged: (_) {
                        if (_emailServerError != null) {
                          setState(() => _emailServerError = null);
                        }
                      },
                      onEditingComplete: () =>
                          FocusScope.of(context).requestFocus(_passwordFocus),
                      validator: validateEmail,
                      live: true,
                      roomFor: const [kEmailTakenCopy, kEmailFormatCopy],
                    ),
                    const SizedBox(height: 12),
                    AuthTextField(
                      controller: _passwordController,
                      focusNode: _passwordFocus,
                      label: 'Password',
                      obscureText: _obscurePassword,
                      textInputAction: TextInputAction.next,
                      autofillHints: const [AutofillHints.newPassword],
                      suffixIcon: PasswordToggle(
                        obscured: _obscurePassword,
                        onPressed: () => setState(
                            () => _obscurePassword = !_obscurePassword),
                      ),
                      onEditingComplete: () =>
                          FocusScope.of(context).requestFocus(_confirmFocus),
                      onChanged: (_) => _recheckConfirm(onlyClear: true),
                      validator: (v) => passwordProblem(v ?? ''),
                      live: true,
                      // B1: the list says what is needed, so it is the error
                      // too. D-14: the meter only advises.
                      below: (hasError) => Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          PasswordStrengthMeter(
                            controller: _passwordController,
                            names: _names,
                          ),
                          PasswordRules(
                            controller: _passwordController,
                            names: _names,
                            error: hasError,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    AuthTextField(
                      key: _confirmField,
                      controller: _confirmController,
                      focusNode: _confirmFocus,
                      label: 'Confirm password',
                      obscureText: _obscureConfirm,
                      textInputAction: TextInputAction.done,
                      autofillHints: const [AutofillHints.newPassword],
                      suffixIcon: PasswordToggle(
                        obscured: _obscureConfirm,
                        onPressed: () => setState(
                            () => _obscureConfirm = !_obscureConfirm),
                      ),
                      onEditingComplete: _submit,
                      validator: (v) {
                        if (v == null || v.isEmpty) {
                          return 'Confirm your password';
                        }
                        if (v != _passwordController.text) {
                          return "Passwords don't match";
                        }
                        return null;
                      },
                      live: true,
                      roomFor: const [
                        'Confirm your password',
                        "Passwords don't match",
                      ],
                    ),
                    const SizedBox(height: 8),
                    const SignUpConsentLine(), // D-11
                    const SizedBox(height: 16),
                    OfflineDim(
                      online: online,
                      child: AppButton(
                        expanded: true,
                        busy: _busy,
                        onPressed: online ? _submit : null,
                        child: const Text('Create account'),
                      ),
                    ),
                    if (!online) const OfflineActionHint(),
                    const SizedBox(height: 24),
                    AuthFooter(
                      prompt: 'Already have an account?',
                      action: 'Sign in',
                      onPressed: _toSignIn,
                    ),
                    const SizedBox(height: 32),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
