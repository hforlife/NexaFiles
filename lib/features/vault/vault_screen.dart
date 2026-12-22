import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import '../../app/theme/design_tokens.dart';
import '../../core/platform/providers.dart';
import '../../core/storage/storage_entry.dart';
import '../../core/vault/vault_service.dart';
import '../../shared/formatters.dart';
import '../../shared/widgets/empty_state.dart';
import '../../shared/widgets/nexa_ui.dart';
import '../files/destination_picker.dart';
import '../files/file_actions.dart';
import '../files/files_controller.dart';
import '../files/selection_bar.dart';
import '../reader/file_opener.dart';
import 'vault_actions.dart';
import 'vault_file_picker.dart';

/// Opens the vault: its creation the first time, then the code (or the
/// fingerprint / face) and its files.
Future<void> openVault(BuildContext context) => Navigator.push(
  context,
  MaterialPageRoute(builder: (_) => const VaultScreen()),
);

/// Unlocks the vault (creating it first if there is none); true once it is
/// open. The caller locks it again when done.
Future<bool> ensureVaultUnlocked(BuildContext context) async {
  final status = await VaultService.instance.status();
  if (status.unlocked) return true;
  if (!context.mounted) return false;
  return await Navigator.push<bool>(
        context,
        MaterialPageRoute(builder: (_) => const VaultScreen(unlockOnly: true)),
      ) ??
      false;
}

/// « Stockage interne › Download › Secret » for a folder path.
String describeFolder(String path, List<RootLocation> roots) {
  for (final root in roots) {
    final base = root.uri.toFilePath();
    if (path == base) return root.name;
    if (p.isWithin(base, path)) {
      return [root.name, ...p.split(p.relative(path, from: base))].join(' › ');
    }
  }
  return path;
}

class VaultScreen extends ConsumerStatefulWidget {
  const VaultScreen({super.key, this.unlockOnly = false});

  /// Pops with true once the vault is open (« Mettre au coffre »).
  final bool unlockOnly;

  /// Vault screens open: the screenshot block is lifted with the last.
  static int _open = 0;

  @override
  ConsumerState<VaultScreen> createState() => _VaultScreenState();
}

class _VaultScreenState extends ConsumerState<VaultScreen>
    with WidgetsBindingObserver {
  final vault = VaultService.instance;
  VaultStatus? status;
  Object? error;
  DateTime? leftAt;

  /// Locks again after this long in the background.
  static const _grace = Duration(seconds: 60);

  @override
  void initState() {
    super.initState();
    VaultScreen._open++;
    WidgetsBinding.instance.addObserver(this);
    // No screenshots, and a blank preview in the recent apps.
    vault.secure(true);
    _load();
  }

  Future<void> _load() async {
    try {
      final s = await vault.status();
      if (mounted) setState(() => status = s);
    } catch (e) {
      if (mounted) setState(() => error = e);
    }
  }

  void _opened() {
    if (widget.unlockOnly) {
      Navigator.pop(context, true);
    } else {
      _load();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      leftAt ??= DateTime.now();
    } else if (state == AppLifecycleState.resumed) {
      final away = leftAt == null
          ? Duration.zero
          : DateTime.now().difference(leftAt!);
      leftAt = null;
      if (away > _grace && (status?.unlocked ?? false)) _autoLock();
    }
  }

  Future<void> _autoLock() async {
    await vault.lock();
    if (!mounted) return;
    // A reader may be showing a file of the vault on top: close it.
    final route = ModalRoute.of(context);
    Navigator.of(context).popUntil((r) => r == route || r.isFirst);
    await _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    VaultScreen._open--;
    if (VaultScreen._open == 0) {
      vault.secure(false);
      // Leaving the vault locks it; « Mettre au coffre » locks it itself
      // once the files are in.
      if (!widget.unlockOnly) vault.lock();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = status;
    if (error != null) {
      return Scaffold(
        appBar: AppBar(title: const Text('Coffre')),
        body: EmptyState(
          icon: Icons.error_outline_rounded,
          title: 'Coffre indisponible',
          message: '$error',
        ),
      );
    }
    if (s == null) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (!s.exists) return VaultSetupView(status: s, onCreated: _opened);
    if (!s.unlocked) {
      return VaultUnlockView(status: s, onUnlocked: _opened, onReset: _load);
    }
    return VaultHomeView(status: s, onChanged: _load);
  }
}

// ---------------------------------------------------------------------------
// Creation

class VaultSetupView extends ConsumerStatefulWidget {
  const VaultSetupView({
    super.key,
    required this.status,
    required this.onCreated,
  });
  final VaultStatus status;
  final VoidCallback onCreated;
  @override
  ConsumerState<VaultSetupView> createState() => _VaultSetupViewState();
}

class _VaultSetupViewState extends ConsumerState<VaultSetupView>
    with WidgetsBindingObserver {
  late VaultStatus status = widget.status;
  int step = 0;
  VaultSecretKind kind = VaultSecretKind.pin;
  final secret = TextEditingController(), confirm = TextEditingController();
  bool hidden = true, biometric = true, busy = false;
  String? problem, exportDir;

  static const _steps = 4;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  /// Back from the phone's settings: the screen lock may be on now.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refresh();
  }

  Future<void> _refresh() async {
    final s = await VaultService.instance.status();
    if (mounted) setState(() => status = s);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    secret.dispose();
    confirm.dispose();
    super.dispose();
  }

  void _next() {
    setState(() => problem = null);
    if (step == 1) {
      final issue = validateVaultSecret(secret.text, kind);
      if (issue != null) return setState(() => problem = issue);
      if (secret.text != confirm.text) {
        return setState(
          () => problem = 'Les deux saisies ne correspondent pas.',
        );
      }
      // Nothing to choose without a fingerprint or face on the phone.
      if (status.biometricState == BiometricState.none) {
        return setState(() => step = 3);
      }
    }
    setState(() => step++);
  }

  void _back() => setState(() {
    problem = null;
    step = step == 3 && status.biometricState == BiometricState.none
        ? 1
        : step - 1;
  });

  Future<void> _chooseFolder() async {
    final picked = await Navigator.push<Uri>(
      context,
      MaterialPageRoute(
        builder: (_) => DestinationPicker(
          storage: ref.read(storageRepositoryProvider),
          roots: ref.read(filesControllerProvider).roots,
          title: 'Dossier de secours',
        ),
      ),
    );
    if (picked != null) setState(() => exportDir = picked.toFilePath());
  }

  Future<void> _create() async {
    setState(() {
      busy = true;
      problem = null;
    });
    try {
      await VaultService.instance.create(
        secret: secret.text,
        kind: kind,
        biometric:
            biometric && status.biometricState == BiometricState.available,
        exportDir: exportDir!,
      );
      widget.onCreated();
    } on VaultError catch (e) {
      if (mounted) {
        setState(() {
          busy = false;
          problem = e.message;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return PopScope(
      canPop: step == 0,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Créer le coffre'),
          bottom: PreferredSize(
            preferredSize: const Size.fromHeight(4),
            child: LinearProgressIndicator(
              value: (step + 1) / _steps,
              minHeight: 4,
            ),
          ),
        ),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 24, 20, 24),
            children: [
              ...switch (step) {
                0 => _intro(theme),
                1 => _code(theme),
                2 => _biometric(theme),
                _ => _folder(theme),
              },
              if (problem != null) ...[
                const SizedBox(height: 16),
                Text(
                  problem!,
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _heading(ThemeData theme, IconData icon, String title, String text) =>
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          IconBubble(icon: icon, color: AppColors.reading, size: 64),
          const SizedBox(height: 20),
          Text(title, style: theme.textTheme.headlineSmall),
          const SizedBox(height: 8),
          Text(text, style: theme.textTheme.bodyLarge),
          const SizedBox(height: 24),
        ],
      );

  Widget _point(IconData icon, String text) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 6),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 22, color: AppColors.reading),
        const SizedBox(width: 14),
        Expanded(child: Text(text)),
      ],
    ),
  );

  List<Widget> _intro(ThemeData theme) => [
    _heading(
      theme,
      Icons.shield_outlined,
      'Votre coffre-fort',
      'Gardez à l’abri les photos, vidéos et documents que personne ne doit voir.',
    ),
    _point(
      Icons.enhanced_encryption_outlined,
      'Les fichiers sont chiffrés (AES-256) et retirés de leur dossier.',
    ),
    _point(
      Icons.visibility_off_outlined,
      'Invisibles dans la galerie, les autres applis et depuis un ordinateur.',
    ),
    _point(
      Icons.fingerprint_rounded,
      'Ouverture par votre code, votre empreinte ou votre visage.',
    ),
    _point(
      Icons.restore_rounded,
      'Code oublié ? Le verrouillage du téléphone permet de tout récupérer.',
    ),
    _point(
      Icons.warning_amber_rounded,
      'Le coffre est lié à ce téléphone : désinstaller NexaFiles ou effacer '
      'ses données l’efface. Sortez vos fichiers avant.',
    ),
    const SizedBox(height: 24),
    if (!status.deviceSecure) ...[
      Card(
        color: theme.colorScheme.errorContainer,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Activez d’abord le verrouillage de l’écran',
                style: theme.textTheme.titleMedium?.copyWith(
                  color: theme.colorScheme.onErrorContainer,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'Code, schéma ou mot de passe du téléphone : il protège la '
                'réinitialisation du coffre si vous oubliez son code.',
                style: TextStyle(color: theme.colorScheme.onErrorContainer),
              ),
              const SizedBox(height: 12),
              FilledButton.tonal(
                onPressed: VaultService.instance.openLockSettings,
                child: const Text('Ouvrir les réglages'),
              ),
            ],
          ),
        ),
      ),
      const SizedBox(height: 12),
    ],
    FilledButton(
      onPressed: status.deviceSecure ? _next : null,
      child: const Text('Créer mon coffre'),
    ),
  ];

  List<Widget> _code(ThemeData theme) {
    final pin = kind == VaultSecretKind.pin;
    InputDecoration field(String label) => InputDecoration(
      labelText: label,
      border: const OutlineInputBorder(),
      suffixIcon: IconButton(
        tooltip: hidden ? 'Afficher' : 'Masquer',
        onPressed: () => setState(() => hidden = !hidden),
        icon: Icon(hidden ? Icons.visibility : Icons.visibility_off),
      ),
    );
    final keyboard = pin ? TextInputType.number : TextInputType.visiblePassword;
    final formatters = pin
        ? [FilteringTextInputFormatter.digitsOnly]
        : const <TextInputFormatter>[];
    return [
      _heading(
        theme,
        Icons.password_rounded,
        'Choisissez le code du coffre',
        'Il vous sera demandé à chaque ouverture. Choisissez-le différent du '
            'code de votre téléphone.',
      ),
      SegmentedButton<VaultSecretKind>(
        segments: const [
          ButtonSegment(
            value: VaultSecretKind.pin,
            icon: Icon(Icons.dialpad_rounded),
            label: Text('Code PIN'),
          ),
          ButtonSegment(
            value: VaultSecretKind.password,
            icon: Icon(Icons.abc_rounded),
            label: Text('Mot de passe'),
          ),
        ],
        selected: {kind},
        onSelectionChanged: (v) => setState(() {
          kind = v.first;
          secret.clear();
          confirm.clear();
          problem = null;
        }),
      ),
      const SizedBox(height: 20),
      TextField(
        controller: secret,
        autofocus: true,
        obscureText: hidden,
        keyboardType: keyboard,
        inputFormatters: formatters,
        decoration: field(pin ? 'Code (4 chiffres ou plus)' : 'Mot de passe'),
      ),
      const SizedBox(height: 12),
      TextField(
        controller: confirm,
        obscureText: hidden,
        keyboardType: keyboard,
        inputFormatters: formatters,
        decoration: field('Confirmer'),
        onSubmitted: (_) => _next(),
      ),
      const SizedBox(height: 8),
      Text(
        pin
            ? '6 chiffres ou plus sont recommandés.'
            : 'Une phrase de quelques mots est à la fois sûre et facile à retenir.',
        style: theme.textTheme.bodySmall,
      ),
      const SizedBox(height: 24),
      FilledButton(onPressed: _next, child: const Text('Continuer')),
    ];
  }

  List<Widget> _biometric(ThemeData theme) {
    final available = status.biometricState == BiometricState.available;
    return [
      _heading(
        theme,
        Icons.fingerprint_rounded,
        'Empreinte ou visage',
        'Ouvrez le coffre d’un simple contact, avec l’empreinte ou le visage '
            'enregistrés sur ce téléphone. Le code reste demandé si la '
            'reconnaissance échoue.',
      ),
      if (available)
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          value: biometric,
          title: const Text('Ouvrir avec l’empreinte ou le visage'),
          onChanged: (v) => setState(() => biometric = v),
        )
      else
        Card(
          child: ListTile(
            leading: const Icon(Icons.info_outline_rounded),
            title: const Text('Aucune empreinte ni visage enregistré'),
            subtitle: const Text(
              'Ajoutez-en dans les réglages du téléphone, puis activez-les '
              'plus tard depuis le menu du coffre.',
            ),
            onTap: VaultService.instance.openLockSettings,
          ),
        ),
      const SizedBox(height: 24),
      FilledButton(onPressed: _next, child: const Text('Continuer')),
    ];
  }

  List<Widget> _folder(ThemeData theme) {
    final roots = ref.watch(filesControllerProvider).roots;
    return [
      _heading(
        theme,
        Icons.folder_special_outlined,
        'Dossier de secours',
        'Si vous oubliez le code, « Réinitialiser le coffre » demande le '
            'verrouillage du téléphone, puis place tous vos fichiers dans un '
            'zip, ici. Le coffre est ensuite vidé.',
      ),
      Card(
        child: ListTile(
          leading: const Icon(Icons.folder_rounded, color: AppColors.folder),
          title: Text(
            exportDir == null ? 'Choisir un dossier' : p.basename(exportDir!),
          ),
          subtitle: Text(
            exportDir == null
                ? 'Par exemple Documents ou Download'
                : describeFolder(exportDir!, roots),
          ),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: busy ? null : _chooseFolder,
        ),
      ),
      const SizedBox(height: 8),
      Text(
        'Ce zip n’est pas protégé : après une réinitialisation, mettez vos '
        'fichiers à l’abri puis supprimez-le.',
        style: theme.textTheme.bodySmall,
      ),
      const SizedBox(height: 24),
      FilledButton(
        onPressed: exportDir == null || busy ? null : _create,
        child: busy
            ? const SizedBox.square(
                dimension: 20,
                child: CircularProgressIndicator(strokeWidth: 2.5),
              )
            : const Text('Créer le coffre'),
      ),
    ];
  }
}

// ---------------------------------------------------------------------------
// Unlocking

class VaultUnlockView extends ConsumerStatefulWidget {
  const VaultUnlockView({
    super.key,
    required this.status,
    required this.onUnlocked,
    required this.onReset,
  });
  final VaultStatus status;
  final VoidCallback onUnlocked, onReset;
  @override
  ConsumerState<VaultUnlockView> createState() => _VaultUnlockViewState();
}

class _VaultUnlockViewState extends ConsumerState<VaultUnlockView> {
  final vault = VaultService.instance;
  final password = TextEditingController();
  String code = '';
  bool checking = false, hidden = true;
  String? message;
  DateTime? lockedUntil;
  Timer? ticker;

  bool get pin => widget.status.kind == VaultSecretKind.pin;
  bool get waiting =>
      lockedUntil != null && lockedUntil!.isAfter(DateTime.now());

  @override
  void initState() {
    super.initState();
    _checkLockout();
    if (widget.status.canUseBiometric) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _biometric());
    }
  }

  Future<void> _checkLockout() async {
    final until = await VaultAttempts.lockedUntil();
    if (!mounted) return;
    setState(() => lockedUntil = until);
    ticker?.cancel();
    if (until != null) {
      ticker = Timer.periodic(const Duration(seconds: 1), (t) {
        if (!mounted) return t.cancel();
        setState(() {});
        if (!waiting) t.cancel();
      });
    }
  }

  @override
  void dispose() {
    ticker?.cancel();
    password.dispose();
    super.dispose();
  }

  Future<void> _biometric() async {
    try {
      if (await vault.authenticate(reset: false)) {
        await VaultAttempts.clear();
        widget.onUnlocked();
      }
    } on VaultError catch (e) {
      if (mounted) setState(() => message = e.message);
    }
  }

  Future<void> _submit() async {
    final secret = pin ? code : password.text;
    if (secret.isEmpty || checking || waiting) return;
    setState(() {
      checking = true;
      message = null;
    });
    try {
      if (await vault.unlock(secret)) {
        await VaultAttempts.clear();
        widget.onUnlocked();
        return;
      }
      final wait = await VaultAttempts.fail();
      final left = VaultAttempts.free - await VaultAttempts.failures();
      HapticFeedback.heavyImpact();
      if (!mounted) return;
      setState(() {
        code = '';
        password.clear();
        message = wait > Duration.zero
            ? 'Code incorrect. Trop d’essais : patientez.'
            : left > 0 && left < VaultAttempts.free - 1
            ? 'Code incorrect. Encore $left essai${left > 1 ? 's' : ''} avant une attente.'
            : 'Code incorrect.';
      });
      await _checkLockout();
    } on VaultError catch (e) {
      if (mounted) setState(() => message = e.message);
    } finally {
      if (mounted) setState(() => checking = false);
    }
  }

  void _digit(String d) {
    if (waiting || checking || code.length >= 16) return;
    HapticFeedback.selectionClick();
    setState(() {
      code += d;
      message = null;
    });
  }

  void _erase() {
    if (code.isEmpty) return;
    setState(() => code = code.substring(0, code.length - 1));
  }

  Future<void> _forgot() async {
    if (await resetVaultFlow(context, ref, widget.status)) widget.onReset();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final remaining = waiting
        ? lockedUntil!.difference(DateTime.now()).inSeconds + 1
        : 0;
    return Scaffold(
      appBar: AppBar(title: const Text('Coffre')),
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, box) => SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: box.maxHeight),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Column(
                    children: [
                      const SizedBox(height: 12),
                      const IconBubble(
                        icon: Icons.lock_rounded,
                        color: AppColors.reading,
                        size: 72,
                      ),
                      const SizedBox(height: 16),
                      Text(
                        'Coffre verrouillé',
                        style: theme.textTheme.headlineSmall,
                      ),
                      const SizedBox(height: 6),
                      Text(
                        pin
                            ? 'Saisissez votre code'
                            : 'Saisissez votre mot de passe',
                        style: theme.textTheme.bodyMedium,
                      ),
                      const SizedBox(height: 24),
                      if (pin)
                        _Dots(count: code.length)
                      else
                        TextField(
                          controller: password,
                          autofocus: !widget.status.canUseBiometric,
                          obscureText: hidden,
                          enabled: !waiting,
                          keyboardType: TextInputType.visiblePassword,
                          textInputAction: TextInputAction.done,
                          onSubmitted: (_) => _submit(),
                          decoration: InputDecoration(
                            labelText: 'Mot de passe',
                            border: const OutlineInputBorder(),
                            suffixIcon: IconButton(
                              tooltip: hidden ? 'Afficher' : 'Masquer',
                              onPressed: () => setState(() => hidden = !hidden),
                              icon: Icon(
                                hidden
                                    ? Icons.visibility
                                    : Icons.visibility_off,
                              ),
                            ),
                          ),
                        ),
                      const SizedBox(height: 16),
                      SizedBox(
                        height: 40,
                        child: checking
                            ? const Center(
                                child: SizedBox.square(
                                  dimension: 22,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2.5,
                                  ),
                                ),
                              )
                            : Text(
                                waiting
                                    ? 'Réessayez dans $remaining s'
                                    : message ?? '',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  color: theme.colorScheme.error,
                                ),
                              ),
                      ),
                    ],
                  ),
                  Column(
                    children: [
                      if (pin)
                        _Keypad(
                          onDigit: _digit,
                          onErase: _erase,
                          onSubmit: _submit,
                          enabled: !waiting && !checking,
                        )
                      else
                        FilledButton(
                          onPressed: waiting || checking ? null : _submit,
                          style: FilledButton.styleFrom(
                            minimumSize: const Size.fromHeight(48),
                          ),
                          child: const Text('Ouvrir'),
                        ),
                      const SizedBox(height: 8),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          if (widget.status.canUseBiometric)
                            TextButton.icon(
                              onPressed: _biometric,
                              icon: const Icon(Icons.fingerprint_rounded),
                              label: const Text('Empreinte / visage'),
                            ),
                          TextButton(
                            onPressed: _forgot,
                            child: const Text('Code oublié ?'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Typed digits, as dots (their count only).
class _Dots extends StatelessWidget {
  const _Dots({required this.count});
  final int count;
  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.primary;
    final shown = count < 4 ? 4 : count;
    return Semantics(
      label:
          '$count chiffre${count > 1 ? 's' : ''} saisi${count > 1 ? 's' : ''}',
      child: Wrap(
        spacing: 14,
        children: [
          for (var i = 0; i < shown; i++)
            AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              width: 14,
              height: 14,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: i < count ? color : Colors.transparent,
                border: Border.all(color: color, width: 2),
              ),
            ),
        ],
      ),
    );
  }
}

class _Keypad extends StatelessWidget {
  const _Keypad({
    required this.onDigit,
    required this.onErase,
    required this.onSubmit,
    required this.enabled,
  });
  final ValueChanged<String> onDigit;
  final VoidCallback onErase, onSubmit;
  final bool enabled;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    Widget key(Widget child, VoidCallback onTap, String label) => Padding(
      padding: const EdgeInsets.all(6),
      child: Semantics(
        button: true,
        label: label,
        excludeSemantics: true,
        child: SizedBox(
          width: 76,
          height: 64,
          child: Material(
            color: theme.colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(AppRadius.md),
            child: InkWell(
              borderRadius: BorderRadius.circular(AppRadius.md),
              onTap: enabled ? onTap : null,
              child: Center(child: child),
            ),
          ),
        ),
      ),
    );
    Widget digit(String d) =>
        key(Text(d, style: theme.textTheme.headlineSmall), () => onDigit(d), d);
    return Column(
      children: [
        for (final row in const [
          ['1', '2', '3'],
          ['4', '5', '6'],
          ['7', '8', '9'],
        ])
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [for (final d in row) digit(d)],
          ),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            key(const Icon(Icons.backspace_outlined), onErase, 'Effacer'),
            digit('0'),
            key(
              Icon(Icons.check_rounded, color: theme.colorScheme.primary),
              onSubmit,
              'Valider',
            ),
          ],
        ),
      ],
    );
  }
}

/// Forgotten code: confirms with the phone's own lock, then writes every
/// file into a zip of the recovery folder and deletes the vault. True once
/// done.
Future<bool> resetVaultFlow(
  BuildContext context,
  WidgetRef ref,
  VaultStatus status,
) async {
  final vault = VaultService.instance;
  final roots = ref.read(filesControllerProvider).roots;
  var dir =
      status.exportDir ??
      roots.firstOrNull?.uri.toFilePath() ??
      '/storage/emulated/0';
  final go =
      await showDialog<bool>(
        context: context,
        builder: (c) => StatefulBuilder(
          builder: (c, setDialog) => AlertDialog(
            icon: const Icon(Icons.restore_rounded),
            title: const Text('Réinitialiser le coffre ?'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Le verrouillage du téléphone (code, schéma ou empreinte) '
                  'va vous être demandé. Tous les fichiers du coffre seront '
                  'ensuite placés dans un zip, puis le coffre sera vidé : '
                  'vous pourrez en créer un nouveau.',
                ),
                const SizedBox(height: 12),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(
                    Icons.folder_rounded,
                    color: AppColors.folder,
                  ),
                  title: Text(p.basename(dir)),
                  subtitle: Text(describeFolder(dir, roots)),
                  trailing: TextButton(
                    onPressed: () async {
                      final picked = await Navigator.push<Uri>(
                        c,
                        MaterialPageRoute(
                          builder: (_) => DestinationPicker(
                            storage: ref.read(storageRepositoryProvider),
                            roots: roots,
                            title: 'Dossier du zip',
                          ),
                        ),
                      );
                      if (picked != null) {
                        setDialog(() => dir = picked.toFilePath());
                      }
                    },
                    child: const Text('Changer'),
                  ),
                ),
                const SizedBox(height: 4),
                const Text(
                  'Ce zip n’est pas protégé : une fois vos fichiers à l’abri, '
                  'supprimez-le.',
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('Annuler'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(c, true),
                child: const Text('Réinitialiser'),
              ),
            ],
          ),
        ),
      ) ??
      false;
  if (!go || !context.mounted) return false;
  final messenger = ScaffoldMessenger.of(context);
  try {
    if (!await vault.authenticate(reset: true)) return false;
  } on VaultError catch (e) {
    messenger.showSnackBar(SnackBar(content: Text(e.message)));
    return false;
  }
  if (!context.mounted) return false;
  final String zip;
  try {
    zip = await runWithProgress(
      context,
      title: 'Réinitialisation…',
      progress: vault.progress,
      task: () => vault.reset(dir),
    );
  } on VaultError catch (e) {
    messenger.showSnackBar(SnackBar(content: Text(e.message)));
    return false;
  }
  if (context.mounted) {
    await showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        icon: const Icon(Icons.check_circle_outline_rounded),
        title: const Text('Coffre réinitialisé'),
        content: Text(
          'Vos fichiers sont dans « ${p.basename(zip)} », dans '
          '${describeFolder(p.dirname(zip), roots)}.',
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }
  return true;
}

/// Runs [task] behind a blocking dialog; [progress] gives done / total.
Future<T> runWithProgress<T>(
  BuildContext context, {
  required String title,
  required Future<T> Function() task,
  ValueListenable<(int, int)?>? progress,
  ValueListenable<String?>? detail,
}) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  var shown = true;
  unawaited(
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      useRootNavigator: true,
      builder: (c) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: Text(title),
          content: ListenableBuilder(
            listenable: Listenable.merge([progress, detail]),
            builder: (c, _) {
              final value = progress?.value;
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  LinearProgressIndicator(
                    value: value == null || value.$2 == 0
                        ? null
                        : value.$1 / value.$2,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    value == null ? 'Patientez…' : '${value.$1} / ${value.$2}',
                  ),
                  if (detail?.value != null)
                    Text(
                      detail!.value!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(c).textTheme.bodySmall,
                    ),
                ],
              );
            },
          ),
        ),
      ),
    ).whenComplete(() => shown = false),
  );
  try {
    return await task();
  } finally {
    if (shown) navigator.pop();
  }
}

// ---------------------------------------------------------------------------
// Contents

class VaultHomeView extends ConsumerStatefulWidget {
  const VaultHomeView({
    super.key,
    required this.status,
    required this.onChanged,
  });
  final VaultStatus status;
  final Future<void> Function() onChanged;
  @override
  ConsumerState<VaultHomeView> createState() => _VaultHomeViewState();
}

enum _VaultSort { recent, name, size }

class _VaultHomeViewState extends ConsumerState<VaultHomeView> {
  final vault = VaultService.instance;
  List<VaultItem>? items;
  Object? error;
  final selected = <String>{};
  final thumbs = <String, Future<Uint8List?>>{};
  _VaultSort sort = _VaultSort.recent;

  bool get selecting => selected.isNotEmpty;
  List<VaultItem> get selection => [
    for (final i in items ?? const <VaultItem>[])
      if (selected.contains(i.id)) i,
  ];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final list = await vault.list();
      if (!mounted) return;
      setState(() {
        items = _sorted(list);
        selected.retainAll(list.map((e) => e.id));
        error = null;
      });
    } catch (e) {
      if (mounted) setState(() => error = e);
    }
  }

  List<VaultItem> _sorted(List<VaultItem> list) => list
    ..sort(
      (a, b) => switch (sort) {
        _VaultSort.recent => b.added.compareTo(a.added),
        _VaultSort.name => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
        _VaultSort.size => b.size.compareTo(a.size),
      },
    );

  void _message(String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  Future<void> _add() async {
    final picked = await Navigator.push<List<StorageEntry>>(
      context,
      MaterialPageRoute(builder: (_) => const VaultFilePicker()),
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    await moveToVault(context, ref, picked, confirm: false);
    await _load();
  }

  Future<void> _open(VaultItem item) async {
    try {
      // Big files take a moment to decrypt: say so.
      final String path;
      if (item.size > 8 * 1024 * 1024) {
        path = await runWithProgress(
          context,
          title: 'Déchiffrement…',
          task: () => vault.open(item.id),
        );
      } else {
        path = await vault.open(item.id);
      }
      if (!mounted) return;
      await openFile(
        context,
        ref,
        StorageEntry(
          uri: Uri.file(path),
          displayName: item.name,
          kind: StorageEntryKind.file,
          mimeType: item.mime,
          size: item.size,
          modifiedAt: item.added,
        ),
        title: item.name,
        private: true,
      );
    } catch (e) {
      if (mounted) _message('Ouverture impossible : $e');
    }
  }

  /// Back to where each file came from (or a chosen folder).
  Future<void> _restore(List<VaultItem> list, {bool choose = false}) async {
    final roots = ref.read(filesControllerProvider).roots;
    String? chosen;
    Future<String?> pick() => Navigator.push<Uri>(
      context,
      MaterialPageRoute(
        builder: (_) => DestinationPicker(
          storage: ref.read(storageRepositoryProvider),
          roots: roots,
          title: 'Sortir du coffre vers…',
        ),
      ),
    ).then((u) => u?.toFilePath());
    if (choose) {
      chosen = await pick();
      if (chosen == null) return;
    }
    if (!mounted) return;
    final step = ValueNotifier<(int, int)?>((0, list.length));
    final name = ValueNotifier<String?>(null);
    var done = 0;
    String? failure;
    await runWithProgress(
      context,
      title: 'Sortie du coffre…',
      progress: step,
      detail: name,
      task: () async {
        for (final item in list) {
          name.value = item.name;
          try {
            await vault.export(item.id, chosen ?? item.origin);
          } on VaultError catch (e) {
            // Its folder is gone (removed SD card…): keep it in the vault.
            failure = e.message;
            continue;
          }
          await vault.remove(item.id);
          step.value = (++done, list.length);
        }
      },
    );
    selected.clear();
    await _load();
    if (!mounted) return;
    _message(
      failure != null && done < list.length
          ? '${countOf(done, 'fichier')} sorti${done > 1 ? 's' : ''}. $failure'
          : chosen != null
          ? '${countOf(done, 'fichier')} sorti${done > 1 ? 's' : ''} du coffre'
          : '${countOf(done, 'fichier')} remis dans ${done > 1 ? 'leurs dossiers' : 'son dossier'}',
    );
  }

  Future<void> _share(List<VaultItem> list) async {
    final ok =
        await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            title: const Text('Partager hors du coffre ?'),
            content: const Text(
              'L’application choisie recevra une copie lisible des fichiers.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('Annuler'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(c, true),
                child: const Text('Partager'),
              ),
            ],
          ),
        ) ??
        false;
    if (!ok || !mounted) return;
    try {
      final paths = await runWithProgress(
        context,
        title: 'Préparation…',
        task: () async => [for (final i in list) await vault.open(i.id)],
      );
      await ref
          .read(storageRepositoryProvider)
          .share(
            paths.map(Uri.file).toList(),
            mimeType: list.length == 1 ? list.first.mime : null,
          );
    } catch (e) {
      if (mounted) _message('Partage impossible : $e');
    }
  }

  Future<void> _delete(List<VaultItem> list) async {
    final ok =
        await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            title: Text(
              list.length == 1
                  ? 'Supprimer « ${list.first.name} » ?'
                  : 'Supprimer ${list.length} fichiers ?',
            ),
            content: const Text(
              'Ils seront effacés définitivement, sans passer par la '
              'corbeille.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('Annuler'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: Theme.of(c).colorScheme.error,
                ),
                onPressed: () => Navigator.pop(c, true),
                child: const Text('Supprimer'),
              ),
            ],
          ),
        ) ??
        false;
    if (!ok) return;
    for (final item in list) {
      await vault.remove(item.id);
    }
    selected.clear();
    await _load();
    if (mounted) {
      _message(
        '${countOf(list.length, 'fichier')} supprimé${list.length > 1 ? 's' : ''}',
      );
    }
  }

  Future<void> _rename(VaultItem item) async {
    final name = await askName(context, 'Renommer', item.name);
    if (name == null || name == item.name) return;
    try {
      await vault.rename(item.id, name);
    } on VaultError catch (e) {
      _message(e.message);
    }
    selected.clear();
    await _load();
  }

  void _info(VaultItem item) {
    final roots = ref.read(filesControllerProvider).roots;
    showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(item.name),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _infoLine(c, 'Taille', formatBytes(item.size)),
            _infoLine(c, 'Ajouté le', formatDateTime(item.added)),
            _infoLine(
              c,
              'Dossier d’origine',
              describeFolder(item.origin, roots),
            ),
            _infoLine(c, 'Protection', 'Chiffré (AES-256-GCM)'),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('Fermer'),
          ),
        ],
      ),
    );
  }

  Widget _infoLine(BuildContext c, String label, String value) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 6),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: Theme.of(c).textTheme.labelMedium),
        Text(value),
      ],
    ),
  );

  void _more() {
    final list = selection;
    final one = list.length == 1 ? list.first : null;
    void run(VoidCallback action) {
      Navigator.pop(context);
      action();
    }

    showModalBottomSheet<void>(
      context: context,
      builder: (_) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('Renommer'),
              enabled: one != null,
              onTap: () => run(() => _rename(one!)),
            ),
            ListTile(
              leading: const Icon(Icons.drive_file_move_outline),
              title: const Text('Sortir vers…'),
              onTap: () => run(() => _restore(list, choose: true)),
            ),
            ListTile(
              leading: const Icon(Icons.ios_share_rounded),
              title: const Text('Partager'),
              onTap: () => run(() => _share(list)),
            ),
            ListTile(
              leading: const Icon(Icons.info_outline_rounded),
              title: const Text('Informations'),
              enabled: one != null,
              onTap: () => run(() => _info(one!)),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _settings(String action) async {
    switch (action) {
      case 'code':
        await Navigator.push<void>(
          context,
          MaterialPageRoute(
            builder: (_) => _ChangeSecretScreen(kind: widget.status.kind),
          ),
        );
      case 'biometric':
        await _toggleBiometric();
      case 'folder':
        final picked = await Navigator.push<Uri>(
          context,
          MaterialPageRoute(
            builder: (_) => DestinationPicker(
              storage: ref.read(storageRepositoryProvider),
              roots: ref.read(filesControllerProvider).roots,
              title: 'Dossier de secours',
            ),
          ),
        );
        if (picked == null) return;
        await vault.setExportDir(picked.toFilePath());
        if (mounted) {
          _message('Dossier de secours : ${p.basename(picked.toFilePath())}');
        }
      case 'reset':
        if (!mounted) return;
        if (await resetVaultFlow(context, ref, widget.status)) {
          await widget.onChanged();
          return;
        }
    }
    await widget.onChanged();
  }

  Future<void> _toggleBiometric() async {
    final status = widget.status;
    if (status.biometric) {
      await vault.setBiometric(false);
      _message('Empreinte et visage désactivés pour le coffre');
      return;
    }
    if (status.biometricState != BiometricState.available) {
      _message(
        status.biometricState == BiometricState.notEnrolled
            ? 'Enregistrez d’abord une empreinte ou un visage dans les réglages du téléphone.'
            : 'Ce téléphone n’a pas de lecteur d’empreinte ni de reconnaissance du visage.',
      );
      return;
    }
    // Checked once, so that it is known to work before relying on it.
    await vault.setBiometric(true);
    try {
      if (await vault.authenticate(reset: false)) {
        _message('Le coffre s’ouvrira avec l’empreinte ou le visage');
        return;
      }
    } on VaultError catch (e) {
      _message(e.message);
    }
    await vault.setBiometric(false);
  }

  Future<void> _lock() async {
    await vault.lock();
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final list = items;
    final total = list?.fold<int>(0, (s, e) => s + e.size) ?? 0;
    return PopScope(
      canPop: !selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(selected.clear);
      },
      child: Scaffold(
        appBar: selecting ? _selectionBar() : _bar(list, total),
        floatingActionButton: selecting
            ? null
            : FloatingActionButton.extended(
                onPressed: _add,
                icon: const Icon(Icons.add_rounded),
                label: const Text('Ajouter'),
              ),
        bottomNavigationBar: selecting
            ? SafeArea(
                child: SelectionActionBar(
                  actions: [
                    SelectionAction(
                      Icons.lock_open_rounded,
                      'Sortir',
                      () => _restore(selection),
                    ),
                    SelectionAction(
                      Icons.ios_share_rounded,
                      'Partager',
                      () => _share(selection),
                    ),
                    SelectionAction(
                      Icons.delete_forever_outlined,
                      'Supprimer',
                      () => _delete(selection),
                    ),
                  ],
                ),
              )
            : null,
        body: error != null
            ? EmptyState(
                icon: Icons.error_outline_rounded,
                title: 'Lecture du coffre impossible',
                message: '$error',
              )
            : list == null
            ? const Center(child: CircularProgressIndicator())
            : list.isEmpty
            ? const EmptyState(
                icon: Icons.lock_outline_rounded,
                title: 'Le coffre est vide',
                message:
                    'Ajoutez des fichiers avec le bouton « Ajouter », ou '
                    'depuis Fichiers : sélectionnez-les puis « Mettre au '
                    'coffre ».',
              )
            : RefreshIndicator(
                onRefresh: _load,
                child: GridView.builder(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 96),
                  gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: 140,
                    childAspectRatio: .78,
                    crossAxisSpacing: 10,
                    mainAxisSpacing: 10,
                  ),
                  itemCount: list.length,
                  itemBuilder: (_, i) {
                    final item = list[i];
                    final isSelected = selected.contains(item.id);
                    return _VaultTile(
                      item: item,
                      thumb: item.hasThumb
                          ? thumbs.putIfAbsent(
                              item.id,
                              () => vault.thumb(item.id),
                            )
                          : null,
                      selected: isSelected,
                      onTap: () => selecting
                          ? setState(
                              () => isSelected
                                  ? selected.remove(item.id)
                                  : selected.add(item.id),
                            )
                          : _open(item),
                      onLongPress: () => setState(
                        () => isSelected
                            ? selected.remove(item.id)
                            : selected.add(item.id),
                      ),
                    );
                  },
                ),
              ),
      ),
    );
  }

  AppBar _bar(List<VaultItem>? list, int total) => AppBar(
    title: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('Coffre'),
        if (list != null)
          Text(
            '${countOf(list.length, 'fichier')} · ${formatBytes(total)}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
      ],
    ),
    actions: [
      PopupMenuButton<_VaultSort>(
        tooltip: 'Trier',
        icon: const Icon(Icons.swap_vert_rounded),
        onSelected: (v) => setState(() {
          sort = v;
          items = _sorted(items ?? []);
        }),
        itemBuilder: (_) => [
          for (final (value, label) in const [
            (_VaultSort.recent, 'Ajoutés récemment'),
            (_VaultSort.name, 'Nom'),
            (_VaultSort.size, 'Taille'),
          ])
            CheckedPopupMenuItem(
              value: value,
              checked: sort == value,
              child: Text(label),
            ),
        ],
      ),
      IconButton(
        tooltip: 'Verrouiller',
        onPressed: _lock,
        icon: const Icon(Icons.lock_rounded),
      ),
      PopupMenuButton<String>(
        tooltip: 'Réglages du coffre',
        onSelected: _settings,
        itemBuilder: (_) => [
          PopupMenuItem(
            value: 'code',
            child: Text(
              widget.status.kind == VaultSecretKind.pin
                  ? 'Changer le code'
                  : 'Changer le mot de passe',
            ),
          ),
          // A switch at the end rather than a check mark: the other
          // entries stay aligned.
          PopupMenuItem(
            value: 'biometric',
            child: Row(
              children: [
                const Expanded(child: Text('Empreinte ou visage')),
                Icon(
                  widget.status.biometric
                      ? Icons.toggle_on_rounded
                      : Icons.toggle_off_outlined,
                  size: 32,
                  color: widget.status.biometric
                      ? Theme.of(context).colorScheme.primary
                      : null,
                ),
              ],
            ),
          ),
          const PopupMenuItem(
            value: 'folder',
            child: Text('Dossier de secours'),
          ),
          const PopupMenuDivider(),
          const PopupMenuItem(
            value: 'reset',
            child: Text('Réinitialiser le coffre'),
          ),
        ],
      ),
    ],
  );

  AppBar _selectionBar() {
    final all = selected.length == (items?.length ?? 0);
    return AppBar(
      leading: IconButton(
        tooltip: 'Annuler la sélection',
        onPressed: () => setState(selected.clear),
        icon: const Icon(Icons.close_rounded),
      ),
      title: Text(
        '${selected.length} sélectionné${selected.length > 1 ? 's' : ''}',
      ),
      actions: [
        IconButton(
          tooltip: all ? 'Tout désélectionner' : 'Tout sélectionner',
          onPressed: () => setState(() {
            all ? selected.clear() : selected.addAll(items!.map((e) => e.id));
          }),
          icon: Icon(all ? Icons.deselect_rounded : Icons.select_all_rounded),
        ),
        IconButton(
          tooltip: 'Plus',
          onPressed: _more,
          icon: const Icon(Icons.more_vert_rounded),
        ),
      ],
    );
  }
}

class _VaultTile extends StatelessWidget {
  const _VaultTile({
    required this.item,
    required this.thumb,
    required this.selected,
    required this.onTap,
    required this.onLongPress,
  });
  final VaultItem item;
  final Future<Uint8List?>? thumb;
  final bool selected;
  final VoidCallback onTap, onLongPress;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final category = FileCategory.fromExtension(
      p.extension(item.name).replaceFirst('.', ''),
    );
    final icon = Center(
      child: IconBubble(icon: category.icon, color: category.color, size: 52),
    );
    return Semantics(
      button: true,
      selected: selected,
      label: '${item.name}, ${formatBytes(item.size)}',
      excludeSemantics: true,
      child: GestureDetector(
        onTap: onTap,
        onLongPress: onLongPress,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: AnimatedPadding(
                duration: const Duration(milliseconds: 120),
                padding: EdgeInsets.all(selected ? 6 : 0),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      ColoredBox(
                        color: theme.colorScheme.surfaceContainerHighest,
                        child: thumb == null
                            ? icon
                            : FutureBuilder<Uint8List?>(
                                future: thumb,
                                builder: (_, snap) => snap.data == null
                                    ? icon
                                    : Image.memory(
                                        snap.data!,
                                        fit: BoxFit.cover,
                                        gaplessPlayback: true,
                                      ),
                              ),
                      ),
                      if (item.video)
                        const Positioned(
                          left: 6,
                          bottom: 6,
                          child: Icon(
                            Icons.play_circle_fill_rounded,
                            color: Colors.white,
                            size: 24,
                            shadows: [Shadow(blurRadius: 6)],
                          ),
                        ),
                      if (selected)
                        Positioned(
                          right: 4,
                          top: 4,
                          child: CircleAvatar(
                            radius: 12,
                            backgroundColor: theme.colorScheme.primary,
                            child: const Icon(
                              Icons.check_rounded,
                              size: 16,
                              color: Colors.white,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(height: 4),
            Text(
              item.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelMedium,
            ),
            Text(formatBytes(item.size), style: theme.textTheme.bodySmall),
          ],
        ),
      ),
    );
  }
}

class _ChangeSecretScreen extends StatefulWidget {
  const _ChangeSecretScreen({required this.kind});
  final VaultSecretKind kind;
  @override
  State<_ChangeSecretScreen> createState() => _ChangeSecretScreenState();
}

class _ChangeSecretScreenState extends State<_ChangeSecretScreen> {
  final old = TextEditingController(),
      secret = TextEditingController(),
      confirm = TextEditingController();
  late VaultSecretKind kind = widget.kind;
  bool busy = false, hidden = true;
  String? problem;

  @override
  void dispose() {
    old.dispose();
    secret.dispose();
    confirm.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final issue = validateVaultSecret(secret.text, kind);
    if (issue != null) return setState(() => problem = issue);
    if (secret.text != confirm.text) {
      return setState(() => problem = 'Les deux saisies ne correspondent pas.');
    }
    setState(() {
      busy = true;
      problem = null;
    });
    try {
      final ok = await VaultService.instance.changeSecret(
        old.text,
        secret.text,
        kind,
      );
      if (!mounted) return;
      if (!ok) {
        setState(() {
          busy = false;
          problem = 'Le code actuel est incorrect.';
        });
        return;
      }
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Code du coffre modifié')));
      Navigator.pop(context);
    } on VaultError catch (e) {
      if (mounted) {
        setState(() {
          busy = false;
          problem = e.message;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    InputDecoration field(String label) => InputDecoration(
      labelText: label,
      border: const OutlineInputBorder(),
      suffixIcon: IconButton(
        tooltip: hidden ? 'Afficher' : 'Masquer',
        onPressed: () => setState(() => hidden = !hidden),
        icon: Icon(hidden ? Icons.visibility : Icons.visibility_off),
      ),
    );
    TextInputType keyboard(VaultSecretKind k) => k == VaultSecretKind.pin
        ? TextInputType.number
        : TextInputType.visiblePassword;
    return Scaffold(
      appBar: AppBar(title: const Text('Changer le code')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          TextField(
            controller: old,
            obscureText: hidden,
            autofocus: true,
            keyboardType: keyboard(widget.kind),
            decoration: field('Code actuel'),
          ),
          const SizedBox(height: 20),
          SegmentedButton<VaultSecretKind>(
            segments: const [
              ButtonSegment(
                value: VaultSecretKind.pin,
                label: Text('Code PIN'),
              ),
              ButtonSegment(
                value: VaultSecretKind.password,
                label: Text('Mot de passe'),
              ),
            ],
            selected: {kind},
            onSelectionChanged: (v) => setState(() => kind = v.first),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: secret,
            obscureText: hidden,
            keyboardType: keyboard(kind),
            inputFormatters: kind == VaultSecretKind.pin
                ? [FilteringTextInputFormatter.digitsOnly]
                : null,
            decoration: field('Nouveau code'),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: confirm,
            obscureText: hidden,
            keyboardType: keyboard(kind),
            inputFormatters: kind == VaultSecretKind.pin
                ? [FilteringTextInputFormatter.digitsOnly]
                : null,
            decoration: field('Confirmer'),
            onSubmitted: (_) => _save(),
          ),
          if (problem != null) ...[
            const SizedBox(height: 12),
            Text(
              problem!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
          const SizedBox(height: 24),
          FilledButton(
            onPressed: busy ? null : _save,
            child: busy
                ? const SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2.5),
                  )
                : const Text('Enregistrer'),
          ),
        ],
      ),
    );
  }
}
