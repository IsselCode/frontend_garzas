import 'dart:async';

import 'package:flutter/material.dart';
import 'package:frontend_garzas/commons/ctrl_response.dart';
import 'package:frontend_garzas/commons/title_bar_controller.dart';
import 'package:frontend_garzas/core/errors/exceptions.dart';
import 'package:frontend_garzas/core/services/api_client.dart';
import 'package:frontend_garzas/core/services/app_preferences.dart';
import 'package:frontend_garzas/core/services/navigation_service.dart';
import 'package:frontend_garzas/src/admin/clean/enums/enums.dart';
import 'package:frontend_garzas/src/admin/controllers/cash_register_controller.dart';
import 'package:frontend_garzas/src/admin/controllers/general_config_controller.dart';
import 'package:frontend_garzas/src/admin/views/home_admin_view.dart';
import 'package:frontend_garzas/src/auth/data/auth_api.dart';
import 'package:frontend_garzas/src/auth/data/auth_storage.dart';
import 'package:frontend_garzas/src/auth/models/auth_session.dart';
import 'package:frontend_garzas/src/auth/views/open_cash_register_cut_view.dart';
import 'package:frontend_garzas/src/auth/views/sign_in_view.dart';
import 'package:frontend_garzas/src/dispatch/views/home_dispatch_view.dart';
import 'package:frontend_garzas/src/sales/views/home_sales_view.dart';

// Bootstrap temporal para desarrollo. Cambia el rol aquí y bórralo después.
const _bootstrapAuthEnabled = false;
const _bootstrapAuthRole = AppRole.seller;
const _bootstrapAuthUsername = 'bootstrap';
const _bootstrapAuthDisplayName = 'Bootstrap';

class AuthController extends ChangeNotifier {
  final AuthApi authApi;
  final CashRegisterController cashRegisterController;
  final GeneralConfigController generalConfigController;
  final AuthStorage authStorage;
  final ApiClient apiClient;
  final NavigationService navigationService;
  final TitleBarController titleBarController;
  final AppPreferences appPreferences;

  AuthController({
    required this.authApi,
    required this.cashRegisterController,
    required this.generalConfigController,
    required this.authStorage,
    required this.apiClient,
    required this.navigationService,
    required this.titleBarController,
    required this.appPreferences,
  }) {
    apiClient.configureAuth(
      accessTokenProvider: () async => _session?.accessToken,
      unauthorizedHandler: () async {
        final response = await refreshSession(navigateOnFailure: true);
        return response.success;
      },
    );

    _initBootstrapSession();
  }

  AuthSession? _session;
  Timer? _refreshTimer;
  Future<CtrlResponse>? _refreshRequest;
  bool _isLoading = false;
  bool _initialized = false;

  AuthSession? get session => _session;
  bool get isLoading => _isLoading;
  bool get isAuthenticated => _session != null;
  bool get initialized => _initialized;
  String? get accessToken => _session?.accessToken;
  AppRole? get role => _session?.role;
  bool get rememberSession => appPreferences.rememberSession;

  //! Sessión

  Future<CtrlResponse> signIn(String username, String password) async {
    _setLoading(true);

    try {
      final session = await authApi.signIn(
        username: username,
        password: password,
      );

      await _setSession(session, persist: true);

      return CtrlResponse(
        success: true,
        message: 'Inicio de sesion exitoso',
        element: session,
      );
    } on AppException catch (e) {
      return CtrlResponse(success: false, message: e.message);
    } catch (e) {
      return CtrlResponse(success: false, message: e.toString());
    } finally {
      _initialized = true;
      _setLoading(false);
    }
  }

  Future<CtrlResponse> restoreSession() async {
    _setLoading(true);

    try {
      if (_bootstrapAuthEnabled) {
        _initialized = true;
        await _navigateToHome();
        return CtrlResponse(success: true, element: _session);
      }

      if (!rememberSession) {
        _initialized = true;
        await _clearSession();
        _navigateToSignIn();
        return CtrlResponse(success: false);
      }

      final storedSession = authStorage.readSession();
      _initialized = true;

      if (storedSession == null) {
        await _clearSession(persist: false);
        _navigateToSignIn();
        return CtrlResponse(success: false);
      }

      if (!storedSession.isExpired && !storedSession.shouldRefreshSoon) {
        await _setSession(storedSession, persist: false);
        await _navigateToHome();
        return CtrlResponse(success: true);
      }

      final response = await refreshSession(navigateOnFailure: true);
      if (response.success) {
        await _navigateToHome();
      }
      return response;
    } finally {
      _setLoading(false);
    }
  }

  Future<CtrlResponse> refreshSession({bool navigateOnFailure = false}) async {
    if (_refreshRequest != null) {
      return _refreshRequest!;
    }

    _refreshRequest = _performRefresh(navigateOnFailure: navigateOnFailure);
    final response = await _refreshRequest!;
    _refreshRequest = null;
    return response;
  }

  Future<void> logout() async {
    await _clearSession();
    _navigateToSignIn();
  }

  Future<bool> setRememberSession(bool value) async {
    final saved = await appPreferences.setRememberSession(value);
    if (!saved) return false;
    final currentSession = _session;
    final stored = value && currentSession != null
        ? await authStorage.saveSession(currentSession)
        : await authStorage.clearSession();
    notifyListeners();
    return stored;
  }

  Future<void> navigateToHome() async {
    await _navigateToHome();
  }

  Future<CtrlResponse> _performRefresh({
    required bool navigateOnFailure,
  }) async {
    final currentSession =
        _session ?? (rememberSession ? authStorage.readSession() : null);

    if (currentSession == null) {
      if (navigateOnFailure) {
        await _clearSession();
        _navigateToSignIn();
      }
      return CtrlResponse(
        success: false,
        message: 'No existe una sesion activa',
      );
    }

    try {
      final refreshedSession = await authApi.refreshToken(
        refreshToken: currentSession.refreshToken,
        previousRefreshToken: currentSession.refreshToken,
      );

      await _setSession(refreshedSession, persist: true);
      return CtrlResponse(success: true);
    } on AppException catch (e) {
      await _clearSession();
      if (navigateOnFailure) {
        _navigateToSignIn();
      }
      return CtrlResponse(success: false, message: e.message);
    } catch (_) {
      await _clearSession();
      if (navigateOnFailure) {
        _navigateToSignIn();
      }
      return CtrlResponse(
        success: false,
        message: 'No fue posible refrescar la sesion',
      );
    }
  }

  Future<void> _setSession(
    AuthSession newSession, {
    required bool persist,
  }) async {
    _session = newSession;
    titleBarController.setTitle(newSession.displayName);
    _scheduleRefresh();

    if (persist && rememberSession) {
      await authStorage.saveSession(newSession);
    } else if (!rememberSession) {
      await authStorage.clearSession();
    }

    notifyListeners();
  }

  void _initBootstrapSession() {
    if (!_bootstrapAuthEnabled) return;

    _session = AuthSession(
      accessToken: 'bootstrap-access-token',
      refreshToken: 'bootstrap-refresh-token',
      uid: 'bootstrap-user',
      username: _bootstrapAuthUsername,
      displayName: _bootstrapAuthDisplayName,
      role: _bootstrapAuthRole,
      expiresAt: DateTime.now().add(const Duration(days: 365)),
    );

    titleBarController.setTitle(_session!.displayName);
    _scheduleRefresh();
  }

  Future<void> _clearSession({bool persist = true}) async {
    _refreshTimer?.cancel();
    _refreshTimer = null;
    _session = null;
    titleBarController.setTitle('');

    if (persist) {
      await authStorage.clearSession();
    }

    notifyListeners();
  }

  void _scheduleRefresh() {
    _refreshTimer?.cancel();

    final currentSession = _session;
    if (currentSession == null) return;

    final refreshIn = currentSession.expiresAt
        .subtract(const Duration(minutes: 5))
        .difference(DateTime.now());

    if (refreshIn.isNegative) {
      unawaited(refreshSession(navigateOnFailure: true));
      return;
    }

    _refreshTimer = Timer(refreshIn, () {
      unawaited(refreshSession(navigateOnFailure: true));
    });
  }

  Future<void> _navigateToHome() async {
    final currentSession = _session;

    if (currentSession == null) {
      _navigateToSignIn();
      return;
    }

    // Cargar configuraciones del negocio
    await generalConfigController.loadGeneralConfig(forceRefresh: true);

    switch (currentSession.role) {
      case AppRole.admin:
        navigationService.pushAndRemoveUntil(const HomeAdminView());
        return;
      case AppRole.dispatch:
        navigationService.pushAndRemoveUntil(const HomeDispatchView());
        return;
      case AppRole.seller:
      case AppRole.salesDispatch:
        await navigateToOpenCashRegisterCut();
        titleBarController.notifyListeners();
        return;
    }
  }

  void _navigateToSignIn() {
    navigationService.pushAndRemoveUntil(SignInView());
  }

  void _setLoading(bool value) {
    if (_isLoading == value) return;
    _isLoading = value;
    notifyListeners();
  }

  Future<void> navigateToOpenCashRegisterCut() async {
    try {
      bool response = await cashRegisterController.active();

      if (response) {
        navigationService.pushAndRemoveUntil(HomeSalesView());
      } else {
        navigationService.pushAndRemoveUntil(OpenCashRegisterCutView());
      }
    } on AppException {
      // TODO: IMPLEMENTAR ERROR
    }
  }
}
