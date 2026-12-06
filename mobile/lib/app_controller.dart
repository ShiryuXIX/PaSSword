import 'dart:async';
import 'dart:convert';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:http/http.dart' as http;
import 'package:local_auth/local_auth.dart';

import 'firebase_setup.dart';
import 'models/vault_metadata.dart';
import 'services/firebase_service.dart';
import 'services/password_exposure_monitor.dart';
import 'services/vault_crypto.dart';
import 'services/vault_key_store.dart';
import 'services/vault_pin_store.dart';

enum AppStage {
  starting,
  configuration,
  signedOut,
  loadingVault,
  createVault,
  configureUnlock,
  unlockVault,
  unlocked,
}

class VaultCredential {
  const VaultCredential({
    required this.id,
    required this.site,
    required this.email,
    required this.password,
    required this.revision,
    required this.hasPendingWrites,
  });

  final String id;
  final String site;
  final String email;
  final String password;
  final String revision;
  final bool hasPendingWrites;
}

class AppController extends ChangeNotifier with WidgetsBindingObserver {
  static const _vaultLoadTimeout = Duration(seconds: 30);
  final VaultKeyStore _keyStore = VaultKeyStore();
  final VaultPinStore _pinStore = VaultPinStore();
  final LocalAuthentication _localAuthentication = LocalAuthentication();
  final PwnedPasswordChecker _passwordExposureChecker = PwnedPasswordChecker();
  late final PasswordExposureMonitor _passwordExposureMonitor =
      PasswordExposureMonitor(
        store: SecurePasswordExposureStateStore(),
        checker: _passwordExposureChecker,
      );
  FirebaseService? _service;
  StreamSubscription<User?>? _authSubscription;
  StreamSubscription<CredentialSnapshot>? _credentialSubscription;
  Timer? _idleTimer;
  Timer? _authLoadTimer;
  Timer? _passwordExposureTimer;
  DateTime? _backgroundedAt;
  int _vaultSessionId = 0;
  int _authLoadRevision = 0;
  int _credentialSetRevision = 0;
  bool _isCheckingPasswordExposure = false;
  User? user;
  VaultMetadata? metadata;
  Uint8List? _vaultKey;
  Uint8List? _pendingUnlockKey;
  List<VaultCredential> credentials = const [];
  AppStage stage = AppStage.starting;
  String? errorMessage;
  String? configurationMessage;
  bool biometricAvailable = false;
  bool hasBiometricKey = false;
  bool hasPinKey = false;
  bool snapshotsFromCache = false;
  bool hasPendingWrites = false;
  bool syncError = false;
  bool isBusy = false;
  Map<String, int> passwordExposureCounts = const {};
  String? passwordExposureError;

  bool get isUnlocked => stage == AppStage.unlocked && _vaultKey != null;
  bool get isCheckingPasswordExposure => _isCheckingPasswordExposure;
  bool get requiresUnlockSetup =>
      !hasPinKey || (biometricAvailable && !hasBiometricKey);

  void clearErrorMessage() {
    if (errorMessage == null) {
      return;
    }
    errorMessage = null;
    notifyListeners();
  }

  String get syncStatus {
    if (!isUnlocked) {
      return 'Bóveda bloqueada';
    }
    if (syncError) {
      return 'Error de sincronización';
    }
    if (hasPendingWrites || snapshotsFromCache) {
      return 'Cambios pendientes de sincronizar';
    }
    return 'Sincronizado';
  }

  Future<void> start() async {
    WidgetsBinding.instance.addObserver(this);
    try {
      await FirebaseSetup.initialize();
      _service = FirebaseService();
      stage = AppStage.signedOut;
      _authSubscription = _service!.authChanges.listen(
        (nextUser) => unawaited(_handleAuthChange(nextUser)),
        onError: (Object error, StackTrace stack) {
          errorMessage = 'No se pudo comprobar la sesión de Google.';
          notifyListeners();
        },
      );
    } on StateError catch (error) {
      configurationMessage = error.message.toString();
      stage = AppStage.configuration;
    } on FirebaseException catch (error) {
      configurationMessage =
          'No se pudo iniciar Firebase. Código: ${error.code}.';
      stage = AppStage.configuration;
    } on PlatformException catch (error) {
      configurationMessage =
          'No se pudo preparar el inicio de sesión. Código: ${error.code}.';
      stage = AppStage.configuration;
    }
    notifyListeners();
  }

  Future<void> signIn() async {
    errorMessage = null;
    notifyListeners();
    try {
      await _service!.signInWithGoogle();
    } on FirebaseAuthException catch (error) {
      errorMessage =
          'No se pudo iniciar sesión con Google. Código: ${error.code}.';
      notifyListeners();
    } on GoogleSignInException catch (error) {
      errorMessage = _googleErrorMessage(error.code.name, error.description);
      notifyListeners();
    } on PlatformException catch (error) {
      errorMessage = _googleErrorMessage(error.code);
      notifyListeners();
    } on StateError catch (error) {
      errorMessage = error.message.toString();
      notifyListeners();
    }
  }

  Future<void> _handleAuthChange(User? nextUser, {bool force = false}) async {
    if (!force && nextUser?.uid == user?.uid && nextUser != null) {
      return;
    }
    final requestRevision = ++_authLoadRevision;
    _authLoadTimer?.cancel();
    _authLoadTimer = null;
    await _credentialSubscription?.cancel();
    _credentialSubscription = null;
    _clearActiveVault();
    user = nextUser;
    metadata = null;
    credentials = const [];
    hasBiometricKey = false;
    hasPinKey = false;
    syncError = false;
    snapshotsFromCache = false;
    hasPendingWrites = false;
    errorMessage = null;

    if (nextUser == null) {
      stage = AppStage.signedOut;
      notifyListeners();
      return;
    }

    stage = AppStage.loadingVault;
    notifyListeners();
    final loadTimer = Timer(_vaultLoadTimeout, () {
      if (_authLoadRevision != requestRevision ||
          user?.uid != nextUser.uid ||
          stage != AppStage.loadingVault) {
        return;
      }
      stage = AppStage.unlockVault;
      errorMessage = 'No se pudo cargar la bóveda en 30 segundos. Comprueba la conexión e inténtalo de nuevo.';
      notifyListeners();
    });
    _authLoadTimer = loadTimer;
    try {
      final rawMetadata = await _service!.readMetadata(
        nextUser.uid,
        preferCache: !force,
      );
      if (!_isCurrentAuthLoad(requestRevision, nextUser)) {
        return;
      }
      if (rawMetadata == null) {
        final orphanedRecoveryKey = await _service!.readRecoveryKey(
          nextUser.uid,
          preferCache: !force,
        );
        if (!_isCurrentAuthLoad(requestRevision, nextUser)) {
          orphanedRecoveryKey?.fillRange(0, orphanedRecoveryKey.length, 0);
          return;
        }
        if (orphanedRecoveryKey != null) {
          orphanedRecoveryKey.fillRange(0, orphanedRecoveryKey.length, 0);
          throw StateError(
            'Se encontró una llave de recuperación sin configuración de bóveda. No se creó una bóveda nueva.',
          );
        }
        stage = AppStage.createVault;
        biometricAvailable = await _isBiometricAvailable();
        if (!_isCurrentAuthLoad(requestRevision, nextUser)) {
          return;
        }
        notifyListeners();
        return;
      }

      metadata = VaultMetadata.fromMap(rawMetadata);
      if (metadata!.rotationInProgress) {
        stage = AppStage.unlockVault;
        errorMessage = 'La bóveda se está actualizando desde otro dispositivo. Vuelve a comprobarlo en unos segundos.';
        notifyListeners();
        return;
      }

      hasBiometricKey = await _keyStore.hasBiometricKey(nextUser.uid);
      if (!_isCurrentAuthLoad(requestRevision, nextUser)) {
        return;
      }
      hasPinKey = await _pinStore.hasPin(nextUser.uid);
      if (!_isCurrentAuthLoad(requestRevision, nextUser)) {
        return;
      }
      biometricAvailable = await _isBiometricAvailable();
      if (!_isCurrentAuthLoad(requestRevision, nextUser)) {
        return;
      }
      await _keyStore.forgetLegacyKey(nextUser.uid);
      if (!_isCurrentAuthLoad(requestRevision, nextUser)) {
        return;
      }
      if (hasBiometricKey || hasPinKey) {
        stage = AppStage.unlockVault;
        notifyListeners();
        return;
      }

      final recoveryKey = await _service!.readRecoveryKey(
        nextUser.uid,
        preferCache: !force,
      );
      if (!_isCurrentAuthLoad(requestRevision, nextUser)) {
        recoveryKey?.fillRange(0, recoveryKey.length, 0);
        return;
      }
      if (recoveryKey != null) {
        if (!await VaultCrypto.verifyKey(
          recoveryKey,
          nextUser.uid,
          metadata!,
        )) {
          recoveryKey.fillRange(0, recoveryKey.length, 0);
          throw StateError(
            'La llave de recuperación de Google no coincide con esta bóveda. No se abrió para proteger tus datos.',
          );
        }
        if (!_isCurrentAuthLoad(requestRevision, nextUser)) {
          recoveryKey.fillRange(0, recoveryKey.length, 0);
          return;
        }
        _beginUnlockSetup(recoveryKey);
        recoveryKey.fillRange(0, recoveryKey.length, 0);
        return;
      }

      stage = AppStage.unlockVault;
    } on FirebaseException catch (error) {
      if (!_isCurrentAuthLoad(requestRevision, nextUser)) {
        return;
      }
      stage = AppStage.unlockVault;
      errorMessage = 'No se pudo leer la bóveda. Código: ${error.code}.';
    } on FormatException catch (error) {
      if (!_isCurrentAuthLoad(requestRevision, nextUser)) {
        return;
      }
      stage = AppStage.unlockVault;
      errorMessage = error.message;
    } on PlatformException catch (error) {
      if (!_isCurrentAuthLoad(requestRevision, nextUser)) {
        return;
      }
      stage = AppStage.unlockVault;
      errorMessage =
          'No se pudo leer la llave guardada. Revisa la conexión y vuelve a iniciar sesión. Código: ${error.code}.';
      biometricAvailable = await _isBiometricAvailable();
    } on TimeoutException {
      if (!_isCurrentAuthLoad(requestRevision, nextUser)) {
        return;
      }
      stage = AppStage.unlockVault;
      errorMessage = 'Firebase tardó demasiado en responder. Revisa la conexión y vuelve a intentarlo.';
    } on StateError catch (error) {
      if (!_isCurrentAuthLoad(requestRevision, nextUser)) {
        return;
      }
      stage = AppStage.unlockVault;
      errorMessage = error.message.toString();
    } finally {
      loadTimer.cancel();
      if (identical(_authLoadTimer, loadTimer)) {
        _authLoadTimer = null;
      }
    }
    notifyListeners();
  }

  bool _isCurrentAuthLoad(int revision, User activeUser) =>
      _authLoadRevision == revision && user?.uid == activeUser.uid;

  Future<void> refreshVault() async {
    final activeUser = user;
    if (activeUser == null) {
      return;
    }
    stage = AppStage.loadingVault;
    errorMessage = null;
    notifyListeners();
    await _handleAuthChange(activeUser, force: true);
  }

  Future<void> createVault() async {
    final activeUser = user;
    if (activeUser == null) {
      errorMessage = 'Inicia sesión con Google antes de crear la bóveda.';
      notifyListeners();
      return;
    }

    errorMessage = null;
    stage = AppStage.loadingVault;
    notifyListeners();
    Uint8List? key = VaultCrypto.createVaultKey();
    var created = false;
    try {
      final salt = VaultCrypto.createSalt();
      final verifier = await VaultCrypto.createVerifier(key, activeUser.uid);
      await _service!.createMetadata(
        uid: activeUser.uid,
        salt: salt,
        verifier: verifier,
        recoveryKey: key,
      );
      if (user?.uid != activeUser.uid) {
        return;
      }
      metadata = VaultMetadata.fromMap({
        'version': 1,
        'kdf': vaultRecoveryKeyMode,
        'iterations': 0,
        'keyGeneration': 1,
        'salt': base64Encode(salt),
        'verifier': verifier,
      });
      created = true;
      _beginUnlockSetup(key);
      key.fillRange(0, key.length, 0);
      key = null;
    } on FirebaseException catch (error) {
      if (user?.uid != activeUser.uid) {
        return;
      }
      stage = AppStage.createVault;
      errorMessage = 'No se pudo crear la bóveda. Código: ${error.code}.';
    } on StateError catch (error) {
      if (user?.uid != activeUser.uid) {
        return;
      }
      stage = AppStage.createVault;
      errorMessage = error.message.toString();
    } finally {
      key?.fillRange(0, key.length, 0);
      if (!created && user?.uid == activeUser.uid) {
        notifyListeners();
      }
    }
  }

  Future<void> unlockWithPassword({required String password}) async {
    if (password.length < 12) {
      errorMessage =
          'La clave antigua de la bóveda debe tener al menos 12 caracteres.';
      notifyListeners();
      return;
    }
    await _unlockLegacyVault(password);
  }

  Future<void> _unlockLegacyVault(String password) async {
    final activeUser = user;
    if (activeUser == null) {
      errorMessage = 'Inicia sesión con Google antes de abrir la bóveda.';
      notifyListeners();
      return;
    }

    errorMessage = null;
    stage = AppStage.loadingVault;
    notifyListeners();
    Uint8List? key;
    try {
      final activeMetadata = metadata;
      if (activeMetadata == null) {
        throw StateError('No se encontró la configuración de la bóveda.');
      }
      key = await VaultCrypto.deriveKey(password, activeMetadata.salt);
      if (!await VaultCrypto.verifyKey(key, activeUser.uid, activeMetadata)) {
        throw StateError('La clave antigua no es correcta.');
      }
      final recoveryWarning = await _saveRecoveryKeyForLegacyVault(
        activeUser,
        key,
        activeMetadata,
      );
      if (user?.uid != activeUser.uid) {
        return;
      }
      if (requiresUnlockSetup) {
        _beginUnlockSetup(key);
      } else {
        _activateVault(key);
      }
      key = null;
      if (recoveryWarning != null) {
        errorMessage = recoveryWarning;
      }
    } on StateError catch (error) {
      if (user?.uid != activeUser.uid) {
        return;
      }
      stage = AppStage.unlockVault;
      errorMessage = error.message.toString();
    } on FormatException catch (error) {
      if (user?.uid != activeUser.uid) {
        return;
      }
      stage = AppStage.unlockVault;
      errorMessage = error.message;
    } finally {
      key?.fillRange(0, key.length, 0);
    }
    notifyListeners();
  }

  Future<void> unlockWithBiometrics() async {
    final activeUser = user;
    final activeMetadata = metadata;
    if (activeUser == null || activeMetadata == null || !hasBiometricKey) {
      return;
    }
    errorMessage = null;
    stage = AppStage.loadingVault;
    notifyListeners();
    Uint8List? key;
    try {
      key = await _keyStore.readKey(activeUser.uid, biometric: true);
      if (key == null ||
          !await VaultCrypto.verifyKey(key, activeUser.uid, activeMetadata)) {
        throw StateError(
          'La llave biométrica no coincide con esta bóveda. Recupera PaSSword con Google o usa la clave antigua si la bóveda aún no se migró.',
        );
      }
      final recoveryWarning = await _saveRecoveryKeyForLegacyVault(
        activeUser,
        key,
        activeMetadata,
      );
      if (user?.uid != activeUser.uid) {
        return;
      }
      if (requiresUnlockSetup) {
        _beginUnlockSetup(key);
      } else {
        _activateVault(key);
      }
      key = null;
      if (recoveryWarning != null) {
        errorMessage = recoveryWarning;
      }
    } on PlatformException catch (error) {
      if (user?.uid != activeUser.uid) {
        return;
      }
      stage = AppStage.unlockVault;
      errorMessage =
          'No se pudo confirmar la identidad en este dispositivo. Recupera PaSSword con Google o usa la clave antigua si la bóveda aún no se migró. Código: ${error.code}.';
    } on StateError catch (error) {
      if (user?.uid != activeUser.uid) {
        return;
      }
      stage = AppStage.unlockVault;
      errorMessage = error.message.toString();
    } on FormatException catch (error) {
      if (user?.uid != activeUser.uid) {
        return;
      }
      stage = AppStage.unlockVault;
      errorMessage = error.message;
    } finally {
      key?.fillRange(0, key.length, 0);
    }
    notifyListeners();
  }

  Future<void> unlockWithPin(String pin) async {
    final activeUser = user;
    final activeMetadata = metadata;
    if (activeUser == null || activeMetadata == null || !hasPinKey) {
      return;
    }
    if (!RegExp(r'^\d{4,6}$').hasMatch(pin)) {
      errorMessage = 'El PIN de PaSSword debe tener entre 4 y 6 cifras.';
      notifyListeners();
      return;
    }
    errorMessage = null;
    stage = AppStage.loadingVault;
    notifyListeners();
    Uint8List? key;
    try {
      key = await _pinStore.readKey(activeUser.uid, pin);
      if (key == null ||
          !await VaultCrypto.verifyKey(key, activeUser.uid, activeMetadata)) {
        throw StateError(
          'El PIN guardado no coincide con esta bóveda. Recupera PaSSword con Google o usa la clave antigua si la bóveda aún no se migró.',
        );
      }
      final recoveryWarning = await _saveRecoveryKeyForLegacyVault(
        activeUser,
        key,
        activeMetadata,
      );
      if (user?.uid != activeUser.uid) {
        return;
      }
      if (requiresUnlockSetup) {
        _beginUnlockSetup(key);
      } else {
        _activateVault(key);
      }
      key = null;
      if (recoveryWarning != null) {
        errorMessage = recoveryWarning;
      }
    } on PlatformException catch (error) {
      if (user?.uid != activeUser.uid) {
        return;
      }
      stage = AppStage.unlockVault;
      errorMessage = 'No se pudo leer el PIN guardado. Código: ${error.code}.';
    } on StateError catch (error) {
      if (user?.uid != activeUser.uid) {
        return;
      }
      stage = AppStage.unlockVault;
      errorMessage = error.message.toString();
    } on FormatException catch (error) {
      if (user?.uid != activeUser.uid) {
        return;
      }
      stage = AppStage.unlockVault;
      errorMessage = error.message;
    } finally {
      key?.fillRange(0, key.length, 0);
    }
    notifyListeners();
  }

  Future<String?> _saveRecoveryKeyForLegacyVault(
    User activeUser,
    Uint8List key,
    VaultMetadata activeMetadata,
  ) async {
    try {
      await _service!.saveRecoveryKeyIfAbsent(
        activeUser.uid,
        key,
        expectedMetadata: activeMetadata.raw,
      );
      return null;
    } on FirebaseException catch (error) {
      return 'La bóveda se abrió, pero no se pudo activar la recuperación con Google. Conéctate y vuelve a entrar. Código: ${error.code}.';
    }
  }

  Future<void> enableBiometricUnlock() async {
    final activeUser = user;
    final key = _vaultKey;
    if (activeUser == null || key == null || !isUnlocked) {
      throw StateError('Desbloquea la bóveda antes de cambiar esta opción.');
    }
    if (!await _isBiometricAvailable()) {
      throw StateError(
        'Configura una huella o un PIN de pantalla en Android antes de activar esta opción.',
      );
    }
    await _keyStore.saveKey(activeUser.uid, key, biometric: true);
    hasBiometricKey = true;
    biometricAvailable = true;
    notifyListeners();
  }

  Future<void> disableBiometricUnlock() async {
    final activeUser = user;
    if (activeUser == null) {
      return;
    }
    await _keyStore.forgetBiometricKey(activeUser.uid);
    hasBiometricKey = false;
    notifyListeners();
  }

  Future<void> enablePinUnlock(String pin) async {
    final activeUser = user;
    final key = _vaultKey;
    if (activeUser == null || key == null || !isUnlocked) {
      throw StateError('Desbloquea la bóveda antes de cambiar esta opción.');
    }
    await _pinStore.saveKey(activeUser.uid, key, pin);
    hasPinKey = true;
    notifyListeners();
  }

  Future<void> completeUnlockSetup(String pin) async {
    final activeUser = user;
    final pendingKey = _pendingUnlockKey;
    if (activeUser == null || pendingKey == null || metadata == null) {
      throw StateError('Inicia sesión con Google para configurar PaSSword.');
    }

    isBusy = true;
    errorMessage = null;
    notifyListeners();
    try {
      await _pinStore.saveKey(activeUser.uid, pendingKey, pin);
      hasPinKey = true;
      if (biometricAvailable && !hasBiometricKey) {
        await _keyStore.saveKey(activeUser.uid, pendingKey, biometric: true);
        hasBiometricKey = true;
      }
      if (user?.uid != activeUser.uid || _pendingUnlockKey != pendingKey) {
        return;
      }
      final key = Uint8List.fromList(pendingKey);
      _pendingUnlockKey = null;
      pendingKey.fillRange(0, pendingKey.length, 0);
      isBusy = false;
      _activateVault(key);
      return;
    } on PlatformException catch (error) {
      errorMessage =
          'No se pudo guardar el desbloqueo seguro. Código: ${error.code}.';
    } on MissingPluginException {
      errorMessage = 'No está disponible el almacenamiento seguro de PaSSword.';
    } on StateError catch (error) {
      errorMessage = error.message.toString();
    } on ArgumentError catch (error) {
      errorMessage = error.message.toString();
    } finally {
      if (user?.uid == activeUser.uid) {
        isBusy = false;
      }
      notifyListeners();
    }
  }

  Future<bool> _isBiometricAvailable() async {
    try {
      return await _localAuthentication.isDeviceSupported();
    } on PlatformException {
      return false;
    }
  }

  void _activateVault(Uint8List key) {
    _clearActiveVault();
    _vaultKey = key;
    stage = AppStage.unlocked;
    errorMessage = null;
    _startCredentialWatch();
    _resetIdleTimer();
    notifyListeners();
  }

  void _beginUnlockSetup(Uint8List key) {
    _pendingUnlockKey?.fillRange(0, _pendingUnlockKey!.length, 0);
    _pendingUnlockKey = Uint8List.fromList(key);
    key.fillRange(0, key.length, 0);
    stage = AppStage.configureUnlock;
    errorMessage = null;
    notifyListeners();
  }

  void _startCredentialWatch() {
    if (_credentialSubscription != null ||
        user == null ||
        _vaultKey == null ||
        _service == null) {
      return;
    }
    _credentialSubscription = _service!
        .watchCredentials(user!.uid)
        .listen(_handleCredentialSnapshot, onError: _handleSyncError);
  }

  Future<void> _handleCredentialSnapshot(CredentialSnapshot snapshot) async {
    final activeUser = user;
    final key = _vaultKey;
    final activeMetadata = metadata;
    if (activeUser == null || key == null || activeMetadata == null) {
      return;
    }

    var shouldCheckPasswordExposure = false;
    try {
      final decrypted = <VaultCredential>[];
      for (final item in snapshot.items) {
        final fields = await VaultCrypto.decryptCredential(
          key,
          activeUser.uid,
          item.id,
          item.document,
        );
        final revision = await VaultCrypto.fingerprintEncryptedCredential(
          item.document,
        );
        decrypted.add(
          VaultCredential(
            id: item.id,
            site: fields['site']!,
            email: fields['email']!,
            password: fields['password']!,
            revision: revision,
            hasPendingWrites: item.hasPendingWrites,
          ),
        );
      }
      credentials = decrypted;
      _credentialSetRevision += 1;
      shouldCheckPasswordExposure = true;
      snapshotsFromCache = snapshot.fromCache;
      hasPendingWrites = snapshot.hasPendingWrites;
      syncError = false;
      errorMessage = null;
    } on StateError catch (error) {
      syncError = true;
      errorMessage = error.message.toString();
    }
    notifyListeners();
    if (shouldCheckPasswordExposure) {
      unawaited(_updatePasswordExposure());
    }
  }

  Future<void> _updatePasswordExposure() async {
    final activeUser = user;
    if (!isUnlocked || activeUser == null || _isCheckingPasswordExposure) {
      return;
    }

    final sessionId = _vaultSessionId;
    final credentialSetRevision = _credentialSetRevision;
    _isCheckingPasswordExposure = true;
    passwordExposureError = null;
    notifyListeners();
    var retryDelay = const Duration(days: 7);
    try {
      final result = await _passwordExposureMonitor.scan(
        userId: activeUser.uid,
        credentials: credentials
            .map(
              (credential) => PasswordExposureCredential(
                id: credential.id,
                password: credential.password,
                revision: credential.revision,
              ),
            )
            .toList(growable: false),
        canCommit: () =>
            isUnlocked &&
            user?.uid == activeUser.uid &&
            _vaultSessionId == sessionId &&
            _credentialSetRevision == credentialSetRevision,
      );
      if (result != null &&
          isUnlocked &&
          user?.uid == activeUser.uid &&
          _vaultSessionId == sessionId &&
          _credentialSetRevision == credentialSetRevision) {
        passwordExposureCounts = result.counts;
        passwordExposureError = null;
        final remaining = result.nextFullCheckAt.difference(DateTime.now());
        retryDelay = remaining.isNegative ? Duration.zero : remaining;
      }
    } on StateError {
      if (_vaultSessionId == sessionId && user?.uid == activeUser.uid) {
        passwordExposureError = 'No se pudo comprobar si hay contraseñas expuestas. Se volverá a intentar más tarde.';
        retryDelay = const Duration(hours: 6);
      }
    } on FormatException {
      if (_vaultSessionId == sessionId && user?.uid == activeUser.uid) {
        passwordExposureError = 'El estado local de seguridad no se pudo leer. No se ha actualizado la comprobación.';
        retryDelay = const Duration(hours: 6);
      }
    } on TimeoutException {
      if (_vaultSessionId == sessionId && user?.uid == activeUser.uid) {
        passwordExposureError = 'La comprobación de contraseñas agotó el tiempo de espera. Se volverá a intentar más tarde.';
        retryDelay = const Duration(hours: 6);
      }
    } on http.ClientException {
      if (_vaultSessionId == sessionId && user?.uid == activeUser.uid) {
        passwordExposureError = 'No se pudo conectar con el servicio de comprobación. Se volverá a intentar más tarde.';
        retryDelay = const Duration(hours: 6);
      }
    } on PlatformException {
      if (_vaultSessionId == sessionId && user?.uid == activeUser.uid) {
        passwordExposureError = 'No se pudo leer el estado local de seguridad. Se volverá a intentar más tarde.';
        retryDelay = const Duration(hours: 6);
      }
    } on MissingPluginException {
      if (_vaultSessionId == sessionId && user?.uid == activeUser.uid) {
        passwordExposureError =
            'No está disponible el almacenamiento local de seguridad.';
        retryDelay = const Duration(hours: 6);
      }
    } finally {
      if (isUnlocked &&
          user?.uid == activeUser.uid &&
          _vaultSessionId == sessionId) {
        _isCheckingPasswordExposure = false;
        notifyListeners();
        if (_credentialSetRevision != credentialSetRevision) {
          unawaited(_updatePasswordExposure());
        } else {
          _passwordExposureTimer?.cancel();
          _passwordExposureTimer = Timer(retryDelay, () {
            unawaited(_updatePasswordExposure());
          });
        }
      }
    }
  }

  void _handleSyncError(Object error, StackTrace stack) {
    syncError = true;
    errorMessage = error is FirebaseException
        ? 'No se pudo sincronizar la bóveda. Código: ${error.code}.'
        : 'No se pudo sincronizar la bóveda.';
    notifyListeners();
  }

  Future<void> saveCredential({
    String? id,
    required String site,
    required String email,
    required String password,
  }) async {
    final activeUser = user;
    final key = _vaultKey;
    final activeMetadata = metadata;
    if (activeUser == null || key == null || activeMetadata == null) {
      throw StateError('Desbloquea la bóveda antes de guardar un acceso.');
    }
    if (activeMetadata.rotationInProgress) {
      throw StateError(
        'La bóveda se está actualizando en otro dispositivo. Inténtalo más tarde.',
      );
    }

    final fields = {'site': site, 'email': email, 'password': password};
    final Future<void> write;
    if (id == null) {
      final created = _service!.createCredential(activeUser.uid, (newId) {
        return VaultCrypto.encryptCredential(
          key,
          activeUser.uid,
          newId,
          fields,
          keyGeneration: activeMetadata.keyGeneration,
        );
      });
      write = created.then((_) {});
    } else {
      write =
          VaultCrypto.encryptCredential(
            key,
            activeUser.uid,
            id,
            fields,
            keyGeneration: activeMetadata.keyGeneration,
          ).then(
            (encrypted) =>
                _service!.saveCredential(activeUser.uid, id, encrypted),
          );
    }
    _queueWrite(write);
  }

  Future<void> deleteCredential(String id) async {
    final activeUser = user;
    if (activeUser == null || !isUnlocked) {
      throw StateError('Desbloquea la bóveda antes de eliminar un acceso.');
    }
    _queueWrite(_service!.deleteCredential(activeUser.uid, id));
  }

  Future<void> changeMasterPassword({
    required String currentPassword,
    required String newPassword,
    required String confirmation,
  }) async {
    final activeUser = user;
    final oldKey = _vaultKey;
    final activeMetadata = metadata;
    if (activeUser == null ||
        oldKey == null ||
        activeMetadata == null ||
        !isUnlocked) {
      throw StateError('Desbloquea la bóveda antes de cambiar la contraseña.');
    }
    if (snapshotsFromCache || hasPendingWrites || syncError) {
      throw StateError(
        'Conéctate y espera a que todos los cambios estén sincronizados antes de continuar.',
      );
    }
    if (newPassword.length < 12 || newPassword.length > 1024) {
      throw StateError(
        'La nueva contraseña maestra debe tener al menos 12 caracteres.',
      );
    }
    if (newPassword != confirmation) {
      throw StateError('Las nuevas contraseñas no coinciden.');
    }
    if (VaultCrypto.normalizeMasterPassword(currentPassword) ==
        VaultCrypto.normalizeMasterPassword(newPassword)) {
      throw StateError('La nueva contraseña debe ser distinta de la actual.');
    }

    isBusy = true;
    errorMessage = null;
    await _credentialSubscription?.cancel();
    _credentialSubscription = null;
    notifyListeners();
    Uint8List? verifiedOldKey;
    Uint8List? newKey;
    var rotationCommitted = false;
    try {
      verifiedOldKey = await VaultCrypto.deriveKey(
        currentPassword,
        activeMetadata.salt,
      );
      if (!await VaultCrypto.verifyKey(
        verifiedOldKey,
        activeUser.uid,
        activeMetadata,
      )) {
        throw StateError('La contraseña maestra actual no es correcta.');
      }
      if (!_keysMatch(verifiedOldKey, oldKey)) {
        throw StateError(
          'La llave activa no coincide con la contraseña maestra actual.',
        );
      }

      final newSalt = VaultCrypto.createSalt();
      newKey = await VaultCrypto.deriveKey(newPassword, newSalt);
      final newGeneration = activeMetadata.keyGeneration + 1;
      final newVerifier = await VaultCrypto.createVerifier(
        newKey,
        activeUser.uid,
      );
      final rotationId = _service!.createRotationId();
      final nextMetadata = <String, Object?>{
        'version': 1,
        'kdf': vaultKdfName,
        'iterations': vaultPbkdf2Iterations,
        'keyGeneration': newGeneration,
        'salt': base64Encode(newSalt),
        'verifier': newVerifier,
      };

      await _service!.reencryptVault(
        uid: activeUser.uid,
        expectedMetadata: activeMetadata.raw,
        nextMetadata: nextMetadata,
        rotationId: rotationId,
        encryptForNewId: (oldId, newId, oldDocument) async {
          final fields = await VaultCrypto.decryptCredential(
            oldKey,
            activeUser.uid,
            oldId,
            oldDocument,
          );
          return VaultCrypto.encryptCredential(
            newKey!,
            activeUser.uid,
            newId,
            fields,
            keyGeneration: newGeneration,
          );
        },
      );

      rotationCommitted = true;
      metadata = VaultMetadata.fromMap(nextMetadata);
      if (hasBiometricKey) {
        await _keyStore.saveKey(activeUser.uid, newKey, biometric: true);
      }
      if (hasPinKey) {
        await _pinStore.forgetPin(activeUser.uid);
        hasPinKey = false;
      }
      oldKey.fillRange(0, oldKey.length, 0);
      _activateVault(newKey);
      newKey = null;
      errorMessage = null;
    } on FirebaseException catch (error) {
      errorMessage = 'No se pudo cambiar la contraseña. Código: ${error.code}.';
    } on PlatformException catch (error) {
      if (rotationCommitted) {
        hasBiometricKey = false;
        hasPinKey = false;
        if (newKey != null) {
          oldKey.fillRange(0, oldKey.length, 0);
          _activateVault(newKey);
          newKey = null;
        }
        var keyStoreStatus = '';
        try {
          await Future.wait([
            _keyStore.forgetKey(activeUser.uid),
            _pinStore.forgetPin(activeUser.uid),
          ]);
        } on PlatformException catch (cleanupError) {
          keyStoreStatus =
              ' No se pudo borrar la llave local anterior. Código: ${cleanupError.code}.';
        }
        errorMessage =
            'La contraseña cambió, pero no se pudo actualizar la llave guardada. Usa la nueva contraseña al volver a entrar. Código: ${error.code}.$keyStoreStatus';
      } else {
        errorMessage =
            'No se pudo acceder al almacenamiento seguro. Código: ${error.code}.';
      }
    } on StateError catch (error) {
      errorMessage = error.message.toString();
    } on ArgumentError catch (error) {
      errorMessage = error.message.toString();
    } finally {
      verifiedOldKey?.fillRange(0, verifiedOldKey.length, 0);
      newKey?.fillRange(0, newKey.length, 0);
      if (user?.uid == activeUser.uid) {
        isBusy = false;
        _startCredentialWatch();
      }
    }
    notifyListeners();
  }

  bool _keysMatch(Uint8List first, Uint8List second) {
    if (first.length != second.length) {
      return false;
    }
    var difference = 0;
    for (var index = 0; index < first.length; index++) {
      difference |= first[index] ^ second[index];
    }
    return difference == 0;
  }

  Future<void> forgetThisDevice() async {
    final activeUser = user;
    if (activeUser == null) {
      return;
    }
    await Future.wait([
      _keyStore.forgetKey(activeUser.uid),
      _pinStore.forgetPin(activeUser.uid),
    ]);
    hasBiometricKey = false;
    hasPinKey = false;
    errorMessage = 'Se borraron los desbloqueos locales. Inicia sesión con Google para configurar PaSSword de nuevo.';
    notifyListeners();
  }

  Future<void> recoverWithGoogle() async {
    await forgetThisDevice();
    await signOut();
  }

  Future<void> signOut() async {
    _clearActiveVault();
    await _service?.signOut();
    user = null;
    metadata = null;
    credentials = const [];
    stage = AppStage.signedOut;
    notifyListeners();
  }

  void _queueWrite(Future<void> write) {
    syncError = false;
    unawaited(
      write.catchError((Object error, StackTrace stack) {
        _handleSyncError(error, stack);
      }),
    );
  }

  Future<void> lockAndSignOut() => signOut();

  void _clearActiveVault() {
    _vaultSessionId += 1;
    _credentialSetRevision += 1;
    _idleTimer?.cancel();
    _passwordExposureTimer?.cancel();
    _passwordExposureTimer = null;
    _isCheckingPasswordExposure = false;
    passwordExposureCounts = const {};
    passwordExposureError = null;
    final key = _vaultKey;
    key?.fillRange(0, key.length, 0);
    _vaultKey = null;
    final pendingKey = _pendingUnlockKey;
    pendingKey?.fillRange(0, pendingKey.length, 0);
    _pendingUnlockKey = null;
    credentials = const [];
  }

  void _resetIdleTimer() {
    _idleTimer?.cancel();
    _idleTimer = Timer(const Duration(minutes: 5), () {
      unawaited(lockAndSignOut());
    });
  }

  void registerActivity() {
    if (isUnlocked) {
      _resetIdleTimer();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _backgroundedAt ??= DateTime.now();
    } else if (state == AppLifecycleState.resumed) {
      final backgroundedAt = _backgroundedAt;
      _backgroundedAt = null;
      if (backgroundedAt != null &&
          DateTime.now().difference(backgroundedAt) >=
              const Duration(minutes: 5)) {
        unawaited(lockAndSignOut());
      } else {
        registerActivity();
      }
    }
  }

  String _googleErrorMessage(String code, [String? description]) {
    if (code == 'sign_in_canceled' || code == 'canceled') {
      return 'Se canceló el inicio de sesión con Google.';
    }
    final technicalDetail = description?.replaceAll(RegExp(r'\s+'), ' ').trim();
    final visibleDetail = technicalDetail == null
        ? null
        : technicalDetail.length > 240
        ? technicalDetail.substring(0, 240)
        : technicalDetail;
    final detailSuffix = visibleDetail == null || visibleDetail.isEmpty
        ? ''
        : ' Detalle: $visibleDetail';
    return 'No se pudo completar el inicio de sesión con Google. Código: $code.$detailSuffix';
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _authLoadRevision++;
    _idleTimer?.cancel();
    _authLoadTimer?.cancel();
    _passwordExposureTimer?.cancel();
    unawaited(_authSubscription?.cancel());
    unawaited(_credentialSubscription?.cancel());
    _passwordExposureChecker.close();
    _clearActiveVault();
    super.dispose();
  }
}
